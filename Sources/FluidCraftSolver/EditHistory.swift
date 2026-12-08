import Foundation

/// Undo and redo for a value that many controls edit through bindings (FluidCraft's case setup).
///
/// Every change is recorded as the value before it, so undoing restores exactly what was there.
/// Changes to the same part in quick succession (dragging a slider, stepping a number) make one
/// step. Text editing is one step too: while a text field or text view is being edited, its own
/// typing undo applies, and the whole edit is recorded when editing ends.
///
/// The steps are kept in their own `UndoManager`, apart from the window's, so they never mix with
/// a text view's typing actions (whose character ranges would no longer fit the text once the
/// value had been restored underneath them).
public final class EditHistory<Value: Equatable> {
    public let undoManager = UndoManager()
    /// A change to the same part within this many seconds of the previous one joins its step: long
    /// enough for the stream of changes from a slider or stepper, short enough that two separate
    /// clicks stay two steps.
    public var coalescingInterval: TimeInterval = 0.5
    /// The clock (tests set it).
    public var now: () -> Date = { Date() }
    /// Reads and writes the value.
    public var read: () -> Value
    public var write: (Value) -> Void
    /// Names what differs between two values, for the Edit menu ("Undo Boundary Conditions").
    public var describe: (Value, Value) -> String
    /// Called whenever what Undo and Redo would do may have changed (menu titles).
    public var onChange: () -> Void = {}

    private var restoring = false
    private var lastPart: String?
    private var lastTime = Date.distantPast
    /// The value when the current text edit began (nil: no text edit).
    private var textBase: Value?

    public init(read: @escaping () -> Value, write: @escaping (Value) -> Void,
                describe: @escaping (Value, Value) -> String = { _, _ in "Change" }) {
        self.read = read
        self.write = write
        self.describe = describe
        undoManager.groupsByEvent = false      // every step is its own group (registerStep)
        undoManager.levelsOfUndo = 100
    }

    /// A text edit is in progress: its changes are recorded together when it ends.
    public var isEditingText: Bool { textBase != nil }

    /// Record a change made by the user (anything but Undo and Redo themselves).
    public func record(from old: Value, to new: Value) {
        guard !restoring, textBase == nil, old != new else { return }
        let part = describe(old, new)
        let t = now()
        defer { lastPart = part; lastTime = t }
        if part == lastPart, t.timeIntervalSince(lastTime) < coalescingInterval, undoManager.canUndo { return }
        registerStep(restoring: old, part: part)
        onChange()
    }

    /// A text field or text view began editing (its first change is about to be made).
    public func beginTextEdit() {
        guard textBase == nil else { return }
        textBase = read()
    }

    /// The text edit ended: record it as one step if it changed the value. `current` is the value
    /// the edit left (by default the value now; a caller that notices the end only after a later
    /// change passes the value from before that change).
    public func endTextEdit(asOf current: Value? = nil) {
        guard let base = textBase else { return }
        textBase = nil
        let current = current ?? read()
        guard base != current else { return }
        registerStep(restoring: base, part: describe(base, current))
        lastPart = nil                          // the next change is a step of its own
        onChange()
    }

    public var canUndo: Bool { undoManager.canUndo }
    public var canRedo: Bool { undoManager.canRedo }
    /// "Undo Boundary Conditions", or "Undo" when there is nothing to undo.
    public var undoTitle: String { undoManager.undoMenuItemTitle }
    public var redoTitle: String { undoManager.redoMenuItemTitle }

    /// Undo the last step. A step whose value is already the current one (its edit was undone
    /// some other way, such as a text field's own Undo) is passed over.
    public func undo() {
        endTextEdit()
        while undoManager.canUndo {
            let before = read()
            undoManager.undo()
            if read() != before { break }
        }
        onChange()
    }

    public func redo() {
        endTextEdit()
        while undoManager.canRedo {
            let before = read()
            undoManager.redo()
            if read() != before { break }
        }
        onChange()
    }

    /// Forget every step: a different case or mesh was loaded.
    public func clear() {
        undoManager.removeAllActions()
        textBase = nil
        lastPart = nil
        onChange()
    }

    private func registerStep(restoring value: Value, part: String) {
        undoManager.beginUndoGrouping()
        undoManager.registerUndo(withTarget: self) { h in h.restore(value, part: part) }
        undoManager.setActionName(part)
        undoManager.endUndoGrouping()
    }

    /// Put `value` back and register the opposite step (on the redo stack while undoing, and on
    /// the undo stack while redoing).
    private func restore(_ value: Value, part: String) {
        let current = read()
        restoring = true
        write(value)
        restoring = false
        undoManager.registerUndo(withTarget: self) { h in h.restore(current, part: part) }
        undoManager.setActionName(part)
        lastPart = nil
    }
}

extension CaseSetup {
    /// The part of the setup that differs between two setups, as the Edit menu names an undo step
    /// ("Boundary Conditions"); "Setup Changes" when several parts differ.
    public static func editedPart(from a: CaseSetup, to b: CaseSetup) -> String {
        var parts: [String] = []
        if a.title != b.title { parts.append("Case Title") }
        if a.general != b.general { parts.append("General Settings") }
        if a.models != b.models { parts.append("Models") }
        if a.materials != b.materials { parts.append("Materials") }
        if a.cellZones != b.cellZones { parts.append("Cell Zone Conditions") }
        if a.boundaries != b.boundaries { parts.append("Boundary Conditions") }
        if a.methods != b.methods { parts.append("Methods") }
        if a.controls != b.controls { parts.append("Controls") }
        if a.residuals != b.residuals { parts.append("Residual Monitors") }
        if a.reports != b.reports { parts.append("Report Definitions") }
        if a.reference != b.reference { parts.append("Reference Values") }
        if a.initialization != b.initialization { parts.append("Initialization") }
        if a.run != b.run { parts.append("Run Settings") }
        if a.expressions != b.expressions { parts.append("Named Expressions") }
        if a.openfoam != b.openfoam { parts.append("OpenFOAM Settings") }
        return parts.count == 1 ? parts[0] : "Setup Changes"
    }
}
