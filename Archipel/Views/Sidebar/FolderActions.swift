import RemoteFolderKit
import SwiftUI

/// The context menu entries every folder in the sidebar offers, projects and worktrees alike.
struct FolderActions: View {
    @Environment(AppModel.self) private var model
    let folder: URL
    /// Only the path can still be copied when the folder is gone.
    var isMissing = false

    var body: some View {
        SidebarMenuContent(entries: Self.entries(model: model, folder: folder, isMissing: isMissing))
    }

    static func entries(model: AppModel, folder: URL, isMissing: Bool) -> [SidebarMenuEntry] {
        let copyPath = SidebarMenuEntry.button(SidebarMenuButton(title: String(localized: "Copy Path"), symbol: "document.on.document") {
            model.copyToPasteboard(folder.pathOnItsMachine)
        })
        // The other entries hand the folder to an app on this Mac.
        guard !folder.isRemote else { return [copyPath] }
        var entries: [SidebarMenuEntry] = [
            .button(SidebarMenuButton(title: String(localized: "Show in Finder"), symbol: "folder", isEnabled: !isMissing) { model.revealInFinder(folder) }),
        ]
        if let editor = model.preferredEditor {
            entries.append(.button(SidebarMenuButton(
                title: String(localized: "Open in \(editor.name)"), symbol: "chevron.left.forwardslash.chevron.right", isEnabled: !isMissing
            ) { model.openInEditor(folder) }))
        }
        entries.append(.button(SidebarMenuButton(title: String(localized: "Open in Terminal"), symbol: "apple.terminal", isEnabled: !isMissing) { model.openInTerminal(folder) }))
        entries.append(copyPath)
        return entries
    }
}

#if DEBUG
#Preview {
    VStack(alignment: .leading, spacing: 6) {
        FolderActions(folder: PreviewFixtures.mainWorktree.path)
    }
    .buttonStyle(.borderless)
    .labelStyle(.titleAndIcon)
    .padding()
    .environment(AppModel.preview())
}
#endif
