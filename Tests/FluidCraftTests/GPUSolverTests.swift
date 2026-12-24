import Testing
import Foundation
@testable import FluidCraftMesh
@testable import FluidCraftSolver
@testable import FluidCraftFoam

/// The Metal GPU pressure solver plug-in for OpenFOAM (metalAMGPCG): built through FluidCraft,
/// selected by the setting, and giving OpenFOAM's answer in serial and parallel runs.
@Suite(.serialized) struct GPUSolverTests {
    static let env: FoamEnvironment? = try? FoamDiscovery.discover().first?.resolve()

    func ensureBuilt() throws -> FoamEnvironment {
        let env = try #require(Self.env)
        if MetalSolverPlugin.status(env) == .needsBuild { try MetalSolverPlugin.build(env) { _ in } }
        guard case .ready = MetalSolverPlugin.status(env) else { throw SolverError("plug-in not ready") }
        return env
    }

    /// Cavity at Re 100; returns the solution and the solver log.
    func cavity(_ mode: FoamGPUSolverMode, cores: Int = 1) throws -> (Solution, String) {
        var (mesh, s) = try Benchmarks.cavityCase(re: 100, cells: 32)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fc-gpu-\(mode.rawValue)-\(cores)-\(UUID().uuidString.prefix(6))")
        defer { try? FileManager.default.removeItem(at: dir) }
        s.openfoam.caseDirectory = dir.path
        s.openfoam.gpuPressureSolver = mode
        s.openfoam.cores = cores
        s.adopt(mesh: mesh)
        var lines: [String] = []
        let out = try FoamSolve(mesh: mesh, setup: s).run(initial: nil, log: { lines.append($0) }, progress: { _, _, _, _ in })
        #expect(out.failure == nil, "\(out.failure ?? "")")
        let solverLog = (try? String(contentsOf: dir.appendingPathComponent("log.\(out.report.application.rawValue)"), encoding: .utf8)) ?? ""
        return (try #require(out.solution), lines.joined(separator: "\n") + "\n" + solverLog)
    }

    func maxDifference(_ a: Solution, _ b: Solution) -> Double {
        zip(a.state.u, b.state.u).map { norm($0 - $1) }.max() ?? .infinity
    }

    @Test(.enabled(if: hasOpenFOAM && env != nil)) func buildsThroughFluidCraft() throws {
        let env = try ensureBuilt()
        guard case .ready(let lib) = MetalSolverPlugin.status(env) else { Issue.record("not ready"); return }
        #expect(lib.lastPathComponent == "libmetalSolvers.dylib")
    }

    /// The ready-made copy, as Scripts/build-app.sh puts it in the app, installs without compiling,
    /// loads in OpenFOAM and solves.
    @Test(.enabled(if: hasOpenFOAM && env != nil)) func readyMadeCopyInstalls() throws {
        let env = try #require(Self.env)
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("fc-readymade-\(UUID().uuidString.prefix(6))")
        let saved = MetalSolverPlugin.readyMadeDirectory
        defer { try? fm.removeItem(at: dir); MetalSolverPlugin.readyMadeDirectory = saved }
        let lib = try MetalSolverPlugin.buildReadyMade(env, into: dir) { _ in }
        #expect(lib.lastPathComponent.hasPrefix("libmetalSolvers-v") && lib.lastPathComponent.hasSuffix(".dylib"))
        MetalSolverPlugin.readyMadeDirectory = dir
        #expect(MetalSolverPlugin.hasReadyMade(env))
        // forget the installed copy, then install the ready-made one
        let user = try #require(MetalSolverPlugin.userLibDir(env))
        try? fm.removeItem(at: MetalSolverPlugin.stamp(user))
        #expect(MetalSolverPlugin.status(env) == .needsBuild)
        var messages: [String] = []
        try MetalSolverPlugin.install(env) { messages.append($0) }
        #expect(messages.contains { $0.contains("ready-made") }, "\(messages)")
        guard case .ready(let installed) = MetalSolverPlugin.status(env) else { Issue.record("not ready"); return }
        #expect(try Data(contentsOf: installed) == Data(contentsOf: lib))
        let (_, log) = try cavity(.always)
        #expect(log.contains("metalAMGPCG:  Solving for p"), "the installed ready-made copy solves p")
    }

    /// A ready-made copy that OpenFOAM cannot load is not left installed.
    @Test(.enabled(if: hasOpenFOAM && env != nil)) func brokenReadyMadeCopyIsRemoved() throws {
        let env = try #require(Self.env)
        let fm = FileManager.default
        let key = try #require(MetalSolverPlugin.info(env)?.key)
        let dir = fm.temporaryDirectory.appendingPathComponent("fc-readymade-bad-\(UUID().uuidString.prefix(6))")
        let saved = MetalSolverPlugin.readyMadeDirectory
        defer { try? fm.removeItem(at: dir); MetalSolverPlugin.readyMadeDirectory = saved; _ = try? ensureBuilt() }
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("not a library".utf8).write(to: dir.appendingPathComponent(MetalSolverPlugin.readyMadeName(key)))
        MetalSolverPlugin.readyMadeDirectory = dir
        #expect(throws: SolverError.self) { try MetalSolverPlugin.installReadyMade(env) { _ in } }
        let user = try #require(MetalSolverPlugin.userLibDir(env))
        #expect(!fm.fileExists(atPath: user.appendingPathComponent("libmetalSolvers.dylib").path))
        #expect(MetalSolverPlugin.status(env) == .needsBuild)
    }

    /// Runs that start together on an installation without the plug-in install it once, and the
    /// library a run may already have chosen stays in place while it is rebuilt. (Each used to build
    /// into the same folder, and a build began by deleting the installed library, so a run could
    /// start without it: "Unknown symmetric matrix solver type metalAMGPCG".)
    @Test(.enabled(if: hasOpenFOAM && env != nil)) func runsStartingTogetherInstallOnce() throws {
        let env = try ensureBuilt()
        let fm = FileManager.default
        let user = try #require(MetalSolverPlugin.userLibDir(env))
        let lib = user.appendingPathComponent("libmetalSolvers.dylib")
        let saved = MetalSolverPlugin.readyMadeDirectory
        defer { MetalSolverPlugin.readyMadeDirectory = saved }
        MetalSolverPlugin.readyMadeDirectory = nil          // so the install is a build, the slow kind
        try? fm.removeItem(at: MetalSolverPlugin.stamp(user))   // as if it had never been installed
        #expect(MetalSolverPlugin.status(env) == .needsBuild)

        var s = CaseSetup()
        s.openfoam.gpuPressureSolver = .always
        let lock = NSLock()
        nonisolated(unsafe) var messages: [String] = [], used: [Bool] = [], missing = 0, finished = false
        let watcher = Thread {
            while true {
                lock.lock(); let done = finished; lock.unlock()
                if done { break }
                if !fm.fileExists(atPath: lib.path) { lock.lock(); missing += 1; lock.unlock() }
                Thread.sleep(forTimeInterval: 0.02)
            }
        }
        watcher.start()
        DispatchQueue.concurrentPerform(iterations: 4) { _ in
            let use = MetalSolverPlugin.shouldUse(s, application: .pimpleFoam, environment: env) { m in
                lock.lock(); messages.append(m); lock.unlock()
            }
            lock.lock(); used.append(use); lock.unlock()
        }
        lock.lock(); finished = true; lock.unlock()
        while !watcher.isFinished { Thread.sleep(forTimeInterval: 0.01) }

        #expect(used == [true, true, true, true], "\(messages)")
        // one build here, or none when a test of another suite got there first
        #expect(messages.filter { $0.hasPrefix("Building the GPU pressure solver") }.count <= 1, "\(messages)")
        #expect(missing == 0, "the installed library was missing \(missing) times during the install")
        guard case .ready = MetalSolverPlugin.status(env) else { Issue.record("not ready"); return }
    }

    @Test(.enabled(if: hasOpenFOAM && env != nil)) func sameAnswerAsGAMG() throws {
        _ = try ensureBuilt()
        let (cpu, cpuLog) = try cavity(.never)
        let (gpu, gpuLog) = try cavity(.always)
        #expect(!cpuLog.contains("metalAMGPCG") && gpuLog.contains("metalAMGPCG:  Solving for p"), "the GPU run must solve p with metalAMGPCG")
        let d = maxDifference(cpu, gpu)
        print(String(format: "cavity: GPU vs GAMG max |Δu| = %.2e of the lid speed", d))
        #expect(d < 2e-3)
    }

    @Test(.enabled(if: hasOpenFOAM && env != nil)) func parallelMatchesSerial() throws {
        _ = try ensureBuilt()
        let (serial, _) = try cavity(.always)
        let (parallel, log) = try cavity(.always, cores: 2)
        #expect(log.contains("metalAMGPCG:  Solving for p") && !log.contains("GAMG instead"), "parallel run on the GPU")
        let d = maxDifference(serial, parallel)
        print(String(format: "cavity: 2 ranks vs serial on the GPU, max |Δu| = %.2e of the lid speed", d))
        #expect(d < 2e-3)
    }

    @Test(.enabled(if: hasOpenFOAM && env != nil)) func settingDecides() throws {
        let env = try ensureBuilt()
        var s = CaseSetup()
        s.openfoam.gpuPressureSolver = .never
        #expect(!MetalSolverPlugin.shouldUse(s, application: .pimpleFoam, environment: env, log: { _ in }))
        s.openfoam.gpuPressureSolver = .automatic
        #expect(MetalSolverPlugin.shouldUse(s, application: .pimpleFoam, environment: env, log: { _ in }))
        #expect(!MetalSolverPlugin.shouldUse(s, application: .simpleFoam, environment: env, log: { _ in }))
        s.openfoam.gpuPressureSolver = .always
        #expect(MetalSolverPlugin.shouldUse(s, application: .simpleFoam, environment: env, log: { _ in }))
        s.openfoam.adaptiveRefinement.enabled = true
        #expect(!MetalSolverPlugin.shouldUse(s, application: .pimpleFoam, environment: env, log: { _ in }), "adaptive refinement runs on GAMG")
        #expect(MetalSolverPlugin.shouldUse(s, application: .simpleFoam, environment: env, log: { _ in }), "steady runs have no refinement")
    }

    /// Write the cavity with the GPU pressure solver, let `patch` edit system/fvSolution, and run
    /// three iterations of the solver directly; returns the exit code and the log.
    func runPatchedCavity(_ patch: (inout String) -> Void) throws -> (Int32, String) {
        let env = try ensureBuilt()
        let (mesh, s) = try Benchmarks.cavityCase(re: 100, cells: 32)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fc-gpu-patched-\(UUID().uuidString.prefix(6))")
        defer { try? FileManager.default.removeItem(at: dir) }
        let report = try FoamCaseWriter.write(mesh: mesh, setup: s, to: dir, gpuPressure: true)
        let fvSolution = dir.appendingPathComponent("system/fvSolution")
        var text = try String(contentsOf: fvSolution, encoding: .utf8)
        patch(&text)
        try text.write(to: fvSolution, atomically: true, encoding: .utf8)
        let controlDict = dir.appendingPathComponent("system/controlDict")
        let control = try String(contentsOf: controlDict, encoding: .utf8)
            .replacingOccurrences(of: #"(?m)^endTime\s+[^;]+;"#, with: "endTime         3;", options: .regularExpression)
        try control.write(to: controlDict, atomically: true, encoding: .utf8)
        var log = ""
        let code = FoamProcess(environment: env, caseDirectory: dir, command: report.application.rawValue, arguments: [], logURL: nil)
            .run { log += $0 + "\n" }
        return (code, log)
    }

    /// "Initial residual = 1, Final residual = 0.0081" → (1, 0.0081)
    func residuals(_ line: Substring) -> (initial: Double, final: Double)? {
        func value(_ key: String) -> Double? {
            guard let r = line.range(of: key) else { return nil }
            return Double(line[r.upperBound...].prefix { "0123456789.eE+-".contains($0) })
        }
        guard let i = value("Initial residual = "), let f = value("Final residual = ") else { return nil }
        return (i, f)
    }

    /// A GPU solve that stops converging is finished by GAMG. A Jacobi weight of 0 makes the
    /// multigrid preconditioner return zero, so conjugate gradients cannot move at all.
    @Test(.enabled(if: hasOpenFOAM && env != nil)) func stalledSolveFinishesWithGAMG() throws {
        let (code, log) = try runPatchedCavity { t in
            t = t.replacingOccurrences(of: "solver          metalAMGPCG;", with: "solver          metalAMGPCG;\n        gpuOmega        0;")
        }
        #expect(code == 0, "\(log.suffix(1500))")
        // it stalls, is retried, and runs out of maxIter: either way GAMG takes over
        #expect(log.contains("solving p with GAMG instead") && log.contains("metalAMGPCG: the GPU solve"))
        let solves = log.split(separator: "\n").filter { $0.contains("metalAMGPCG:  Solving for p") }
        #expect(solves.count >= 3)
        for line in solves {
            // relTol 0.01 (tolerance 1e-7) is met, and the initial residual is the solve's own
            guard let r = residuals(line) else { Issue.record("unreadable: \(line)"); continue }
            #expect(r.final <= max(1e-7, 0.01 * r.initial) * 1.0001, "\(line)")
        }
    }

    /// A case that names the GPU solver for an asymmetric matrix (here U) runs, on GAMG.
    @Test(.enabled(if: hasOpenFOAM && env != nil)) func asymmetricMatrixFallsBack() throws {
        let (code, log) = try runPatchedCavity { t in
            t = t.replacingOccurrences(of: "    U\n    {\n        solver          smoothSolver;",
                                       with: "    U\n    {\n        solver          metalAMGPCG;")
        }
        #expect(code == 0, "\(log.suffix(1500))")
        #expect(log.contains("only symmetric matrices with processor or cyclic couplings are supported; solving Ux with GAMG instead"))
        #expect(log.contains("GAMG:  Solving for Ux"))
    }
}
