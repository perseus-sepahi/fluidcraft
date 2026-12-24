import Foundation
import FluidCraftMesh
import FluidCraftSolver
import FluidCraftPost
import FluidCraftFoam

/// The Solver module's second choice: the open case solved on this Mac's GPU by FluidCraft's own
/// solver (FluidCraftGPU) instead of in OpenFOAM, and its result shown like any other.
extension Workspace {
    /// What stands in the way of solving the open case on the GPU (empty: nothing).
    var gpuUnsupported: [String] {
        guard let mesh else { return ["Build or load a case first."] }
        return GPUFlowBridge.unsupported(mesh: mesh, setup: setup)
    }

    /// Solve the open case on the GPU and make the result the current solution.
    func gpuSolve() {
        guard !isRunning, !gpuBusy else { return }
        guard let mesh else { log("No mesh loaded.", .error); return }
        let problems = GPUFlowBridge.unsupported(mesh: mesh, setup: setup)
        guard problems.isEmpty else {
            log("The GPU solver cannot run this case. " + problems.joined(separator: " ") + " Choose OpenFOAM in the Solver module (or on Run Calculation) to solve it.", .error)
            gpuStatus = "Cannot run this case"
            return
        }
        isRunning = true
        gpuBusy = true
        gpuStatus = "Preparing…"
        statusText = "GPU solver: preparing…"
        var s = setup
        s.adopt(mesh: mesh)
        // start as an OpenFOAM run would: from the loaded results, or the case's own initialization
        let current = (hasResults && initialized) || liveInitial ? solver : nil
        let fromLive = liveInitial && !hasResults
        let job = GPUFlowJob(mesh: mesh, setup: s, settings: moduleParams.solver)
        gpuJob = job
        log("Calculating on the GPU (\(mesh.nCells) cells)…", .command)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            do {
                var initial: FlowState? = nil
                if s.openfoam.initialFields == .fluidcraft {
                    if let cur = current {
                        initial = cur.state
                        DispatchQueue.main.async { self.log(fromLive ? "Initial fields: the live preview's flow." : "Initial fields: the current solution (iteration \(cur.iteration)).") }
                    } else {
                        initial = try FoamSolve.initialFields(mesh: mesh, setup: s)
                    }
                }
                let out = try job.run(initial: initial, log: { line in DispatchQueue.main.async { self.log(line) } },
                                      progress: { history, iteration in
                                          DispatchQueue.main.async {
                                              self.residuals = history
                                              self.currentIteration = iteration
                                              self.statusText = "GPU solver iteration \(iteration)"
                                              self.gpuStatus = "Iteration \(iteration)"
                                          }
                                      })
                DispatchQueue.main.async { self.gpuFinish(out) }
            } catch {
                DispatchQueue.main.async {
                    self.gpuJob = nil
                    self.gpuBusy = false
                    self.isRunning = false
                    self.statusText = "Ready"
                    self.gpuStatus = "Failed"
                    self.log("\(error)", .error)
                }
            }
        }
    }

    private func gpuFinish(_ out: GPUFlowJob.Outcome) {
        gpuJob = nil
        gpuBusy = false
        isRunning = false
        statusText = "Ready"
        residuals = out.residuals
        reportHistory = ReportHistory()
        let each = out.iterations > 0 ? 1000 * out.seconds / Double(out.iterations) : 0
        var how = out.converged ? "converged" : (out.stopped ? "stopped" : "ended")
        how += String(format: " after %d iterations in %.2f s (%.1f ms each, set-up %.1f s) on the %@", out.iterations, out.seconds, each, out.setupSeconds, out.device)
        log("GPU solver \(how).")
        var res = String(format: "  residuals: momentum %.2e, continuity %.2e", out.final.momentum, out.final.continuity)
        if out.turbulent { res += String(format: ", k %.2e, omega %.2e", out.final.k, out.final.omega) }
        log(res)
        if let at = out.coupledAt {
            log(String(format: "  double precision from the CPU from iteration %d (%.2f s on the CPU).", at, out.cpuSeconds))
        }
        if !out.converged && !out.stopped {
            log("  The residuals stopped falling before the tolerance: that is as far as this case converges here (with a gradient limiter, often near 1e-5).", .warning)
        }
        adoptExternalSolver(out.solution)
        for rep in setup.reports { log(String(format: "  %@ = %.8g", rep.name, Reports.evaluate(rep, solver: out.solution))) }
        gpuStatus = String(format: "%@ after %d iterations in %.2f s", out.converged ? "Converged" : (out.stopped ? "Stopped" : "Ended"), out.iterations, out.seconds)
        foamStatus = "Results from the GPU solver (not written to the OpenFOAM case folder)"
        isDirty = true
    }

    func gpuStop() {
        guard let job = gpuJob else { return }
        job.cancel()
        log("Stopping the GPU solver…", .warning)
    }
}
