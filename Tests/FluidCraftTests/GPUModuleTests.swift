import Testing
import Foundation
@testable import FluidCraftFoam
import FluidCraftGPU
import FluidCraftSolver
import FluidCraftMesh

/// The Solver module's GPU choice: a FluidCraft case goes to the GPU solver through the files FluidCraft
/// writes for OpenFOAM, and the result comes back as a FluidCraft solution.
@Suite struct GPUModuleTests {
    /// The cavity tutorial's case (`Benchmarks.cavityCase`) on a mesh built in memory, so that
    /// these tests run where OpenFOAM, whose blockMesh FluidCraft's block meshes need, is not installed.
    static func cavityCase(re: Int, cells: Int) throws -> (Mesh, CaseSetup) {
        let mesh = try BlockMesh.box(nx: cells, ny: cells, nz: 1, size: Vec3(1, 1, 0.1), kinds: ["zmin": .empty, "zmax": .empty])
        var s = CaseSetup()
        s.title = "Lid-driven cavity Re=\(re)"
        s.models.viscous = .laminar
        var fluid = Material(name: "cavity-fluid")
        fluid.density = 1; fluid.viscosity = 1 / Double(re)
        s.materials.append(fluid)
        s.adopt(mesh: mesh)
        for k in s.cellZones.keys { s.cellZones[k]!.material = "cavity-fluid" }
        var lid = BoundarySettings(type: .wall)
        lid.wallMotion = .moving; lid.wallVelocity = [1, 0, 0]
        s.boundaries["ymax"] = lid
        s.methods.coupling = .simplec
        s.run.iterations = 4000
        s.reference.velocity = 1; s.reference.density = 1
        return (mesh, s)
    }

    /// The cavity tutorial's case, solved on the GPU, against Ghia et al. through FluidCraft's own
    /// comparison (the one the validation suite makes of OpenFOAM's result).
    @Test(.enabled(if: hasMetal)) func cavityCaseSolvesOnTheGPU() throws {
        var (mesh, setup) = try Self.cavityCase(re: 100, cells: 48)
        setup.run.iterations = 3000
        #expect(GPUFlowBridge.unsupported(mesh: mesh, setup: setup).isEmpty)
        var settings = SolverSettings()
        settings.tolerance = 1e-8
        var looks = 0
        let out = try GPUFlowJob(mesh: mesh, setup: setup, settings: settings).run(initial: nil, log: { _ in }, progress: { _, _ in looks += 1 })
        #expect(out.converged && out.final.worst < 1e-8, "residuals \(out.final.momentum) / \(out.final.continuity) after \(out.iterations) iterations")
        #expect(out.coupledAt != nil, "1e-8 needs the double-precision coupling")
        #expect(looks > 3 && out.residuals.iterations.count == out.residuals.values.count && out.residuals.names.contains("momentum"))
        #expect(out.solution.iteration == out.iterations)
        // the boundary values come back with the result: the lid moves at 1, the other walls rest
        let lid = mesh.zone(named: "ymax")!, floor = mesh.zone(named: "ymin")!
        #expect(out.solution.state.bU[lid.start - mesh.nInternalFaces] == Vec3(1, 0, 0) && out.solution.state.bU[floor.start - mesh.nInternalFaces] == .zero)
        for c in Benchmarks.compareCavity(out.solution, re: 100) { #expect(c.maxAbsError < 0.01, "\(c.name): largest difference \(c.maxAbsError)") }
    }

    /// The case's own settings reach the solver: SIMPLEC, its relaxation factors, the moving lid.
    @Test func caseSettingsReachTheSolver() throws {
        let (mesh, setup) = try Self.cavityCase(re: 100, cells: 16)
        let p = try GPUFlowBridge.prepare(mesh: mesh, setup: setup, initial: nil)
        // FluidCraft writes SIMPLEC for OpenFOAM with its own relaxation (U 0.9, p 1), and a limited gradient
        #expect(p.options.consistent && abs(p.options.alphaU - 0.9) < 1e-12 && abs(p.options.alphaP - 1) < 1e-12)
        #expect(p.options.limitedGradient && p.options.linearUpwind)
        #expect(abs(p.flow.nu - 0.01) < 1e-12 && p.flow.turbulence == nil)
        #expect(p.flow.boundaries["ymax"] == .wall(velocity: Vec3(1, 0, 0)))
        #expect(p.flow.boundaries.values.contains(.slip), "the planes of the 2D slab")
        let g = FlowGeometry(p.flow)
        #expect(g.bcType.filter { $0 == 4 }.count == 4 * 16 && g.refCell == 0)
    }

    /// A turbulent flat plate with wall functions: k-ω SST on the GPU against the CPU reference
    /// in double, and the skin friction through FluidCraft's own evaluation. (Its graded block
    /// mesh needs OpenFOAM's blockMesh.)
    @Test(.enabled(if: hasMetal && hasOpenFOAM)) func turbulentFlatPlateOnTheGPU() throws {
        var (mesh, setup) = try Benchmarks.flatPlateCase(model: .kOmegaSST, xCells: 64, yCells: 48, wallFunctionMesh: true)
        setup.run.iterations = 1500
        #expect(GPUFlowBridge.unsupported(mesh: mesh, setup: setup).isEmpty)
        let prepared = try GPUFlowBridge.prepare(mesh: mesh, setup: setup, initial: try FoamSolve.initialFields(mesh: mesh, setup: setup))
        #expect(prepared.flow.turbulence != nil)
        var settings = SolverSettings()
        settings.tolerance = 1e-6
        let out = try GPUFlowJob(mesh: mesh, setup: setup, settings: settings).run(initial: try FoamSolve.initialFields(mesh: mesh, setup: setup),
                                                                                    log: { _ in }, progress: { _, _ in })
        #expect(out.turbulent && out.final.worst < 1e-4, "residuals \(out.final) after \(out.iterations) iterations")
        // the same case in double on the CPU
        let ref = FlowCPU(prepared.flow, options: prepared.options)
        ref.solve(tolerance: 1e-6, maxIterations: 1500)
        let a = ref.velocity, b = out.solution.state.u
        var worst = 0.0
        for i in 0..<a.count { worst = max(worst, norm(a[i] - b[i])) }
        #expect(worst < 2e-3 * (a.map { norm($0) }.max() ?? 1), "largest velocity difference from the CPU: \(worst)")
        // skin friction at Re_x = 5·10⁶·x against the turbulent flat-plate law 0.0576 Re_x^(−1/5), loosely
        let x = 0.8 * mesh.bounds.max.x
        let cf = Benchmarks.flatPlateSkinFriction(out.solution, x: x).cf
        #expect(cf > 0.001 && cf < 0.006, "skin friction \(cf) at x = \(x)")
        #expect((out.solution.state.muT.max() ?? 0) > 0)
    }

    /// What the solver cannot do is said in words, before anything runs.
    @Test func unsupportedCasesAreRefused() throws {
        var (mesh, setup) = try Self.cavityCase(re: 100, cells: 8)
        setup.general.time = .transient
        #expect(GPUFlowBridge.unsupported(mesh: mesh, setup: setup).contains { $0.contains("steady") })
        (mesh, setup) = try Self.cavityCase(re: 100, cells: 8)
        setup.models.energy = true
        #expect(!GPUFlowBridge.unsupported(mesh: mesh, setup: setup).isEmpty)
        #expect(throws: GPUFlowError.self) { _ = try GPUFlowBridge.prepare(mesh: mesh, setup: setup, initial: nil) }
        (mesh, setup) = try Self.cavityCase(re: 100, cells: 8)
        setup.models.viscous = .spalartAllmaras
        #expect(GPUFlowBridge.unsupported(mesh: mesh, setup: setup).contains { $0.contains("k-ω SST") })
    }

    /// Module settings saved before this module existed still load.
    @Test func settingsDecodeFromOlderFiles() throws {
        let old = try JSONDecoder().decode(ModuleParameters.self, from: Data("{}".utf8))
        #expect(old.solver == SolverSettings())
        var p = ModuleParameters()
        p.solver.tolerance = 1e-7; p.solver.doublePrecision = false; p.solver.maxIterations = 250
        #expect(try JSONDecoder().decode(ModuleParameters.self, from: JSONEncoder().encode(p)).solver == p.solver)
        #expect(AppModule.solver.category == .generalCFD && !AppModule.solver.buildsCase)
        #expect(old.solver.engine == .openFOAM, "OpenFOAM unless the GPU solver is chosen")
        p.solver.engine = .gpu
        #expect(try JSONDecoder().decode(ModuleParameters.self, from: JSONEncoder().encode(p)).solver.engine == .gpu)
    }
}
