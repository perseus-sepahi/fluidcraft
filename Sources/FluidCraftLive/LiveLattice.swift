import Foundation
import FluidCraftMesh
import FluidCraftSolver

/// A uniform lattice filled from a FluidCraft case: which nodes are fluid, which carry a boundary
/// condition (and its velocity), plus the unit conversion between the case and the lattice.
///
/// Nodes inside the mesh are fluid. A node outside it that touches a fluid node takes the
/// condition of the nearest boundary face: wall (still, moving or rotating), inlet or far field
/// (velocity), outlet or pressure inlet (fixed pressure), symmetry or slip wall (free slip).
/// Solid cell zones become walls. A ring of ghost nodes surrounds the mesh's bounding box, so
/// every fluid node has all its lattice neighbours.
public struct LiveLattice: Sendable {
    public enum Node: UInt8, Sendable { case fluid = 0, wall = 1, inlet = 2, outlet = 3, slip = 4, solid = 5 }

    /// 2 (D2Q9, for 2D cases) or 3 (D3Q19).
    public let dimensions: Int
    public let nx: Int, ny: Int, nz: Int
    /// World position of node (0, 0, 0).
    public let origin: Vec3
    /// Node spacing [m].
    public let dx: Double
    /// World axis of lattice x, y and z (a 2D case's lattice z is the axis it is thin along).
    public let axes: [Int]
    public var flags: [UInt8]
    /// Boundary velocity of inlet and wall nodes, lattice units, in lattice axes (w unused).
    public var velocity: [SIMD4<Float>]
    /// Lattice axis normal to a slip node's boundary.
    public var normalAxis: [UInt8]
    /// Extra relaxation time per node: an absorbing layer in front of outlets, so vortices
    /// fade before they reach the boundary instead of reflecting or drawing flow back in.
    public var sponge: [Float]

    /// Speed that the lattice speed `latticeSpeed` stands for [m/s].
    public let referenceSpeed: Double
    public let latticeSpeed: Double
    /// Fluid properties of the case.
    public let density: Double
    public let kinematicViscosity: Double
    public let referenceLength: Double
    /// How much the viscosity is raised so the lattice stays stable (1 = the case's own).
    public let viscosityFactor: Double
    /// Lattice relaxation time of the (possibly raised) molecular viscosity.
    public let tau: Double
    /// Initial fluid velocity, lattice units, in lattice axes.
    public let initialVelocity: SIMD3<Float>
    public var notes: [String]

    public var count: Int { nx * ny * nz }
    /// Seconds of flow per lattice step.
    public var timeStep: Double { latticeSpeed * dx / referenceSpeed }
    /// m/s per lattice velocity unit.
    public var velocityScale: Double { referenceSpeed / latticeSpeed }
    /// Pa per lattice pressure unit ((rho - 1)/3).
    public var pressureScale: Double { density * velocityScale * velocityScale }
    public var caseReynolds: Double { referenceSpeed * referenceLength / max(kinematicViscosity, 1e-300) }
    public var previewReynolds: Double { caseReynolds / viscosityFactor }
    public var fluidNodes: Int { flags.reduce(0) { $0 + ($1 == Node.fluid.rawValue ? 1 : 0) } }

    public func index(_ x: Int, _ y: Int, _ z: Int) -> Int { x + nx * (y + ny * z) }

    /// World position of a node.
    public func position(_ x: Int, _ y: Int, _ z: Int) -> Vec3 {
        var p = origin
        p[axes[0]] += Double(x) * dx
        p[axes[1]] += Double(y) * dx
        if dimensions == 3 { p[axes[2]] += Double(z) * dx }
        return p
    }

    /// A lattice set up by hand (tests, simple shapes). Velocities are lattice units.
    public init(dimensions: Int, nx: Int, ny: Int, nz: Int, dx: Double = 1, flags: [UInt8], velocity: [SIMD4<Float>],
                normalAxis: [UInt8]? = nil, tau: Double, latticeSpeed: Double = 0.1, initialVelocity: SIMD3<Float> = .zero) {
        self.dimensions = dimensions; self.nx = nx; self.ny = ny; self.nz = nz
        self.origin = .zero; self.dx = dx; self.axes = [0, 1, 2]
        self.flags = flags; self.velocity = velocity
        self.normalAxis = normalAxis ?? [UInt8](repeating: 0, count: flags.count)
        self.sponge = [Float](repeating: 0, count: flags.count)
        self.referenceSpeed = latticeSpeed; self.latticeSpeed = latticeSpeed
        self.density = 1; self.kinematicViscosity = (tau - 0.5) / 3; self.referenceLength = 1
        self.viscosityFactor = 1; self.tau = tau; self.initialVelocity = initialVelocity; self.notes = []
    }

    public enum Resolution: String, CaseIterable, Sendable, Identifiable {
        case coarse = "Coarse", medium = "Medium", fine = "Fine"
        public var id: String { rawValue }
        /// Nodes along the longest side.
        public func nodes(dimensions: Int) -> Int {
            switch self {
            case .coarse: return dimensions == 2 ? 240 : 96
            case .medium: return dimensions == 2 ? 480 : 160
            case .fine: return dimensions == 2 ? 960 : 240
            }
        }
    }

    /// Highest cell Reynolds number (lattice speed × one spacing / viscosity) the preview runs at.
    /// At 50 the mixing tee showed node-to-node wiggles 23× larger than at 20 (the lattice then
    /// behaves like central differencing at high cell Reynolds number); at 20 it is smooth.
    public static let maxCellReynolds = 20.0

    /// Largest lattice built (two copies of 19 floats per node: ~150 bytes each in 3D).
    public static let maxNodes = 3_000_000

    public struct BuildError: Error, CustomStringConvertible { public var description: String }

    /// Fill a lattice from the case. `extraViscosity` multiplies the viscosity further (the app
    /// uses it to recover from a lattice that became unstable).
    public static func build(mesh: Mesh, setup: CaseSetup, resolution: Resolution = .medium,
                             extraViscosity: Double = 1) throws -> LiveLattice {
        let sol = try Solution(mesh: mesh, setup: setup)
        let bc = sol.bc
        let nI = mesh.nInternalFaces
        var notes: [String] = []

        // lattice axes: the in-plane axes of a 2D case, then the thin axis
        let dims = mesh.isTwoDimensional ? 2 : 3
        let axes: [Int]
        if let a = mesh.twoDimensionalAxis { axes = [0, 1, 2].filter { $0 != a } + [a] } else { axes = [0, 1, 2] }
        let b = mesh.bounds
        let size = b.size
        let lengths = axes.prefix(dims).map { size[$0] }
        var n = resolution.nodes(dimensions: dims)
        var dx = (lengths.max() ?? 1) / Double(n)
        func counts(_ dx: Double) -> [Int] { lengths.map { max(2, Int(($0 / dx).rounded(.up))) + 2 } }
        var c = counts(dx)
        while c.reduce(1, *) > maxNodes && n > 16 {
            n = Int(Double(n) * 0.9); dx = (lengths.max() ?? 1) / Double(n); c = counts(dx)
        }
        if n < resolution.nodes(dimensions: dims) { notes.append("Resolution reduced to fit memory (\(c.map(String.init).joined(separator: "×")) nodes).") }
        let nx = c[0], ny = c[1], nz = dims == 3 ? c[2] : 1
        // node 1 sits half a spacing inside the bounding box; node 0 is a ghost outside it
        var origin = b.min
        for k in 0..<dims {
            let a = axes[k]
            origin[a] = b.min[a] + 0.5 * (lengths[k] - Double(c[k] - 2) * dx) - 0.5 * dx
        }
        if dims == 2 { origin[axes[2]] = 0.5 * (b.min[axes[2]] + b.max[axes[2]]) }
        let N = nx * ny * nz

        // 1. fluid nodes: inside a fluid cell of the mesh
        let locator = CellLocator(mesh: mesh)
        let solidZone = mesh.cellZones.map { $0.kind == .solid }
        var flags = [UInt8](repeating: Node.solid.rawValue, count: N)
        var insideSolid = [Bool](repeating: false, count: N)
        let rows = ny * nz
        flags.withUnsafeMutableBufferPointer { fp in insideSolid.withUnsafeMutableBufferPointer { sp in
            let fbase = fp.baseAddress!, sbase = sp.baseAddress!
            DispatchQueue.concurrentPerform(iterations: rows) { r in
                let y = r % ny, z = r / ny
                var hint: Int? = nil
                for x in 0..<nx {
                    var p = origin
                    p[axes[0]] += Double(x) * dx; p[axes[1]] += Double(y) * dx
                    if dims == 3 { p[axes[2]] += Double(z) * dx }
                    let cell = hint.map { locator.walk(from: $0, to: p) } ?? locator.locate(p)
                    guard let cell else { continue }
                    if locator.inside(cell, p, tolerance: 1e-9) {
                        hint = cell
                        let i = x + nx * (y + ny * z)
                        if solidZone[Int(mesh.cellZone[cell])] { sbase[i] = true } else { fbase[i] = Node.fluid.rawValue }
                    } else {
                        hint = nil
                    }
                }
            }
        }}
        let nFluid = flags.reduce(0) { $0 + ($1 == 0 ? 1 : 0) }
        guard nFluid > 0 else { throw BuildError(description: "No lattice node fell inside the mesh's fluid region.") }

        // 2. boundary nodes: non-fluid nodes next to a fluid node take the nearest boundary face's condition
        let faces = (nI..<mesh.nFaces).filter { f in
            let k = bc.kind[f - nI]
            return k != .empty
        }
        guard !faces.isEmpty else { throw BuildError(description: "The mesh has no boundary faces to take conditions from.") }
        let cellSize = max(dx * 2, 1e-12)
        var grid: [SIMD3<Int32>: [Int32]] = [:]
        func key(_ p: Vec3) -> SIMD3<Int32> {
            SIMD3(Int32(floor((p.x - b.min.x) / cellSize)), Int32(floor((p.y - b.min.y) / cellSize)), Int32(floor((p.z - b.min.z) / cellSize)))
        }
        for f in faces { grid[key(mesh.faceCentres[f]), default: []].append(Int32(f)) }
        func nearestFace(_ p: Vec3) -> Int {
            let k0 = key(p)
            var best = -1, bd = Double.infinity, r: Int32 = 0
            while r < 4096 {
                for i in -r...r { for j in -r...r { for k in -r...r where max(abs(i), abs(j), abs(k)) == r {
                    if let list = grid[k0 &+ SIMD3(i, j, k)] {
                        for f in list {
                            let d = lengthSquared(mesh.faceCentres[Int(f)] - p)
                            if d < bd { bd = d; best = Int(f) }
                        }
                    }
                }}}
                // a face in ring r is at least (r - 1) cells away; stop once nothing nearer can exist
                if best >= 0 && Double(r - 1) * cellSize > sqrt(bd) { break }
                r += 1
                if best >= 0 && r > 6 { break }
            }
            return best
        }
        let offsets: [(Int, Int, Int)] = dims == 2
            ? [(-1, -1, 0), (0, -1, 0), (1, -1, 0), (-1, 0, 0), (1, 0, 0), (-1, 1, 0), (0, 1, 0), (1, 1, 0)]
            : (-1...1).flatMap { i in (-1...1).flatMap { j in (-1...1).map { k in (i, j, k) } } }.filter { $0 != (0, 0, 0) }
        var velocity = [SIMD4<Float>](repeating: .zero, count: N)
        var normalAxis = [UInt8](repeating: 0, count: N)
        var boundaryNodes: [Int] = []
        for z in 0..<nz { for y in 0..<ny { for x in 0..<nx {
            let i = x + nx * (y + ny * z)
            guard flags[i] != Node.fluid.rawValue else { continue }
            var touches = false
            for (a, bb, cc) in offsets {
                let X = x + a, Y = y + bb, Z = z + cc
                guard X >= 0, Y >= 0, Z >= 0, X < nx, Y < ny, Z < nz else { continue }
                if flags[X + nx * (Y + ny * Z)] == Node.fluid.rawValue { touches = true; break }
            }
            if touches { boundaryNodes.append(i) }
        }}}

        // reference speed: the fastest inlet, far field or moving wall
        var uRef = 0.0, inletSum = Vec3.zero, inletArea = 0.0
        for f in faces {
            let bf = f - nI
            switch bc.kind[bf] {
            case .velocityInlet, .farField:
                uRef = max(uRef, norm(bc.uSpec[bf]))
                inletSum += mesh.faceAreaMag[f] * bc.uSpec[bf]; inletArea += mesh.faceAreaMag[f]
            case .wall:
                uRef = max(uRef, norm(bc.uSpec[bf]))
            default: break
            }
        }
        if uRef <= 0 {
            uRef = 1
            notes.append("The case has no inlet velocity, far field or moving wall, so the preview shows the fluid at rest.")
        }
        // lattice speed of the fastest boundary: low enough that flow speeding up 3× through a
        // gap stays near Mach 0.3 in lattice terms (the lattice is only accurate well below 1)
        let uLattice = dims == 2 ? 0.07 : 0.05
        let scale = uRef / uLattice
        func toLattice(_ v: Vec3) -> SIMD4<Float> {
            SIMD4(Float(v[axes[0]] / scale), Float(v[axes[1]] / scale), dims == 3 ? Float(v[axes[2]] / scale) : 0, 0)
        }

        guard let fluidMaterial = sol.zoneMaterial.first(where: { $0.kind == .fluid }) ?? setup.materials.first(where: { $0.kind == .fluid }) else {
            throw BuildError(description: "The case has no fluid material.")
        }
        if sol.zoneMaterial.contains(where: { $0.kind == .fluid && $0.densityMethod != .constant }) {
            notes.append("Density is taken as constant (\(String(format: "%.4g", fluidMaterial.density)) kg/m³); the preview has no compressibility or buoyancy.")
        }
        if setup.models.energy { notes.append("The preview shows the flow only, not temperature.") }

        func nodePosition(_ i: Int) -> Vec3 {
            let x = i % nx, y = (i / nx) % ny, z = i / (nx * ny)
            var p = origin
            p[axes[0]] += Double(x) * dx; p[axes[1]] += Double(y) * dx
            if dims == 3 { p[axes[2]] += Double(z) * dx }
            return p
        }
        var counts = [Int](repeating: 0, count: 6)
        for i in boundaryNodes {
            if insideSolid[i] {
                flags[i] = Node.wall.rawValue; counts[1] += 1
                continue
            }
            let f = nearestFace(nodePosition(i))
            guard f >= 0 else { flags[i] = Node.wall.rawValue; continue }
            let bf = f - nI
            switch bc.kind[bf] {
            case .wall:
                flags[i] = Node.wall.rawValue; velocity[i] = toLattice(bc.uSpec[bf])
            case .velocityInlet, .farField:
                flags[i] = Node.inlet.rawValue; velocity[i] = toLattice(bc.uSpec[bf])
            case .pressureInlet, .pressureOutlet, .outflow:
                flags[i] = Node.outlet.rawValue
                // outward normal, so the outlet can refuse to draw flow back in
                let nrm = normalized(mesh.faceAreas[f])
                velocity[i] = SIMD4(Float(nrm[axes[0]]), Float(nrm[axes[1]]), dims == 3 ? Float(nrm[axes[2]]) : 0, 0)
            case .symmetry, .slipWall:
                flags[i] = Node.slip.rawValue
                let nrm = mesh.faceAreas[f]
                var bestAxis = 0, bestValue = -1.0
                for k in 0..<dims where abs(nrm[axes[k]]) > bestValue { bestValue = abs(nrm[axes[k]]); bestAxis = k }
                normalAxis[i] = UInt8(bestAxis)
            case .empty:
                flags[i] = Node.wall.rawValue
            }
            counts[Int(flags[i])] += 1
        }
        if setup.cellZones.values.contains(where: { $0.porous != nil }) {
            notes.append("Porous zones are shown as open fluid.")
        }

        // viscosity: the case's, raised only as far as the lattice needs to stay stable
        let nu = fluidMaterial.viscosity / max(fluidMaterial.density, 1e-300)
        let dt = uLattice * dx / uRef
        let nuLattice = nu * dt / (dx * dx)
        // the lattice is stable and free of node-to-node wiggles only up to a cell Reynolds
        // number of about `maxCellReynolds`; below that the viscosity is raised
        let nuMin = uLattice / maxCellReynolds
        let factor = max(1, nuMin / max(nuLattice, 1e-300)) * max(1, extraViscosity)
        let tau = 3 * nuLattice * factor + 0.5
        let length = setup.reference.length > 0 ? setup.reference.length : (lengths.min() ?? 1)
        if factor > 1.0001 {
            notes.append(String(format: "Viscosity raised %.3g× for a stable lattice at this resolution: the preview runs at Reynolds number %.3g instead of %.3g. A finer resolution brings it closer.",
                                factor, uRef * length / nu / factor, uRef * length / nu))
        }
        let initial: SIMD3<Float>
        if inletArea > 0 {
            let u = toLattice(inletSum / inletArea)
            initial = SIMD3(u.x, u.y, u.z)
        } else {
            initial = .zero
        }

        let sponge = absorbingLayer(flags: flags, nx: nx, ny: ny, nz: nz, dims: dims, tau: tau)
        var lat = LiveLattice(dimensions: dims, nx: nx, ny: ny, nz: nz, dx: dx, origin: origin, axes: axes, flags: flags,
                              velocity: velocity, normalAxis: normalAxis, sponge: sponge, referenceSpeed: uRef, latticeSpeed: uLattice,
                              density: fluidMaterial.density, kinematicViscosity: nu, referenceLength: length,
                              viscosityFactor: factor, tau: tau, initialVelocity: initial, notes: notes)
        lat.notes = notes
        return lat
    }

    /// Extra relaxation time rising towards outlets over a few nodes (multi-source breadth-first
    /// distance through the fluid from every outlet node).
    public static func absorbingLayer(flags: [UInt8], nx: Int, ny: Int, nz: Int, dims: Int, tau: Double) -> [Float] {
        let n = flags.count
        var sponge = [Float](repeating: 0, count: n)
        let depth = max(6, min(16, max(nx, ny, nz) / 20))
        let target = max(0.62, tau + 0.08)           // relaxation time reached at the outlet
        var dist = [Int32](repeating: -1, count: n)
        var queue: [Int] = []
        for i in 0..<n where flags[i] == Node.outlet.rawValue { dist[i] = 0; queue.append(i) }
        guard !queue.isEmpty else { return sponge }
        let steps = dims == 2 ? [(1, 0, 0), (-1, 0, 0), (0, 1, 0), (0, -1, 0)]
                              : [(1, 0, 0), (-1, 0, 0), (0, 1, 0), (0, -1, 0), (0, 0, 1), (0, 0, -1)]
        var head = 0
        while head < queue.count {
            let i = queue[head]; head += 1
            let d = Int(dist[i])
            guard d < depth else { continue }
            let x = i % nx, y = (i / nx) % ny, z = i / (nx * ny)
            for (a, b, c) in steps {
                let X = x + a, Y = y + b, Z = z + c
                guard X >= 0, Y >= 0, Z >= 0, X < nx, Y < ny, Z < nz else { continue }
                let j = X + nx * (Y + ny * Z)
                guard dist[j] < 0, flags[j] == Node.fluid.rawValue else { continue }
                dist[j] = Int32(d + 1)
                let s = Float(depth - d) / Float(depth)          // 1 next to the outlet, 0 at the edge of the layer
                sponge[j] = Float(target - tau) * s * s
                queue.append(j)
            }
        }
        return sponge
    }

    init(dimensions: Int, nx: Int, ny: Int, nz: Int, dx: Double, origin: Vec3, axes: [Int], flags: [UInt8],
         velocity: [SIMD4<Float>], normalAxis: [UInt8], sponge: [Float], referenceSpeed: Double, latticeSpeed: Double, density: Double,
         kinematicViscosity: Double, referenceLength: Double, viscosityFactor: Double, tau: Double,
         initialVelocity: SIMD3<Float>, notes: [String]) {
        self.dimensions = dimensions; self.nx = nx; self.ny = ny; self.nz = nz; self.dx = dx; self.origin = origin
        self.axes = axes; self.flags = flags; self.velocity = velocity; self.normalAxis = normalAxis; self.sponge = sponge
        self.referenceSpeed = referenceSpeed; self.latticeSpeed = latticeSpeed; self.density = density
        self.kinematicViscosity = kinematicViscosity; self.referenceLength = referenceLength
        self.viscosityFactor = viscosityFactor; self.tau = tau; self.initialVelocity = initialVelocity; self.notes = notes
    }
}
