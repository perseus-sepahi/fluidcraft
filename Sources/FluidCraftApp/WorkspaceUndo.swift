import AppKit
import FluidCraftSolver
import FluidCraftFoam

/// What Edit › Undo and Redo cover: the case setup, the module pages' parameters and the
/// post-processing surfaces. Meshes, results and the view are not undone; loading another case or
/// mesh starts a new history.
struct EditableState: Equatable {
    var setup = CaseSetup()
    var modules = ModuleParameters()
    var surfaces: [NamedSurface] = []

    /// The menu's name for an edit ("Undo Boundary Conditions").
    static func part(_ a: EditableState, _ b: EditableState) -> String {
        let setup = a.setup != b.setup, modules = a.modules != b.modules, surfaces = a.surfaces != b.surfaces
        switch (setup, modules, surfaces) {
        case (true, false, false): return CaseSetup.editedPart(from: a.setup, to: b.setup)
        case (false, true, false): return "Module Parameters"
        case (false, false, true): return "Surfaces"
        default: return "Changes"
        }
    }
}

/// The Edit menu's Undo and Redo items, kept observable so the menu follows them.
struct UndoMenuState: Equatable {
    var canUndo = false
    var canRedo = false
    var undoTitle = "Undo"
    var redoTitle = "Redo"
    /// Text is being edited in the case's window, or another window is in front: Undo and Redo go
    /// to the focused view (typing undo), as everywhere else on the Mac.
    var forwardsToResponder = false
}

extension Workspace {
    var editableState: EditableState {
        get { EditableState(setup: setup, modules: moduleParams, surfaces: namedSurfaces) }
        set {
            if setup != newValue.setup { setup = newValue.setup }
            if moduleParams != newValue.modules { moduleParams = newValue.modules }
            if namedSurfaces != newValue.surfaces { namedSurfaces = newValue.surfaces }
        }
    }

    /// Called by the edited properties' observers with the value they had before.
    func recordEdit(from old: EditableState) {
        settleTextEdit(asOf: old)
        history.record(from: old, to: editableState)
    }

    /// A text edit whose end was never announced (its field went away while being edited, as when
    /// the page changes): if no text view in the case's window is being edited any more, record it
    /// now, so later edits and Undo are not held back.
    func settleTextEdit(asOf value: EditableState? = nil) {
        guard history.isEditingText else { return }
        if let tv = mainWindow?.firstResponder as? NSTextView, tv.isEditable { return }
        history.endTextEdit(asOf: value)
        mainWindow?.undoManager?.removeAllActions()
    }

    func configureHistory() {
        history.read = { [unowned self] in self.editableState }
        history.write = { [unowned self] in self.editableState = $0 }
        history.describe = EditableState.part
        history.onChange = { [unowned self] in self.refreshUndoMenu() }
        let nc = NotificationCenter.default
        // Typing in a text field or text view of the case's window: the view's own typing undo
        // applies while it is edited, and the whole edit becomes one step when editing ends.
        nc.addObserver(forName: NSText.didBeginEditingNotification, object: nil, queue: .main) { [weak self] n in
            guard let self, self.isInMainWindow(n.object) else { return }
            self.history.beginTextEdit()
            self.refreshUndoMenu()
        }
        nc.addObserver(forName: NSText.didEndEditingNotification, object: nil, queue: .main) { [weak self] n in
            guard let self, self.isInMainWindow(n.object) else { return }
            // a text field commits its value as editing ends, so record once that has happened
            DispatchQueue.main.async {
                self.history.endTextEdit()
                // the view's typing undo would no longer fit its text once the history restores it
                self.mainWindow?.undoManager?.removeAllActions()
                self.refreshUndoMenu()
            }
        }
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.refreshUndoMenu() }
        }
    }

    private func isInMainWindow(_ object: Any?) -> Bool {
        guard let v = object as? NSView, let w = mainWindow else { return false }
        return v.window === w
    }

    func refreshUndoMenu() {
        settleTextEdit()
        var m = UndoMenuState()
        let key = NSApp.keyWindow
        if history.isEditingText || (key != nil && key !== mainWindow) {
            m.forwardsToResponder = true
            m.canUndo = true; m.canRedo = true
            m.undoTitle = history.isEditingText ? "Undo Typing" : "Undo"
            m.redoTitle = history.isEditingText ? "Redo Typing" : "Redo"
        } else {
            m.canUndo = history.canUndo; m.canRedo = history.canRedo
            m.undoTitle = history.undoTitle; m.redoTitle = history.redoTitle
        }
        if undoMenu != m { undoMenu = m }
    }

    /// Edit › Undo (⌘Z): typing undo in a text being edited (or in another window), otherwise
    /// the last setup edit.
    func undoFromMenu() {
        settleTextEdit()
        refreshUndoMenu()
        if undoMenu.forwardsToResponder, NSApp.sendAction(Selector(("undo:")), to: nil, from: nil) { return }
        afterEndingFieldEditing { self.undoEdit() }
    }

    /// Edit › Redo (⇧⌘Z).
    func redoFromMenu() {
        settleTextEdit()
        refreshUndoMenu()
        if undoMenu.forwardsToResponder, NSApp.sendAction(Selector(("redo:")), to: nil, from: nil) { return }
        afterEndingFieldEditing { self.redoEdit() }
    }

    /// A text field that still has the keyboard focus (after Return, say) keeps showing its own text
    /// and writes it back when it loses focus, which would take back the undo. End its editing
    /// first, and change the value once what it commits has arrived: SwiftUI commits a field's
    /// value in its own update pass after the focus has gone, so wait a moment rather than one turn
    /// of the main queue.
    private func afterEndingFieldEditing(_ change: @escaping () -> Void) {
        guard let w = mainWindow, w.firstResponder is NSTextView else { change(); return }
        w.makeFirstResponder(nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: change)
    }

    /// Undo the last setup edit; returns its name ("Boundary Conditions"), nil if there was none.
    @discardableResult func undoEdit() -> String? {
        guard history.canUndo else { NSSound.beep(); return nil }
        let name = history.undoManager.undoActionName
        history.undo()
        mainWindow?.undoManager?.removeAllActions()
        return name
    }

    @discardableResult func redoEdit() -> String? {
        guard history.canRedo else { NSSound.beep(); return nil }
        let name = history.undoManager.redoActionName
        history.redo()
        mainWindow?.undoManager?.removeAllActions()
        return name
    }

    /// A different case or mesh was loaded: its edits start a new history. The setup changes that
    /// follow in the same pass (the setup adopting the mesh's zones) are not edits either.
    func startNewHistory() {
        history.clear()
        DispatchQueue.main.async { [weak self] in self?.history.clear() }
    }
}
