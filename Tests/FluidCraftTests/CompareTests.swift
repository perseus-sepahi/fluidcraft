import Testing
import Foundation
@testable import FluidCraftMesh
@testable import FluidCraftSolver
@testable import FluidCraftFoam

@Suite(.serialized) struct CompareTests {
    func cavity(_ cells: Int, _ name: String) throws -> (Solution, CaseSetup, URL) {
        var (mesh, setup) = try Benchmarks.cavityCase(re: 100, cells: cells)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fc-cmp-\(name)-\(UUID().uuidString.prefix(6))")
        setup.openfoam.caseDirectory = dir.path
        setup.adopt(mesh: mesh)
        let out = try FoamSolve(mesh: mesh, setup: setup).run(initial: nil, log: { _ in }, progress: { _, _, _, _ in })
        return (try #require(out.solution), setup, dir)
    }

    @Test(.enabled(if: hasOpenFOAM)) func comparesRuns() throws {
        let (a, setupA, dirA) = try cavity(32, "a")
        let (_, _, dirB) = try cavity(24, "b")
        defer { try? FileManager.default.removeItem(at: dirA); try? FileManager.default.removeItem(at: dirB) }

        // a run against itself: same mesh, no difference
        let selfCmp = try FoamComparison.load(other: dirA, current: a, setup: setupA)
        #expect(selfCmp.sameMesh && selfCmp.matchedCells == selfCmp.totalCells)
        let du = try #require(selfCmp.differences.first { $0.field == "velocity-magnitude" })
        #expect(du.maxAbs < 1e-9)

        // against a coarser mesh: every cell mapped, differences small next to the lid speed (1)
        let c = try FoamComparison.load(other: dirB, current: a, setup: setupA)
        #expect(!c.sameMesh && c.matchedCells == c.totalCells)
        let d = try #require(c.differences.first { $0.field == "velocity-magnitude" })
        print(String(format: "cavity 32 vs 24 cells: |U| max difference %.4f, rms %.4f", d.maxAbs, d.rms))
        #expect(d.rms > 1e-4 && d.rms < 0.05)
        #expect(c.fields[RunComparison.differenceName("velocity-magnitude")]?.count == a.mesh.nCells)
    }

    @Test func replaysMonitorsFromALog() {
        let log = """
        Time = 1

        forceCoeffs cd write:
            Cd       : 1.5
            Cl       : 0.2

        Time = 2

        forceCoeffs cd write:
            Cd       : 1.4
            Cl       : -0.1

        End
        """
        let live = [FoamLiveReport(report: "cd", key: "cd/Cd", direction: nil, scale: 1, offset: 0)]
        let h = FoamComparison.reportHistory(log: log, liveReports: live, transient: true)
        let s = h.series("cd")
        #expect(s.count == 2 && s[0].0 == 1 && s[1].1 == 1.4, "\(s)")
    }
}
