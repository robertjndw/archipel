import AgentKit
import AppKit
import ArchipelCore
import GitKit
import SwiftUI
import UISupport

/// What a newcomer sees in place of the panes until the first project is added: a short tour that
/// checks the tools, asks the few choices worth making up front and ends at Add Project. What it
/// checks comes in as plain values, so every combination of missing tools can be previewed. The
/// choices go straight to the settings, so they show up in Settings and can be changed there later.
struct WelcomeView: View {
    enum Step: Int, CaseIterable {
        case welcome, setup, interface, sidebar, panes, ready
    }

    struct Agent: Identifiable, Equatable {
        let id: String
        let name: String
        let symbol: String
        let isInstalled: Bool
        let isDefault: Bool
        let installURL: URL?
    }

    struct Checks: Equatable {
        var agents: [Agent]
        var isGitInstalled: Bool
        var gitHubCLI: GitHubAccess
        /// Launched from the DMG or Downloads, so macOS runs it from a randomized read-only path.
        var isTranslocated: Bool

        var hasInstalledAgent: Bool { agents.contains(where: \.isInstalled) }
    }

    let checks: Checks
    let settings: AppSettings
    /// Stored per agent in the settings, so the caller decides which agents a choice here covers.
    @Binding var interface: SessionInterface
    var onAddProject: () -> Void = {}
    var onCloneRepository: () -> Void = {}
    var onMakeDefault: (String) -> Void = { _ in }
    var onStepChange: (Step) -> Void = { _ in }

    @State private var step: Step
    /// The step the buttons lead to. The shown one follows it an update later, see `go`.
    @State private var pendingStep: Step
    @State private var goingForward = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        checks: Checks,
        settings: AppSettings,
        interface: Binding<SessionInterface>,
        startingAt step: Step = .welcome,
        onAddProject: @escaping () -> Void = {},
        onCloneRepository: @escaping () -> Void = {},
        onMakeDefault: @escaping (String) -> Void = { _ in },
        onStepChange: @escaping (Step) -> Void = { _ in }
    ) {
        self.checks = checks
        self.settings = settings
        _interface = interface
        _step = State(initialValue: step)
        _pendingStep = State(initialValue: step)
        self.onAddProject = onAddProject
        self.onCloneRepository = onCloneRepository
        self.onMakeDefault = onMakeDefault
        self.onStepChange = onStepChange
    }

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    ZStack {
                        content
                            .id(step)
                            .transition(transition)
                    }
                    // A fixed height keeps the footer still while steps of different heights slide by.
                    .frame(height: 540)
                    .clipped()
                    footer
                }
                // On top of the one that sets the step. A real mouse click skips a Button's withAnimation for
                // some views in this app, and the step would then swap in one frame.
                .animation(stepAnimation, value: step)
                .frame(width: 520)
                .padding(.vertical, 32)
                .frame(maxWidth: .infinity, minHeight: proxy.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: checks)
        .onChange(of: pendingStep) { withAnimation(stepAnimation) { step = pendingStep } }
        .onChange(of: step) { onStepChange(step) }
        .accessibilityIdentifier("welcome")
    }

    private var transition: AnyTransition {
        if reduceMotion { return .crossfade }
        return .asymmetric(
            insertion: .move(edge: goingForward ? .trailing : .leading).combined(with: .opacity),
            removal: .move(edge: goingForward ? .leading : .trailing).combined(with: .opacity)
        )
    }

    /// A step leaves with the transition it was last drawn with, so the direction has to be set one
    /// update before the step.
    private func go(_ delta: Int) {
        guard let next = Step(rawValue: pendingStep.rawValue + delta) else { return }
        goingForward = delta > 0
        pendingStep = next
    }

    private var stepAnimation: Animation? {
        reduceMotion ? nil : .smooth(duration: 0.35)
    }

    // MARK: - Steps

    @ViewBuilder private var content: some View {
        switch step {
        case .welcome:
            StepLayout(hero: AppIconHero(), title: String(localized: "Welcome to Archipel"), message: String(localized: "Run coding agents side by side, each in its own worktree.")) {
                VStack(alignment: .leading, spacing: 16) {
                    point("square.stack.3d.up.fill", String(localized: "Islands"), String(localized: "Groups of projects, like Work and Personal. Switch between them with Control-1 to 9."))
                    point("folder.fill", String(localized: "Projects"), String(localized: "A git repository on this Mac."))
                    point("arrow.triangle.branch", String(localized: "Worktrees"), String(localized: "One checkout per task, with its own branch and agent sessions, so agents never edit the same files."))
                }
            }

        case .setup:
            StepLayout(symbol: "checklist", title: String(localized: "Your Agents and Tools"), message: String(localized: "Archipel starts the agents installed on this Mac. New sessions use the default one.")) {
                VStack(alignment: .leading, spacing: 20) {
                    section(String(localized: "Agents")) {
                        ForEach(checks.agents) { agentRow($0) }
                        if !checks.hasInstalledAgent {
                            note(String(localized: "Install at least one agent to start sessions. Archipel finds it on your login shell's PATH when you come back."))
                        }
                    }
                    section(String(localized: "Tools")) {
                        toolRow("Git", symbol: "terminal", note: checks.isGitInstalled ? nil : String(localized: "Needed for branches and worktrees. Part of Apple's Command Line Tools.")) {
                            if checks.isGitInstalled {
                                badge(String(localized: "Installed"))
                            } else {
                                Button("Install") { DeveloperTools.install() }
                                    .buttonStyle(.link)
                            }
                        }
                        toolRow("GitHub CLI", symbol: "link", note: gitHubNote) {
                            switch checks.gitHubCLI {
                            case .notInstalled: Link("Install", destination: URL(string: "https://cli.github.com")!)
                            case .signedOut: Text("Not signed in").foregroundStyle(.orange)
                            case .unknown: OrbitIndicator().controlSize(.small)
                            case .signedIn, .turnedOff, .failed: badge(String(localized: "Installed"))
                            }
                        }
                    }
                    if checks.isTranslocated {
                        note(String(localized: "Move Archipel to the Applications folder and open it from there. Run from the disk image or Downloads, it can't update itself or report status from shell tabs."))
                    }
                }
            }

        case .interface:
            StepLayout(symbol: "bubble.left.and.text.bubble.right.fill", title: String(localized: "Chat or Terminal"), message: String(localized: "How new agent sessions open. Each session can switch later from the Session menu.")) {
                VStack(spacing: 14) {
                    TilePicker(selection: $interface, options: SessionInterface.allCases, title: \.title, previewRadius: Chrome.controlRadius) {
                        InterfacePreview(interface: $0)
                    }
                    Text(interface.welcomeSummary)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .contentTransition(.opacity)
                }
            }
            // The picker animates only its own tiles. Without this the summary's cross-fade never
            // plays and the text swaps in one frame while the ring is still sliding.
            .animation(reduceMotion ? nil : Motion.selection, value: interface)

        case .sidebar:
            StepLayout(symbol: "sidebar.left", title: String(localized: "Sidebar"), message: String(localized: "How much room each worktree gets, and what its row shows.")) {
                sidebarChoices
            }

        case .panes:
            StepLayout(symbol: "rectangle.split.2x1.fill", title: String(localized: "Panes"), message: String(localized: "Split the window to keep a diff or a file next to an agent. You can change this later in Settings > Appearance.")) {
                @Bindable var settings = settings
                VStack(spacing: 14) {
                    TilePicker(selection: $settings.paneStyle, options: AppSettings.PaneStyle.allCases, title: \.title) {
                        PaneStylePreview(style: $0, gap: 1.5).enlarged(by: 2.2)
                    }
                    Text(settings.paneStyle.summary)
                        .foregroundStyle(.secondary)
                        .contentTransition(.opacity)
                }
            }
            // As for the interface step: the picker animates only its own tiles.
            .animation(reduceMotion ? nil : Motion.selection, value: settings.paneStyle)

        case .ready:
            StepLayout(symbol: "folder.fill.badge.plus", title: String(localized: "Add Your First Project"), message: String(localized: "Choose a folder with a git repository. It becomes the first project on this island.")) {
                VStack(spacing: 24) {
                    // Under the message it answers, so the footer keeps one action beside the page dots.
                    Button("Or clone a repository…", action: onCloneRepository)
                        .buttonStyle(.link)
                    VStack(alignment: .leading, spacing: 12) {
                        shortcut("⌘K", String(localized: "Go to any island, worktree, session or command"))
                        shortcut("⌘T", String(localized: "Start a session with your default agent"))
                        shortcut("⇧⌘N", String(localized: "Add a worktree for a new task"))
                        shortcut("⇧⌘U", String(localized: "Jump to the next session that needs you"))
                    }
                }
            }
        }
    }

    /// Density tiles plus the row preview from Settings. The row parts get checkboxes here because
    /// in Settings they are only in the preview's context menu, which new users won't find.
    private var sidebarChoices: some View {
        @Bindable var settings = settings
        return VStack(spacing: 16) {
            TilePicker(selection: $settings.sidebarDensity, options: AppSettings.SidebarDensity.allCases, title: \.title) {
                SidebarDensityPreview(density: $0)
            }
            SidebarRowsPreview(settings: settings)
            HStack(spacing: 18) {
                Toggle("Git status", isOn: $settings.showsGitStatusInSidebar)
                Toggle("Pull requests", isOn: $settings.showsPullRequestsInSidebar)
                Toggle("Agent messages", isOn: $settings.showsAgentMessagesInSidebar)
            }
            .toggleStyle(.checkbox)
        }
    }

    // MARK: - Footer

    private var footer: some View {
        HStack {
            Button("Back") { go(-1) }
                .buttonStyle(.glass)
                .untinted()
                .opacity(step == .welcome ? 0 : 1)
                .disabled(step == .welcome)
            Spacer()
            if step == .ready {
                Button("Add Project…", action: onAddProject)
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
            } else {
                Button("Continue") { go(1) }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        // An overlay, so the dots stay centered while the buttons on either side change width.
        .overlay { PageDots(count: Step.allCases.count, current: step.rawValue) }
        .controlSize(.large)
        .buttonBorderShape(.capsule)
        .padding(.top, 12)
    }

    // MARK: - Pieces

    private func point(_ symbol: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: symbol)
                .font(.title2)
                .foregroundStyle(.tint)
                .frame(width: 32)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(detail)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }

    private func section<Rows: View>(_ title: String, @ViewBuilder rows: () -> Rows) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
            rows()
        }
        .multilineTextAlignment(.leading)
    }

    private func agentRow(_ agent: Agent) -> some View {
        HStack(spacing: 10) {
            Image(symbol: agent.symbol)
                .frame(width: 20)
                .accessibilityHidden(true)
            Text(agent.name)
            Spacer(minLength: 12)
            if !agent.isInstalled {
                Text("Not installed").foregroundStyle(.secondary)
                if let url = agent.installURL { Link("Install", destination: url) }
            } else if agent.isDefault {
                badge(String(localized: "Default"))
            } else {
                Button("Make Default") { onMakeDefault(agent.id) }
                    .buttonStyle(.link)
            }
        }
        .opacity(agent.isInstalled ? 1 : 0.7)
    }

    private var gitHubNote: String? {
        switch checks.gitHubCLI {
        case .notInstalled: String(localized: "Optional. Shows pull requests, their checks and the repository's issues.")
        case .signedOut: String(localized: "Run “gh auth login” in Terminal to see pull requests and issues.")
        case .unknown, .signedIn, .turnedOff, .failed: nil
        }
    }

    private func toolRow<Status: View>(_ name: String, symbol: String, note: String?, @ViewBuilder status: () -> Status) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(.secondary)
                .frame(width: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                if let note {
                    Text(note)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            status()
        }
    }

    private func shortcut(_ keys: String, _ action: String) -> some View {
        HStack(spacing: 14) {
            Text(keys)
                .font(.body.monospaced())
                .foregroundStyle(.secondary)
                .frame(width: 56, alignment: .trailing)
            Text(action)
        }
        .accessibilityElement(children: .combine)
    }

    private func badge(_ text: String) -> some View {
        Label(text, systemImage: "checkmark.circle.fill")
            .foregroundStyle(.green)
            .transition(reduceMotion ? .fadeIn : AnyTransition(.blurReplace))
    }

    private func note(_ text: String) -> some View {
        Label {
            Text(text).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
        .font(.callout)
    }
}

private extension SessionInterface {
    var welcomeSummary: String {
        switch self {
        case .terminal: String(localized: "The agent's own CLI in a Ghostty terminal.")
        case .acp: String(localized: "The conversation as messages instead of a terminal.")
        }
    }
}

private extension View {
    /// The Settings tiles are drawn for a narrow form. Scaling the drawing, rather than giving it more
    /// room, keeps every proportion the same as what Settings shows.
    func enlarged(by factor: CGFloat) -> some View {
        scaleEffect(factor)
            .frame(width: AppearancePreview.size.width * factor, height: AppearancePreview.size.height * factor)
    }
}

// MARK: - Layout

private struct StepLayout<Hero: View, Detail: View>: View {
    let hero: Hero
    let title: String
    let message: String
    @ViewBuilder let detail: Detail

    var body: some View {
        VStack(spacing: 12) {
            Spacer(minLength: 0)
            hero.padding(.bottom, 6)
            Text(title)
                .font(.largeTitle.weight(.semibold))
            Text(message)
                .font(.title3)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            detail
                .padding(.top, 14)
            Spacer(minLength: 0)
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 12)
    }
}

extension StepLayout where Hero == SymbolHero {
    init(symbol: String, title: String, message: String, @ViewBuilder detail: () -> Detail) {
        self.init(hero: SymbolHero(name: symbol), title: title, message: message, detail: detail)
    }
}

private struct SymbolHero: View {
    let name: String
    @ScaledMetric private var size = 52.0
    @State private var appeared = false

    var body: some View {
        Image(systemName: name)
            .font(.system(size: size))
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(.tint)
            // One bounce as the step slides in. Symbol effects already respect Reduce Motion.
            .symbolEffect(.bounce, value: appeared)
            .frame(height: size * 1.3)
            .accessibilityHidden(true)
            .onAppear { appeared = true }
    }
}

private struct AppIconHero: View {
    @ScaledMetric private var size = 96.0

    var body: some View {
        Image(nsImage: NSApp.applicationIconImage)
            .resizable()
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

private struct PageDots: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let count: Int
    let current: Int

    var body: some View {
        HStack(spacing: 7) {
            ForEach(0..<count, id: \.self) { index in
                Capsule()
                    .fill(index == current ? Color.primary : Color.secondary.opacity(0.35))
                    .frame(width: index == current ? 18 : 7, height: 7)
            }
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.3), value: current)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Step \(current + 1) of \(count)")
    }
}

/// A sketch of a session in each interface: prompt lines on the terminal's own colors, or a
/// conversation of bubbles. Bars instead of text, like the other Settings tiles.
private struct InterfacePreview: View {
    let interface: SessionInterface
    static let size = CGSize(width: 170, height: 106)

    var body: some View {
        Group {
            switch interface {
            case .terminal: terminal
            case .acp: chat
            }
        }
        .frame(width: Self.size.width, height: Self.size.height, alignment: .topLeading)
    }

    private var terminal: some View {
        let text = Color.white.opacity(0.45)
        return VStack(alignment: .leading, spacing: 7) {
            prompt { bar(70, .white.opacity(0.8)) }
            bar(110, text)
            bar(90, text)
            HStack(spacing: 4) { bar(26, .orange.opacity(0.8)); bar(60, text) }
            bar(100, text)
            prompt { Rectangle().fill(.white.opacity(0.8)).frame(width: 5, height: 9) }
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // Dark in both appearances, like most terminal themes.
        .background(Color(white: 0.11))
    }

    private func prompt(@ViewBuilder _ rest: () -> some View) -> some View {
        HStack(spacing: 4) {
            Text("❯").font(.system(size: 9, design: .monospaced)).foregroundStyle(.green)
            rest()
        }
        .frame(height: 9)
    }

    private func bar(_ width: CGFloat, _ color: Color) -> some View {
        Capsule().fill(color).frame(width: width, height: 3)
    }

    private var chat: some View {
        VStack(spacing: 7) {
            bubble(widths: [64, 40], isUser: true)
            bubble(widths: [110, 96, 70], isUser: false)
            HStack(spacing: 4) {
                RoundedRectangle(cornerRadius: 2).fill(.tint.opacity(0.6)).frame(width: 8, height: 8)
                Capsule().fill(.tertiary).frame(width: 60, height: 3)
                Spacer(minLength: 0)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
    }

    private func bubble(widths: [CGFloat], isUser: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(widths, id: \.self) { width in
                Capsule().fill(isUser ? AnyShapeStyle(.white.opacity(0.9)) : AnyShapeStyle(.secondary)).frame(width: width, height: 3)
            }
        }
        .padding(.horizontal, isUser ? 8 : 0)
        .padding(.vertical, isUser ? 6 : 0)
        .background {
            if isUser { RoundedRectangle(cornerRadius: Chrome.controlRadius, style: .continuous).fill(.tint) }
        }
        .frame(maxWidth: .infinity, alignment: isUser ? .trailing : .leading)
    }
}

// MARK: - Model glue

/// Fills `WelcomeView` from the model. The model already looks for agents and git again whenever
/// the app comes forward; `gh` is only looked up here, since nothing else needs to know before a
/// project exists.
struct WelcomeScreen: View {
    @Environment(AppModel.self) private var model
    let onAddProject: () -> Void
    let onCloneRepository: () -> Void

    @State private var gitHubCLI = GitHubAccess.unknown

    var body: some View {
        WelcomeView(
            checks: checks,
            settings: model.settings,
            interface: interface,
            // After the tour, an empty workspace only needs Add Project.
            startingAt: model.settings.hasSeenWelcome ? .ready : .welcome,
            onAddProject: onAddProject,
            onCloneRepository: onCloneRepository,
            onMakeDefault: { id in
                if let agent = model.agentRegistry.adapter(id: id) { model.makeDefault(agent) }
            },
            onStepChange: { step in
                if step == .ready { model.settings.hasSeenWelcome = true }
            }
        )
        // Again when the login shell turns out to have another PATH than at launch.
        .task(id: model.loginPATH) { await lookForGitHubCLI() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await lookForGitHubCLI() }
        }
    }

    private var checks: WelcomeView.Checks {
        let defaultID = model.defaultAgent.id
        return WelcomeView.Checks(
            // The shell takes no prompts and is always there, so it is not worth a row.
            agents: model.agentRegistry.adapters.filter(\.capabilities.acceptsPrompts).map {
                WelcomeView.Agent(
                    id: $0.id, name: $0.displayName, symbol: $0.symbolName,
                    isInstalled: model.isInstalled($0), isDefault: $0.id == defaultID,
                    installURL: $0.installURL
                )
            },
            isGitInstalled: model.isGitAvailable,
            gitHubCLI: gitHubCLI,
            isTranslocated: Bundle.main.bundlePath.contains("/AppTranslocation/")
        )
    }

    /// The interface is stored per agent. The tour asks once and sets it for every agent that can
    /// run as a chat; it reads back the default agent's, since that is what ⌘T opens.
    private var interface: Binding<SessionInterface> {
        let settings = model.settings
        let chatAgents = model.agentRegistry.adapters.filter { $0.acp != nil }
        return Binding(
            get: { settings.interface(for: model.defaultAgent.id) },
            set: { new in
                for agent in chatAgents { settings.setInterface(new, for: agent.id) }
            }
        )
    }

    private func lookForGitHubCLI() async {
        let found = await model.gitHubCLIAccess()
        if !Task.isCancelled, found != gitHubCLI { gitHubCLI = found }
    }
}

// MARK: - Previews

#if DEBUG
private func previewAgents(installed: Set<String>, default defaultID: String = "claude") -> [WelcomeView.Agent] {
    AgentRegistry.builtIn.adapters.filter(\.capabilities.acceptsPrompts).map {
        WelcomeView.Agent(
            id: $0.id, name: $0.displayName, symbol: $0.symbolName,
            isInstalled: installed.contains($0.id), isDefault: $0.id == defaultID,
            installURL: $0.installURL
        )
    }
}

/// The preview model has its own defaults suite, cleared for each preview, so clicking tiles and
/// checkboxes in the canvas never changes the Debug app's settings.
private struct WelcomePreview: View {
    var step: WelcomeView.Step = .welcome
    var installed: Set<String> = ["claude", "codex"]
    var isGitInstalled = true
    var gitHubCLI = GitHubAccess.signedIn
    var isTranslocated = false
    var size = CGSize(width: 900, height: 760)

    @State private var defaultAgent = "claude"
    @State private var interface = SessionInterface.terminal
    @State private var model = AppModel.emptyPreview()

    var body: some View {
        WelcomeView(
            checks: .init(
                agents: previewAgents(installed: installed, default: defaultAgent),
                isGitInstalled: isGitInstalled,
                gitHubCLI: gitHubCLI,
                isTranslocated: isTranslocated
            ),
            settings: model.settings,
            interface: $interface,
            startingAt: step,
            onMakeDefault: { defaultAgent = $0 }
        )
        // The sidebar rows read the model.
        .environment(model)
        .frame(width: size.width, height: size.height)
    }
}

#Preview("1 Welcome") { WelcomePreview(step: .welcome) }
#Preview("2 Agents and Tools") { WelcomePreview(step: .setup, installed: ["claude"], gitHubCLI: .signedOut) }
#Preview("2 Nothing Installed") {
    WelcomePreview(step: .setup, installed: [], isGitInstalled: false, gitHubCLI: .notInstalled, isTranslocated: true)
}
#Preview("3 Chat or Terminal") { WelcomePreview(step: .interface) }
#Preview("4 Sidebar") { WelcomePreview(step: .sidebar) }
#Preview("5 Panes") { WelcomePreview(step: .panes) }
#Preview("6 Add Project") { WelcomePreview(step: .ready) }
#Preview("Short Window") {
    WelcomePreview(step: .setup, gitHubCLI: .unknown, size: CGSize(width: 700, height: 480))
}
#Preview("Dark") {
    WelcomePreview(step: .interface)
        .preferredColorScheme(.dark)
}
#endif
