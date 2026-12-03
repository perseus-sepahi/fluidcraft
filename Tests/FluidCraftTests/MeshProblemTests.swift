import Testing
import Foundation
@testable import FluidCraftMesh
@testable import FluidCraftFoam

/// A structured hex grid built in Swift (no OpenFOAM needed), with optional node positions.
func hexGrid(nx: Int, ny: Int, nz: Int, point: (Int, Int, Int) -> Vec3) throws -> Mesh {
    var b = MeshBuilder()
    b.renumber = false
    func pid(_ i: Int, _ j: Int, _ k: Int) -> Int32 { Int32(i + (nx + 1) * (j + (ny + 1) * k)) }
    func cid(_ i: Int, _ j: Int, _ k: Int) -> Int32 { Int32(i + nx * (j + ny * k)) }
    for k in 0...nz { for j in 0...ny { for i in 0...nx { b.points.append(point(i, j, k)) } } }
    b.nCells = nx * ny * nz
    let walls = b.addZone("walls", kind: .wall)
    // x faces (normal +x), y faces (+y), z faces (+z); boundary faces on the low side are reversed
    for k in 0..<nz { for j in 0..<ny { for i in 0...nx {
        let f = [pid(i, j, k), pid(i, j + 1, k), pid(i, j + 1, k + 1), pid(i, j, k + 1)]
        if i == 0 { b.addFace(f.reversed(), c0: cid(0, j, k), c1: -1, zone: walls) }
        else if i == nx { b.addFace(f, c0: cid(nx - 1, j, k), c1: -1, zone: walls) }
        else { b.addFace(f, c0: cid(i - 1, j, k), c1: cid(i, j, k)) }
    }}}
    for k in 0..<nz { for j in 0...ny { for i in 0..<nx {
        let f = [pid(i, j, k), pid(i, j, k + 1), pid(i + 1, j, k + 1), pid(i + 1, j, k)]
        if j == 0 { b.addFace(f.reversed(), c0: cid(i, 0, k), c1: -1, zone: walls) }
        else if j == ny { b.addFace(f, c0: cid(i, ny - 1, k), c1: -1, zone: walls) }
        else { b.addFace(f, c0: cid(i, j - 1, k), c1: cid(i, j, k)) }
    }}}
    for k in 0...nz { for j in 0..<ny { for i in 0..<nx {
        let f = [pid(i, j, k), pid(i + 1, j, k), pid(i + 1, j + 1, k), pid(i, j + 1, k)]
        if k == 0 { b.addFace(f.reversed(), c0: cid(i, j, 0), c1: -1, zone: walls) }
        else if k == nz { b.addFace(f, c0: cid(i, j, nz - 1), c1: -1, zone: walls) }
        else { b.addFace(f, c0: cid(i, j, k - 1), c1: cid(i, j, k)) }
    }}}
    return try b.build()
}

@Suite struct MeshProblemTests {
    /// 6×6×6 cube with one interior node pushed far off its place and one very thin layer.
    func distortedMesh() throws -> Mesh {
        try hexGrid(nx: 6, ny: 6, nz: 6) { i, j, k in
            var z = Double(k)
            if k == 6 { z = 5.0005 }                        // the top layer is 1/2000 as thick
            var p = Vec3(Double(i), Double(j), z)
            if i == 3 && j == 3 && k == 3 { p = Vec3(3.93, 3.9, 3.88) }   // a badly kinked node
            return p
        }
    }

    @Test func regularGridHasNoProblems() throws {
        let m = try hexGrid(nx: 4, ny: 3, nz: 2) { i, j, k in Vec3(Double(i), Double(j) * 0.5, Double(k) * 2) }
        let p = MeshQuality.problemCells(m)
        #expect(p.isEmpty)
        #expect(p.maxNonOrthogonality < 1e-6 && p.maxSkewness < 1e-6)
        #expect(abs(p.maxAspectRatio - 4) < 1e-9)          // 1 × 0.5 × 2 cells
    }

    @Test func distortedCellsAreFound() throws {
        let m = try distortedMesh()
        let p = MeshQuality.problemCells(m)
        #expect(!p.nonOrthogonal.isEmpty || !p.skewed.isEmpty)
        // the eight cells around the kinked node are the skewed / non-orthogonal ones
        let around = Set((2...3).flatMap { k in (2...3).flatMap { j in (2...3).map { i in Int32(i + 6 * (j + 6 * k)) } } })
        #expect(Set(p.nonOrthogonal + p.skewed).isSubset(of: around), "\(p.nonOrthogonal) \(p.skewed)")
        #expect(p.highAspectRatio.count == 36, "thin top layer: \(p.highAspectRatio.count) cells")
        // the kink folds one cell: checkMesh reports its face pyramids too (see matchesCheckMesh)
        #expect(p.invalid.count == 1 && p.invalid.allSatisfy(around.contains), "\(p.invalid)")
    }

    /// The same mesh through OpenFOAM's checkMesh: maxima and counts agree.
    @Test(.enabled(if: hasOpenFOAM)) func matchesCheckMesh() throws {
        let m = try distortedMesh()
        let p = MeshQuality.problemCells(m)
        let env = try FoamMeshTools.environment()
        let dir = try FoamMeshTools.scratchCase("checkmesh")
        defer { try? FileManager.default.removeItem(at: dir) }
        try MeshWriters.writeFoamPolyMesh(m, caseDir: dir)
        var out = ""
        _ = FoamProcess(environment: env, caseDirectory: dir, command: "checkMesh", arguments: ["-constant"], logURL: nil)
            .run { out += $0 + "\n" }
        func number(after key: String, from anchor: String? = nil) -> Double? {
            let start = anchor.flatMap { out.range(of: $0)?.upperBound } ?? out.startIndex
            guard let r = out.range(of: key, range: start..<out.endIndex) else { return nil }
            let rest = out[r.upperBound...].drop { $0 == " " || $0 == ":" || $0 == "=" }
            return Double(rest.prefix { "0123456789.eE+-".contains($0) })
        }
        let skew = try #require(number(after: "Max skewness"))
        let orth = try #require(number(after: "Mesh non-orthogonality Max"))
        let ar = try #require(number(after: "Max aspect ratio"))
        print(String(format: "checkMesh: skewness %.4g, non-orthogonality %.4g°, aspect ratio %.5g; FluidCraft: %.4g, %.4g°, %.5g",
                     skew, orth, ar, p.maxSkewness, p.maxNonOrthogonality, p.maxAspectRatio))
        #expect(abs(skew - p.maxSkewness) / skew < 1e-3)
        #expect(abs(orth - p.maxNonOrthogonality) < 0.05)
        #expect(abs(ar - p.maxAspectRatio) / ar < 1e-3)
        // counts: high-aspect cells, severely non-orthogonal faces, inverted face pyramids
        #expect(Int(number(after: "number of cells", from: "High aspect ratio cells found") ?? -1) == p.highAspectRatio.count)
        #expect(Int(number(after: "severely non-orthogonal (> 70 degrees) faces") ?? 0) == p.nonOrthogonalFaces)
        #expect(Int(number(after: "Error in face pyramids") ?? 0) == p.invertedPyramids)
    }
}
