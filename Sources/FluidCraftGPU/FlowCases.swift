import Foundation
import FluidCraftMesh

/// The small cases the prototype is tested and timed on.
public enum FlowCases {
    /// Lid-driven cavity of side 1 with the lid (ymax) moving at 1 in x: n × n cells in 2D
    /// (the z planes are empty), or n³ with resting z walls.
    public static func cavity(n: Int, reynolds: Double, threeD: Bool = false, shear: Double = 0) throws -> FlowCase {
        let mesh = try BlockMesh.box(nx: n, ny: n, nz: threeD ? n : 1, size: Vec3(1, 1, threeD ? 1 : 1 / Double(n)), shear: shear,
                                     kinds: threeD ? [:] : ["zmin": .empty, "zmax": .empty])
        return FlowCase(mesh: mesh, nu: 1 / reynolds, boundaries: ["ymax": .wall(velocity: Vec3(1, 0, 0))])
    }

    /// Plane channel of height 1: uniform inflow of speed 1 at xmin, zero pressure at xmax, walls
    /// at ymin and ymax, 4n·length/4 × n cells. `shear` slants the mesh (and the inlet and outlet).
    public static func channel(n: Int, length: Double = 4, reynolds: Double, shear: Double = 0) throws -> FlowCase {
        let nx = max(2, Int((Double(n) * length / 2).rounded()))
        let mesh = try BlockMesh.box(nx: nx, ny: n, nz: 1, size: Vec3(length, 1, length / Double(nx)), shear: shear,
                                     kinds: ["xmin": .velocityInlet, "xmax": .pressureOutlet, "zmin": .empty, "zmax": .empty])
        return FlowCase(mesh: mesh, nu: 1 / reynolds, boundaries: ["xmin": .inlet(velocity: Vec3(1, 0, 0))])
    }

    /// The same channel in turbulent flow with the k-ω SST model and wall functions: 5 % turbulence
    /// intensity and a length scale of 0.07 heights at the inlet. Long enough (60 heights by
    /// default) for the flow to develop. The Reynolds number is on the mean speed and the height.
    public static func turbulentChannel(n: Int, length: Double = 60, reynolds: Double) throws -> FlowCase {
        var c = try channel(n: n, length: length, reynolds: reynolds)
        var t = TurbulenceCase()
        t.inletK = 1.5 * 0.05 * 0.05
        t.inletOmega = t.inletK.squareRoot() / (TurbulenceCase.cmu25 * 0.07)
        t.initialK = t.inletK; t.initialOmega = t.inletOmega
        c.turbulence = t
        c.initialVelocity = [Vec3](repeating: Vec3(1, 0, 0), count: c.mesh.nCells)
        return c
    }

    /// Dean's correlation for the skin friction of developed turbulent channel flow,
    /// τw / (½ρU²) = 0.073 Re^(−1/4), Re on the mean speed and the full height.
    public static func deanSkinFriction(reynolds: Double) -> Double { 0.073 * pow(reynolds, -0.25) }

    /// u on the vertical centreline of the cavity at Re = 100 (Ghia, Ghia & Shin 1982).
    public static let ghia100: [(y: Double, u: Double)] = [
        (0.9766, 0.84123), (0.9688, 0.78871), (0.9609, 0.73722), (0.9531, 0.68717), (0.8516, 0.23151), (0.7344, 0.00332),
        (0.6172, -0.13641), (0.5, -0.20581), (0.4531, -0.21090), (0.2813, -0.15662), (0.1719, -0.10150), (0.1016, -0.06434),
        (0.0703, -0.04775), (0.0625, -0.04192), (0.0547, -0.03717),
    ]

    /// A cell field along the line x = `x` (at mid z) of a box mesh, as a function of y: in every
    /// row of cells the value is interpolated in x between the two cells around the line, then
    /// the rows are interpolated in y. Rows are told apart by their height, so the mesh may be
    /// slanted in x but not in y.
    public static func profile(_ mesh: Mesh, _ values: [Double], x: Double, atY ys: [Double]) -> [Double] {
        let zMid = (mesh.bounds.min.z + mesh.bounds.max.z) / 2
        var nearestZ = Double.infinity
        for c in 0..<mesh.nCells { nearestZ = min(nearestZ, abs(mesh.cellCentres[c].z - zMid)) }
        let h = (mesh.bounds.max.y - mesh.bounds.min.y) * 1e-6
        var rows: [Int: [(x: Double, y: Double, v: Double)]] = [:]
        for c in 0..<mesh.nCells {
            let p = mesh.cellCentres[c]
            guard abs(p.z - zMid) < nearestZ * 1.01 + 1e-12 else { continue }
            rows[Int((p.y / h).rounded()), default: []].append((p.x, p.y, values[c]))
        }
        let pts: [(Double, Double)] = rows.values.map { row in
            let r = row.sorted { $0.x < $1.x }
            guard let hi = r.firstIndex(where: { $0.x >= x }) else { return (r[0].y, r[r.count - 1].v) }
            if hi == 0 { return (r[0].y, r[0].v) }
            let a = r[hi - 1], b = r[hi]
            return (a.y, a.v + (b.v - a.v) * (x - a.x) / (b.x - a.x))
        }.sorted { $0.0 < $1.0 }
        return ys.map { y in
            guard let hi = pts.firstIndex(where: { $0.0 >= y }) else { return pts.last?.1 ?? 0 }
            if hi == 0 { return pts[0].1 }
            let a = pts[hi - 1], b = pts[hi]
            return a.1 + (b.1 - a.1) * (y - a.0) / (b.0 - a.0)
        }
    }

    /// The largest difference from Ghia's centreline velocities at Re = 100 for a cavity solution.
    public static func ghiaError(_ mesh: Mesh, velocity: [Vec3]) -> Double {
        let u = profile(mesh, velocity.map(\.x), x: 0.5, atY: ghia100.map(\.y))
        return zip(u, ghia100).map { abs($0 - $1.u) }.max() ?? .infinity
    }
}
