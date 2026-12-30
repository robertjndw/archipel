import Foundation

private let subjectKey = UndoManager.UserInfoKey(rawValue: "ArchipelUndoSubject")

extension UndoManager {
    /// Notes what the action registered last is about. Its name cannot tell: every archived worktree
    /// has the same one, and each window has a stack of its own.
    public func setUndoSubject(_ ids: [UUID]) {
        setActionUserInfoValue(ids.map(\.uuidString), forKey: subjectKey)
    }

    /// Whether the next undo is the action about exactly these.
    public func undoes(_ ids: [UUID]) -> Bool {
        canUndo && undoActionUserInfoValue(forKey: subjectKey) as? [String] == ids.map(\.uuidString)
    }
}
