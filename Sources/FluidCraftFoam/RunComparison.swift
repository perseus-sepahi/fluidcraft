import Foundation
import FluidCraftMesh
import FluidCraftSolver

/// Another OpenFOAM run set against the one on screen: its fields on this mesh, the differences,
/// and its monitor histories.
public struct RunComparison: Sendable {
    public var caseDirectory: URL
    public var time: String
    /// Same cells in the same order: values compared cell by cell. Otherwise each of this mesh's
    /// cells takes the value of the other mesh's cell that contains its centre.
    public var sameMesh: Bool
    /// Cells of this mesh with a value from the other run.
    public var matchedCells: Int
    public var totalCells: Int
    /// Display fields: "other run: <field>" and "Δ <field> (this − other)".
    public var fields: [String: [Double]] = [:]
    /// The compared quantities, with the largest difference and the root-mean-square difference.
    public var differences: [(field: String, maxAbs: Double, rms: Double)] = []
    /// The other run's monitors, read from its solver log with this case's report definitions.
    public var reports = ReportHistory()

    public static func otherName(_ f: String) -> String { "other run: \(f)" }
    public static func differenceName(_ f: String) -> String { "Δ \(f) (this − other)" }
}

public enum FoamComparison {
    /// Fields compared when both runs have them.
    static let compared = ["velocity-magnitude", "x-velocity", "y-velocity", "z-velocity", "pressure", "temperature",
                           "turbulent-kinetic-energy", "turbulent-viscosity"]

    public static func load(other dir: URL, current: Solution, setup: CaseSetup) throws -> RunComparison {
        let mesh = current.mesh
        guard FileManager.default.fileExists(atPath: dir.appendingPathComponent("constant/polyMesh/owner").path) else {
            throw SolverError("\(dir.path) is not an OpenFOAM case with a mesh in constant/polyMesh.")
        }
        let otherMesh = try FoamMeshReader.read(url: dir, preserveOrder: true)
        var os = setup
        os.adopt(mesh: otherMesh)
        let loaded = try FoamResults.load(caseDirectory: dir, mesh: otherMesh, setup: os)
        let other = try Solution(mesh: otherMesh, setup: os)
        try other.load(external: loaded.solution)

        // this mesh's cell → the other mesh's cell
        let n = mesh.nCells
        var map = [Int?](repeating: nil, count: n)
        var same = otherMesh.nCells == n
        if same {
            var worst = 0.0
            for c in Swift.stride(from: 0, to: n, by: max(1, n / 2000)) { worst = max(worst, norm(mesh.cellCentres[c] - otherMesh.cellCentres[c])) }
            same = worst < 1e-9 * max(mesh.bounds.diagonal, 1e-300)
        }
        if same { for c in 0..<n { map[c] = c } }
        else {
            let loc = CellLocator(mesh: otherMesh)
            for c in 0..<n { map[c] = loc.locate(mesh.cellCentres[c]) }
        }
        var r = RunComparison(caseDirectory: dir, time: loaded.timeName, sameMesh: same,
                              matchedCells: map.reduce(0) { $0 + ($1 == nil ? 0 : 1) }, totalCells: n)
        let mine = Set(FieldCatalog.available(for: current)), theirs = Set(FieldCatalog.available(for: other))
        for f in compared where mine.contains(f) && theirs.contains(f) {
            guard let a = FieldCatalog.cellValues(f, current), let b = FieldCatalog.cellValues(f, other) else { continue }
            var o = a, d = [Double](repeating: 0, count: n)
            var maxAbs = 0.0, sum = 0.0, count = 0
            for c in 0..<n {
                guard let k = map[c] else { continue }      // outside the other mesh: no difference shown
                o[c] = b[k]; d[c] = a[c] - b[k]
                maxAbs = max(maxAbs, abs(d[c])); sum += d[c] * d[c]; count += 1
            }
            if f == "z-velocity" && maxAbs == 0 && (a.allSatisfy { $0 == 0 }) { continue }
            r.fields[RunComparison.otherName(f)] = o
            r.fields[RunComparison.differenceName(f)] = d
            r.differences.append((f, maxAbs, (sum / Double(max(count, 1))).squareRoot()))
        }
        r.reports = reportHistory(caseDirectory: dir, mesh: mesh, setup: setup)
        return r
    }

    /// The monitors of a run, from its solver log, under this case's report names.
    public static func reportHistory(caseDirectory dir: URL, mesh: Mesh, setup: CaseSetup) -> ReportHistory {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("fluidcraft-compare-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: tmp) }
        guard (try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)) != nil,
              let report = try? FoamCaseWriter.write(mesh: mesh, setup: setup, to: tmp, writeMesh: false, writeFields: false),
              let text = try? String(contentsOf: dir.appendingPathComponent("log.\(report.application.rawValue)"), encoding: .utf8)
        else { return ReportHistory() }
        return reportHistory(log: text, liveReports: report.liveReports, transient: report.application.isTransient)
    }

    /// Replays a solver log the way the runner reads it live: one record per time step.
    public static func reportHistory(log: String, liveReports live: [FoamLiveReport], transient: Bool) -> ReportHistory {
        var h = ReportHistory()
        guard !live.isEmpty else { return h }
        var parser = FoamLogParser()
        var metrics = FoamRunMetrics()
        var time = 0.0, steps = 0, inStep = false
        func flush() {
            guard inStep else { return }
            var rep: [String: Double] = [:]
            for r in live {
                if let d = r.direction { if let v = metrics.functionVectors[r.key] { rep[r.report] = r.scale * dot(v, d) + r.offset } }
                else if let v = metrics.functionValues[r.key] { rep[r.report] = r.scale * v + r.offset }
            }
            if !rep.isEmpty { h.record(x: transient ? time : time.rounded(), rep) }
        }
        for line in log.split(separator: "\n", omittingEmptySubsequences: false) {
            for e in parser.parse(String(line)) {
                if case .time(let t) = e { flush(); time = t; steps += 1; inStep = true }
                _ = metrics.apply(e)
            }
        }
        flush()
        return h
    }
}
