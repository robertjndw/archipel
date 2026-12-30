import ACPKit
import AgentKit
import ArchipelCore
import ChatUI
import RemoteKit
import SwiftUI
import UISupport

/// Whether a new session of the agent opens in a terminal or as a chat, and the program the chat
/// runs on. Only for agents that can run as a chat.
struct AgentInterfaceSection: View {
    @Environment(AppModel.self) private var model
    let agent: any AgentAdapter

    var body: some View {
        Section {
            // fixedSize only on the control, as in Appearance, so the row still spans the form.
            LabeledContent {
                Picker("New sessions open in", selection: interface) {
                    ForEach(SessionInterface.allCases, id: \.self) { interface in
                        Text(interface.title).tag(interface)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
                .accessibilityIdentifier("settings.agents.\(agent.id).interface")
            } label: {
                Text("New sessions open in")
            }
            if case .registry = agent.acp?.launch {
                ChatAdapterRow(agent: agent)
                // Each machine has an adapter of its own.
                ForEach(machines) { machine in
                    ChatAdapterRow(agent: agent, machine: machine)
                }
            }
            // Known only once a chat of the agent has started and said so.
            if model.chatFacts.facts[agent.id]?.canLogOut == true {
                AgentAccountRow(agent: agent)
            }
        } footer: {
            Text("Chat shows the conversation as messages instead of a terminal, and talks to the agent over the Agent Client Protocol. Presets always open in a terminal. A session can switch later from the Session menu.")
        }
    }

    /// The machines the agent runs on.
    private var machines: [Machine] {
        model.settings.remoteMachinesEnabled ? model.remoteMachines.machines.filter { !model.keepsClaudeHere(agent, on: $0.id) } : []
    }

    private var interface: Binding<SessionInterface> {
        Binding(
            get: { model.settings.interface(for: agent.id) },
            set: { model.settings.setInterface($0, for: agent.id) }
        )
    }
}

/// Signs the agent out of its account, for whoever wants to switch accounts or leave the Mac
/// signed out. Asks first: every chat of the agent will want a sign-in again.
///
/// The work is not cancelled when the pane goes away: a sign-out cut off halfway would leave the
/// user unsure whether it happened.
private struct AgentAccountRow: View {
    enum Status: Equatable {
        case idle
        case signingOut
        case signedOut
        case failed(String)
    }

    @Environment(AppModel.self) private var model
    let agent: any AgentAdapter

    @State private var status: Status
    @State private var isConfirming = false

    /// Previews pass a `status` to show the row in it.
    init(agent: any AgentAdapter, status: Status = .idle) {
        self.agent = agent
        _status = State(initialValue: status)
    }

    var body: some View {
        LabeledContent {
            Button("Sign Out…") { isConfirming = true }
                .disabled(status == .signingOut)
                .accessibilityIdentifier("settings.agents.\(agent.id).signOut")
        } label: {
            Text("Account")
            if let line {
                Text(line)
            }
        }
        .confirmationDialog("Sign out of \(agent.displayName)?", isPresented: $isConfirming) {
            Button("Sign Out", role: .destructive, action: signOut)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Chats of \(agent.displayName) will ask you to sign in again. Terminal sessions of \(agent.displayName) may be signed out too.")
        }
    }

    private var line: String? {
        switch status {
        case .idle: nil
        case .signingOut: String(localized: "Signing out…")
        case .signedOut: String(localized: "Signed out.")
        case .failed(let message): message
        }
    }

    private func signOut() {
        guard status != .signingOut else { return }
        status = .signingOut
        let model = model
        let agent = agent
        Task {
            do {
                try await model.signOut(of: agent)
                status = .signedOut
            } catch is CancellationError {
                status = .idle
            } catch {
                status = .failed(error.localizedDescription)
            }
        }
    }
}

/// The adapter program a chat of this agent runs, downloaded from the ACP registry, on this Mac or on
/// a machine. A chat installs it on first start by itself; this row shows which version is there and
/// installs or updates it ahead of time, so the user does not wait in the chat.
private struct ChatAdapterRow: View {
    @Environment(AppModel.self) private var model
    let agent: any AgentAdapter
    var machine: Machine?
    /// For previews, which have no adapter to look at.
    var preview: ChatAdapterStatus?

    @State private var launcher: (any ChatAdapterInstalling)?

    var body: some View {
        let status = preview ?? model.chatAdapterStatus(for: agent.id, on: machine?.id)
        LabeledContent {
            if status.isInstalling {
                Button("Cancel", systemImage: "xmark.circle.fill") { status.cancel() }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Cancel")
                    .accessibilityIdentifier("\(identifier).cancel")
            } else if !status.needsNode, isReachable {
                Button(actionTitle(status)) { if let launcher { status.act(with: launcher) } }
                    .disabled((!status.isLoaded && status.failure == nil) || (launcher == nil && preview == nil) || status.progress != nil)
                    .accessibilityIdentifier("\(identifier).update")
            }
        } label: {
            if let machine {
                Text("Chat support on \(machine.name)")
            } else {
                Text("Chat support")
            }
            if let line = line(status) {
                let percent = downloadPercent(status)
                Text(line)
                    .contentTransition(.numericText(value: Double(percent ?? 0)))
                    // Only the number rolls. The lines before and after a download are other words.
                    .transaction(value: percent == nil) { $0.animation = nil }
                    .motion(Motion.change, value: percent)
            }
            if status.installed?.isUnverifiedDownload == true {
                Text("Not verified: the download came without a checksum.")
            }
            if let failure = status.failure {
                Text(failure)
            }
        }
        .accessibilityIdentifier(identifier)
        .task(id: isReachable) {
            guard preview == nil, isReachable else { return }
            if let machine {
                launcher = model.remoteChatLauncher(for: agent, on: machine)
            } else {
                launcher = await model.chatLauncher(for: agent)
            }
            if let launcher { await status.load(launcher) }
        }
    }

    private var identifier: String {
        "settings.agents.\(agent.id).chatAdapter" + (machine.map { ".\($0.name)" } ?? "")
    }

    /// Settings connects to no machine by itself.
    private var isReachable: Bool {
        machine.map { model.remoteMachines.connections[$0.id]?.system != nil } ?? true
    }

    /// Whole percent, as the line shows it: the fraction itself changes many times a second.
    private func downloadPercent(_ status: ChatAdapterStatus) -> Int? {
        guard case .downloading(let fraction) = status.progress else { return nil }
        return Int((fraction * 100).rounded())
    }

    private func line(_ status: ChatAdapterStatus) -> String? {
        if let progress = status.progress {
            return switch progress {
            case .checkingRegistry: String(localized: "Checking…")
            case .downloading(let fraction): String(localized: "Downloading… \(fraction.formatted(.percent.precision(.fractionLength(0))))")
            // Done is only seen for a moment between the install and the row taking it in.
            case .installingPackages, .done: String(localized: "Installing…")
            }
        }
        if !isReachable { return String(localized: "Not connected") }
        // Couldn't be looked at, which the failure below says.
        if !status.isLoaded { return status.failure == nil ? String(localized: "Checking…") : nil }
        if status.needsNode { return ChatLaunchError.nodeMissing(agentName: agent.displayName).localizedDescription }
        guard let version = status.installed?.version else { return String(localized: "Not installed. Downloaded the first time a chat starts.") }
        guard let latest = status.latest else { return String(localized: "Version \(version)") }
        if latest.isUpdateAvailable { return String(localized: "Version \(version). New chats will use the update.") }
        return String(localized: "Version \(version), up to date")
    }

    private func actionTitle(_ status: ChatAdapterStatus) -> String {
        if !status.isLoaded, status.failure != nil { return String(localized: "Try Again") }
        if status.installed == nil { return String(localized: "Install Now") }
        if let latest = status.latest, latest.isUpdateAvailable { return String(localized: "Update to \(latest.latestVersion)") }
        return String(localized: "Check for Update")
    }
}

#if DEBUG
#Preview("Claude Code") {
    Form {
        AgentInterfaceSection(agent: ClaudeAdapter())
    }
    .formStyle(.grouped)
    .environment(AppModel.preview())
    .frame(width: 500, height: 260)
}

#Preview("Chat Support Row States") {
    let installed = ChatInstalledAdapter(version: "0.119.2", source: .binary, checksumVerified: true)
    let update = ChatAgentUpdateCheck(installedVersion: "0.119.2", latestVersion: "0.120.1")
    let model = AppModel.preview()
    let studio = MachineConnection(.preview("Studio", "alex@studio.local"), preview: .connected(.preview(os: "macos")))
    let lab = MachineConnection(.preview("Lab", "lab"), preview: .idle)
    model.remoteMachines = RemoteMachineStore(preview: [studio, lab])
    return Form {
        Section {
            ChatAdapterRow(agent: ClaudeAdapter(), preview: ChatAdapterStatus(isLoaded: true, installed: installed))
            ChatAdapterRow(agent: ClaudeAdapter(), preview: ChatAdapterStatus(isLoaded: true, installed: installed, latest: update))
            ChatAdapterRow(
                agent: ClaudeAdapter(), preview: ChatAdapterStatus(isLoaded: true, installed: installed, latest: update, progress: .downloading(fraction: 0.42))
            )
            ChatAdapterRow(
                agent: ClaudeAdapter(),
                preview: ChatAdapterStatus(
                    isLoaded: true, failure: "Couldn't install Claude Code. Couldn't reach the download server. Check your internet connection and try again."
                )
            )
            ChatAdapterRow(agent: ClaudeAdapter(), machine: studio.machine, preview: ChatAdapterStatus(isLoaded: true, installed: installed, latest: update))
            ChatAdapterRow(agent: ClaudeAdapter(), machine: lab.machine, preview: ChatAdapterStatus())
            ChatAdapterRow(agent: ClaudeAdapter(), machine: studio.machine, preview: ChatAdapterStatus(failure: "Studio didn't answer in time."))
        }
    }
    .formStyle(.grouped)
    .environment(model)
    .frame(width: 500, height: 530)
}

#Preview("Claude Code, Can Sign Out") {
    let model = AppModel.preview()
    model.chatFacts.remember(AgentCapabilities(auth: .init(logout: true)), for: ClaudeAdapter().id)
    return Form {
        AgentInterfaceSection(agent: ClaudeAdapter())
    }
    .formStyle(.grouped)
    .environment(model)
    .frame(width: 500, height: 300)
}

#Preview("Account Row States") {
    Form {
        Section {
            AgentAccountRow(agent: ClaudeAdapter())
            AgentAccountRow(agent: ClaudeAdapter(), status: .signingOut)
            AgentAccountRow(agent: ClaudeAdapter(), status: .signedOut)
            AgentAccountRow(agent: ClaudeAdapter(), status: .failed("Couldn't sign out. Claude Code didn't respond."))
        }
    }
    .formStyle(.grouped)
    .environment(AppModel.preview())
    .frame(width: 500, height: 300)
}

#Preview("Account Row States, Dark") {
    Form {
        Section {
            AgentAccountRow(agent: ClaudeAdapter())
            AgentAccountRow(agent: ClaudeAdapter(), status: .signingOut)
            AgentAccountRow(agent: ClaudeAdapter(), status: .failed("Nothing to sign out of yet: Codex hasn't been used as a chat on this Mac."))
        }
    }
    .formStyle(.grouped)
    .environment(AppModel.preview())
    .frame(width: 500, height: 260)
    .preferredColorScheme(.dark)
}

#Preview("OpenCode, Chat by default") {
    let model = AppModel.preview()
    model.settings.setInterface(.acp, for: OpenCodeAdapter().id)
    return Form {
        AgentInterfaceSection(agent: OpenCodeAdapter())
    }
    .formStyle(.grouped)
    .environment(model)
    .frame(width: 500, height: 200)
}
#endif
