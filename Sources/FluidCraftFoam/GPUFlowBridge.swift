import Foundation
import FluidCraftMesh
import FluidCraftSolver
import FluidCraftGPU

/// What solves a case.
public enum SolverEngine: String, Codable, CaseIterable, Sendable, Identifiable {
    /// OpenFOAM, which FluidCraft writes the case for and runs (every kind of case).
    case openFOAM = "openfoam"
    /// FluidCraft's own solver on the Mac's GPU (a preview: steady, incompressible flow).
    case gpu
    public var id: String { rawValue }
    public var title: String { self == .openFOAM ? "OpenFOAM" : "GPU solver (preview)" }
}

/// The Solver module's settings (stored with the workspace): which solver Calculate uses, and
/// the GPU solver's own controls.
public struct SolverSettings: Codable, Sendable, Equatable {
    public var engine = SolverEngine.openFOAM
    /// GPU solver: let the CPU hold the flow in double precision once 32-bit round-off limits convergence.
    public var doublePrecision = true
    /// GPU solver: stop when every residual is below this.
    public var tolerance = 1e-5
    /// GPU solver: most iterations; 0 takes the case's own number (Run Calculation › Iterations).
    public var maxIterations = 0
    public init() {}

    private enum K: String, CodingKey { case engine, doublePrecision, tolerance, maxIterations }
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: K.self)
        engine = (try? c.decodeIfPresent(SolverEngine.self, forKey: .engine)) ?? .openFOAM
        doublePrecision = (try? c.decodeIfPresent(Bool.self, forKey: .doublePrecision)) ?? true
        tolerance = (try? c.decodeIfPresent(Double.self, forKey: .tolerance)) ?? 1e-5
        maxIterations = (try? c.decodeIfPresent(Int.self, forKey: .maxIterations)) ?? 0
    }
}

public struct GPUFlowError: Error, CustomStringConvertible {
    public var description: String
    public init(_ d: String) { description = d }
}

/// FluidCraft's cases for the GPU flow solver (FluidCraftGPU). A case goes to it the way it goes
/// to OpenFOAM: FluidCraft writes its OpenFOAM dictionaries and starting fields (into a scratch
/// folder, without the mesh), and the conditions, per-face inlet values, relaxation factors and
/// schemes are read from those, so both solvers are given the same problem.
public enum GPUFlowBridge {
    public struct Prepared: @unchecked Sendable {
        public var flow: FlowCase
        public var options: FlowOptions
        /// Where the GPU solver departs from what the case asks of OpenFOAM.
        public var notes: [String]
    }

    /// What about a case the GPU solver cannot do, judged from the setup alone (quick: the module's
    /// page shows it). Empty when nothing stands in the way; `prepare` checks the rest.
    public static func unsupported(mesh: Mesh, setup: CaseSetup) -> [String] {
        var s = setup
        s.adopt(mesh: mesh)
        var out: [String] = []
        let app = FoamCaseWriter.resolvedApplication(s)
        if app != .simpleFoam {
            out.append("It solves steady, incompressible flow without heat transfer (what simpleFoam solves); this case needs \(app.rawValue).")
        }
        let turbulence = FoamCaseWriter.resolvedTurbulence(s, application: app)
        if turbulence != .laminar && turbulence != .kOmegaSST {
            out.append("Its turbulence model is k-ω SST (or laminar flow); this case uses \(turbulence.rawValue).")
        }
        if s.cellZones.values.contains(where: { $0.kind == .solid }) { out.append("It has no solid zones.") }
        if s.cellZones.values.contains(where: { $0.frameMotion || $0.porous != nil || $0.actuatorDisk != nil }) {
            out.append("It has no rotating, porous or actuator-disk zones.")
        }
        return out
    }

    /// The case for the GPU solver; throws a `GPUFlowError` listing what it cannot do.
    public static func prepare(mesh: Mesh, setup: CaseSetup, initial: FlowState?) throws -> Prepared {
        var s = setup
        s.adopt(mesh: mesh)
        let quick = unsupported(mesh: mesh, setup: s)
        guard quick.isEmpty else { throw GPUFlowError(quick.joined(separator: " ")) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fluidcraft-gpu-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let report = try FoamCaseWriter.write(mesh: mesh, setup: s, to: dir, initial: initial, writeMesh: false)
        var problems: [String] = []
        for (file, what) in [("constant/fvOptions", "porous zones, sources or constraints"), ("constant/MRFProperties", "rotating zones"),
                             ("constant/dynamicMeshDict", "a mesh that changes"), ("constant/g", "gravity")]
        where report.files.contains(where: { $0.hasSuffix(file) }) { problems.append("It has no \(what).") }
        let flow = try flowCase(fromFoam: dir, mesh: mesh, problems: &problems)
        guard problems.isEmpty else { throw GPUFlowError(problems.joined(separator: " ")) }
        let (options, notes) = self.options(fromFoam: dir)
        return Prepared(flow: flow, options: options, notes: notes)
    }

    static func text(_ dir: URL, _ path: String) -> String {
        (try? String(contentsOf: dir.appendingPathComponent(path), encoding: .utf8)) ?? ""
    }

    /// The value of `key value;` in a dictionary text.
    static func entry(_ key: String, in s: String) -> String? {
        guard let r = s.range(of: "(?m)^\\s*" + NSRegularExpression.escapedPattern(for: key) + "\\s+([^;]+);", options: .regularExpression) else { return nil }
        let line = s[r].trimmingCharacters(in: .whitespacesAndNewlines).dropLast()
        return line.dropFirst(key.count).trimmingCharacters(in: .whitespaces)
    }

    /// A FlowCase from an OpenFOAM case folder as FluidCraft writes it: ν, the starting fields of
    /// 0/, fixed-value patches as inlets (with their per-face values), wall patches as walls,
    /// fixed-pressure patches as outlets. `mesh` nil reads the folder's polyMesh, in OpenFOAM's
    /// numbering. Whatever the solver cannot do is added to `problems`.
    public static func flowCase(fromFoam dir: URL, mesh given: Mesh? = nil, laminar: Bool = false, nu override: Double? = nil,
                                problems: inout [String]) throws -> FlowCase {
        let mesh = try given ?? FoamMeshReader.read(url: dir, preserveOrder: true)
        let transport = text(dir, "constant/transportProperties")
        if let model = entry("transportModel", in: transport), model != "Newtonian" { problems.append("Its fluid is Newtonian; this case has \(model).") }
        let nu = override ?? entry("nu", in: transport).flatMap { $0.split(separator: " ").last }.flatMap { Double($0) } ?? 1e-3
        var c = FlowCase(mesh: mesh, nu: nu)
        let Uf = try FoamFieldReader.read(url: dir.appendingPathComponent("0/U")), pf = try FoamFieldReader.read(url: dir.appendingPathComponent("0/p"))
        c.initialVelocity = Uf.internalField?.vectors(count: mesh.nCells)
        c.initialPressure = pf.internalField?.scalars(count: mesh.nCells)
        let turbulenceText = text(dir, "constant/turbulenceProperties")
        var turbulent = false
        if !laminar, entry("simulationType", in: turbulenceText) != "laminar" {
            let model = entry("RASModel", in: turbulenceText) ?? entry("simulationType", in: turbulenceText) ?? "none given"
            if model == "kOmegaSST" { turbulent = true } else { problems.append("Its turbulence model is k-ω SST (or laminar flow); this case uses \(model).") }
        }
        var t = TurbulenceCase()
        let kf = turbulent ? try FoamFieldReader.read(url: dir.appendingPathComponent("0/k")) : nil
        let wf = turbulent ? try FoamFieldReader.read(url: dir.appendingPathComponent("0/omega")) : nil
        let nf = turbulent ? try? FoamFieldReader.read(url: dir.appendingPathComponent("0/nut")) : nil
        if let v = kf?.internalField?.scalars(count: 1)?.first { t.initialK = v }
        if let v = wf?.internalField?.scalars(count: 1)?.first { t.initialOmega = v }
        for z in mesh.boundaryZones {
            let name = Uf.patchTypes[MeshWriters.foamName(z.name)] != nil ? MeshWriters.foamName(z.name) : z.name
            let type = Uf.patchTypes[name] ?? ""
            let isWall = z.kind == .wall
            switch type {
            case "noSlip":
                c.boundaries[z.name] = .wall(velocity: .zero)
            case "fixedValue", "movingWallVelocity":
                if isWall {
                    if case .list? = Uf.patchValues[name] { problems.append("Its moving walls slide at one velocity; \(z.name) has a velocity per face.") }
                    c.boundaries[z.name] = .wall(velocity: Uf.patchValues[name]?.vectors(count: 1)?.first ?? .zero)
                } else {
                    c.boundaries[z.name] = .inlet(velocity: .zero)
                    c.faceVelocity[z.name] = Uf.patchValues[name]?.vectors(count: z.count)
                }
            case "slip", "symmetry", "symmetryPlane", "empty":
                c.boundaries[z.name] = .slip
            case "pressureInletOutletVelocity", "zeroGradient", "inletOutlet":
                if pf.patchTypes[name] == "fixedValue", let p = pf.patchValues[name]?.scalars(count: 1)?.first {
                    c.boundaries[z.name] = .outlet(pressure: p)
                } else {
                    problems.append("Its outlets hold one fixed pressure; \(z.name) has the pressure condition \(pf.patchTypes[name] ?? "none").")
                }
            default:
                problems.append("It has fixed-velocity inlets, fixed-pressure outlets, walls and symmetry planes; \(z.name) has the velocity condition \(type.isEmpty ? "none" : type).")
            }
            guard turbulent else { continue }
            if isWall || type == "noSlip" {
                for (file, field, want) in [(kf, "k", ["kqRWallFunction"]), (wf, "omega", ["omegaWallFunction"]), (nf, "nut", ["nutUSpaldingWallFunction"])] {
                    if let have = file?.patchTypes[name], !want.contains(have) {
                        problems.append("Its wall treatment is Spalding's wall function with the ω wall function (FluidCraft's automatic treatment); \(z.name) has \(have) for \(field).")
                    }
                }
            }
            if let v = kf?.patchValues[name]?.scalars(count: z.count) { t.faceK[z.name] = v }
            if let v = wf?.patchValues[name]?.scalars(count: z.count) { t.faceOmega[z.name] = v }
        }
        if turbulent { c.turbulence = t }
        return c
    }

    /// The solver's settings from the case's fvSolution and fvSchemes: SIMPLE or SIMPLEC, the
    /// relaxation factors, the gradient limiter and the convection scheme of the velocity.
    public static func options(fromFoam dir: URL) -> (FlowOptions, [String]) {
        var o = FlowOptions(), notes: [String] = []
        let solution = text(dir, "system/fvSolution"), schemes = text(dir, "system/fvSchemes")
        if entry("consistent", in: solution) == "yes" { o.consistent = true }
        if let r = solution.range(of: "relaxationFactors") {
            let block = String(solution[r.upperBound...])
            func factor(_ pattern: String) -> Double? {
                guard let m = block.range(of: "(?m)^\\s*" + pattern + "\\s+([0-9.eE+-]+)\\s*;", options: .regularExpression) else { return nil }
                return Double(block[m].trimmingCharacters(in: .whitespacesAndNewlines).dropLast().split(separator: " ").last ?? "")
            }
            if let v = factor("U") { o.alphaU = min(max(v, 0.05), 1) }
            if let v = factor("p") { o.alphaP = min(max(v, 0.05), 1) }
            if let v = factor("\"\\(k\\|omega[^\"]*\\)\"") ?? factor("k") { o.alphaTurbulence = min(max(v, 0.05), 1) }
        }
        // an unrelaxed velocity (factor 1) leaves the Jacobi sweeps nothing to converge with
        if o.alphaU > 0.95 { o.alphaU = 0.95; notes.append("velocity relaxation 0.95 (the case asks for more)") }
        if let g = entry("grad(U)", in: schemes) ?? entry("default", in: schemes) {
            if g.contains("Limited") { o.limitedGradient = true }
            if g.contains("leastSquares") { notes.append("Green–Gauss gradients (the case asks for least squares)") }
        }
        if let d = entry("div(phi,U)", in: schemes) {
            if d.contains("linearUpwind") { o.linearUpwind = true }
            else if d.contains("upwind") { o.linearUpwind = false }
            else { notes.append("linear-upwind convection of the velocity (the case asks for \(d.replacingOccurrences(of: "bounded ", with: "")))") }
        }
        return (o, notes)
    }

    /// The solver's result as a FluidCraft solution (pressure in Pa, mass fluxes, wall shear and
    /// y⁺), so that the Results pages and the report definitions work on it as on OpenFOAM's.
    public static func solution(mesh: Mesh, setup: CaseSetup, flow: FlowCase, geometry: FlowGeometry? = nil, velocity U: [Vec3], pressure p: [Double],
                                fluxes phi: [Double], k: [Double], omega: [Double], eddyViscosity nut: [Double], boundaryViscosity: [Double],
                                iteration: Int) throws -> Solution {
        var s = setup
        s.adopt(mesh: mesh)
        let solution = try Solution(mesh: mesh, setup: s)
        solution.loadInitialFields()
        let n = mesh.nCells, nI = mesh.nInternalFaces
        let zoneDensity = mesh.cellZones.map { z in s.cellZones[z.name].flatMap { s.material(named: $0.material) }?.density ?? 1 }
        let rho = (0..<n).map { zoneDensity[Int(mesh.cellZone[$0])] }
        var e = ExternalSolution(u: U, p: (0..<n).map { p[$0] * rho[$0] })
        e.k = k.count == n ? k : solution.state.k
        e.omega = omega.count == n ? omega : solution.state.omega
        e.epsilon = solution.state.epsilon; e.nuTilda = solution.state.nuTilda
        if nut.count == n { e.muT = (0..<n).map { nut[$0] * rho[$0] } }
        if phi.count == mesh.nFaces {
            e.massFlux = (0..<mesh.nFaces).map { f in
                let o = Int(mesh.owner[f])
                return phi[f] * (f < nI ? 0.5 * (rho[o] + rho[Int(mesh.neighbour[f])]) : rho[o])
            }
        }
        // wall shear (the force per area the fluid puts on the wall) and y⁺ from the cell next to the wall
        var shear = [Vec3](repeating: .zero, count: mesh.nBoundaryFaces), yPlus = [Double](repeating: 0, count: mesh.nBoundaryFaces)
        for z in mesh.boundaryZones {
            guard case .wall(let wallVelocity)? = flow.boundaries[z.name] ?? (z.kind == .wall ? .wall(velocity: .zero) : nil) else { continue }
            for f in z.faceRange {
                let b = f - nI, o = Int(mesh.owner[f]), normal = mesh.faceAreas[f] / mesh.faceAreaMag[f]
                let distance = dot(mesh.faceCentres[f] - mesh.cellCentres[o], normal)
                guard distance > 0, b < boundaryViscosity.count else { continue }
                var slip = U[o] - wallVelocity
                slip -= dot(slip, normal) * normal
                shear[b] = rho[o] * boundaryViscosity[b] / distance * slip
                yPlus[b] = distance * (norm(shear[b]) / rho[o]).squareRoot() / flow.nu
            }
        }
        e.bWallShear = shear; e.bYPlus = yPlus
        // the values the solver held at the boundary faces: fixed velocities at walls and inlets,
        // the fixed pressure at outlets, no flow through slip planes, the cell's value otherwise
        if let G = geometry, G.nBoundary == mesh.nBoundaryFaces {
            let turbulent = G.turbulence != nil && k.count == n && omega.count == n
            var bU = [Vec3](repeating: .zero, count: G.nBoundary), bP = [Double](repeating: 0, count: G.nBoundary)
            var bK = [Double](repeating: 0, count: turbulent ? G.nBoundary : 0), bW = bK
            for b in 0..<G.nBoundary {
                let f = b + nI, o = Int(mesh.owner[f]), type = G.bcType[b]
                bP[b] = (type == 1 ? G.bcP[b] : p[o]) * rho[o]
                if type & 3 == 0 { bU[b] = Vec3(G.bcU[3 * b], G.bcU[3 * b + 1], G.bcU[3 * b + 2]) }
                else if type == 1 { bU[b] = U[o] }
                else { let normal = mesh.faceAreas[f] / mesh.faceAreaMag[f]; bU[b] = U[o] - dot(U[o], normal) * normal }
                if turbulent { bK[b] = type == 0 ? G.bcK[b] : k[o]; bW[b] = type == 0 ? G.bcOmega[b] : omega[o] }
            }
            e.bU = bU; e.bP = bP
            if turbulent { e.bK = bK; e.bOmega = bW }
        }
        e.iteration = iteration
        try solution.load(external: e)
        return solution
    }
}

/// One run of the GPU solver on a FluidCraft case.
public final class GPUFlowJob: @unchecked Sendable {
    public struct Outcome: @unchecked Sendable {
        public var solution: Solution
        public var residuals: ResidualHistory
        public var iterations = 0
        /// Solving, and before it preparing (wall distance, multigrid grouping, compiling the kernels).
        public var seconds = 0.0, setupSeconds = 0.0
        public var device = ""
        public var converged = false, stopped = false
        /// The iteration at which the CPU took the flow over in double precision; nil if it never did.
        public var coupledAt: Int?
        public var cpuSeconds = 0.0
        public var final = FlowResiduals(momentum: .infinity, continuity: .infinity)
        public var turbulent = false
        public var notes: [String] = []
    }

    public let mesh: Mesh
    public let setup: CaseSetup
    public let settings: SolverSettings
    private let lock = NSLock()
    private var cancelled = false

    public init(mesh: Mesh, setup: CaseSetup, settings: SolverSettings) {
        self.mesh = mesh; self.setup = setup; self.settings = settings
    }

    public func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    public var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }

    /// Prepare the case, solve it and return the result as a FluidCraft solution. `progress` gets
    /// the residual history and the iteration at every look at the residuals (every 20 iterations).
    public func run(initial: FlowState?, log: (String) -> Void, progress: @escaping (ResidualHistory, Int) -> Void) throws -> Outcome {
        let t0 = Date()
        let prepared = try GPUFlowBridge.prepare(mesh: mesh, setup: setup, initial: initial)
        for note in prepared.notes { log("GPU solver: \(note).") }
        let solver = try FlowGPU(prepared.flow, options: prepared.options)
        let setupSeconds = Date().timeIntervalSince(t0)
        var history = ResidualHistory()
        let turbulent = prepared.flow.turbulence != nil
        let most = settings.maxIterations > 0 ? settings.maxIterations : max(setup.run.iterations, 1)
        let t1 = Date()
        let report = try solver.solve(tolerance: max(settings.tolerance, 0), maxIterations: most,
                                      precision: settings.doublePrecision ? .hybrid : .gpu32) { step in
            var r = ["continuity": step.residuals.continuity, "momentum": step.residuals.momentum]
            if turbulent { r["k"] = step.residuals.k; r["omega"] = step.residuals.omega }
            if history.iterations.last != step.iteration { history.record(iteration: step.iteration, r) }
            progress(history, step.iteration)
            return !self.isCancelled && step.residuals.worst.isFinite
        }
        guard report.residuals.worst.isFinite else { throw GPUFlowError("The GPU solver diverged after \(report.iterations) iterations (the residuals are no longer finite). OpenFOAM may still solve this case.") }
        let seconds = Date().timeIntervalSince(t1)
        let solution = try GPUFlowBridge.solution(mesh: mesh, setup: setup, flow: prepared.flow, geometry: solver.geometry, velocity: solver.velocity, pressure: solver.pressure,
                                                  fluxes: solver.fluxes, k: solver.turbulentEnergy, omega: solver.specificDissipation,
                                                  eddyViscosity: solver.turbulentViscosity, boundaryViscosity: solver.boundaryViscosity,
                                                  iteration: report.iterations)
        var out = Outcome(solution: solution, residuals: history)
        out.iterations = report.iterations; out.seconds = seconds; out.setupSeconds = setupSeconds
        out.device = solver.device.name; out.converged = report.converged; out.stopped = report.stopped || isCancelled
        out.coupledAt = report.switchedAt; out.cpuSeconds = report.cpuSeconds; out.final = report.residuals
        out.turbulent = turbulent; out.notes = prepared.notes
        return out
    }
}
