@testable import AgentKit
import ArchipelCore
import Foundation
import Testing

/// A support directory, a home and an XDG config home of their own, all inside one throwaway folder
/// and never the real ones.
struct OpenCodeHost {
    let root: URL
    var support: URL { root.appending(path: "Support", directoryHint: .isDirectory) }
    var home: URL { root.appending(path: "home", directoryHint: .isDirectory) }
    var configHome: URL { root.appending(path: "config", directoryHint: .isDirectory) }
    var pluginFile: URL { support.appending(path: "opencode-plugin/tui.js") }
    /// Stands in for the plugin the app bundles.
    var bundledPlugin: URL { root.appending(path: "bundle/archipel-opencode-tui.js") }

    static func with(_ body: (OpenCodeHost) throws -> Void) throws {
        let host = OpenCodeHost(root: FileManager.default.temporaryDirectory.appending(path: "opencode-host-\(UUID().uuidString)"))
        defer { try? FileManager.default.removeItem(at: host.root) }
        for folder in [host.support, host.home, host.configHome, host.bundledPlugin.deletingLastPathComponent()] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try Data("export default {}\n".utf8).write(to: host.bundledPlugin)
        try body(host)
    }

    var preparation: PreparationContext {
        let bundled = bundledPlugin
        return PreparationContext(supportDirectory: support) { name, ext in
            name == "archipel-opencode-tui" && ext == "js" ? bundled : nil
        }
    }

    func writeConfig(_ text: String) throws {
        let file = configHome.appending(path: "opencode/cli.json")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }

    func context(agentSessionID: String? = "ses_abc") -> LaunchContext {
        var context = LaunchFixture.context(agentSessionID: agentSessionID)
        context.supportDirectory = support
        context.environment = ["XDG_CONFIG_HOME": configHome.path]
        context.homeDirectory = home
        return context
    }
}

struct OpenCodeAdapterTests {
    let opencode = OpenCodeAdapter()

    func injectedPlugins(_ command: LaunchCommand) throws -> [Any]? {
        guard let json = command.environment["OPENCODE_CLI_CONFIG_CONTENT"] else { return nil }
        return try #require((try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])?["plugins"] as? [Any])
    }

    @Test func freshAndResumeUseTheSessionFlag() throws {
        let fresh = opencode.launchCommand(for: LaunchFixture.context(agentSessionID: "ses_abc"))
        #expect(fresh.executable == "opencode")
        #expect(fresh.arguments == ["--session=ses_abc"])
        LaunchFixture.expectHookEnvironment(fresh)
        #expect(fresh.environment["ARCHIPEL_HOOK_BIN"] == LaunchFixture.hook.path)

        let resumed = try #require(opencode.resumeCommand(for: LaunchFixture.context(agentSessionID: "ses_old")))
        #expect(resumed.arguments == ["--session=ses_old"])
    }

    @Test func presetIDsAreAcceptedByOpenCode() {
        let first = opencode.makePresetSessionID()
        #expect(first.hasPrefix("ses_"))
        #expect(first.count == 32)
        #expect(first.dropFirst(4).allSatisfy { $0.isHexDigit && !$0.isUppercase })
        #expect(first != opencode.makePresetSessionID())
    }

    // MARK: Plugin

    @Test func preparingInstallsThePluginAndLeavesAnIdenticalCopyAlone() throws {
        try OpenCodeHost.with { host in
            opencode.prepare(host.preparation)
            #expect(try Data(contentsOf: host.pluginFile) == Data(contentsOf: host.bundledPlugin))

            let stamp = Date(timeIntervalSince1970: 1_000_000)
            try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: host.pluginFile.path)
            opencode.prepare(host.preparation)
            let unchanged = try FileManager.default.attributesOfItem(atPath: host.pluginFile.path)[.modificationDate] as? Date
            #expect(unchanged == stamp)

            try Data("export default { v: 2 }\n".utf8).write(to: host.bundledPlugin)
            opencode.prepare(host.preparation)
            #expect(try Data(contentsOf: host.pluginFile) == Data(contentsOf: host.bundledPlugin))
        }
    }

    @Test func preparingWithoutTheBundledPluginInstallsNothing() throws {
        try OpenCodeHost.with { host in
            opencode.prepare(PreparationContext(supportDirectory: host.support) { _, _ in nil })
            #expect(!FileManager.default.fileExists(atPath: host.pluginFile.path))
        }
    }

    @Test func injectedConfigKeepsTheUsersPluginsFirst() throws {
        try OpenCodeHost.with { host in
            opencode.prepare(host.preparation)
            try host.writeConfig(#"{"plugins": ["@scope/theirs", ["local", {"a": 1}]]}"#)
            for command in [opencode.launchCommand(for: host.context()), try #require(opencode.resumeCommand(for: host.context()))] {
                let plugins = try #require(try injectedPlugins(command))
                #expect(plugins.count == 3)
                #expect(plugins[0] as? String == "@scope/theirs")
                #expect((plugins[1] as? [Any])?.first as? String == "local")
                #expect(plugins[2] as? String == host.pluginFile.deletingLastPathComponent().path)
            }
        }
    }

    @Test func injectedConfigIsByteForByteWhatOpenCodeGetsTold() throws {
        try OpenCodeHost.with { host in
            opencode.prepare(host.preparation)
            try host.writeConfig(#"{"plugins": ["a", {"b": 1}]}"#)
            let directory = host.pluginFile.deletingLastPathComponent()
            #expect(opencode.launchCommand(for: host.context()).environment["OPENCODE_CLI_CONFIG_CONTENT"]
                == OpenCodeCLIConfig.injectedConfig(userPlugins: [#""a""#, #"{"b":1}"#], pluginDirectory: directory))
        }
    }

    @Test func configIsReadForEveryLaunch() throws {
        try OpenCodeHost.with { host in
            opencode.prepare(host.preparation)
            #expect(try injectedPlugins(opencode.launchCommand(for: host.context()))?.count == 1)
            try host.writeConfig(#"{"plugins": ["added-since"]}"#)
            #expect(try injectedPlugins(opencode.launchCommand(for: host.context()))?.first as? String == "added-since")
        }
    }

    @Test func configIsFoundThroughTheHomeWithoutXDG() throws {
        try OpenCodeHost.with { host in
            opencode.prepare(host.preparation)
            let file = host.home.appending(path: ".config/opencode/cli.json")
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(#"{"plugins": ["from-home"]}"#.utf8).write(to: file)
            var context = host.context()
            context.environment = [:]
            #expect(try injectedPlugins(opencode.launchCommand(for: context))?.first as? String == "from-home")
        }
    }

    @Test func nothingIsInjectedWhenTheConfigCannotBeRead() throws {
        try OpenCodeHost.with { host in
            opencode.prepare(host.preparation)
            try host.writeConfig(#"{"plugins": "not a list"}"#)
            #expect(opencode.launchCommand(for: host.context()).environment["OPENCODE_CLI_CONFIG_CONTENT"] == nil)
            #expect(opencode.resumeCommand(for: host.context())?.environment["OPENCODE_CLI_CONFIG_CONTENT"] == nil)
        }
    }

    @Test func nothingIsInjectedWithoutThePlugin() throws {
        try OpenCodeHost.with { host in
            try host.writeConfig(#"{"plugins": ["a"]}"#)
            #expect(opencode.launchCommand(for: host.context()).environment["OPENCODE_CLI_CONFIG_CONTENT"] == nil)

            var context = host.context()
            context.supportDirectory = nil
            opencode.prepare(host.preparation)
            #expect(opencode.launchCommand(for: context).environment["OPENCODE_CLI_CONFIG_CONTENT"] == nil)
            #expect(opencode.launchCommand(for: host.context()).environment["OPENCODE_CLI_CONFIG_CONTENT"] != nil)
        }
    }

    @Test func chatSupport() throws {
        let acp = try #require(opencode.acp)
        #expect(acp.registryID == "opencode")
        #expect(acp.launch == .cli(arguments: ["acp"]))
        #expect(acp.sharesConversationIDs)
        #expect(acp.environment.isEmpty)
    }

    @Test func capabilities() {
        let capabilities = opencode.capabilities
        #expect(capabilities.sessionID == .presetByApp)
        #expect(capabilities.lifecycle == .hooksOnceSeen)
        #expect(!capabilities.answersApprovalsInTerminal)
        #expect(capabilities.usage == nil)
        #expect(!capabilities.reportsContextInTerminal)
        #expect(opencode.transcriptReader == nil)
        #expect(capabilities.settingsSections.map(\.rows.count) == [1])
        guard case .folder(let label, let location, let identifier)? = capabilities.settingsSections.first?.rows.first else {
            Issue.record("OpenCode's settings should show where its plugin lives")
            return
        }
        #expect(label == "Plugin")
        #expect(location(URL(fileURLWithPath: "/support")).path == "/support/opencode-plugin")
        #expect(identifier == "settings.openCode.reveal")
        #expect(opencode.hookTrustToken(link: LaunchFixture.stableHook) == nil)
        #expect(opencode.userSettingsHooks == nil)
        #expect(AgentRegistry.builtIn.adapter(forHookSource: "opencode")?.id == "opencode")
    }

    // MARK: cli.json

    @Test func readsPluginsFromJSONWithCommentsAndTrailingCommas() throws {
        let text = """
        {
          // where "plugins" live
          "theme": "https://example.com/a//b",
          "plugins": [
            "one", /* inline */
            ["two", {"k": "v"}],
          ],
        }
        """
        let plugins = try #require(OpenCodeCLIConfig.userPlugins(in: Data(text.utf8)))
        #expect(plugins == [#""one""#, #"["two",{"k":"v"}]"#])
    }

    @Test func aLineCommentEndsAtACRLFLineEnding() throws {
        let text = "{\r\n  // the plugins\r\n  \"plugins\": [\"one\"] // trailing\r\n}\r\n"
        #expect(OpenCodeCLIConfig.stripComments(text) == "{\r\n  \r\n  \"plugins\": [\"one\"] \r\n}\r\n")
        #expect(OpenCodeCLIConfig.userPlugins(in: Data(text.utf8)) == [#""one""#])
    }

    @Test func missingPluginsMeansNone() {
        #expect(OpenCodeCLIConfig.userPlugins(in: Data(#"{"theme":"x"}"#.utf8)) == [])
        #expect(OpenCodeCLIConfig.userPlugins(in: Data("  \n".utf8)) == [])
    }

    @Test func unreadableConfigIsNotGuessedAt() {
        #expect(OpenCodeCLIConfig.userPlugins(in: Data("{ nope".utf8)) == nil)
        #expect(OpenCodeCLIConfig.userPlugins(in: Data(#"{"plugins":"x"}"#.utf8)) == nil)
        #expect(OpenCodeCLIConfig.userPlugins(in: Data("[1]".utf8)) == nil)
    }

    @Test func configLocationFollowsXDG() throws {
        let home = URL(fileURLWithPath: "/Users/me")
        #expect(OpenCodeCLIConfig.fileURL(environment: [:], homeDirectory: home).path == "/Users/me/.config/opencode/cli.json")
        #expect(OpenCodeCLIConfig.fileURL(environment: ["XDG_CONFIG_HOME": "/x"], homeDirectory: home).path == "/x/opencode/cli.json")

        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let environment = ["XDG_CONFIG_HOME": folder.path]
        #expect(OpenCodeCLIConfig.userPlugins(environment: environment, homeDirectory: home) == [])
        try FileManager.default.createDirectory(at: folder.appending(path: "opencode"), withIntermediateDirectories: true)
        try Data(#"{"plugins":["a"]}"#.utf8).write(to: folder.appending(path: "opencode/cli.json"))
        #expect(OpenCodeCLIConfig.userPlugins(environment: environment, homeDirectory: home) == [#""a""#])
    }

    // MARK: Hooks

    func decode(_ payload: [String: Any]) -> DecodedHook? {
        opencode.decodeHook(source: "opencode", payload: payload, receivedAt: Date())
    }

    @Test func decodesEveryEvent() {
        func event(_ name: String, _ extra: [String: Any] = [:]) -> AgentEvent? {
            decode(["event": name, "opencodeSessionID": "ses_1"].merging(extra) { $1 })?.event
        }
        #expect(event("started") == .sessionStarted)
        #expect(event("started", ["running": false]) == .sessionStarted)
        #expect(event("started", ["running": true]) == .activity)
        #expect(event("switched", ["running": true]) == .activity)
        #expect(event("switched", ["running": false]) == .turnInterrupted)
        #expect(event("interrupted") == .turnInterrupted)
        #expect(event("prompt") == .promptSubmitted)
        #expect(event("busy") == .activity)
        #expect(event("permission-replied") == .activity)
        #expect(event("idle") == .turnFinished(message: nil))
        #expect(event("error", ["message": "boom"]) == .turnFailed(message: "boom"))
        #expect(event("permission", ["action": "bash", "resources": ["ls", "pwd"]]) == .attentionRequested(.permission, message: "ls, pwd"))
        #expect(event("permission", ["action": "edit"]) == .attentionRequested(.permission, message: "edit"))
        #expect(event("question") == .attentionRequested(.question, message: nil))
        #expect(event("question", ["message": "Which one?"]) == .attentionRequested(.question, message: "Which one?"))
        #expect(event("question-closed") == .activity)
        #expect(event("nonsense") == nil)
        // The plugin of an older Archipel, as above, sends no ids.
        #expect(event("permission", ["action": "edit", "requestID": "per_1"])
            == .attentionRequested(.permission, message: "edit", request: "per_1", closesByID: true))
        #expect(event("question", ["requestID": "frm_1"]) == .attentionRequested(.question, message: nil, request: "frm_1", closesByID: true))
        #expect(event("permission-replied", ["requestID": "per_1"]) == .requestClosed(id: "per_1"))
        #expect(event("question-closed", ["requestID": "frm_1"]) == .requestClosed(id: "frm_1"))
        #expect(decode(["event": "busy", "opencodeSessionID": "ses_1"])?.agentSessionID == "ses_1")
    }

    @Test func titleLosesItsPrefix() {
        #expect(opencode.conversationTitle(fromTerminalTitle: "OC | Fix the build") == "Fix the build")
        #expect(opencode.conversationTitle(fromTerminalTitle: "OpenCode") == nil)
        #expect(opencode.conversationTitle(fromTerminalTitle: "OC |  ") == nil)
        #expect(ClaudeAdapter().conversationTitle(fromTerminalTitle: "✳ Fix it") == "Fix it")
    }
}
