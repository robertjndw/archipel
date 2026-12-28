import Foundation

/// The diffs of the open tabs, so one that is switched away from comes back with its lines, folds
/// and place: the view is destroyed whenever its tab is not selected.
///
/// By tab rather than by file, since two panes can show the same diff at different places.
@MainActor
public final class DiffViewerStore {
    private var models: [UUID: DiffViewerModel] = [:]

    public init() {}

    /// A tab shows one diff at a time. The one before it, such as in a preview tab that moved on to
    /// the next file, is let go.
    func model(for tab: UUID, root: URL, path: String, staged: Bool) -> DiffViewerModel {
        if let model = models[tab], model.root == root, model.path == path, model.staged == staged { return model }
        let model = DiffViewerModel(root: root, path: path, staged: staged)
        models[tab] = model
        return model
    }

    /// The app calls this with the diff tabs that are still open.
    public func retain(only tabs: Set<UUID>) {
        models = models.filter { tabs.contains($0.key) }
    }
}

/// Where the reader is in a diff, and what they opened. Outlives the view.
@MainActor
final class DiffViewState {
    /// The line at the top, and how far into it the view is scrolled, in parts of its height.
    struct Place: Equatable {
        var anchor: DiffLineAnchor
        var offset: CGFloat
    }

    var place: Place?
    var unfolded: Set<DiffUnchangedLine> = []
}
