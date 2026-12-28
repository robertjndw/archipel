import GitKit
import SwiftUI
import UISupport

/// The question whether to sign in at an address, on its way to the user and back.
struct AddressRequest: Identifiable {
    /// Answers once. A sheet can go away in more ways than by its buttons, and whoever waits has to
    /// hear from it all the same.
    final class Answer {
        private var continuation: CheckedContinuation<Bool, Never>?

        init(_ continuation: CheckedContinuation<Bool, Never>?) { self.continuation = continuation }

        func give(_ isApproved: Bool) {
            continuation?.resume(returning: isApproved)
            continuation = nil
        }

        isolated deinit { give(false) }
    }

    let id = UUID()
    let approval: GitRelayApproval
    /// What was approved for the same remote before.
    let earlier: GitRelayAddress?
    let machineName: String
    let answer: Answer

    var address: GitRelayAddress { approval.address }
}

/// An address with its host standing out, since that is where `github.com.example.net` gives itself away.
struct GitRelayAddressText: View {
    let address: GitRelayAddress

    var body: some View {
        var text = AttributedString(address.description)
        if let range = text.range(of: address.host) { text[range].inlinePresentationIntent = .stronglyEmphasized }
        return Text(text)
            .font(.callout.monospaced())
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Shown before this Mac first signs in to a server for a repository on another machine, and when the
/// machine names another address than before.
struct RemoteAddressSheet: View {
    let request: AddressRequest
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        MachineStep(
            symbolName: request.earlier == nil ? "arrow.up.arrow.down" : "exclamationmark.triangle",
            title: request.earlier == nil
                ? String(localized: "Is this your repository?")
                : String(localized: "The repository's address has changed"),
            message: message
        ) {
            VStack(spacing: 6) {
                GitRelayAddressText(address: request.address)
                    .accessibilityIdentifier("remoteAddress.address")
                if let earlier = request.earlier {
                    GitRelayAddressText(address: earlier)
                        .strikethrough()
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Before: \(earlier.description)")
                }
            }
        }
        .frame(width: SheetLayout.width, height: SheetLayout.machineHeight)
        .navigationTitle("Connect to \(request.address.host)")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { finish(false) }
                    .untinted()
                    .accessibilityIdentifier("remoteAddress.cancel")
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Connect") { finish(true) }
                    // Return must not approve an address unread.
                    .keyboardShortcut(nil)
                    .accessibilityIdentifier("remoteAddress.connect")
            }
        }
        .sheetButtons()
        .onDisappear { request.answer.give(false) }
    }

    private var message: String {
        let remote = request.approval.isForPushOnly ? String(localized: "pushes to \(request.approval.remote)") : request.approval.remote
        if request.earlier != nil {
            return String(localized: "\(request.machineName) now names this address for \(remote). If you didn't change it, don't connect: Archipel would sign in there as you.")
        }
        return String(localized: "\(request.machineName) names this address for \(remote). Archipel signs in there with this Mac's login, which \(request.machineName) never gets.")
    }

    private func finish(_ isApproved: Bool) {
        request.answer.give(isApproved)
        dismiss()
    }
}

#if DEBUG
extension GitRelayApproval {
    static func preview(_ address: String, repository: String = "/home/alex/orbit", remote: String = "origin", isForPushOnly: Bool = false) -> GitRelayApproval {
        GitRelayApproval(machine: UUID(), repository: repository, remote: remote, isForPushOnly: isForPushOnly, address: try! GitRelayAddress(address))
    }
}

private func addressPreview(_ address: String, isForPushOnly: Bool = false, earlier: String? = nil) -> some View {
    RemoteAddressSheet(request: AddressRequest(
        approval: .preview(address, isForPushOnly: isForPushOnly), earlier: earlier.map { try! GitRelayAddress($0) }, machineName: "studio", answer: .init(nil)
    ))
}

#Preview("First time") { addressPreview("git@github.com:alex/orbit.git") }
#Preview("For pushes") { addressPreview("git@github.com:alex/orbit-fork.git", isForPushOnly: true) }
#Preview("Changed, dark") {
    addressPreview("https://github.com.example.net/alex/orbit.git", earlier: "https://github.com/alex/orbit.git").preferredColorScheme(.dark)
}
#endif
