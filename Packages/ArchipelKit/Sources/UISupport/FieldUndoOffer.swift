import AppKit

/// Lets Command-Z in a text field take back something that was done next to the field, such as
/// deleting the row it has selected.
///
/// Command-Z goes to the field editor, which hands it to the window's undo manager. What can be
/// undone is put there for as long as it can be, on top of whatever was typed into the field or done
/// in the window before, so Undo takes back the latest thing.
@MainActor
public final class FieldUndoOffer {
    /// The undo manager it was registered with, to take it off again.
    private weak var registeredWith: UndoManager?
    private let undo: () -> Void

    public init(undo: @escaping () -> Void) {
        self.undo = undo
    }

    /// Can be called with every update of the field. `name` is what the Undo menu item says.
    public func offer(named name: String, in field: NSView?) {
        guard registeredWith == nil, let manager = field?.window?.undoManager else { return }
        manager.registerUndo(withTarget: self) { offer in
            offer.registeredWith = nil
            offer.undo()
        }
        manager.setActionName(name)
        registeredWith = manager
    }

    public func withdraw() {
        registeredWith?.removeAllActions(withTarget: self)
        registeredWith = nil
    }
}
