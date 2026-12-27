import GitKit
import SwiftUI

/// Where this Mac may sign in for the projects on a machine. An address gets here by being approved, and
/// once it is removed the question comes up again.
struct MachineAddressesSheet: View {
    let machineName: String
    let remove: (GitRelayApproval) -> Void
    @State private var approvals: [GitRelayApproval]
    @Environment(\.dismiss) private var dismiss

    init(machineName: String, approvals: [GitRelayApproval], remove: @escaping (GitRelayApproval) -> Void) {
        self.machineName = machineName
        self.remove = remove
        _approvals = State(initialValue: approvals)
    }

    private var repositories: [String] { Set(approvals.map(\.repository)).sorted() }

    var body: some View {
        Form {
            if approvals.isEmpty {
                Section {
                    Text("No approved addresses. Archipel asks before it first signs in to a git server for a project on \(machineName).")
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(repositories, id: \.self) { repository in
                Section {
                    ForEach(approvals.filter { $0.repository == repository }, id: \.self, content: row)
                } header: {
                    Text(repository)
                        .lineLimit(1)
                        .truncationMode(.head)
                } footer: {
                    if repository == repositories.last {
                        Text("Archipel signs in at these addresses with this Mac's login. If you remove one, it asks again before it goes there.")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: SheetLayout.wideWidth)
        .frame(minHeight: 160, maxHeight: 420)
        .fixedSize(horizontal: false, vertical: true)
        .navigationTitle("Approved Addresses")
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { dismiss() }
                    .accessibilityIdentifier("settings.remoteMachines.addresses.done")
            }
        }
        .sheetButtons()
    }

    private func row(_ approval: GitRelayApproval) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                GitRelayAddressText(address: approval.address)
                Text(approval.isForPushOnly ? String(localized: "\(approval.remote), for pushes") : approval.remote)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            Button("Remove") {
                remove(approval)
                approvals.removeAll { $0 == approval }
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Remove \(approval.address.description)")
            .accessibilityIdentifier("settings.remoteMachines.addresses.remove")
        }
    }
}

#if DEBUG
#Preview("Addresses") {
    MachineAddressesSheet(machineName: "studio", approvals: [
        .preview("git@github.com:orbit-labs/orbit.git", remote: "upstream"),
        .preview("https://github.com/alex/orbit.git"),
        .preview("git@github.com:alex/orbit.git", isForPushOnly: true),
        .preview("https://gitlab.example.com/a/rather/long/path/to/a/project.git", repository: "/home/alex/atlas"),
    ], remove: { _ in })
}

#Preview("None, dark") {
    MachineAddressesSheet(machineName: "studio", approvals: [], remove: { _ in })
        .preferredColorScheme(.dark)
}
#endif
