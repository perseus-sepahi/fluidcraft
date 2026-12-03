import Foundation
import FluidCraftMesh
import FluidCraftSolver

/// What a parameter sweep varies.
public enum SweepParameter: Hashable, Sendable, Identifiable {
    /// Speed of one velocity inlet [m/s].
    case inletSpeed(zone: String)
    /// A named expression set to a number (boundary conditions or other expressions that use it follow).
    case expression(name: String)
    /// The fluid's dynamic viscosity [Pa·s] (a Reynolds-number sweep).
    case viscosity

    public var id: String { label }
    public var label: String {
        switch self {
        case .inletSpeed(let z): return "Inlet speed of \(z) (m/s)"
        case .expression(let n): return "Named expression \(n)"
        case .viscosity: return "Fluid viscosity (Pa·s)"
        }
    }

    public static func available(_ s: CaseSetup, mesh: Mesh) -> [SweepParameter] {
        let inlets = mesh.boundaryZones.filter { (s.boundaries[$0.name]?.type ?? $0.kind) == .velocityInlet }.map(\.name)
        return inlets.map { .inletSpeed(zone: $0) } + s.expressions.map { .expression(name: $0.name) } + [.viscosity]
    }

    /// The value in this setup, when it is a plain number.
    public func current(in s: CaseSetup) -> Double? {
        switch self {
        case .inletSpeed(let z): return s.boundaries[z]?.velocityMagnitude.constantValue
        case .expression(let n): return s.expressions.first { $0.name == n }.flatMap { Double($0.definition.trimmingCharacters(in: .whitespaces)) }
        case .viscosity: return FoamCaseWriter.fluidMaterial(s)?.viscosity
        }
    }

    public func apply(_ v: Double, to s: inout CaseSetup) {
        switch self {
        case .inletSpeed(let z):
            var b = s.boundaries[z] ?? BoundarySettings(type: .velocityInlet)
            b.velocityMagnitude = .constant(v)
            s.boundaries[z] = b
        case .expression(let n):
            if let i = s.expressions.firstIndex(where: { $0.name == n }) { s.expressions[i].definition = String(v) }
        case .viscosity:
            if let name = FoamCaseWriter.fluidMaterial(s)?.name, let i = s.materials.firstIndex(where: { $0.name == name }) { s.materials[i].viscosity = v }
        }
    }
}

/// One run of a sweep.
public struct SweepRun: Sendable, Identifiable {
    public var id: Int
    public var value: Double
    public var caseDirectory: URL
    public var reports: [String: Double] = [:]
    public var failure: String?
    public var seconds = 0.0
}

public enum FoamSweep {
    /// The value a monitor settles to: the last value of a steady run, the mean over the last
    /// quarter of a transient one.
    public static func settled(_ h: ReportHistory, transient: Bool) -> [String: Double] {
        var out: [String: Double] = [:]
        for n in h.names {
            let s = h.series(n).map(\.1).filter(\.isFinite)
            guard let last = s.last else { continue }
            if transient {
                let tail = s.suffix(max(1, s.count / 4))
                out[n] = tail.reduce(0, +) / Double(tail.count)
            } else { out[n] = last }
        }
        return out
    }

    /// Run the case once per value, each in its own case folder next to the case's own.
    public static func run(mesh: Mesh, setup: CaseSetup, parameter: SweepParameter, values: [Double],
                           log: @escaping (String) -> Void, isCancelled: @escaping () -> Bool,
                           progress: @escaping (SweepRun) -> Void, started: @escaping (FoamSolve) -> Void) -> [SweepRun] {
        let base = FoamLocations.caseDirectory(for: setup)
        var runs: [SweepRun] = []
        for (k, v) in values.enumerated() {
            if isCancelled() { break }
            var s = setup
            parameter.apply(v, to: &s)
            let dir = base.deletingLastPathComponent().appendingPathComponent("\(base.lastPathComponent)_sweep\(k + 1)")
            s.openfoam.caseDirectory = dir.path
            s.openfoam.continueFromLatestTime = false
            var r = SweepRun(id: k, value: v, caseDirectory: dir)
            log(String(format: "Sweep %d of %d: %@ = %.6g → %@", k + 1, values.count, parameter.label, v, dir.lastPathComponent))
            let t0 = Date()
            do {
                s.adopt(mesh: mesh)
                let initial = try FoamSolve.initialFields(mesh: mesh, setup: s)
                let job = FoamSolve(mesh: mesh, setup: s)
                started(job)
                let out = try job.run(initial: initial, log: { _ in }, progress: { _, _, _, _ in })
                r.failure = out.failure
                let transient = FoamCaseWriter.resolvedApplication(s).isTransient
                r.reports = settled(out.reports, transient: transient)
                if let sol = out.solution {
                    for d in s.reports where r.reports[d.name] == nil { r.reports[d.name] = Reports.evaluate(d, solver: sol) }
                }
            } catch { r.failure = "\(error)" }
            r.seconds = Date().timeIntervalSince(t0)
            if let f = r.failure { log("  failed: \(f)") }
            else { log("  " + r.reports.sorted { $0.key < $1.key }.map { String(format: "%@ = %.6g", $0.key, $0.value) }.joined(separator: ", ")) }
            runs.append(r)
            progress(r)
        }
        return runs
    }

    public static func csv(_ runs: [SweepRun], parameter: SweepParameter) -> String {
        let names = Array(Set(runs.flatMap { $0.reports.keys })).sorted()
        var s = ([parameter.label] + names + ["seconds", "case"]).map { "\"\($0)\"" }.joined(separator: ",") + "\n"
        for r in runs {
            s += ([String(r.value)] + names.map { r.reports[$0].map { String($0) } ?? "" } + [String(format: "%.1f", r.seconds), r.caseDirectory.path]).joined(separator: ",") + "\n"
        }
        return s
    }
}

/// Grid convergence from three finished runs of the same case on refined meshes.
public enum FoamGridConvergence {
    /// Cells of a case's mesh, from the header note of constant/polyMesh/owner.
    public static func cellCount(_ dir: URL) -> Int? {
        guard let h = FileHandle(forReadingAtPath: dir.appendingPathComponent("constant/polyMesh/owner").path) else { return nil }
        defer { try? h.close() }
        let head = String(decoding: h.readData(ofLength: 4096), as: UTF8.self)
        guard let r = head.range(of: "nCells:") else { return nil }
        return Int(head[r.upperBound...].prefix { $0.isNumber })
    }

    public struct Row: Sendable { public var report: String; public var result: GridConvergence?; public var values: [Double] }

    /// Each report's settled value in the three runs, and its GCI.
    public static func compute(cases: [URL], mesh: Mesh, setup: CaseSetup) throws -> (cells: [Int], rows: [Row]) {
        guard cases.count == 3 else { throw SolverError("Choose three runs: fine, medium and coarse.") }
        let cells = try cases.map { u -> Int in
            guard let n = cellCount(u) else { throw SolverError("\(u.path) has no mesh in constant/polyMesh.") }
            return n
        }
        guard Set(cells).count == 3 else { throw SolverError("The three runs need three different meshes (cells: \(cells.map(String.init).joined(separator: ", "))).") }
        let transient = FoamCaseWriter.resolvedApplication(setup).isTransient
        let values = cases.map { FoamSweep.settled(FoamComparison.reportHistory(caseDirectory: $0, mesh: mesh, setup: setup), transient: transient) }
        let names = Array(Set(values.flatMap(\.keys))).sorted()
        guard !names.isEmpty else { throw SolverError("No monitors found in the runs' solver logs: add report definitions (Solution › Report Definitions) and run the three meshes.") }
        let d = mesh.isTwoDimensional ? 2 : 3
        let rows = names.map { n -> Row in
            let v = values.map { $0[n] ?? .nan }
            return Row(report: n, result: v.allSatisfy(\.isFinite) ? GridConvergence.compute(cells: cells, values: v, dimensions: d) : nil, values: v)
        }
        return (cells, rows)
    }
}
