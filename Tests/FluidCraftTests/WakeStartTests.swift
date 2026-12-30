import Testing
import Foundation
@testable import FluidCraftMesh
@testable import FluidCraftSolver
@testable import FluidCraftFoam
import FluidCraftGPU

/// The measurement behind the cylinder-wake validation (`Benchmarks.analyseShedding`) must not
/// depend on when the shedding started. These histories are made up, so the answer is known.
@Suite struct SheddingMeasurementTests {
    static let strouhal = 0.1647, drag = 1.3407, lift = 0.3246

    /// Lift and drag of a wake that grows and then settles, as the cylinder's does at Re = 100: the
    /// amplitude follows a Landau equation (half of its final value squared at `halfway`), and while
    /// it is short of its final value the wake sheds more slowly and with less drag, in proportion
    /// to 1 − (A/A_final)². Near the end the distance to the final amplitude halves about every
    /// period, which is what OpenFOAM's wake does.
    static func history(halfway: Double, end: Double = 200, dt: Double = 0.05,
                        amplitude: ((Double) -> Double)? = nil) -> ReportHistory {
        var h = ReportHistory()
        var phase = 0.0
        for i in 1...Int((end / dt).rounded()) {
            let t = Double(i) * dt
            let a = amplitude?(t) ?? 1 / (1 + exp(-0.114 * (t - halfway))).squareRoot()
            let short = 1 - a * a
            phase += 2 * Double.pi * (strouhal - 0.04 * short) * dt
            h.record(x: t, ["cl": lift * a * sin(phase),
                            "cd": drag - 0.25 * short + 0.009 * a * a * sin(2 * phase)])
        }
        return h
    }

    /// Whenever the wake settles (early, as with the kick, or as late as t = 157), the Strouhal
    /// number and the mean drag come out the same: within 0.15 % of the settled values.
    @Test(arguments: [20.0, 60, 100, 120]) func sameResultWheneverTheWakeSettles(halfway: Double) throws {
        let r = try #require(Benchmarks.analyseShedding(Self.history(halfway: halfway), settle: 100))
        #expect(abs(r.strouhal - Self.strouhal) < 0.0015 * Self.strouhal, "St \(r.strouhal), \(r.periods) periods from \(r.start)")
        #expect(abs(r.cdMean - Self.drag) < 0.0015 * Self.drag, "C_D \(r.cdMean)")
        #expect(abs(r.clAmplitude - Self.lift) < 0.005 * Self.lift, "lift amplitude \(r.clAmplitude)")
        #expect(r.start >= 100 && r.periods >= 4)
    }

    /// A wake settled long before the window is measured over all of the window: sixteen whole
    /// periods between t = 100 and t = 200, beginning at the first up-crossing after t = 100.
    @Test func settledWakeUsesEveryPeriod() throws {
        let r = try #require(Benchmarks.analyseShedding(Self.history(halfway: 20), settle: 100))
        #expect(r.periods == 16 && r.start >= 100 && r.start < 100 + 1 / Self.strouhal, "\(r.periods) periods from \(r.start)")
        #expect(abs(r.strouhal - Self.strouhal) < 1e-4 * Self.strouhal)
        #expect(abs(r.cdMean - Self.drag) < 1e-4 * Self.drag)
        #expect(abs(r.clAmplitude - Self.lift) < 1e-4 * Self.lift)
    }

    /// What the validation did before: every period after t = 100, growth included. A wake that
    /// settles late then reads several per cent low, which is how identical runs came to differ.
    @Test func growthInTheWindowIsWhatMovedTheNumbers() throws {
        let late = Self.history(halfway: 120)
        let everything = try #require(Benchmarks.analyseShedding(late, settle: 100, tolerance: .infinity, minimumPeriods: 1))
        #expect(everything.strouhal < 0.97 * Self.strouhal && everything.cdMean < 0.97 * Self.drag)
        let settled = try #require(Benchmarks.analyseShedding(late, settle: 100))
        #expect(settled.start > 150 && settled.periods < everything.periods)
    }

    /// No result from a wake that has not settled by the end of the run, or that has only just:
    /// fewer than four periods at the final amplitude do not show that it is final.
    @Test(arguments: [140.0, 190]) func noResultFromAWakeStillGrowing(halfway: Double) {
        #expect(Benchmarks.analyseShedding(Self.history(halfway: halfway), settle: 100) == nil)
    }

    @Test func noResultWithoutShedding() {
        var h = ReportHistory()
        for i in 1...4000 { h.record(x: Double(i) * 0.05, ["cl": 1e-9, "cd": 1.07]) }
        #expect(Benchmarks.analyseShedding(h, settle: 100) == nil)
        #expect(Benchmarks.analyseShedding(ReportHistory(), settle: 0) == nil)
    }

    /// An amplitude that comes down to its final value (a strong start) is treated like one that
    /// grows to it: only the periods at the final amplitude count.
    @Test func overshootIsLeftOut() throws {
        let h = Self.history(halfway: 0) { 1 + 0.3 * exp(-0.1 * $0) }
        let r = try #require(Benchmarks.analyseShedding(h, settle: 0))
        #expect(r.start > 35 && r.start < 60, "from \(r.start)")
        #expect(abs(r.clAmplitude - Self.lift) < 0.005 * Self.lift)
    }

    /// Fifteen samples a period instead of 121: the crest of each period is read off a parabola
    /// through its top three samples, so the periods are still recognised as equal.
    @Test func coarseSamplingStillFindsTheSettledPeriods() throws {
        let r = try #require(Benchmarks.analyseShedding(Self.history(halfway: 20, dt: 0.4), settle: 100))
        #expect(r.periods == 16)
        #expect(abs(r.strouhal - Self.strouhal) < 0.002 * Self.strouhal, "St \(r.strouhal)")
        #expect(abs(r.clAmplitude - Self.lift) < 0.002 * Self.lift, "lift amplitude \(r.clAmplitude)")
    }
}

/// Velocity patches of the Initialization page with hybrid initialization. potentialFoam, the
/// first stage of such a run, computes the velocity from the boundary conditions alone, so the
/// patches are put on its result by a stage of their own. (Before, they were lost: the kick that
/// starts the cylinder wake's shedding among them.)
@Suite struct VelocityPatchTests {
    /// A 2 m × 1 m channel, inlet at x = 0 and outlet at x = 2, meshed in memory (20 × 10 cells).
    static func channel() throws -> (Mesh, CaseSetup) {
        let mesh = try BlockMesh.box(nx: 20, ny: 10, nz: 1, size: Vec3(2, 1, 0.1),
                                     kinds: ["xmin": .velocityInlet, "xmax": .pressureOutlet, "zmin": .empty, "zmax": .empty])
        var s = CaseSetup()
        s.models.viscous = .laminar
        s.adopt(mesh: mesh)
        var inlet = BoundarySettings(type: .velocityInlet)
        inlet.velocitySpecification = .components
        inlet.velocity = [1, 0, 0]
        s.boundaries["xmin"] = inlet
        s.boundaries["xmax"] = BoundarySettings(type: .pressureOutlet)
        s.run.iterations = 2
        return (mesh, s)
    }

    /// The same channel with a Boussinesq fluid at its reference temperature: a p_rgh solver
    /// (buoyantBoussinesqSimpleFoam) that hybrid initialization starts with potentialFoam.
    static func boussinesqChannel() throws -> (Mesh, CaseSetup) {
        var (mesh, s) = try channel()
        s.models.energy = true
        var fluid = Material(name: "bq"); fluid.densityMethod = .boussinesq; fluid.density = 1.2; fluid.thermalExpansion = 0.003
        s.materials.append(fluid)
        for k in s.cellZones.keys { s.cellZones[k]!.material = "bq" }
        s.general.operatingTemperature = 300
        return (mesh, s)
    }

    /// y-velocity 0.2 in the box 0.5 ≤ x ≤ 1, y ≤ 0.5: 5 × 5 cells.
    static func kick(field: String = "y-velocity", value: Quantity = 0.2) -> PatchSettings {
        var p = PatchSettings()
        p.region = .box; p.parameters = [0.5, 0, -1, 1, 0.5, 1]; p.field = field; p.value = value
        return p
    }

    static func inKick(_ c: Vec3) -> Bool { c.x >= 0.5 && c.x <= 1 && c.y <= 0.5 }

    func tempDir(_ tag: String) -> URL {
        URL(fileURLWithPath: "/tmp").appendingPathComponent("fluidcraft-\(tag)-\(UUID().uuidString.prefix(8))")
    }

    /// A vector field's cell values; `cells` is needed where OpenFOAM may have written the field
    /// as one uniform value (a processor's part in which no cell is patched).
    func vectors(_ url: URL, cells: Int? = nil) throws -> [Vec3] {
        let f = try FoamFieldReader.read(url: url)
        let data = try #require(f.internalField)
        return try #require(data.vectors(count: cells ?? data.count ?? 0))
    }

    /// The written case: the patches as two fields, the dictionary that blends them into the
    /// velocity, and the stage that does it between potentialFoam and the solver.
    @Test func hybridCaseCarriesItsVelocityPatchesPastPotentialFoam() throws {
        var (mesh, s) = try Self.channel()
        #expect(s.initialization.method == .hybrid)
        s.initialization.patches = [Self.kick(), Self.kick(field: "x-velocity", value: .expression("2*y"))]
        let initial = try #require(try FoamSolve.initialFields(mesh: mesh, setup: s))
        let dir = tempDir("patch")
        defer { try? FileManager.default.removeItem(at: dir) }
        let r = try FoamCaseWriter.write(mesh: mesh, setup: s, to: dir, initial: initial)
        #expect(r.runsPotentialFoam && r.appliesVelocityPatches)

        let stages = FoamRunPlan.stages(report: r, setup: s, freshMesh: true)
        let i = try #require(stages.firstIndex { $0.id == "potentialFoam" })
        // potentialFoam's fluxes belong to the potential flow alone: not written, so the solver
        // works them out from the patched velocity
        #expect(stages[i].arguments.isEmpty)
        #expect(stages[i + 1].command == "setExprFields" && stages[i + 1].arguments == ["-dict", "system/fluidcraftVelocityPatches"])
        #expect(stages[i + 2].isSolver)

        let keep = try vectors(dir.appendingPathComponent("0/fluidcraftPatchKeep"))
        let value = try vectors(dir.appendingPathComponent("0/fluidcraftPatchValue"))
        #expect(keep.count == mesh.nCells && value.count == mesh.nCells)
        var patched = 0
        for c in 0..<mesh.nCells {
            let x = mesh.cellCentres[c]
            if Self.inKick(x) {
                patched += 1
                #expect(keep[c] == Vec3(0, 0, 1) && abs(value[c].x - 2 * x.y) < 1e-9 && value[c].y == 0.2 && value[c].z == 0)
            } else {
                #expect(keep[c] == Vec3(1, 1, 1) && value[c] == .zero)
            }
        }
        #expect(patched == 25)
        let dict = try String(contentsOf: dir.appendingPathComponent("system/fluidcraftVelocityPatches"), encoding: .utf8)
        #expect(dict.contains("readFields      ( U fluidcraftPatchKeep fluidcraftPatchValue );"))
        #expect(dict.contains("fluidcraftPatchKeep.y()*U.y() + fluidcraftPatchValue.y()"))
        let allrun = try String(contentsOf: dir.appendingPathComponent("Allrun"), encoding: .utf8)
        #expect(allrun.contains("runApplication potentialFoam\nrunApplication setExprFields -dict system/fluidcraftVelocityPatches\n"))
    }

    /// Nothing changes for cases without a velocity patch to carry: potentialFoam keeps its
    /// fluxes and no stage is added. A standard initialization has no potentialFoam at all and
    /// carries its patches in `0/U`, as before.
    @Test func otherCasesAreWrittenAsBefore() throws {
        let (mesh, base) = try Self.channel()
        func written(_ s: CaseSetup, initial: Bool = true) throws -> (FoamCaseReport, [FoamStage], URL) {
            let dir = tempDir("nopatch")
            let r = try FoamCaseWriter.write(mesh: mesh, setup: s, to: dir, initial: initial ? try FoamSolve.initialFields(mesh: mesh, setup: s) : nil)
            return (r, FoamRunPlan.stages(report: r, setup: s, freshMesh: true), dir)
        }
        func unchanged(_ s: CaseSetup, initial: Bool = true, _ what: Comment) throws {
            let (r, stages, dir) = try written(s, initial: initial)
            defer { try? FileManager.default.removeItem(at: dir) }
            #expect(r.runsPotentialFoam && !r.appliesVelocityPatches, what)
            #expect(stages.first { $0.id == "potentialFoam" }?.arguments == ["-writephi"], what)
            #expect(!stages.contains { $0.command == "setExprFields" }, what)
            #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("0/fluidcraftPatchKeep").path), what)
            #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("system/fluidcraftVelocityPatches").path), what)
        }
        try unchanged(base, "no patches")
        var pressure = base; pressure.initialization.patches = [Self.kick(field: "pressure", value: 3)]
        try unchanged(pressure, "a pressure patch: potentialFoam leaves the pressure alone")
        var outside = base; outside.initialization.patches = [Self.kick()]; outside.initialization.patches[0].parameters = [5, 5, 5, 6, 6, 6]
        try unchanged(outside, "a patch that reaches no cell")
        var uniform = base; uniform.initialization.patches = [Self.kick()]
        try unchanged(uniform, initial: false, "written without FluidCraft's initial fields")

        var standard = base
        standard.initialization.method = .standard
        standard.initialization.velocity = [1, 0, 0]
        standard.initialization.patches = [Self.kick()]
        let (r, stages, dir) = try written(standard)
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(!r.runsPotentialFoam && !r.appliesVelocityPatches)
        #expect(!stages.contains { $0.command == "potentialFoam" || $0.command == "setExprFields" })
        let u = try vectors(dir.appendingPathComponent("0/U"))
        #expect((0..<mesh.nCells).allSatisfy { u[$0] == (Self.inKick(mesh.cellCentres[$0]) ? Vec3(1, 0.2, 0) : Vec3(1, 0, 0)) })
    }

    /// Through OpenFOAM, on one core and on two: after potentialFoam and the patch stage, the
    /// velocity the solver starts from has the patch's y-velocity in the patch's cells and
    /// potentialFoam's everywhere else, and the x-velocity is potentialFoam's in every cell.
    @Test(.enabled(if: hasOpenFOAM), arguments: [1, 2]) func solverStartsFromThePatchedPotentialFlow(cores: Int) throws {
        var (mesh, s) = try Self.channel()
        s.initialization.patches = [Self.kick()]
        s.openfoam.cores = cores
        s.openfoam.loadResults = false
        s.openfoam.caseDirectory = "/tmp/fluidcraft-test-velocity-patch-\(cores)"
        let dir = URL(fileURLWithPath: s.openfoam.caseDirectory)
        try? FileManager.default.removeItem(at: dir)
        var lines: [String] = []
        let out = try FoamSolve(mesh: mesh, setup: s).run(initial: try FoamSolve.initialFields(mesh: mesh, setup: s),
                                                          log: { lines.append($0) }, progress: { _, _, _, _ in })
        #expect(out.failure == nil, "\(out.failure ?? "")\n\(lines.suffix(25).joined(separator: "\n"))")
        #expect(out.report.appliesVelocityPatches)
        #expect(lines.contains { $0.contains("Velocity patches on the potential flow") })
        // the solver's start: 0/ of the case, or of each processor's part of it
        let starts = cores == 1 ? [dir.appendingPathComponent("0")] : (0..<cores).map { dir.appendingPathComponent("processor\($0)/0") }
        var patched = 0, cells = 0
        for start in starts {
            let u = try vectors(start.appendingPathComponent("U"))
            let keep = try vectors(start.appendingPathComponent("fluidcraftPatchKeep"), cells: u.count)
            let value = try vectors(start.appendingPathComponent("fluidcraftPatchValue"), cells: u.count)
            #expect(!FileManager.default.fileExists(atPath: start.appendingPathComponent("phi").path))
            cells += u.count
            for c in u.indices {
                // the channel's potential flow: 1 m/s along x
                #expect(abs(u[c].x - 1) < 0.01, "x-velocity \(u[c].x)")
                if keep[c].y == 0 {
                    patched += 1
                    #expect(u[c].y == 0.2 && value[c].y == 0.2)
                } else {
                    #expect(abs(u[c].y) < 0.01, "y-velocity \(u[c].y) outside the patch")
                }
            }
        }
        #expect(cells == mesh.nCells && patched == 25)
        if out.failure == nil && ProcessInfo.processInfo.environment["FLUIDCRAFT_KEEP_TEST_CASES"] == nil {
            try? FileManager.default.removeItem(at: dir)
        }
    }

    /// Both at once, through OpenFOAM, on one core and on two: a Boussinesq fluid under gravity is
    /// the one kind of case that has potentialFoam and a p_rgh solver together. The outlet carries
    /// the weight of the fluid outside and the pressure starts hydrostatic (gravity with open
    /// boundaries); the velocity starts from the patched potential flow, as without gravity. The
    /// fluid is at the reference temperature everywhere, so its weight is held by the pressure
    /// alone and must not change the flow: the result is the one of the same case without gravity.
    @Test(.enabled(if: hasOpenFOAM), arguments: [1, 2]) func patchedStartUnderGravity(cores: Int) throws {
        var (mesh, base) = try Self.boussinesqChannel()
        base.initialization.patches = [Self.kick()]
        base.run.iterations = 20
        base.openfoam.cores = cores
        func run(gravity: Bool) throws -> (FoamSolve.Outcome, URL) {
            var s = base
            s.general.gravityEnabled = gravity; s.general.gravity = [0, -9.81, 0]
            s.openfoam.caseDirectory = "/tmp/fluidcraft-test-patch-gravity-\(gravity ? "on" : "off")-\(cores)"
            let dir = URL(fileURLWithPath: s.openfoam.caseDirectory)
            try? FileManager.default.removeItem(at: dir)
            var lines: [String] = []
            let out = try FoamSolve(mesh: mesh, setup: s).run(initial: try FoamSolve.initialFields(mesh: mesh, setup: s),
                                                              log: { lines.append($0) }, progress: { _, _, _, _ in })
            #expect(out.failure == nil, "gravity \(gravity): \(out.failure ?? "")\n\(lines.suffix(25).joined(separator: "\n"))")
            #expect(out.report.application == .buoyantBoussinesqSimpleFoam && out.report.runsPotentialFoam && out.report.appliesVelocityPatches)
            return (out, dir)
        }
        let (heavy, dir) = try run(gravity: true)
        // gravity with open boundaries: heights from mid-channel, the outlet's pressure a list (one value per face)
        let hRef = try String(contentsOf: dir.appendingPathComponent("constant/hRef"), encoding: .utf8)
        #expect(hRef.contains("value           0.5;"))
        let prgh = try String(contentsOf: dir.appendingPathComponent("0/p_rgh"), encoding: .utf8)
        #expect(prgh.contains("type            prghPressure;") && prgh.contains("p               nonuniform List<scalar> 10"))
        // the velocity-patch start: the solver began from the channel's potential flow (1 m/s along x) with the patch on it
        let starts = cores == 1 ? [dir.appendingPathComponent("0")] : (0..<cores).map { dir.appendingPathComponent("processor\($0)/0") }
        var patched = 0, cells = 0
        for start in starts {
            let u = try vectors(start.appendingPathComponent("U"))
            let keep = try vectors(start.appendingPathComponent("fluidcraftPatchKeep"), cells: u.count)
            cells += u.count
            for c in u.indices {
                #expect(abs(u[c].x - 1) < 0.01, "x-velocity \(u[c].x)")
                if keep[c].y == 0 { patched += 1; #expect(u[c].y == 0.2) } else { #expect(abs(u[c].y) < 0.01, "y-velocity \(u[c].y) outside the patch") }
            }
        }
        #expect(cells == mesh.nCells && patched == 25)

        let (light, lightDir) = try run(gravity: false)
        #expect(!FileManager.default.fileExists(atPath: lightDir.appendingPathComponent("constant/hRef").path))
        let a = try #require(heavy.solution).state.u, b = try #require(light.solution).state.u
        let apart = zip(a, b).map { norm($0 - $1) }.max() ?? 1
        print(String(format: "patched start under gravity, %d core(s): largest difference from the run without gravity %.1e m/s", cores, apart))
        #expect(a.count == mesh.nCells && apart < 1e-8, "the fluid's weight changed the flow by \(apart) m/s")
        if heavy.failure == nil && light.failure == nil && ProcessInfo.processInfo.environment["FLUIDCRAFT_KEEP_TEST_CASES"] == nil {
            try? FileManager.default.removeItem(at: dir); try? FileManager.default.removeItem(at: lightDir)
        }
    }

    /// potentialFoam finds where the flow leaves from the boundaries that fix the pressure. A
    /// p_rgh solver has those in `0/p_rgh`: its `0/p` is calculated on every boundary, and read
    /// from there the potential is held at zero on the walls and the inlet too, so the flow that
    /// comes back is almost none. Such a case therefore names the field (`-pName p_rgh`).
    @Test func pRghCaseShowsPotentialFoamItsOutlets() throws {
        func written(_ s: CaseSetup, _ mesh: Mesh) throws -> (FoamCaseReport, [String], String) {
            let dir = tempDir("pname")
            defer { try? FileManager.default.removeItem(at: dir) }
            let r = try FoamCaseWriter.write(mesh: mesh, setup: s, to: dir, initial: try FoamSolve.initialFields(mesh: mesh, setup: s))
            let stage = try #require(FoamRunPlan.stages(report: r, setup: s, freshMesh: true).first { $0.id == "potentialFoam" })
            return (r, stage.arguments, try String(contentsOf: dir.appendingPathComponent("Allrun"), encoding: .utf8))
        }
        var (mesh, s) = try Self.boussinesqChannel()
        let (r, arguments, allrun) = try written(s, mesh)
        #expect(r.application == .buoyantBoussinesqSimpleFoam && r.runsPotentialFoam && r.potentialFoamPressure == "p_rgh")
        #expect(arguments == ["-pName", "p_rgh", "-writephi"])
        #expect(allrun.contains("runApplication potentialFoam -pName p_rgh -writephi\n"))
        // with a velocity patch to come: the same field, and no fluxes written
        s.initialization.patches = [Self.kick()]
        let patched = try written(s, mesh)
        #expect(patched.1 == ["-pName", "p_rgh"])
        #expect(patched.2.contains("runApplication potentialFoam -pName p_rgh\nrunApplication setExprFields -dict system/fluidcraftVelocityPatches\n"))
        // no boundary that fixes the pressure: nothing for potentialFoam to find in p_rgh, written as before
        s.initialization.patches = []
        s.boundaries["xmax"] = BoundarySettings(type: .outflow)
        let closed = try written(s, mesh)
        #expect(closed.0.runsPotentialFoam && closed.0.potentialFoamPressure == nil && closed.1 == ["-writephi"])
        // a solver with p alone reads p, as before
        let (plainMesh, plain) = try Self.channel()
        let kinematic = try written(plain, plainMesh)
        #expect(kinematic.0.application == .simpleFoam && kinematic.0.potentialFoamPressure == nil && kinematic.1 == ["-writephi"])
        #expect(kinematic.2.contains("runApplication potentialFoam -writephi\n"))
    }

    /// Through OpenFOAM, on one core and on two: the Boussinesq solver starts from the channel's
    /// potential flow, 1 m/s along x in every cell, with potentialFoam's fluxes beside it.
    /// (Before, potentialFoam read `0/p` and returned about 0.0001 m/s.)
    @Test(.enabled(if: hasOpenFOAM), arguments: [1, 2]) func pRghSolverStartsFromThePotentialFlow(cores: Int) throws {
        var (mesh, s) = try Self.boussinesqChannel()
        s.openfoam.cores = cores
        s.openfoam.loadResults = false
        s.openfoam.caseDirectory = "/tmp/fluidcraft-test-prgh-potential-\(cores)"
        let dir = URL(fileURLWithPath: s.openfoam.caseDirectory)
        try? FileManager.default.removeItem(at: dir)
        var lines: [String] = []
        let out = try FoamSolve(mesh: mesh, setup: s).run(initial: try FoamSolve.initialFields(mesh: mesh, setup: s),
                                                          log: { lines.append($0) }, progress: { _, _, _, _ in })
        #expect(out.failure == nil, "\(out.failure ?? "")\n\(lines.suffix(25).joined(separator: "\n"))")
        #expect(out.report.application == .buoyantBoussinesqSimpleFoam && out.report.potentialFoamPressure == "p_rgh")
        let starts = cores == 1 ? [dir.appendingPathComponent("0")] : (0..<cores).map { dir.appendingPathComponent("processor\($0)/0") }
        var cells = 0, slowest = Double.infinity, sideways = 0.0
        for start in starts {
            let u = try vectors(start.appendingPathComponent("U"))
            #expect(FileManager.default.fileExists(atPath: start.appendingPathComponent("phi").path))
            cells += u.count
            for v in u { slowest = min(slowest, v.x); sideways = max(sideways, abs(v.y)) }
            #expect(u.allSatisfy { abs($0.x - 1) < 0.01 && abs($0.y) < 0.01 })
        }
        print(String(format: "p_rgh solver's start, %d core(s): x-velocity at least %.5f m/s, y-velocity at most %.1e m/s", cores, slowest, sideways))
        #expect(cells == mesh.nCells)
        if out.failure == nil && ProcessInfo.processInfo.environment["FLUIDCRAFT_KEEP_TEST_CASES"] == nil {
            try? FileManager.default.removeItem(at: dir)
        }
    }
}
