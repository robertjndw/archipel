import RemoteKit
import SwiftUI
import UISupport

extension SheetLayout {
    /// The sheets about a machine keep this height while they go from a form to progress, a
    /// question and the result, so the buttons stay where they are.
    static let machineHeight: CGFloat = 310
}

/// One step of connecting to or removing a machine: what is going on in a few words, with room
/// for a control below. Every step has its symbol and title in the same place.
struct MachineStep<Content: View>: View {
    var symbolName = RemoteMachinesFeaturePreview.symbolName
    var symbolStyle = AnyShapeStyle(.secondary)
    let title: String
    var message: String?
    @ViewBuilder var content: Content

    var body: some View {
        // Scrolls only when ssh has more to say than fits. A field inside the scroll view would not
        // get the focus when it appears.
        ViewThatFits(in: .vertical) {
            step
            ScrollView { step }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .onAppear {
            // The step replaces the last one without moving the focus, which VoiceOver would miss.
            AccessibilityNotification.Announcement(title).post()
        }
    }

    private var step: some View {
        VStack(spacing: 14) {
            Image(systemName: symbolName)
                .font(.system(size: 30))
                .foregroundStyle(symbolStyle)
                .frame(height: 36)
                .accessibilityHidden(true)
            VStack(spacing: 6) {
                Text(title)
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                if let message {
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
            content
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 32)
        .padding(.top, 28)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity)
    }
}

/// Shows the progress of connecting, or the question ssh is asking. Each fades on its own, since a
/// sheet may keep this view from one question to the next.
struct MachineConnectingSteps: View {
    let connection: MachineConnection
    let name: String
    @Binding var secret: String

    var body: some View {
        if let asked = connection.asked {
            switch asked.question {
            case .hostKey(let key): HostKeyStep(key: key).transition(.crossfade)
            case .secret(let prompt):
                SecretStep(name: name, prompt: prompt, isRepeated: asked.isRepeated, secret: $secret)
                    // Asked twice in a row it is a new question, and its field gets the focus again.
                    .id(asked.id)
                    .transition(.crossfade)
            case .notice(let text):
                // The only one there is. The text is from ssh and says which key.
                MachineStep(symbolName: "key.radiowaves.forward", title: String(localized: "Touch your security key"), message: text) { OrbitIndicator() }
                    .transition(.crossfade)
            }
        } else {
            MachineStep(title: title) { OrbitIndicator() }
                .contentTransition(.opacity)
                .motion(Motion.change, value: title)
                .transition(.crossfade)
        }
    }

    private var title: String {
        connection.phase == .installing
            ? String(localized: "Copying Archipel's helper to \(name)…")
            : String(localized: "Connecting to \(name)…")
    }
}

/// The button that answers what `MachineConnectingSteps` asks. In a view of its own because it
/// belongs in the sheet's toolbar.
struct MachineAnswerButton: View {
    let connection: MachineConnection
    @Binding var secret: String

    var body: some View {
        switch connection.asked?.question {
        case .hostKey:
            Button("Trust") { connection.answer(.accept) }
                // Pressing Return twice on Connect must not accept the key unread.
                .keyboardShortcut(nil)
                .accessibilityIdentifier("settings.remoteMachines.trust")
        case .secret:
            Button("Continue") {
                connection.answer(.secret(secret))
                secret = ""
            }
            // Nothing typed is no password, and a second Return would send it by accident.
            .disabled(secret.isEmpty)
            .accessibilityIdentifier("settings.remoteMachines.answer")
        case .notice:
            EmptyView()
        case nil:
            // Keeps its place, so Cancel does not move between two questions.
            Button("Continue") {}
                .disabled(true)
        }
    }
}

private struct HostKeyStep: View {
    let key: SSHQuestion.HostKey

    var body: some View {
        MachineStep(
            title: String(localized: "Is this the right machine?"),
            message: String(localized: "This Mac hasn't connected to \(key.host) before. Check that this \(key.algorithm) fingerprint is the machine's own. If it isn't, don't connect.")
        ) {
            Text(verbatim: key.fingerprint)
                .font(.callout.monospaced())
                .textSelection(.enabled)
                .accessibilityLabel("Fingerprint")
                .accessibilityValue(key.fingerprint)
                .accessibilityIdentifier("settings.remoteMachines.fingerprint")
        }
    }
}

private struct SecretStep: View {
    let name: String
    let prompt: String
    let isRepeated: Bool
    @Binding var secret: String
    @FocusState private var isFocused: Bool

    var body: some View {
        MachineStep(title: String(localized: "Sign in to \(name)"), message: prompt) {
            VStack(spacing: 8) {
                SecureField("Answer", text: $secret, prompt: Text(verbatim: ""))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.leading)
                    .frame(width: 260)
                    .focused($isFocused)
                    .onAppear {
                        secret = ""
                        isFocused = true
                    }
                    .accessibilityLabel(prompt)
                    .accessibilityIdentifier("settings.remoteMachines.secret")
                Text(isRepeated ? "That didn't work. Try again." : "Archipel doesn't save what you type.")
                    .font(.callout)
                    .foregroundStyle(isRepeated ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
            }
        }
    }
}

/// Why there is no connection.
struct MachineFailureStep: View {
    let name: String
    let error: RemoteError?

    var body: some View {
        MachineStep(
            symbolName: "exclamationmark.triangle",
            title: String(localized: "\(name) isn't connected"),
            message: error?.localizedDescription
        ) { EmptyView() }
    }
}

/// Answers for a machine from the list that is being connected.
struct ConnectMachineSheet: View {
    let name: String
    let connection: MachineConnection
    /// Nil where the list says how it went. The sheet then leaves as soon as there is an outcome.
    var tryAgain: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var secret = ""

    var body: some View {
        ZStack {
            if let failure {
                MachineFailureStep(name: name, error: failure)
                    .transition(.crossfade)
                    .accessibilityIdentifier("connectMachine.failure")
            } else {
                MachineConnectingSteps(connection: connection, name: name, secret: $secret)
                    .transition(.crossfade)
            }
        }
        .animation(reduceMotion ? nil : Motion.crossfade, value: connection.asked)
        .animation(reduceMotion ? nil : Motion.crossfade, value: failure)
        .frame(width: SheetLayout.width, height: SheetLayout.machineHeight)
        .navigationTitle("Connect to \(name)")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(failure == nil ? "Cancel" : "Close") {
                    // After a failure it may go on trying by itself, which does no harm.
                    if failure == nil { connection.disconnect() } else { connection.finishAttempt() }
                    dismiss()
                }
                .untinted()
            }
            ToolbarItem(placement: .confirmationAction) {
                if failure != nil, let tryAgain {
                    Button("Try Again", action: tryAgain)
                        .accessibilityIdentifier("connectMachine.tryAgain")
                } else {
                    MachineAnswerButton(connection: connection, secret: $secret)
                }
            }
        }
        .sheetButtons()
        .onChange(of: isOver) { if isOver { dismiss() } }
        // Someone connects to it from somewhere else, and is asked there.
        .onChange(of: connection.origin) { dismiss() }
    }

    private var failure: RemoteError? { tryAgain == nil || connection.asked != nil ? nil : connection.reach.error }

    private var isOver: Bool {
        switch connection.reach {
        case .connecting: false
        case .connected: true
        case .retrying, .disconnected: failure == nil && connection.asked == nil
        }
    }
}

extension RemoteSystem {
    /// The helper names the processor the way its compiler does.
    var summary: String {
        let system = switch os {
        case "linux": "Linux"
        case "macos": "macOS"
        default: os
        }
        return "\(system), \(arch == "aarch64" ? "arm64" : arch)"
    }
}

#if DEBUG
extension RemoteSystem {
    static func preview(os: String = "linux", arch: String = "aarch64") -> RemoteSystem {
        try! JSONDecoder().decode(RemoteSystem.self, from: Data(#"{"os":"\#(os)","arch":"\#(arch)"}"#.utf8))
    }
}

extension Machine {
    static func preview(_ name: String, _ destination: String) -> Machine {
        Machine(name: name, destination: SSHDestination(destination)!)
    }
}

extension SSHQuestion {
    static let previewPassphrase = SSHQuestion.secret(prompt: "Enter passphrase for key '/Users/alex/.ssh/id_ed25519':")
    static let previewSecurityKey = SSHQuestion.notice("Confirm user presence for key ED25519-SK SHA256:1uZqkQ0v7bXyWc3PpLr5TnE9sHdGfJa2MiKoVeRtYxA")
}

extension ChangedHostKey {
    static let preview = ChangedHostKey(host: "[studio.local]:2222", file: NSHomeDirectory() + "/.ssh/known_hosts", line: 12)
}

#Preview("Passphrase") {
    ConnectMachineSheet(name: "Studio", connection: MachineConnection(.preview("Studio", "studio"), preview: .connecting, asking: .previewPassphrase))
}

#Preview("Passphrase again, dark") {
    ConnectMachineSheet(
        name: "Studio",
        connection: MachineConnection(.preview("Studio", "studio"), preview: .connecting, asking: .previewPassphrase, isRepeated: true)
    )
    .preferredColorScheme(.dark)
}

#Preview("Security key, dark") {
    ConnectMachineSheet(name: "Studio", connection: MachineConnection(.preview("Studio", "studio"), preview: .connecting, asking: .previewSecurityKey))
        .preferredColorScheme(.dark)
}

#Preview("Failed") {
    ConnectMachineSheet(name: "Studio", connection: MachineConnection(.preview("Studio", "studio"), preview: .failed(.hostKeyChanged(.preview)))) {}
}

#Preview("Failed, dark") {
    ConnectMachineSheet(name: "Studio", connection: MachineConnection(
        .preview("Studio", "studio"), preview: .waiting(until: .distantFuture, .unreachable("ssh: connect to host studio port 22: Connection refused"))
    )) {}
    .preferredColorScheme(.dark)
}

#Preview("Copying the helper") {
    ConnectMachineSheet(name: "Studio", connection: MachineConnection(.preview("Studio", "studio"), preview: .installing))
}

private func previewHostKey() -> some View {
    ConnectMachineSheet(name: "Studio", connection: MachineConnection(
        .preview("Studio", "studio"), preview: .connecting,
        asking: .hostKey(.init(
            host: "studio.local (192.168.1.20)", algorithm: "ED25519",
            fingerprint: "SHA256:1uZqkQ0v7bXyWc3PpLr5TnE9sHdGfJa2MiKoVeRtYxA"
        ))
    ))
}

#Preview("Host key") {
    previewHostKey()
}

#Preview("Host key, dark") {
    previewHostKey().preferredColorScheme(.dark)
}
#endif
