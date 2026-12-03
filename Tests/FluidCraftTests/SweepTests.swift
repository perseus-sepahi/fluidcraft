import Testing
import Foundation
@testable import FluidCraftMesh
@testable import FluidCraftSolver
@testable import FluidCraftFoam

@Suite(.serialized) struct SweepTests {
    /// The cavity with the lid's drag force as an OpenFOAM monitor.
    func cavity(_ cells: Int, dir: URL) throws -> (Mesh, CaseSetup) {
        var (mesh, s) = try Benchmarks.cavityCase(re: 100, cells: cells)
        var lid = ReportDefinition(name: "lid force", kind: .dragCoefficient)
        lid.zones = ["y-max"]; lid.direction = [1, 0, 0]
        var bottom = ReportDefinition(name: "bottom force", kind: .dragCoefficient)
        bottom.zones = ["y-min"]; bottom.direction = [1, 0, 0]
        s.reports = [lid, bottom]
        s.openfoam.caseDirectory = dir.path
        s.adopt(mesh: mesh)
        return (mesh, s)
    }

    @Test(.enabled(if: hasOpenFOAM)) func sweepsViscosity() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("fc-sweep-\(UUID().uuidString.prefix(6))")
        defer { for k in 0...2 { try? FileManager.default.removeItem(at: URL(fileURLWithPath: tmp.path + (k == 0 ? "" : "_sweep\(k)"))) } }
        let (mesh, s) = try cavity(24, dir: tmp)
        let nu = try #require(SweepParameter.viscosity.current(in: s))
        let runs = FoamSweep.run(mesh: mesh, setup: s, parameter: .viscosity, values: [nu, 2 * nu], log: { _ in }, isCancelled: { false },
                                 progress: { _ in }, started: { _ in })
        #expect(runs.count == 2 && runs.allSatisfy { $0.failure == nil }, "\(runs.map(\.failure))")
        let a = try #require(runs[0].reports["lid force"]), b = try #require(runs[1].reports["lid force"])
        print(String(format: "sweep: lid force coefficient %.5g at nu, %.5g at 2 nu", a, b))
        #expect(abs(a - b) > 1e-6 * abs(a))
        #expect(FoamSweep.csv(runs, parameter: .viscosity).split(separator: "\n").count == 3)
    }

    @Test(.enabled(if: hasOpenFOAM)) func gridConvergenceFromThreeRuns() throws {
        var dirs: [URL] = []
        defer { dirs.forEach { try? FileManager.default.removeItem(at: $0) } }
        var setup: CaseSetup?, fine: Mesh?
        for n in [36, 24, 16] {
            let d = FileManager.default.temporaryDirectory.appendingPathComponent("fc-gci\(n)-\(UUID().uuidString.prefix(6))")
            let (mesh, s) = try cavity(n, dir: d)
            let out = try FoamSolve(mesh: mesh, setup: s).run(initial: nil, log: { _ in }, progress: { _, _, _, _ in })
            #expect(out.failure == nil)
            dirs.append(d)
            if setup == nil { setup = s; fine = mesh }
        }
        let (cells, rows) = try FoamGridConvergence.compute(cases: dirs, mesh: fine!, setup: setup!)
        #expect(cells == [1296, 576, 256])
        for row in rows {
            if let g = row.result {
                print(String(format: "GCI: %@ %.6g / %.6g / %.6g, order %.2f, extrapolated %.6g, GCI %.2f %%", row.report, g.values[0], g.values[1], g.values[2], g.order, g.extrapolated, 100 * g.gciFine))
            }
        }
        // the bottom wall's shear force is smooth: a fine-mesh uncertainty well under 1 % (on these
        // meshes it converges with a small oscillation, which the result flags)
        let bottom = try #require(rows.first { $0.report == "bottom force" }?.result)
        #expect(abs(bottom.r21 - 1.5) < 1e-9)
        #expect(bottom.gciFine < 0.01)
        let v = bottom.values
        #expect(bottom.oscillatory == ((v[2] - v[1]) * (v[1] - v[0]) < 0))
        // the lid force is singular at the lid's corners: barely converging, and the GCI says so
        let lid = try #require(rows.first { $0.report == "lid force" }?.result)
        #expect(lid.order < 0.5 && lid.gciFine > 0.5)
    }
}
