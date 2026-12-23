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
    let remote: String
    let address: GitRelayAddress
    /// What was approved for the same repository before.
    let earlier: GitRelayAddress?
    let machineName: String
    let answer: Answer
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
                address(request.address)
                    .accessibilityIdentifier("remoteAddress.address")
                if let earlier = request.earlier {
                    address(earlier)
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
        if request.earlier != nil {
            return String(localized: "\(request.machineName) now names this address for \(request.remote). If you didn't change it, don't connect: Archipel would sign in there as you.")
        }
        return String(localized: "\(request.machineName) names this address for \(request.remote). Archipel signs in there with this Mac's login, which \(request.machineName) never gets.")
    }

    /// The host stands out, since that is where `github.com.example.net` gives itself away.
    private func address(_ address: GitRelayAddress) -> some View {
        var text = AttributedString(address.description)
        if let range = text.range(of: address.host) { text[range].inlinePresentationIntent = .stronglyEmphasized }
        return Text(text)
            .font(.callout.monospaced())
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func finish(_ isApproved: Bool) {
        request.answer.give(isApproved)
        dismiss()
    }
}

#if DEBUG
private func addressPreview(_ address: String, earlier: String? = nil) -> some View {
    RemoteAddressSheet(request: AddressRequest(
        remote: "origin", address: try! GitRelayAddress(address), earlier: earlier.map { try! GitRelayAddress($0) }, machineName: "studio",
        answer: .init(nil)
    ))
}

#Preview("First time") { addressPreview("git@github.com:alex/orbit.git") }
#Preview("Changed, dark") {
    addressPreview("https://github.com.example.net/alex/orbit.git", earlier: "https://github.com/alex/orbit.git").preferredColorScheme(.dark)
}
#endif
