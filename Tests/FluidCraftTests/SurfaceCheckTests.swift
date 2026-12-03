import Testing
import Foundation
@testable import FluidCraftMesh
@testable import FluidCraftFoam

@Suite struct SurfaceCheckTests {
    /// Unit cube as 12 triangles (outward normals); `dropTop` leaves the +z face open.
    func cubeSTL(dropTop: Bool) -> String {
        let v: [[Double]] = [[0,0,0],[1,0,0],[1,1,0],[0,1,0],[0,0,1],[1,0,1],[1,1,1],[0,1,1]]
        let quads = [[0,3,2,1], [4,5,6,7], [0,1,5,4], [2,3,7,6], [1,2,6,5], [0,4,7,3]]   // -z +z -y +y +x -x
        var s = "solid body\n"
        for (k, q) in quads.enumerated() where !(dropTop && k == 1) {
            for t in [[q[0], q[1], q[2]], [q[0], q[2], q[3]]] {
                s += "facet normal 0 0 0\n outer loop\n"
                for i in t { s += "  vertex \(v[i][0]) \(v[i][1]) \(v[i][2])\n" }
                s += " endloop\nendfacet\n"
            }
        }
        return s + "endsolid body\n"
    }

    func run(_ stl: String) throws -> SurfaceCheck {
        let env = try FoamMeshTools.environment()
        let dir = try FoamMeshTools.scratchCase("surfcheck")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("constant/triSurface"), withIntermediateDirectories: true)
        try stl.write(to: dir.appendingPathComponent("constant/triSurface/body.stl"), atomically: true, encoding: .utf8)
        var out = ""
        _ = FoamProcess(environment: env, caseDirectory: dir, command: "surfaceCheck",
                        arguments: ["-checkSelfIntersection", "constant/triSurface/body.stl"], logURL: nil).run { out += $0 + "\n" }
        return SurfaceCheck.parse(out)
    }

    @Test(.enabled(if: hasOpenFOAM)) func closedCubeIsClean() throws {
        let r = try run(cubeSTL(dropTop: false))
        #expect(r.closed == true)
        #expect(r.selfIntersections == 0)
        #expect(r.problems(internalFlow: true).isEmpty, "\(r)")
    }

    @Test(.enabled(if: hasOpenFOAM)) func openCubeIsReported() throws {
        let r = try run(cubeSTL(dropTop: true))
        #expect(r.closed == false)
        #expect(r.openEdges == 4)
        let p = r.problems(internalFlow: true)
        #expect(p.count == 1 && p[0].contains("4 open edges"), "\(p)")
    }

    @Test func parsesIntersectionsAndFlippedNormals() {
        let text = """
        Surface has 2 illegal triangles.
        Surface is closed. All edges connected to two faces.
        Number of unconnected parts : 1
        Number of zones (connected area with consistent normal) : 3
        Checking self-intersection.
        Surface is self-intersecting at 17 locations.
        """
        let r = SurfaceCheck.parse(text)
        #expect(r.closed == true && r.illegalTriangles == 2 && r.selfIntersections == 17 && r.parts == 1 && r.normalZones == 3)
        #expect(r.problems(internalFlow: false).count == 3)
    }
}
