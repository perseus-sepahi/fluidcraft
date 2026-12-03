import Foundation
import FluidCraftMesh
import FluidCraftSolver
import FluidCraftFoam

extension Workspace {
    /// Use the live preview's current flow as the initial velocity and pressure for OpenFOAM, so a
    /// transient run starts from a developed flow instead of rest. Turbulence and temperature keep
    /// the Initialization page's values.
    func initializeFromLivePreview() {
        guard !isRunning, let mesh else { return }
        guard let ls = live.solver, ls.steps > 0 else {
            log("Run the Live Preview first: its flow becomes the initial fields.", .warning); return
        }
        if live.isStale(self) { log("The case changed since the live preview was built: rebuild it first.", .warning); return }
        if setup.openfoam.continueFromLatestTime || setup.openfoam.initialFields != .fluidcraft {
            log("The OpenFOAM page is set to start from \(setup.openfoam.continueFromLatestTime ? "the latest time" : setup.openfoam.initialFields.displayName); set Initial fields to the Initialization page to use the preview.", .warning)
            return
        }
        solver = nil
        guard let s = ensureSolver() else { return }
        s.loadInitialFields()
        let samples = ls.sample(mesh.cellCentres)
        var u = s.state.u, p = s.state.p, filled = 0
        for (i, v) in samples.enumerated() { if let v { u[i] = v.u; p[i] = v.p; filled += 1 } }
        s.adoptFlow(u: u, p: p)
        initialized = true
        hasResults = false
        liveInitial = true
        residuals = ResidualHistory()
        reportHistory = ReportHistory()
        let lat = ls.lattice
        log(String(format: "Initial fields from the live preview (%.3g s of flow): velocity and pressure in %d of %d cells, the rest from the Initialization page.",
                   ls.flowTime, filled, mesh.nCells))
        if lat.viscosityFactor > 1.01 {
            log(String(format: "  The preview ran at Reynolds number %.3g instead of %.3g, so this is a starting point: OpenFOAM develops the case's own flow from it.", lat.previewReynolds, lat.caseReynolds))
        }
        if display.mode == .mesh { display.mode = .contours }
        refreshDisplay()
    }
}
