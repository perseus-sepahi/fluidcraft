import SwiftUI
import AppKit
import FluidCraftFoam

/// Asking before work is lost: unsaved changes when the open case is replaced, its window closes or
/// FluidCraft quits, and running jobs (OpenFOAM, PINN training, Python scripts) on close and quit.
extension Workspace {

    // MARK: Unsaved changes

    /// The case has changes its saved package does not: a new mesh or results, or setup or surface
    /// edits, since it was opened or saved. Without a mesh there is nothing that could be saved.
    var hasUnsavedChanges: Bool {
        mesh != nil && (isDirty || setup != savedSetup || namedSurfaces != savedSurfaces)
    }

    /// The case as it is now counts as saved: after opening, saving, a tutorial or a new case.
    func markSaved() {
        isDirty = false
        savedSetup = setup
        savedSurfaces = namedSurfaces
    }

    var caseDisplayName: String {
        documentURL?.deletingPathExtension().lastPathComponent ?? (setup.title.isEmpty ? "Untitled" : setup.title)
    }

    /// Before the open case is replaced (New Case, Open, a tutorial, a module or CAD analysis):
    /// offer to save it. True when the caller may go on.
    func confirmReplacingCase() -> Bool {
        guard !scripted, hasUnsavedChanges else { return true }
        return askToSave()
    }

    /// Save / Don't Save / Cancel. True when the changes were saved or the user chose not to.
    func askToSave() -> Bool {
        let a = NSAlert()
        a.messageText = "Do you want to save the changes to the case “\(caseDisplayName)”?"
        a.informativeText = "Your changes will be lost if you don't save them."
        a.addButton(withTitle: "Save")
        a.addButton(withTitle: "Cancel")
        let dont = a.addButton(withTitle: "Don't Save")
        dont.keyEquivalent = "d"
        dont.keyEquivalentModifierMask = [.command]
        switch a.runModal() {
        case .alertFirstButtonReturn:
            saveCase(as: false)          // cancelling its save panel, or a failed write, keeps the changes
            return !hasUnsavedChanges
        case .alertThirdButtonReturn:
            return true
        default:
            return false
        }
    }

    // MARK: Running jobs

    /// Work that closing would cut off, in words; empty when nothing runs.
    var runningWork: [String] {
        var w: [String] = []
        if sweepRunning { w.append("a parameter sweep in OpenFOAM") }
        else if gpuBusy { w.append("a run on the GPU") }
        else if isRunning { w.append("an OpenFOAM run") }
        if isMeshing { w.append("meshing") }
        if pinnBusy { w.append("neural-network training") }
        if postScriptRunning != nil { w.append("a Python script") }
        return w
    }

    /// Jobs that `stopRunningWork` stops and that report when they have ended.
    private var stoppableWorkRunning: Bool { isRunning || sweepRunning || pinnBusy || postScriptRunning != nil }

    /// Ask whether to stop the running work so that the window can close or FluidCraft can quit.
    private func askToStop(_ work: [String], quitting: Bool) -> Bool {
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = "FluidCraft is busy with \(ListFormatter.localizedString(byJoining: work))."
        a.informativeText = (quitting ? "Quitting" : "Closing the window") + (work.count > 1 ? " stops them. " : " stops it. ")
            + (isRunning ? "The time steps OpenFOAM has already written stay in its case folder." : "Unfinished results are lost.")
        a.addButton(withTitle: quitting ? "Stop and Quit" : "Stop and Close")
        a.addButton(withTitle: "Cancel")
        return a.runModal() == .alertFirstButtonReturn
    }

    /// Stop OpenFOAM (the run or sweep), PINN training and Python scripts.
    func stopRunningWork() {
        stop()
        pinnJob?.cancel()
        postScriptJob?.cancel()
        statusText = "Stopping…"
    }

    /// Call `then` once the stopped jobs have ended (OpenFOAM gets SIGKILL 4 s after SIGTERM), or after
    /// `timeout`. The timer runs in the run loop's common modes, so it also fires while AppKit waits
    /// for a `terminateLater` reply.
    func whenStopped(timeout: TimeInterval = 12, _ then: @escaping () -> Void) {
        let deadline = Date().addingTimeInterval(timeout)
        let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            if !self.stoppableWorkRunning || Date() > deadline {
                timer.invalidate()
                then()
            }
        }
        RunLoop.main.add(t, forMode: .common)
    }

    // MARK: Closing the window and quitting

    /// The case's window is about to close (the red button, ⌘W). True to close now; after a
    /// "Stop and Close" it closes itself once the jobs have stopped and the user has answered.
    func shouldCloseMainWindow(_ window: NSWindow) -> Bool {
        if closeConfirmed || scripted { return true }
        let work = runningWork
        if !work.isEmpty {
            guard askToStop(work, quitting: false) else { return false }
            stopRunningWork()
            whenStopped { [weak self, weak window] in
                guard let self, let window else { return }
                if !self.hasUnsavedChanges || self.askToSave() {
                    self.closeConfirmed = true
                    window.close()
                }
            }
            return false
        }
        guard hasUnsavedChanges else { return true }
        if askToSave() { closeConfirmed = true; return true }
        return false
    }

    /// FluidCraft is quitting (⌘Q, or the last window closed): stop running work and offer to save.
    func shouldQuit() -> NSApplication.TerminateReply {
        if closeConfirmed || scripted { return .terminateNow }
        let work = runningWork
        if !work.isEmpty {
            guard askToStop(work, quitting: true) else { return .terminateCancel }
            stopRunningWork()
            whenStopped { [weak self] in
                guard let self else { NSApp.reply(toApplicationShouldTerminate: true); return }
                NSApp.reply(toApplicationShouldTerminate: !self.hasUnsavedChanges || self.askToSave())
            }
            return .terminateLater
        }
        guard hasUnsavedChanges else { return .terminateNow }
        return askToSave() ? .terminateNow : .terminateCancel
    }
}

// MARK: - The window's close button

/// Placed in the case's window: watches for its window, puts `CloseGuard` in front of the window's
/// delegate, and keeps the close button's edited dot in step with unsaved changes.
struct MainWindowAccessor: NSViewRepresentable {
    let ws: Workspace
    func makeNSView(context: Context) -> NSView { WindowWatcher(ws: ws) }
    func updateNSView(_ view: NSView, context: Context) { (view as? WindowWatcher)?.install() }
}

final class WindowWatcher: NSView {
    let ws: Workspace
    private var closeGuard: CloseGuard?

    init(ws: Workspace) {
        self.ws = ws
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        install()
    }

    /// Wrap the window's delegate once per window, and again if SwiftUI replaced it.
    func install() {
        guard let w = window else { return }
        if closeGuard?.window !== w || w.delegate !== closeGuard {
            closeGuard = CloseGuard(ws: ws, window: w)
        }
        if ws.mainWindow !== w {
            ws.mainWindow = w
            ws.closeConfirmed = false          // the case is on screen again: closing asks again
            w.isDocumentEdited = ws.hasUnsavedChanges
        }
    }
}

/// Stands in front of SwiftUI's window delegate to ask before the case's window closes; every other
/// delegate message goes on to SwiftUI's delegate unchanged.
final class CloseGuard: NSObject, NSWindowDelegate {
    let ws: Workspace
    weak var window: NSWindow?
    /// SwiftUI's own delegate (held strongly: the window holds its delegate weakly).
    private let next: NSWindowDelegate?

    init(ws: Workspace, window: NSWindow) {
        self.ws = ws
        self.window = window
        let current = window.delegate
        next = (current as? CloseGuard)?.next ?? current
        super.init()
        window.delegate = self
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if let next, next.responds(to: #selector(NSWindowDelegate.windowShouldClose(_:))),
           next.windowShouldClose?(sender) == false { return false }
        return ws.shouldCloseMainWindow(sender)
    }

    override func responds(to aSelector: Selector!) -> Bool {
        super.responds(to: aSelector) || (next?.responds(to: aSelector) ?? false)
    }

    override func forwardingTarget(for aSelector: Selector!) -> Any? {
        if let next, next.responds(to: aSelector) { return next }
        return super.forwardingTarget(for: aSelector)
    }
}
