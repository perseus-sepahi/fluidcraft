import Foundation

/// What OpenFOAM's surfaceCheck found in a triangulated surface (STL), read from its output.
public struct SurfaceCheck: Sendable, Equatable {
    public var closed: Bool?
    /// Edges with only one face (holes) and with more than two faces (non-manifold).
    public var openEdges = 0
    public var multiplyConnectedEdges = 0
    public var illegalTriangles = 0
    /// Separate pieces of surface.
    public var parts: Int?
    /// Connected areas with consistent normals: more than `parts` means some normals are flipped.
    public var normalZones: Int?
    /// Places where the surface cuts itself; nil when not checked.
    public var selfIntersections: Int?

    public static func parse(_ text: String) -> SurfaceCheck {
        var r = SurfaceCheck()
        func int(after key: String, in line: Substring) -> Int? {
            guard let k = line.range(of: key) else { return nil }
            return Int(line[k.upperBound...].trimmingCharacters(in: .whitespaces).prefix { $0.isNumber })
        }
        for line in text.split(separator: "\n") {
            if line.contains("Surface is closed") { r.closed = true }
            if line.contains("Surface is not closed") { r.closed = false }
            if let n = int(after: "connected to one face :", in: line) { r.openEdges = n }
            if let n = int(after: "connected to >2 faces :", in: line) { r.multiplyConnectedEdges = n }
            if let n = int(after: "Surface has ", in: line), line.contains("illegal triangles") { r.illegalTriangles = n }
            if let n = int(after: "Number of unconnected parts :", in: line) { r.parts = n }
            if let n = int(after: "Number of zones (connected area with consistent normal) :", in: line) { r.normalZones = n }
            if line.contains("Surface is not self-intersecting") { r.selfIntersections = 0 }
            if let n = int(after: "Surface is self-intersecting at ", in: line) { r.selfIntersections = n }
        }
        return r
    }

    /// Problems worth fixing before meshing. An internal flow needs a closed surface to tell
    /// inside from outside; an external body with holes still meshes, but the holes leak.
    public func problems(internalFlow: Bool) -> [String] {
        var p: [String] = []
        if closed == false {
            p.append("the surface is not closed: \(openEdges) open edge\(openEdges == 1 ? "" : "s") and \(multiplyConnectedEdges) edge\(multiplyConnectedEdges == 1 ? "" : "s") shared by more than two triangles"
                     + (internalFlow ? " (an internal flow needs a watertight surface)" : ""))
        }
        if illegalTriangles > 0 { p.append("\(illegalTriangles) illegal (degenerate or duplicate) triangle\(illegalTriangles == 1 ? "" : "s")") }
        if let s = selfIntersections, s > 0 { p.append("the surface cuts itself at \(s) place\(s == 1 ? "" : "s")") }
        if let z = normalZones, let n = parts, z > n { p.append("\(z - n) area\(z - n == 1 ? " has" : "s have") normals pointing the other way") }
        return p
    }

    public func summary(internalFlow: Bool) -> String {
        let p = problems(internalFlow: internalFlow)
        if p.isEmpty { return "Surface check: closed, no illegal triangles\(selfIntersections == 0 ? ", not self-intersecting" : "")." }
        return "Surface check found problems: " + p.joined(separator: "; ") + ". Repair the CAD export (or the STL) if snappyHexMesh fails or leaks; log.surfaceCheck has the details."
    }
}
