import AppKit
import SwiftUI

/// A folder an agent's integration lives in, such as a plugin the agent loads from there.
struct IntegrationFolderRow: View {
    let label: String
    let folder: URL
    let accessibilityIdentifier: String

    var body: some View {
        LabeledContent(label) {
            HStack {
                Text(folder.path)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                Button("Reveal") {
                    NSWorkspace.shared.activateFileViewerSelecting([folder])
                }
                .accessibilityIdentifier(accessibilityIdentifier)
            }
        }
    }
}
