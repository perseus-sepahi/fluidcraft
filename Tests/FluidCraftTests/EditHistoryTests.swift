import Testing
import Foundation
@testable import FluidCraftSolver

/// Undo and redo of setup edits (Edit › Undo in the app).
@Suite struct EditHistoryTests {
    /// A setup edited the way the app's bindings edit it: every change goes through `set`, which
    /// tells the history what it was before.
    final class Model {
        var setup = CaseSetup()
        var clock = Date(timeIntervalSince1970: 0)
        lazy var history: EditHistory<CaseSetup> = {
            let h = EditHistory<CaseSetup>(read: { [unowned self] in self.setup },
                                           write: { [unowned self] in self.set($0) },
                                           describe: CaseSetup.editedPart)
            h.now = { [unowned self] in self.clock }
            return h
        }()
        func set(_ s: CaseSetup) { let old = setup; setup = s; history.record(from: old, to: s) }
        func edit(_ change: (inout CaseSetup) -> Void, after seconds: TimeInterval = 5) {
            clock += seconds
            var s = setup; change(&s); set(s)
        }
    }

    @Test func undoRestoresAndRedoReapplies() {
        let m = Model()
        m.edit { $0.title = "Pipe" }
        m.edit { $0.models.energy = true }
        #expect(m.history.undoTitle == "Undo Models")
        m.history.undo()
        #expect(!m.setup.models.energy && m.setup.title == "Pipe")
        #expect(m.history.redoTitle == "Redo Models")
        m.history.undo()
        #expect(m.setup.title == "Untitled" && !m.history.canUndo)
        m.history.redo()
        m.history.redo()
        #expect(m.setup.title == "Pipe" && m.setup.models.energy)
        #expect(!m.history.canRedo)
    }

    @Test func quickChangesToOnePartAreOneStep() {
        let m = Model()
        // a slider dragged: many changes, a few hundredths of a second apart
        for k in 1...20 { m.edit({ $0.controls.urf.pressure = 0.3 + Double(k) * 0.01 }, after: 0.03) }
        m.edit { $0.title = "Drag" }      // another part, later: a step of its own
        m.history.undo()
        #expect(m.setup.title == "Untitled" && abs(m.setup.controls.urf.pressure - 0.5) < 1e-12)
        m.history.undo()
        #expect(m.setup.controls.urf.pressure == CaseSetup().controls.urf.pressure)
        #expect(!m.history.canUndo)
    }

    @Test func differentPartsAreSeparateStepsEvenWhenQuick() {
        let m = Model()
        m.edit({ $0.models.energy = true }, after: 0.1)
        m.edit({ $0.title = "Quick" }, after: 0.1)
        m.history.undo()
        #expect(m.setup.models.energy && m.setup.title == "Untitled")
    }

    @Test func aNewEditClearsRedo() {
        let m = Model()
        m.edit { $0.title = "A" }
        m.history.undo()
        #expect(m.history.canRedo)
        m.edit { $0.title = "B" }
        #expect(!m.history.canRedo)
        m.history.undo()
        #expect(m.setup.title == "Untitled")
    }

    @Test func textEditIsOneStepRecordedWhenItEnds() {
        let m = Model()
        m.history.beginTextEdit()
        for (k, s) in ["P", "Pi", "Pip", "Pipe"].enumerated() { m.edit({ $0.title = s }, after: Double(k) * 2) }
        #expect(!m.history.canUndo, "nothing is recorded while the text is being edited")
        m.history.endTextEdit()
        #expect(m.history.undoTitle == "Undo Case Title")
        m.history.undo()
        #expect(m.setup.title == "Untitled")
        m.history.redo()
        #expect(m.setup.title == "Pipe")
    }

    /// A text edit whose end is noticed only when the next change arrives is still its own step.
    @Test func textEditEndedLateKeepsItsOwnStep() {
        let m = Model()
        m.history.beginTextEdit()
        m.edit { $0.title = "Typed" }
        let beforeToggle = m.setup
        // the field went away unannounced; the next change (a toggle) notices and closes the edit
        var s = m.setup; s.models.energy = true
        m.setup = s
        m.history.endTextEdit(asOf: beforeToggle)
        m.history.record(from: beforeToggle, to: s)
        #expect(m.history.undoTitle == "Undo Models")
        m.history.undo()
        #expect(!m.setup.models.energy && m.setup.title == "Typed")
        #expect(m.history.undoTitle == "Undo Case Title")
        m.history.undo()
        #expect(m.setup.title == "Untitled")
    }

    @Test func aTextEditThatChangesNothingLeavesNoStep() {
        let m = Model()
        m.history.beginTextEdit()
        m.edit { $0.title = "X" }
        m.edit { $0.title = "Untitled" }    // typed, then deleted again
        m.history.endTextEdit()
        #expect(!m.history.canUndo)
    }

    @Test func stepsAlreadyUndoneAnotherWayArePassedOver() {
        let m = Model()
        m.edit { $0.models.energy = true }
        m.edit { $0.title = "T" }
        m.setup.title = "Untitled"          // taken back without the history (a text field's own Undo)
        m.history.undo()                    // the title step would change nothing: energy goes off
        #expect(!m.setup.models.energy && m.setup.title == "Untitled")
        #expect(!m.history.canUndo)
        m.history.redo()
        #expect(m.setup.models.energy)
    }

    @Test func clearForgetsEverything() {
        let m = Model()
        m.edit { $0.title = "A" }
        m.history.clear()
        #expect(!m.history.canUndo && !m.history.canRedo)
        #expect(m.history.undoTitle == "Undo")
    }

    @Test func partNames() {
        var b = CaseSetup()
        b.reference.velocity += 1
        #expect(CaseSetup.editedPart(from: CaseSetup(), to: b) == "Reference Values")
        b.title = "two parts"
        #expect(CaseSetup.editedPart(from: CaseSetup(), to: b) == "Setup Changes")
    }
}
