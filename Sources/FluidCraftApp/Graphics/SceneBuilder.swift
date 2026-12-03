import Foundation
import simd
import FluidCraftMesh
import FluidCraftSolver
import FluidCraftPost

/// GPU-ready geometry for the graphics window.
struct SceneContent {
    var surfaces: [SurfaceMesh] = []
    /// Surfaces drawn in a flat colour (mesh display, outline context).
    var flatSurfaces: [SurfaceMesh] = []
    /// Cells drawn in red over everything else (mesh problems).
    var highlightSurfaces: [SurfaceMesh] = []
    /// Wireframes drawn on top in an accent colour (refinement and setFields boxes).
    var overlayLines: [LineSet] = []
    var lines: [LineSet] = []
    var showEdges = false
    var colorField: String? = nil
    var range: ClosedRange<Float> = 0...1
    var colormap: Colormap = .rainbow
    var bands = 0
    var bounds = BoundingBox(min: .zero, max: Vec3(1, 1, 1))
    var twoDimensionalAxis: Int? = nil
    var version = UUID()
    var title = ""
}

enum SceneBuilder {
    /// The faces of `cells` (2D slabs: their face on the visible side), for highlighting.
    static func cellsSurface(_ mesh: Mesh, cells: [Int32], name: String) -> SurfaceMesh {
        let b = SurfaceBuilder(mesh: mesh)
        var faces: [Int] = []
        if mesh.isTwoDimensional {
            let visible = Set(b.twoDimensionalFaces())
            for c in cells { for k in mesh.cellFaceRange(Int(c)) where visible.contains(Int(mesh.cellFaces[k])) { faces.append(Int(mesh.cellFaces[k])) } }
        } else {
            var seen = Set<Int>()
            for c in cells { for k in mesh.cellFaceRange(Int(c)) where seen.insert(Int(mesh.cellFaces[k])).inserted { faces.append(Int(mesh.cellFaces[k])) } }
        }
        return b.zoneSurface(faces: faces, name: name, nodeValues: nil)
    }

    static func lines(_ shape: OverlayShape) -> LineSet {
        switch shape {
        case .box(let a, let b): return boxLines(min: a, max: b, name: "box")
        case .sphere(let c, let r):
            var l = LineSet(name: "sphere")
            for axis in 0..<3 { circle(&l, centre: c, axis: axis == 0 ? [1, 0, 0] : axis == 1 ? [0, 1, 0] : [0, 0, 1], radius: r) }
            return l
        case .cylinder(let a, let b, let r):
            var l = LineSet(name: "cylinder")
            guard a.count == 3, b.count == 3 else { return l }
            let d = [b[0] - a[0], b[1] - a[1], b[2] - a[2]]
            circle(&l, centre: a, axis: d, radius: r)
            circle(&l, centre: b, axis: d, radius: r)
            // four lines along the axis
            let (u, v) = perpendicular(d)
            for (cu, cv) in [(1.0, 0.0), (-1.0, 0.0), (0.0, 1.0), (0.0, -1.0)] {
                let o = (0..<3).map { r * (cu * u[$0] + cv * v[$0]) }
                let i = UInt32(l.positions.count)
                l.positions += [SIMD3<Float>(Float(a[0] + o[0]), Float(a[1] + o[1]), Float(a[2] + o[2])),
                                SIMD3<Float>(Float(b[0] + o[0]), Float(b[1] + o[1]), Float(b[2] + o[2]))]
                l.values += [0, 0]
                l.segments += [i, i + 1]
            }
            return l
        }
    }

    static func perpendicular(_ d: [Double]) -> ([Double], [Double]) {
        let n = max((d[0] * d[0] + d[1] * d[1] + d[2] * d[2]).squareRoot(), 1e-300)
        let w = d.map { $0 / n }
        let h: [Double] = abs(w[0]) < 0.9 ? [1, 0, 0] : [0, 1, 0]
        var u = [w[1] * h[2] - w[2] * h[1], w[2] * h[0] - w[0] * h[2], w[0] * h[1] - w[1] * h[0]]
        let un = max((u[0] * u[0] + u[1] * u[1] + u[2] * u[2]).squareRoot(), 1e-300)
        u = u.map { $0 / un }
        let v = [w[1] * u[2] - w[2] * u[1], w[2] * u[0] - w[0] * u[2], w[0] * u[1] - w[1] * u[0]]
        return (u, v)
    }

    static func circle(_ l: inout LineSet, centre c: [Double], axis: [Double], radius r: Double, segments n: Int = 48) {
        guard c.count == 3 else { return }
        let (u, v) = perpendicular(axis)
        let base = UInt32(l.positions.count)
        for k in 0..<n {
            let t = 2 * Double.pi * Double(k) / Double(n)
            let p = (0..<3).map { c[$0] + r * (cos(t) * u[$0] + sin(t) * v[$0]) }
            l.positions.append(SIMD3<Float>(Float(p[0]), Float(p[1]), Float(p[2])))
            l.values.append(0)
            l.segments += [base + UInt32(k), base + UInt32((k + 1) % n)]
        }
    }

    /// Edges of an axis-aligned box as a line set.
    static func boxLines(min a: [Double], max b: [Double], name: String) -> LineSet {
        var l = LineSet(name: name)
        guard a.count == 3, b.count == 3 else { return l }
        for k in 0..<8 {
            l.positions.append(SIMD3<Float>(Float(k & 1 == 0 ? a[0] : b[0]), Float(k & 2 == 0 ? a[1] : b[1]), Float(k & 4 == 0 ? a[2] : b[2])))
            l.values.append(0)
        }
        for (i, j) in [(0, 1), (2, 3), (4, 5), (6, 7), (0, 2), (1, 3), (4, 6), (5, 7), (0, 4), (1, 5), (2, 6), (3, 7)] {
            l.segments += [UInt32(i), UInt32(j)]
        }
        return l
    }

    static func meshScene(mesh: Mesh, settings: DisplaySettings) -> SceneContent {
        var sc = SceneContent()
        let zones = settings.surfaces.filter { s in mesh.boundaryZones.contains { $0.name == s } }
        var s = PostProcessor.meshSurface(mesh, zones: zones)
        s.name = "mesh"
        sc.flatSurfaces = [s]
        sc.showEdges = true
        sc.bounds = mesh.bounds
        sc.twoDimensionalAxis = mesh.twoDimensionalAxis
        sc.title = "Mesh — \(mesh.nCells) cells"
        return sc
    }

    static func definition(_ name: String, mesh: Mesh, named: [NamedSurface]) -> SurfaceDefinition {
        if name == "2D domain" { return .twoDimensionalDomain }
        if let s = named.first(where: { $0.name == name }) { return s.definition }
        return .zone(name)
    }

    /// Default surfaces when the user selected none: the 2D domain, or all non-empty walls for 3D.
    static func defaultSurfaces(_ mesh: Mesh) -> [SurfaceDefinition] {
        if mesh.isTwoDimensional { return [.twoDimensionalDomain] }
        return mesh.boundaryZones.filter { $0.kind == .wall }.map { .zone($0.name) }
    }

    static func build(post: PostProcessor, mesh: Mesh, settings: DisplaySettings, named: [NamedSurface]) -> SceneContent {
        var sc = SceneContent()
        sc.bounds = mesh.bounds
        sc.twoDimensionalAxis = mesh.twoDimensionalAxis
        sc.colormap = settings.colormap
        sc.bands = settings.bands
        sc.showEdges = settings.showEdges
        let defs = settings.surfaces.isEmpty ? defaultSurfaces(mesh) : settings.surfaces.map { definition($0, mesh: mesh, named: named) }
        switch settings.mode {
        case .mesh:
            return meshScene(mesh: mesh, settings: settings)
        case .contours:
            sc.colorField = settings.field
            sc.surfaces = defs.map { post.surface($0, field: settings.field) }.filter { !$0.isEmpty }
            sc.title = "Contours of \(settings.field)"
        case .vectors:
            sc.colorField = "velocity-magnitude"
            sc.lines = defs.map { post.vectors(on: $0, colorField: settings.field, scale: settings.vectorScale, skip: settings.vectorSkip) }
            sc.title = "Velocity vectors coloured by \(settings.field)"
            sc.colorField = settings.field
        case .pathlines:
            let seedZone = settings.pathlineSeeds.isEmpty ? (mesh.boundaryZones.first { $0.kind == .velocityInlet }?.name ?? mesh.boundaryZones.first?.name ?? "") : settings.pathlineSeeds
            let seeds = post.seeds(fromZone: seedZone, count: settings.pathlineCount)
            sc.lines = [post.pathlines(seeds: seeds, colorField: settings.field, maxSteps: settings.pathlineSteps)]
            sc.colorField = settings.field
            sc.title = "Pathlines from \(seedZone) coloured by \(settings.field)"
        }
        // context outline: walls drawn flat & translucent edges
        if settings.showOutline && (settings.mode != .contours || !mesh.isTwoDimensional) {
            // 3D: all boundaries (drawn as feature edges); 2D: the domain (drawn as a translucent backdrop)
            var outline = mesh.isTwoDimensional ? PostProcessor.meshSurface(mesh, zones: [])
                : PostProcessor.meshSurface(mesh, zones: mesh.boundaryZones.filter { $0.kind != .empty }.map(\.name))
            outline.name = "outline"
            if !outline.isEmpty { sc.flatSurfaces = [outline] }
        }
        // range
        var lo = Float.infinity, hi = -Float.infinity
        for s in sc.surfaces { if let r = s.valueRange { lo = min(lo, r.lowerBound); hi = max(hi, r.upperBound) } }
        for l in sc.lines { if let r = l.valueRange { lo = min(lo, r.lowerBound); hi = max(hi, r.upperBound) } }
        if settings.autoRange {
            if lo.isFinite && hi.isFinite { sc.range = lo...max(hi, lo + max(abs(lo), 1) * 1e-6) }
        } else {
            sc.range = Float(settings.minValue)...Float(max(settings.maxValue, settings.minValue + 1e-12))
        }
        return sc
    }
}
