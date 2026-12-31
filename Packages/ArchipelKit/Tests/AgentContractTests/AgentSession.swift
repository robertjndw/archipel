import AgentKit
import ArchipelCore
import Foundation
import Testing
import TestSupport

/// One agent in a home folder of its own, started and followed the way the app does it.
@MainActor
final class AgentSession {
    private static let size = (columns: 120, rows: 40)
    static let command = "touch made.txt"
    static let prompt = "please make a file"

    let project: URL
    private let contract: Contract
    private let id = UUID()
    private let root: URL
    private let socket: URL
    private let hooks: HookServer
    private let hasReported = Gate()
    private var api: ModelAPI?
    private var port: UInt16 = 0
    private var following: Task<Void, Never>?
    private var terminal: PseudoTerminal?
    private var intake = HookIntake()
    private var notificationsSeen = 0

    private(set) var activity = SessionActivity()
    /// What the app was told, for the message of a failed test.
    private(set) var events: [AgentEvent] = []
    private(set) var agentSessionID: String?

    private var adapter: any AgentAdapter { contract.agent.adapter }

    /// `call` is what the model asks for, or nil for the command.
    init(_ contract: Contract, call: ModelAPI.Call? = nil) async throws {
        self.contract = contract
        // Short, since a socket's path has to stay below 104 bytes.
        root = URL(filePath: "/private/tmp/arc-\(String(UInt32.random(in: .min ... .max), radix: 36))", directoryHint: .isDirectory)
        project = root.appending(path: "project", directoryHint: .isDirectory)
        socket = root.appending(path: "hook.sock")
        Leftovers.watch(folder: root.path)
        for folder in [project, root.appending(path: "support"), root.appending(path: "tmp")] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        hooks = HookServer(socketURL: socket)
        try hooks.start()
        // OpenCode loads the app's plugin a moment after it has sent the prompt, and hears nothing of what
        // was asked before.
        let api = ModelAPI(contract.format, call: call ?? contract.command(Self.command)) { [hasReported] in
            // An agent without hooks never reports anything.
            Task {
                try? await Task.sleep(for: .seconds(5))
                hasReported.open()
            }
            await hasReported.pass()
        }
        self.api = api
        port = try await api.start()
        if contract.agent.adapter.capabilities.sessionID == .presetByApp { agentSessionID = contract.agent.adapter.makePresetSessionID() }

        let home = root.appending(path: "home")
        for (path, text) in contract.files(port, project.path) {
            let file = home.appending(path: path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file)
        }
        adapter.prepare(PreparationContext(supportDirectory: root.appending(path: "support", directoryHint: .isDirectory)) { name, ext in
            Self.appResource(name + "." + ext)
        })
        following = Task { [weak self, messages = hooks.messages] in
            for await message in messages { self?.receive(message) }
        }
    }

    func end() {
        terminal?.end()
        following?.cancel()
        hooks.stop()
        Leftovers.end(in: root.path)
        try? FileManager.default.removeItem(at: root)
        Leftovers.forget(folder: root.path)
    }

    /// `resuming` goes on with the conversation, as the app does after a restart.
    func start(resuming: Bool = false) async throws {
        await terminal?.hangUp()
        terminal?.end()
        activity = SessionActivity()
        events = []
        notificationsSeen = 0
        intake.forgetHooks(of: id)
        let environment = [
            "HOME": root.path + "/home", "TMPDIR": root.path + "/tmp", "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin", "TERM": "xterm-256color",
            "LANG": "en_US.UTF-8",
        ].merging(contract.environment(port)) { $1 }
        let hook = try #require(Products.hook, "archipel-hook was not built next to the tests")
        let context = LaunchContext(
            archipelSessionID: id, agentSessionID: agentSessionID, hookExecutableURL: hook, stableHookURL: hook, socketURL: socket,
            supportDirectory: root.appending(path: "support", directoryHint: .isDirectory), environment: environment,
            homeDirectory: root.appending(path: "home", directoryHint: .isDirectory)
        )
        let launch = resuming ? try #require(adapter.resumeCommand(for: context)) : adapter.launchCommand(for: context)
        let executable = try #require(Self.path(of: launch.executable), "\(launch.executable) is not installed")
        activity.apply(.launched, isBeingViewed: false)
        let (columns, rows) = Self.size
        terminal = try PseudoTerminal(
            executable, launch.arguments + contract.arguments + (resuming ? [] : adapter.initialPromptArguments(Self.prompt)),
            environment: environment.merging(launch.environment) { $1 }, in: project, columns: UInt16(columns), rows: UInt16(rows)
        ) { piece, all in
            let piece = String(decoding: piece, as: UTF8.self)
            // Where the cursor is, and what kind of terminal this is.
            if piece.contains("\u{1B}[6n") {
                let cursor = TerminalScreen(all, columns: columns, rows: rows).cursor
                return "\u{1B}[\(cursor.row + 1);\(cursor.column + 1)R"
            }
            return piece.contains("\u{1B}[c") ? "\u{1B}[?62;22c" : nil
        }
    }

    var screen: String { look().text }

    func type(_ keys: String) { terminal?.type(keys) }

    /// Chooses from a menu step by step. Codex ignores keys that come right after it has drawn one.
    func choose(_ label: String, number: String) async throws {
        try await wait("offering \"\(label)\"") { $0.screen.contains(label) }
        var next = ContinuousClock.now
        try await wait("done with the menu for \"\(label)\"") { session in
            guard let line = session.screen.split(separator: "\n").first(where: { $0.contains(label) }) else { return true }
            if ContinuousClock.now >= next {
                session.type(line.contains("›") ? "\r" : number)
                next = .now + .milliseconds(300)
            }
            return false
        }
    }

    /// Waits for something the app would see. A failure says all there is to know: the next one to look at
    /// it may only have the log of a run in CI.
    func wait(_ what: String, atMost limit: Duration = .seconds(60), at location: SourceLocation = #_sourceLocation, _ isTrue: (AgentSession) -> Bool) async throws {
        let end = ContinuousClock.now + limit
        while true {
            look()
            if isTrue(self) { return }
            guard ContinuousClock.now < end, terminal?.isRunning == true else { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        Issue.record("\(contract.name): not \(what).\(report)", sourceLocation: location)
        throw TimedOut(description: what)
    }

    var report: Comment {
        """

        status: \(activity.status), request: \(activity.pendingRequest?.summary ?? "none"), running: \(terminal?.isRunning == true)
        events: \(events.map { "\($0)" }.joined(separator: ", "))
        requests to the API: \(api?.paths.joined(separator: ", ") ?? "")
        screen:
        \(screen.split(separator: "\n").joined(separator: "\n"))
        """
    }

    // MARK: As the app does

    @discardableResult
    private func look() -> TerminalScreen {
        let screen = TerminalScreen(terminal?.raw ?? Data(), columns: Self.size.columns, rows: Self.size.rows)
        for body in screen.notifications.dropFirst(notificationsSeen) { receive(notification: body) }
        notificationsSeen = screen.notifications.count
        return screen
    }

    private func receive(_ message: HookMessage) {
        let facts = HookIntake.SessionFacts(agent: contract.agent, interface: .terminal, isPlainShell: false, agentSessionID: agentSessionID, launchedAt: .now)
        for effect in intake.receive(message, session: facts) {
            switch effect {
            case .event(let event):
                apply(event)
                hasReported.open()
            case .saveAgentSessionID(let id): agentSessionID = id
            default: break
            }
        }
    }

    /// See `AppModel.receiveTerminalNotification`.
    private func receive(notification body: String) {
        let isHooked = adapter.capabilities.lifecycle == .hooks || intake.hookedSessions.contains(id)
        guard !isHooked || adapter.announcesPromptsInTerminal, let reason = adapter.attentionReason(forTerminalNotification: body) else { return }
        apply(isHooked && reason == .permission ? .attentionConfirmed(reason, message: body) : .attentionRequested(reason, message: body))
    }

    private func apply(_ event: AgentEvent) {
        events.append(event)
        activity.apply(event, isBeingViewed: false)
    }

    // MARK: What it needs

    static func path(of program: String) -> String? {
        ["/opt/homebrew/bin/", "/usr/local/bin/", NSHomeDirectory() + "/.local/bin/"].map { $0 + program }.first(where: FileManager.default.isExecutableFile)
    }

    /// The app's own file, which a package test only finds in the repository.
    private nonisolated static func appResource(_ name: String) -> URL? {
        var folder = URL(filePath: #filePath)
        for _ in 0..<5 { folder.deleteLastPathComponent() }
        let file = folder.appending(path: "Archipel/Resources/OpenCode/\(name)")
        return FileManager.default.fileExists(atPath: file.path) ? file : nil
    }
}

private final class BundleToken {}

private enum Products {
    static let hook = [Bundle(for: BundleToken.self), Bundle.main]
        .map { $0.bundleURL.deletingLastPathComponent().appending(path: "archipel-hook") }
        .first { FileManager.default.isExecutableFile(atPath: $0.path) }
}
