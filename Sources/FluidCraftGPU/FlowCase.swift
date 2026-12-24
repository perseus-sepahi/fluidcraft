import Foundation
import FluidCraftMesh

/// A boundary condition of the prototype flow solver.
public enum FlowBoundary: Sendable, Equatable {
    /// Fixed velocity (zero for a resting wall), zero-gradient pressure.
    case wall(velocity: Vec3)
    /// Fixed velocity, zero-gradient pressure.
    case inlet(velocity: Vec3)
    /// Fixed (kinematic) pressure, zero-gradient velocity.
    case outlet(pressure: Double)
    /// No flow through and no shear: symmetry planes and the empty planes of 2D slabs.
    case slip

    static func standard(for kind: ZoneKind) -> FlowBoundary {
        switch kind {
        case .velocityInlet, .massFlowInlet: return .inlet(velocity: .zero)
        case .pressureOutlet, .outflow, .pressureInlet, .pressureFarField: return .outlet(pressure: 0)
        case .symmetry, .empty: return .slip
        default: return .wall(velocity: .zero)
        }
    }
}

/// The k-ω SST turbulence model's part of a case (Menter 2003, as in OpenFOAM's kOmegaSST, with
/// Spalding's wall function for the eddy viscosity and OpenFOAM's omegaWallFunction at walls).
public struct TurbulenceCase: Sendable {
    public var initialK = 1e-3, initialOmega = 1.0
    /// Values at inlets, and for flow that comes back in through an outlet, unless given per face.
    public var inletK = 1e-3, inletOmega = 1.0
    /// Per-face values by zone name (in the zone's face order).
    public var faceK: [String: [Double]] = [:], faceOmega: [String: [Double]] = [:]
    public init() {}

    // model constants
    static let alphaK1 = 0.85, alphaK2 = 1.0, alphaOmega1 = 0.5, alphaOmega2 = 0.856
    static let gamma1 = 5.0 / 9.0, gamma2 = 0.44, beta1 = 0.075, beta2 = 0.0828, betaStar = 0.09
    static let a1 = 0.31, b1 = 1.0, c1 = 10.0
    // wall functions
    static let kappa = 0.41, E = 9.8, cmu25 = 0.5477225575051661     // 0.09^(1/4)
}

/// What the prototype solves: steady, incompressible flow on a FluidCraft mesh, laminar or with
/// the k-ω SST model.
public struct FlowCase: Sendable {
    public var mesh: Mesh
    /// Kinematic viscosity, m²/s.
    public var nu: Double
    /// Conditions by boundary zone name; zones not named take the standard condition of their kind.
    public var boundaries: [String: FlowBoundary]
    /// Velocities per face of a zone (in the zone's face order), where they are not uniform.
    public var faceVelocity: [String: [Vec3]] = [:]
    /// Fields to start from; zero if nil.
    public var initialVelocity: [Vec3]?
    public var initialPressure: [Double]?
    /// nil: laminar.
    public var turbulence: TurbulenceCase?

    public init(mesh: Mesh, nu: Double, boundaries: [String: FlowBoundary] = [:]) {
        self.mesh = mesh; self.nu = nu; self.boundaries = boundaries
    }
}

/// Numerical settings shared by the CPU reference and the GPU solver, so that both solve the
/// same discrete equations.
public struct FlowOptions: Sendable, Equatable {
    /// Jacobi sweeps on the momentum equation per iteration.
    public var momentumSweeps = 6
    /// Precondition the pressure solve with a multigrid V-cycle; with Jacobi if false.
    public var multigrid = true
    /// Most conjugate-gradient iterations on the pressure correction per iteration. The GPU always
    /// queues this many (it reads nothing back in between) and leaves a solve alone once it has
    /// met the tolerance.
    public var pressureIterations = 6
    /// The pressure solve stops once its preconditioned residual has fallen by this factor.
    public var pressureTolerance = 0.02
    /// Multigrid: Jacobi sweeps before and after the coarse correction, their weight, and the
    /// factor on the coarse correction (above 1 makes up for the plain grouping of cells).
    public var smoothingSweeps = 2
    public var smoothingWeight = 0.8
    public var coarseCorrection = 1.5
    public var alphaU = 0.7
    public var alphaP = 0.3
    /// SIMPLEC: the consistent pressure-velocity coupling (use alphaU 0.9, alphaP 1).
    public var consistent = false
    /// Second-order (linear-upwind) convection by deferred correction; first-order upwind if false.
    public var linearUpwind = true
    /// Add the non-orthogonal part of the diffusion from the cell gradients (off only to test it).
    public var nonOrthogonalCorrection = true
    /// Limit the velocity gradient in each cell so that it predicts no face value beyond the
    /// neighbouring cells' (OpenFOAM's `cellLimited Gauss linear 1`); needed on irregular meshes.
    public var limitedGradient = false
    /// Turbulence: relaxation of the k and ω equations and Jacobi sweeps on each per iteration.
    public var alphaTurbulence = 0.8
    public var turbulenceSweeps = 16

    public init() {}

    public static var simplec: FlowOptions {
        var o = FlowOptions(); o.consistent = true; o.alphaU = 0.9; o.alphaP = 1; return o
    }
}

/// The mesh and its conditions flattened into the arrays the solvers loop over, in double.
/// Face f has area vector sf (owner to neighbour), g = |Sf|²/(Sf·d) for the face-normal gradient,
/// w = the owner's interpolation weight, dP and dN = face centre minus owner / neighbour centre.
public final class FlowGeometry: @unchecked Sendable {
    public let nCells: Int, nInternal: Int, nFaces: Int
    public var nBoundary: Int { nFaces - nInternal }
    public let owner: [Int32]
    /// Neighbour cell; -1 for boundary faces.
    public let neigh: [Int32]
    public let sf: [Double], g: [Double], w: [Double], dP: [Double], dN: [Double], magSf: [Double]
    public let vol: [Double]
    public let cfOff: [Int32]
    /// Faces of each cell: f if the cell owns the face, ~f if it is the neighbour.
    public let cf: [Int32]
    /// The cell on the other side of each of those faces; -1 at a boundary.
    public let cn: [Int32]
    /// Per boundary face: 0 inlet (fixed velocity), 1 outlet (fixed pressure), 2 slip, 4 wall (fixed
    /// velocity, wall functions with turbulence). `type & 3 == 0` is true of both fixed-velocity kinds.
    public let bcType: [Int32]
    public let bcU: [Double], bcP: [Double]
    /// Turbulence (empty arrays for laminar cases): boundary values of k and ω, the distance of
    /// each cell centre from the nearest wall, of each wall face from its cell's centre, and for
    /// each cell 1 / (the number of its wall faces), 0 if it has none.
    public let bcK: [Double], bcOmega: [Double], wallDistance: [Double], faceWallDistance: [Double], wallWeight: [Double]
    public let turbulence: TurbulenceCase?
    public let initialU: [Double]?, initialP: [Double]?
    /// The cell whose pressure is held when no boundary fixes it; -1 otherwise.
    public let refCell: Int32
    public let nu: Double

    public init(_ c: FlowCase) {
        let m = c.mesh
        nCells = m.nCells; nInternal = m.nInternalFaces; nFaces = m.nFaces; nu = c.nu
        owner = m.owner
        var nb = [Int32](repeating: -1, count: nFaces)
        for f in 0..<nInternal { nb[f] = m.neighbour[f] }
        neigh = nb
        var sf = [Double](repeating: 0, count: 3 * nFaces), dP = sf, dN = sf
        var g = [Double](repeating: 0, count: nFaces), w = [Double](repeating: 1, count: nFaces), mag = g
        for f in 0..<nFaces {
            let s = m.faceAreas[f], xf = m.faceCentres[f], xP = m.cellCentres[Int(m.owner[f])]
            let a = xf - xP
            var d = a
            var b = Vec3.zero
            if f < nInternal {
                let xN = m.cellCentres[Int(m.neighbour[f])]
                b = xf - xN
                d = xN - xP
                let sd = dot(s, d)
                w[f] = sd != 0 ? dot(s, xN - xf) / sd : 0.5
            }
            let sd = dot(s, d)
            g[f] = sd > 0 ? lengthSquared(s) / sd : 0
            mag[f] = norm(s)
            for k in 0..<3 { sf[3 * f + k] = s[k]; dP[3 * f + k] = a[k]; dN[3 * f + k] = b[k] }
        }
        self.sf = sf; self.g = g; self.w = w; self.dP = dP; self.dN = dN; self.magSf = mag
        vol = m.cellVolumes
        cfOff = m.cellFaceOffsets
        var cf = m.cellFaces, cn = [Int32](repeating: -1, count: m.cellFaces.count)
        for cell in 0..<nCells {
            for e in Int(cfOff[cell])..<Int(cfOff[cell + 1]) {
                let f = Int(cf[e])
                if f < nInternal {
                    if Int(m.owner[f]) == cell { cn[e] = m.neighbour[f] } else { cn[e] = m.owner[f]; cf[e] = ~Int32(f) }
                }
            }
        }
        self.cf = cf; self.cn = cn
        let nB = nFaces - nInternal
        var type = [Int32](repeating: 0, count: nB), bu = [Double](repeating: 0, count: 3 * nB), bp = [Double](repeating: 0, count: nB)
        var bk = [Double](repeating: 0, count: c.turbulence == nil ? 0 : nB), bw = bk
        var anyPressure = false
        for z in m.boundaryZones {
            let bc = c.boundaries[z.name] ?? FlowBoundary.standard(for: z.kind)
            let perFace = c.faceVelocity[z.name]
            for (i, f) in z.faceRange.enumerated() {
                let b = f - nInternal
                switch bc {
                case .wall(let v): type[b] = 4; for k in 0..<3 { bu[3 * b + k] = v[k] }
                case .inlet(let v):
                    type[b] = 0
                    let u = perFace.flatMap { i < $0.count ? $0[i] : nil } ?? v
                    for k in 0..<3 { bu[3 * b + k] = u[k] }
                case .outlet(let p): type[b] = 1; bp[b] = p; anyPressure = true
                case .slip: type[b] = 2
                }
                if let t = c.turbulence {
                    bk[b] = t.faceK[z.name].flatMap { i < $0.count ? $0[i] : nil } ?? t.inletK
                    bw[b] = t.faceOmega[z.name].flatMap { i < $0.count ? $0[i] : nil } ?? t.inletOmega
                }
            }
        }
        bcType = type; bcU = bu; bcP = bp; bcK = bk; bcOmega = bw
        refCell = anyPressure ? -1 : 0
        turbulence = c.turbulence
        initialU = c.initialVelocity.map { v in (0..<(3 * m.nCells)).map { v[$0 / 3][$0 % 3] } }
        initialP = c.initialPressure
        if c.turbulence != nil {
            let firstBoundary = m.nInternalFaces
            let walls = (0..<nB).filter { type[$0] == 4 }.map { $0 + firstBoundary }
            wallDistance = FlowGeometry.distanceToFaces(m, walls)
            var fy = [Double](repeating: 0, count: nB), count = [Double](repeating: 0, count: nCells)
            for f in walls {
                let b = f - nInternal
                fy[b] = (dP[3 * f] * sf[3 * f] + dP[3 * f + 1] * sf[3 * f + 1] + dP[3 * f + 2] * sf[3 * f + 2]) / mag[f]
                count[Int(m.owner[f])] += 1
            }
            faceWallDistance = fy
            wallWeight = count.map { $0 > 0 ? 1 / $0 : 0 }
        } else {
            wallDistance = []; faceWallDistance = []; wallWeight = []
        }
    }

    /// The distance from every cell centre to the nearest of the given faces: for each cell the
    /// four faces with the nearest centres are found (all faces are tried, on all cores), and the
    /// distance to those faces themselves, as fans of triangles, is taken.
    static func distanceToFaces(_ m: Mesh, _ faces: [Int]) -> [Double] {
        var out = [Double](repeating: .infinity, count: m.nCells)
        guard !faces.isEmpty else { return out.map { _ in 1e30 } }
        let centres = faces.map { m.faceCentres[$0] }
        let threads = ProcessInfo.processInfo.activeProcessorCount
        out.withUnsafeMutableBufferPointer { buf in
            let res = buf.baseAddress!
            centres.withUnsafeBufferPointer { cs in
                parallelFor(m.nCells, threads) { cells in
                    for c in cells {
                        let x = m.cellCentres[c]
                        var best = (Double.infinity, Double.infinity, Double.infinity, Double.infinity)
                        var who = (-1, -1, -1, -1)
                        for i in 0..<cs.count {
                            let d = lengthSquared(cs[i] - x)
                            if d < best.3 {
                                if d < best.0 { best = (d, best.0, best.1, best.2); who = (i, who.0, who.1, who.2) }
                                else if d < best.1 { best = (best.0, d, best.1, best.2); who = (who.0, i, who.1, who.2) }
                                else if d < best.2 { best = (best.0, best.1, d, best.2); who = (who.0, who.1, i, who.2) }
                                else { best.3 = d; who.3 = i }
                            }
                        }
                        var dmin = Double.infinity
                        for i in [who.0, who.1, who.2, who.3] where i >= 0 {
                            let f = faces[i], fc = m.faceCentres[f]
                            let r = m.faceNodeRange(f)
                            for q in r {
                                let a = m.points[Int(m.faceNodes[q])]
                                let b = m.points[Int(m.faceNodes[q + 1 < r.upperBound ? q + 1 : r.lowerBound])]
                                dmin = min(dmin, norm(x - closestPoint(onTriangle: fc, a, b, to: x)))
                            }
                        }
                        res[c] = dmin
                    }
                }
            }
        }
        return out
    }

    /// The point of triangle abc closest to p (Ericson, Real-Time Collision Detection).
    static func closestPoint(onTriangle a: Vec3, _ b: Vec3, _ c: Vec3, to p: Vec3) -> Vec3 {
        let ab = b - a, ac = c - a, ap = p - a
        let d1 = dot(ab, ap), d2 = dot(ac, ap)
        if d1 <= 0 && d2 <= 0 { return a }
        let bp = p - b, d3 = dot(ab, bp), d4 = dot(ac, bp)
        if d3 >= 0 && d4 <= d3 { return b }
        let vc = d1 * d4 - d3 * d2
        if vc <= 0 && d1 >= 0 && d3 <= 0 { return a + ab * (d1 / (d1 - d3)) }
        let cp = p - c, d5 = dot(ab, cp), d6 = dot(ac, cp)
        if d6 >= 0 && d5 <= d6 { return c }
        let vb = d5 * d2 - d1 * d6
        if vb <= 0 && d2 >= 0 && d6 <= 0 { return a + ac * (d2 / (d2 - d6)) }
        let va = d3 * d6 - d5 * d4
        if va <= 0 && (d4 - d3) >= 0 && (d5 - d6) >= 0 { return b + (c - b) * ((d4 - d3) / ((d4 - d3) + (d5 - d6))) }
        let denom = 1 / (va + vb + vc)
        return a + ab * (vb * denom) + ac * (vc * denom)
    }
}

/// Small structured test meshes built in memory (no mesher needed).
public enum BlockMesh {
    /// A box of nx × ny × nz hexahedra. Boundary zones are named xmin, xmax, ymin, ymax, zmin and
    /// zmax and are walls unless `kinds` says otherwise. `shear` moves every point by shear·y in x,
    /// which makes the mesh non-orthogonal.
    public static func box(nx: Int, ny: Int, nz: Int = 1, size: Vec3 = Vec3(1, 1, 1), shear: Double = 0,
                           kinds: [String: ZoneKind] = [:]) throws -> Mesh {
        var b = MeshBuilder()
        b.nCells = nx * ny * nz
        let px = nx + 1, py = ny + 1
        for k in 0...nz { for j in 0...ny { for i in 0...nx {
            let y = size.y * Double(j) / Double(ny)
            b.points.append(Vec3(size.x * Double(i) / Double(nx) + shear * y, y, size.z * Double(k) / Double(nz)))
        } } }
        func p(_ i: Int, _ j: Int, _ k: Int) -> Int32 { Int32(i + px * (j + py * k)) }
        func c(_ i: Int, _ j: Int, _ k: Int) -> Int32 { Int32(i + nx * (j + ny * k)) }
        var zone: [String: Int32] = [:]
        for name in ["xmin", "xmax", "ymin", "ymax", "zmin", "zmax"] { zone[name] = b.addZone(name, kind: kinds[name] ?? .wall) }
        for k in 0..<nz { for j in 0..<ny { for i in 0...nx {
            let nodes = [p(i, j, k), p(i, j + 1, k), p(i, j + 1, k + 1), p(i, j, k + 1)]
            if i == 0 { b.addFace(nodes, c0: c(0, j, k), c1: -1, zone: zone["xmin"]!) }
            else if i == nx { b.addFace(nodes, c0: c(nx - 1, j, k), c1: -1, zone: zone["xmax"]!) }
            else { b.addFace(nodes, c0: c(i - 1, j, k), c1: c(i, j, k)) }
        } } }
        for k in 0..<nz { for j in 0...ny { for i in 0..<nx {
            let nodes = [p(i, j, k), p(i + 1, j, k), p(i + 1, j, k + 1), p(i, j, k + 1)]
            if j == 0 { b.addFace(nodes, c0: c(i, 0, k), c1: -1, zone: zone["ymin"]!) }
            else if j == ny { b.addFace(nodes, c0: c(i, ny - 1, k), c1: -1, zone: zone["ymax"]!) }
            else { b.addFace(nodes, c0: c(i, j - 1, k), c1: c(i, j, k)) }
        } } }
        for k in 0...nz { for j in 0..<ny { for i in 0..<nx {
            let nodes = [p(i, j, k), p(i + 1, j, k), p(i + 1, j + 1, k), p(i, j + 1, k)]
            if k == 0 { b.addFace(nodes, c0: c(i, j, 0), c1: -1, zone: zone["zmin"]!) }
            else if k == nz { b.addFace(nodes, c0: c(i, j, nz - 1), c1: -1, zone: zone["zmax"]!) }
            else { b.addFace(nodes, c0: c(i, j, k - 1), c1: c(i, j, k)) }
        } } }
        return try b.build()
    }
}
