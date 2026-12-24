import Foundation
import FluidCraftMesh

/// Run `body` over 0..<n in `threads` contiguous pieces at once. Every loop of the solver writes
/// only to its own cell or face, so the pieces are independent.
@inline(__always)
func parallelFor(_ n: Int, _ threads: Int, _ body: (Range<Int>) -> Void) {
    let pieces = min(threads, max(1, n / 2048))
    if pieces <= 1 { body(0..<n); return }
    withoutActuallyEscaping(body) { body in
        DispatchQueue.concurrentPerform(iterations: pieces) { k in body((k * n / pieces)..<((k + 1) * n / pieces)) }
    }
}

/// Convergence measures, both without units: the momentum imbalance over the size of the momentum
/// equation's diagonal term, and the mass imbalance of the cells over the flow through their faces.
public struct FlowResiduals: Sendable, Equatable {
    public var momentum: Double
    public var continuity: Double
    /// The k and ω equations' imbalance over their diagonal terms (0 for laminar cases).
    public var k = 0.0, omega = 0.0
    public var worst: Double { max(max(momentum, continuity), max(k, omega)) }
    public init(momentum: Double, continuity: Double, k: Double = 0, omega: Double = 0) {
        self.momentum = momentum; self.continuity = continuity; self.k = k; self.omega = omega
    }
}

/// The prototype's discrete equations in double precision on the CPU cores: SIMPLE (or SIMPLEC)
/// on collocated cells with Rhie–Chow fluxes, upwind convection corrected to linear-upwind,
/// Jacobi sweeps for momentum and Jacobi-preconditioned conjugate gradients for the pressure
/// correction. It is the reference the GPU solver is checked against, the same-algorithm CPU
/// baseline for timing, and the double-precision residual of the hybrid solver.
public final class FlowCPU: @unchecked Sendable {
    public let geometry: FlowGeometry
    public let options: FlowOptions
    public var threads: Int

    typealias D = UnsafeMutablePointer<Double>
    typealias I = UnsafeMutablePointer<Int32>
    private let owned: [UnsafeMutableRawPointer]
    let nC: Int, nI: Int, nF: Int
    let owner: I, neigh: I, cfOff: I, cf: I, cn: I, bcType: I
    let sf: D, g: D, w: D, dP: D, dN: D, magSf: D, vol: D, bcU: D, bcP: D
    /// Velocity (3 per cell); the two others are the sweeps' work space.
    var U: D, Ua: D, Ub: D
    /// p: pressure. phi: the face fluxes the coefficients are built from (after a correction they
    /// conserve mass). phiStar: the Rhie–Chow fluxes of the present U and p.
    let p: D, phi: D, phiStar: D
    let gp: D, gU: D, lim: D, aP: D, rAU: D, Dp: D, b: D, diag: D, ext: D, pc: D, resU: D, cr: D, cd: D, cq: D
    /// aN: the momentum coefficient of each cell-face entry; E: the momentum source that the sweeps
    /// leave alone; rAUc: rAU for the pressure correction (differs from rAU with SIMPLEC only).
    let aN: D, E: D, rAUc: D
    /// The momentum equation's diagonal per velocity component: aP plus, in cells at a slip plane,
    /// the damping of the velocity normal to it.
    let aD: D
    /// Effective viscosity ν + νt of the cells and at the boundary faces (ν itself when laminar).
    let nuEff: D, nuEffB: D
    var cz: D, czt: D
    let hierarchy: PressureHierarchy?
    var mg: [CPUMultigridLevel] = []
    // turbulence (allocated only with a turbulence model)
    let turbulent: Bool
    let bcK: D, bcW: D, y: D, yFace: D, wallWeight: D
    var k: D, om: D, s1: D, s2: D
    let nut: D, gK: D, gW: D, Dk: D, Dw: D, srcK: D, spK: D, srcW: D, spW: D, wOm: D, S2: D, aNs: D, aPs: D, Es: D, none: D
    var gradUIsCurrent = false
    var lastResK = 0.0, lastResW = 0.0
    public private(set) var iterations = 0
    public private(set) var pressureIterationsUsed = 0
    /// By how much the last pressure solve reduced its (preconditioned) residual.
    public private(set) var lastPressureReduction = 0.0

    public convenience init(_ c: FlowCase, options: FlowOptions = FlowOptions(), threads: Int? = nil) {
        self.init(geometry: FlowGeometry(c), options: options, threads: threads)
    }

    public init(geometry G: FlowGeometry, options: FlowOptions = FlowOptions(), threads: Int? = nil, hierarchy: PressureHierarchy? = nil) {
        geometry = G; self.options = options
        self.hierarchy = options.multigrid ? (hierarchy ?? PressureHierarchy(G)) : nil
        self.threads = threads ?? ProcessInfo.processInfo.activeProcessorCount
        nC = G.nCells; nI = G.nInternal; nF = G.nFaces
        var owned: [UnsafeMutableRawPointer] = []
        func ints(_ a: [Int32]) -> I {
            let q = I.allocate(capacity: max(a.count, 1)); q.initialize(repeating: 0, count: max(a.count, 1))
            a.withUnsafeBufferPointer { if let s = $0.baseAddress { q.update(from: s, count: a.count) } }
            owned.append(UnsafeMutableRawPointer(q)); return q
        }
        func doubles(_ a: [Double]) -> D {
            let q = D.allocate(capacity: max(a.count, 1)); q.initialize(repeating: 0, count: max(a.count, 1))
            a.withUnsafeBufferPointer { if let s = $0.baseAddress { q.update(from: s, count: a.count) } }
            owned.append(UnsafeMutableRawPointer(q)); return q
        }
        func zeros(_ n: Int) -> D { doubles([Double](repeating: 0, count: n)) }
        owner = ints(G.owner); neigh = ints(G.neigh); cfOff = ints(G.cfOff); cf = ints(G.cf); cn = ints(G.cn); bcType = ints(G.bcType)
        sf = doubles(G.sf); g = doubles(G.g); w = doubles(G.w); dP = doubles(G.dP); dN = doubles(G.dN); magSf = doubles(G.magSf)
        vol = doubles(G.vol); bcU = doubles(G.bcU); bcP = doubles(G.bcP)
        let n = G.nCells, nf = G.nFaces, nB = G.nBoundary
        U = zeros(3 * n); Ua = zeros(3 * n); Ub = zeros(3 * n)
        p = zeros(n); phi = zeros(nf); phiStar = zeros(nf)
        gp = zeros(3 * n); gU = zeros(9 * n); lim = zeros(3 * n); aP = zeros(n); rAU = zeros(n); Dp = zeros(nf)
        b = zeros(n); diag = zeros(n); ext = zeros(n); pc = zeros(n); resU = zeros(3 * n); cr = zeros(n); cd = zeros(n); cq = zeros(n)
        cz = zeros(n); czt = zeros(n)
        aN = zeros(G.cf.count); E = zeros(3 * n); rAUc = zeros(n); aD = zeros(3 * n)
        nuEff = doubles([Double](repeating: G.nu, count: n)); nuEffB = doubles([Double](repeating: G.nu, count: max(nB, 1)))
        turbulent = G.turbulence != nil
        if let t = G.turbulence {
            bcK = doubles(G.bcK); bcW = doubles(G.bcOmega); y = doubles(G.wallDistance); yFace = doubles(G.faceWallDistance)
            wallWeight = doubles(G.wallWeight)
            k = doubles([Double](repeating: t.initialK, count: n)); om = doubles([Double](repeating: t.initialOmega, count: n))
            s1 = zeros(n); s2 = zeros(n)
            nut = zeros(n); gK = zeros(3 * n); gW = zeros(3 * n); Dk = zeros(n); Dw = zeros(n); srcK = zeros(n); spK = zeros(n)
            srcW = zeros(n); spW = zeros(n); wOm = zeros(n); S2 = zeros(n); aNs = zeros(G.cf.count); aPs = zeros(n); Es = zeros(n)
            none = doubles([Double](repeating: -1, count: n))
        } else {
            let z = zeros(1)
            bcK = z; bcW = z; y = z; yFace = z; wallWeight = z; k = z; om = z; s1 = z; s2 = z
            nut = z; gK = z; gW = z; Dk = z; Dw = z; srcK = z; spK = z; srcW = z; spW = z; wOm = z; S2 = z; aNs = z; aPs = z; Es = z; none = z
        }
        self.owned = owned
        if let h = self.hierarchy { mg = h.levels.dropFirst().map { CPUMultigridLevel($0) } }
        if let u = G.initialU { for i in 0..<(3 * n) { U[i] = u[i] } }
        if let q = G.initialP { for i in 0..<n { p[i] = q[i] } }
        initialiseFlux()
        if turbulent {
            // as OpenFOAM does at the start: the eddy viscosity of the starting fields
            gradU(U, into: gU, storedLimiter: false)
            strainRate()
            eddyViscosity()
            wallViscosity()
            gradUIsCurrent = true
        }
    }

    deinit { for q in owned { q.deallocate() } }

    // MARK: The discrete operators (the Metal kernels in FlowKernels.swift are the same, in 32-bit)

    /// The starting face fluxes: the interpolated velocity through each face.
    func initialiseFlux() {
        let owner = self.owner, neigh = self.neigh, w = self.w, sf = self.sf, bcType = self.bcType, bcU = self.bcU, nI = self.nI, U = self.U, phi = self.phi
        parallelFor(nF, threads) { faces in
            for f in faces {
                let o = Int(owner[f]), sx = sf[3 * f], sy = sf[3 * f + 1], sz = sf[3 * f + 2]
                if f < nI {
                    let n = Int(neigh[f]), wP = w[f], wN = 1 - wP
                    phi[f] = (wP * U[3 * o] + wN * U[3 * n]) * sx + (wP * U[3 * o + 1] + wN * U[3 * n + 1]) * sy + (wP * U[3 * o + 2] + wN * U[3 * n + 2]) * sz
                } else {
                    let k = f - nI
                    if bcType[k] & 3 == 0 { phi[f] = bcU[3 * k] * sx + bcU[3 * k + 1] * sy + bcU[3 * k + 2] * sz }
                    else if bcType[k] == 1 { phi[f] = U[3 * o] * sx + U[3 * o + 1] * sy + U[3 * o + 2] * sz }
                    else { phi[f] = 0 }
                }
            }
        }
    }

    /// Green–Gauss gradient of a cell scalar. Boundary faces take `fixed`'s value where the type is
    /// `fixedType` (1: the outlets' pressure; 0: the inlets' k or ω) and the cell's value elsewhere.
    func gradScalar(_ p: D, fixed bcP: D, fixedType: Int32, into gp: D) {
        let cfOff = self.cfOff, cf = self.cf, cn = self.cn, w = self.w, sf = self.sf, vol = self.vol, bcType = self.bcType, nI = self.nI
        parallelFor(nC, threads) { cells in
            for c in cells {
                let pC = p[c]
                var gx = 0.0, gy = 0.0, gz = 0.0
                for e in Int(cfOff[c])..<Int(cfOff[c + 1]) {
                    var f = Int(cf[e]); var s = 1.0
                    if f < 0 { f = ~f; s = -1 }
                    let o = Int(cn[e])
                    let pf: Double
                    if o >= 0 { let wP = s > 0 ? w[f] : 1 - w[f]; pf = wP * pC + (1 - wP) * p[o] }
                    else { let k = f - nI; pf = bcType[k] == fixedType ? bcP[k] : pC }
                    gx += s * pf * sf[3 * f]; gy += s * pf * sf[3 * f + 1]; gz += s * pf * sf[3 * f + 2]
                }
                let v = 1 / vol[c]
                gp[3 * c] = gx * v; gp[3 * c + 1] = gy * v; gp[3 * c + 2] = gz * v
            }
        }
    }

    /// Green–Gauss gradient of the pressure.
    func gradP(_ p: D, into gp: D) { gradScalar(p, fixed: bcP, fixedType: 1, into: gp) }

    /// Green–Gauss gradient of the velocity: rows are the gradients of u, v and w. With
    /// `limitedGradient` each row is scaled so that it predicts no face value beyond the values
    /// around the cell (OpenFOAM's cellLimited, k = 1); the factors are kept in `lim`, and with
    /// `storedLimiter` they are reused instead (the hybrid solver's corrections take the limiter of
    /// the flow they correct).
    func gradU(_ U: D, into gU: D, storedLimiter: Bool) {
        let cfOff = self.cfOff, cf = self.cf, cn = self.cn, w = self.w, sf = self.sf, vol = self.vol, bcType = self.bcType, bcU = self.bcU
        let magSf = self.magSf, nI = self.nI, dP = self.dP, dN = self.dN, lim = self.lim
        let limit = options.limitedGradient
        parallelFor(nC, threads) { cells in
            for c in cells {
                let ux = U[3 * c], uy = U[3 * c + 1], uz = U[3 * c + 2]
                var m = (0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0)
                var hi = (ux, uy, uz), lo = (ux, uy, uz)
                for e in Int(cfOff[c])..<Int(cfOff[c + 1]) {
                    var f = Int(cf[e]); var s = 1.0
                    if f < 0 { f = ~f; s = -1 }
                    let o = Int(cn[e])
                    var fx = ux, fy = uy, fz = uz
                    if o >= 0 {
                        let wP = s > 0 ? w[f] : 1 - w[f]
                        let ox = U[3 * o], oy = U[3 * o + 1], oz = U[3 * o + 2]
                        fx = wP * ux + (1 - wP) * ox; fy = wP * uy + (1 - wP) * oy; fz = wP * uz + (1 - wP) * oz
                        hi = (max(hi.0, ox), max(hi.1, oy), max(hi.2, oz)); lo = (min(lo.0, ox), min(lo.1, oy), min(lo.2, oz))
                    } else {
                        let k = f - nI
                        if bcType[k] & 3 == 0 { fx = bcU[3 * k]; fy = bcU[3 * k + 1]; fz = bcU[3 * k + 2] }
                        else if bcType[k] == 2 {
                            let im = 1 / magSf[f]
                            let nx = sf[3 * f] * im, ny = sf[3 * f + 1] * im, nz = sf[3 * f + 2] * im
                            let un = ux * nx + uy * ny + uz * nz
                            fx = ux - un * nx; fy = uy - un * ny; fz = uz - un * nz
                        }
                        hi = (max(hi.0, fx), max(hi.1, fy), max(hi.2, fz)); lo = (min(lo.0, fx), min(lo.1, fy), min(lo.2, fz))
                    }
                    let sx = s * sf[3 * f], sy = s * sf[3 * f + 1], sz = s * sf[3 * f + 2]
                    m.0 += fx * sx; m.1 += fx * sy; m.2 += fx * sz
                    m.3 += fy * sx; m.4 += fy * sy; m.5 += fy * sz
                    m.6 += fz * sx; m.7 += fz * sy; m.8 += fz * sz
                }
                let v = 1 / vol[c], q = 9 * c
                m = (m.0 * v, m.1 * v, m.2 * v, m.3 * v, m.4 * v, m.5 * v, m.6 * v, m.7 * v, m.8 * v)
                if limit {
                    var l = (1.0, 1.0, 1.0)
                    if storedLimiter { l = (lim[3 * c], lim[3 * c + 1], lim[3 * c + 2]) } else {
                        let up = (hi.0 - ux, hi.1 - uy, hi.2 - uz), dn = (lo.0 - ux, lo.1 - uy, lo.2 - uz)
                        for e in Int(cfOff[c])..<Int(cfOff[c + 1]) {
                            let enc = Int(cf[e]), f = enc < 0 ? ~enc : enc
                            let d = enc < 0 ? dN : dP
                            let dx = d[3 * f], dy = d[3 * f + 1], dz = d[3 * f + 2]
                            let e0 = m.0 * dx + m.1 * dy + m.2 * dz, e1 = m.3 * dx + m.4 * dy + m.5 * dz, e2 = m.6 * dx + m.7 * dy + m.8 * dz
                            if e0 > up.0 + 1e-300 { l.0 = min(l.0, up.0 / e0) } else if e0 < dn.0 - 1e-300 { l.0 = min(l.0, dn.0 / e0) }
                            if e1 > up.1 + 1e-300 { l.1 = min(l.1, up.1 / e1) } else if e1 < dn.1 - 1e-300 { l.1 = min(l.1, dn.1 / e1) }
                            if e2 > up.2 + 1e-300 { l.2 = min(l.2, up.2 / e2) } else if e2 < dn.2 - 1e-300 { l.2 = min(l.2, dn.2 / e2) }
                        }
                        lim[3 * c] = l.0; lim[3 * c + 1] = l.1; lim[3 * c + 2] = l.2
                    }
                    m = (m.0 * l.0, m.1 * l.0, m.2 * l.0, m.3 * l.1, m.4 * l.1, m.5 * l.1, m.6 * l.2, m.7 * l.2, m.8 * l.2)
                }
                gU[q] = m.0; gU[q + 1] = m.1; gU[q + 2] = m.2
                gU[q + 3] = m.3; gU[q + 4] = m.4; gU[q + 5] = m.5
                gU[q + 6] = m.6; gU[q + 7] = m.7; gU[q + 8] = m.8
            }
        }
    }

    /// Build the under-relaxed momentum equation from U and make its first Jacobi sweep:
    /// Uout = (α/aP)(Σ aN·U + E) + (1 − α) U. Convection is in OpenFOAM's bounded form,
    /// Σ F (Uf − U), so aP is the sum of the neighbour coefficients whatever the mass imbalance.
    /// Leaves aP, aN, E (everything the sweeps do not change: boundary values, the linear-upwind
    /// and non-orthogonal corrections, the transposed-gradient part of the stress, −V∇p), rAU,
    /// rAUc and, when asked, the residual Σ aN·U + E − aP·U of the equation without relaxation.
    func momentumSetup(_ Uin: D, into Uout: D, residual: Bool) {
        let cfOff = self.cfOff, cf = self.cf, cn = self.cn, w = self.w, sf = self.sf, g = self.g, dP = self.dP, dN = self.dN, vol = self.vol
        let bcType = self.bcType, bcU = self.bcU, magSf = self.magSf, nI = self.nI, nuEff = self.nuEff, nuEffB = self.nuEffB
        let phi = self.phi, gp = self.gp, gU = self.gU, aPout = self.aP, rAU = self.rAU, rAUc = self.rAUc, resU = self.resU, aNout = self.aN, E = self.E
        let aD = self.aD
        let alpha = options.alphaU, lu = options.linearUpwind, consistent = options.consistent
        let nonOrth = options.nonOrthogonalCorrection
        parallelFor(nC, threads) { cells in
            for c in cells {
                let ux = Uin[3 * c], uy = Uin[3 * c + 1], uz = Uin[3 * c + 2], a9 = 9 * c
                var aP = 0.0, sumN = 0.0, hx = 0.0, hy = 0.0, hz = 0.0, ex = 0.0, ey = 0.0, ez = 0.0
                var slipX = 0.0, slipY = 0.0, slipZ = 0.0
                for e in Int(cfOff[c])..<Int(cfOff[c + 1]) {
                    var f = Int(cf[e]); var s = 1.0
                    if f < 0 { f = ~f; s = -1 }
                    let o = Int(cn[e])
                    let F = s * phi[f]
                    let sx = sf[3 * f], sy = sf[3 * f + 1], sz = sf[3 * f + 2]
                    if o >= 0 {
                        let wP = s > 0 ? w[f] : 1 - w[f], wN = 1 - wP, n9 = 9 * o
                        let nuf = wP * nuEff[c] + wN * nuEff[o]
                        let a = nuf * g[f] + max(-F, 0)
                        aNout[e] = a
                        aP += a; sumN += a
                        hx += a * Uin[3 * o]; hy += a * Uin[3 * o + 1]; hz += a * Uin[3 * o + 2]
                        if lu {
                            // the upwind cell's gradient times the vector from its centre to the face
                            let up = F > 0 ? c : o
                            let d = (F > 0) == (s > 0) ? dP : dN
                            let dx = d[3 * f], dy = d[3 * f + 1], dz = d[3 * f + 2], q = 9 * up
                            ex -= F * (gU[q] * dx + gU[q + 1] * dy + gU[q + 2] * dz)
                            ey -= F * (gU[q + 3] * dx + gU[q + 4] * dy + gU[q + 5] * dz)
                            ez -= F * (gU[q + 6] * dx + gU[q + 7] * dy + gU[q + 8] * dz)
                        }
                        // the face's velocity gradient, for the two explicit parts of the stress
                        let g0 = wP * gU[a9] + wN * gU[n9], g1 = wP * gU[a9 + 1] + wN * gU[n9 + 1], g2 = wP * gU[a9 + 2] + wN * gU[n9 + 2]
                        let g3 = wP * gU[a9 + 3] + wN * gU[n9 + 3], g4 = wP * gU[a9 + 4] + wN * gU[n9 + 4], g5 = wP * gU[a9 + 5] + wN * gU[n9 + 5]
                        let g6 = wP * gU[a9 + 6] + wN * gU[n9 + 6], g7 = wP * gU[a9 + 7] + wN * gU[n9 + 7], g8 = wP * gU[a9 + 8] + wN * gU[n9 + 8]
                        let t = s * nuf
                        if nonOrth {
                            // non-orthogonal part of the diffusion: ν k·(∇U)f with k = Sf − g d
                            let kx = sx - g[f] * (dP[3 * f] - dN[3 * f]), ky = sy - g[f] * (dP[3 * f + 1] - dN[3 * f + 1]), kz = sz - g[f] * (dP[3 * f + 2] - dN[3 * f + 2])
                            ex += t * (g0 * kx + g1 * ky + g2 * kz); ey += t * (g3 * kx + g4 * ky + g5 * kz); ez += t * (g6 * kx + g7 * ky + g8 * kz)
                        }
                        // ν dev2((∇U)ᵀ)·Sf: the transposed gradient less two thirds of its trace
                        let tr = (2.0 / 3.0) * (g0 + g4 + g8)
                        ex += t * (g0 * sx + g3 * sy + g6 * sz - tr * sx)
                        ey += t * (g1 * sx + g4 * sy + g7 * sz - tr * sy)
                        ez += t * (g2 * sx + g5 * sy + g8 * sz - tr * sz)
                    } else {
                        aNout[e] = 0
                        let k = f - nI, nub = nuEffB[k]
                        if bcType[k] & 3 == 0 {
                            let cN = nub * g[f] + max(-F, 0)
                            aP += cN
                            ex += cN * bcU[3 * k]; ey += cN * bcU[3 * k + 1]; ez += cN * bcU[3 * k + 2]
                        } else if bcType[k] == 1 {
                            aP += max(-F, 0)            // flow coming back in brings no momentum
                        } else {
                            // a slip plane damps the velocity normal to it, −ν g (U·n) n: each component's
                            // own share goes on its diagonal (left explicit it lets a checkerboard grow)
                            let dif = nub * g[f], im = 1 / magSf[f]
                            let nx = sx * im, ny = sy * im, nz = sz * im
                            let un = ux * nx + uy * ny + uz * nz
                            slipX += dif * nx * nx; slipY += dif * ny * ny; slipZ += dif * nz * nz
                            ex -= dif * nx * (un - nx * ux); ey -= dif * ny * (un - ny * uy); ez -= dif * nz * (un - nz * uz)
                        }
                        let tr = (2.0 / 3.0) * (gU[a9] + gU[a9 + 4] + gU[a9 + 8])
                        ex += nub * (gU[a9] * sx + gU[a9 + 3] * sy + gU[a9 + 6] * sz - tr * sx)
                        ey += nub * (gU[a9 + 1] * sx + gU[a9 + 4] * sy + gU[a9 + 7] * sz - tr * sy)
                        ez += nub * (gU[a9 + 2] * sx + gU[a9 + 5] * sy + gU[a9 + 8] * sz - tr * sz)
                    }
                }
                aP = max(aP, 1e-300)
                let V = vol[c]
                ex -= V * gp[3 * c]; ey -= V * gp[3 * c + 1]; ez -= V * gp[3 * c + 2]
                E[3 * c] = ex; E[3 * c + 1] = ey; E[3 * c + 2] = ez
                let rx = hx + ex, ry = hy + ey, rz = hz + ez
                let ax = aP + slipX, ay = aP + slipY, az = aP + slipZ
                aD[3 * c] = ax; aD[3 * c + 1] = ay; aD[3 * c + 2] = az
                if residual { resU[3 * c] = rx - ax * ux; resU[3 * c + 1] = ry - ay * uy; resU[3 * c + 2] = rz - az * uz }
                Uout[3 * c] = alpha / ax * rx + (1 - alpha) * ux
                Uout[3 * c + 1] = alpha / ay * ry + (1 - alpha) * uy
                Uout[3 * c + 2] = alpha / az * rz + (1 - alpha) * uz
                aPout[c] = aP
                rAU[c] = V * alpha / aP
                rAUc[c] = consistent ? V / (aP / alpha - sumN) : V * alpha / aP
            }
        }
    }

    /// A further Jacobi sweep: Uout = (α/aP)(Σ aN·Uin + E) + (1 − α) Uold.
    func momentumSweep(_ Uin: D, old Uold: D, into Uout: D) {
        let cfOff = self.cfOff, cn = self.cn, aN = self.aN, aD = self.aD, E = self.E, alpha = options.alphaU
        parallelFor(nC, threads) { cells in
            for c in cells {
                var hx = E[3 * c], hy = E[3 * c + 1], hz = E[3 * c + 2]
                for e in Int(cfOff[c])..<Int(cfOff[c + 1]) {
                    let o = Int(cn[e]); if o < 0 { continue }
                    let a = aN[e]
                    hx += a * Uin[3 * o]; hy += a * Uin[3 * o + 1]; hz += a * Uin[3 * o + 2]
                }
                Uout[3 * c] = alpha / aD[3 * c] * hx + (1 - alpha) * Uold[3 * c]
                Uout[3 * c + 1] = alpha / aD[3 * c + 1] * hy + (1 - alpha) * Uold[3 * c + 1]
                Uout[3 * c + 2] = alpha / aD[3 * c + 2] * hz + (1 - alpha) * Uold[3 * c + 2]
            }
        }
    }

    // MARK: Turbulence (k-ω SST)

    /// S² = 2|symm(∇U)|² of every cell, from the present velocity gradient.
    func strainRate() {
        let gU = self.gU, S2 = self.S2
        parallelFor(nC, threads) { cells in
            for c in cells {
                let q = 9 * c
                let sxy = 0.5 * (gU[q + 1] + gU[q + 3]), sxz = 0.5 * (gU[q + 2] + gU[q + 6]), syz = 0.5 * (gU[q + 5] + gU[q + 7])
                S2[c] = 2 * (gU[q] * gU[q] + gU[q + 4] * gU[q + 4] + gU[q + 8] * gU[q + 8] + 2 * (sxy * sxy + sxz * sxz + syz * syz))
            }
        }
    }

    /// νt = a1 k / max(a1 ω, b1 F2 S), and with it the cells' effective viscosity.
    func eddyViscosity() {
        typealias T = TurbulenceCase
        let k = self.k, om = self.om, y = self.y, S2 = self.S2, nut = self.nut, nuEff = self.nuEff, nu = geometry.nu
        parallelFor(nC, threads) { cells in
            for c in cells {
                let kk = k[c], ww = om[c], yy = y[c]
                let arg2 = min(max(2 * kk.squareRoot() / (T.betaStar * ww * yy), 500 * nu / (yy * yy * ww)), 100)
                let F2 = tanh(arg2 * arg2)
                nut[c] = T.a1 * kk / max(T.a1 * ww, T.b1 * F2 * S2[c].squareRoot())
                nuEff[c] = nu + nut[c]
            }
        }
    }

    /// The effective viscosity at the boundary faces. At walls it comes from Spalding's law of
    /// the wall (one curve from the viscous sublayer to the log layer): the friction velocity that
    /// puts the cell's velocity on the curve gives the wall shear, and so the viscosity.
    func wallViscosity() {
        typealias T = TurbulenceCase
        let owner = self.owner, bcType = self.bcType, bcU = self.bcU, g = self.g, magSf = self.magSf, U = self.U, yFace = self.yFace
        let nuEff = self.nuEff, nuEffB = self.nuEffB, nI = self.nI, nu = geometry.nu
        parallelFor(nF - nI, threads) { faces in
            for b in faces {
                let f = b + nI, c = Int(owner[f])
                guard bcType[b] == 4 else { nuEffB[b] = nuEff[c]; continue }
                let dx = U[3 * c] - bcU[3 * b], dy = U[3 * c + 1] - bcU[3 * b + 1], dz = U[3 * c + 2] - bcU[3 * b + 2]
                let up = (dx * dx + dy * dy + dz * dz).squareRoot(), magGradU = up * g[f] / magSf[f], yy = yFace[b]
                var ut = (nuEffB[b] * magGradU).squareRoot()
                if ut > 1e-150 {
                    var iter = 0, err = 1.0
                    repeat {
                        let kUu = min(T.kappa * up / ut, 50)
                        let fkUu = exp(kUu) - 1 - kUu * (1 + 0.5 * kUu)
                        let fn = -ut * yy / nu + up / ut + (fkUu - kUu * kUu * kUu / 6) / T.E
                        let df = yy / nu + up / (ut * ut) + kUu * fkUu / (T.E * ut)
                        let new = ut + fn / df
                        err = abs((ut - new) / ut)
                        ut = new
                        iter += 1
                    } while ut > 1e-150 && err > 0.01 && iter < 10
                    ut = max(0, ut)
                    nuEffB[b] = nu + max(0, ut * ut / (magGradU + 1e-150) - nu)
                } else { nuEffB[b] = nu }
            }
        }
    }

    /// Everything the k and ω equations need from the present fields: the blending function F1 and
    /// with it the diffusivities and the model's coefficients, the production (from the wall
    /// function in cells at a wall), the sources and sinks, and ω in the cells at a wall.
    func turbulenceSources() {
        typealias T = TurbulenceCase
        let cfOff = self.cfOff, cf = self.cf, cn = self.cn, vol = self.vol, bcType = self.bcType, bcU = self.bcU, g = self.g, magSf = self.magSf
        let nI = self.nI, phi = self.phi, U = self.U, gU = self.gU, k = self.k, om = self.om, y = self.y, yFace = self.yFace, wallWeight = self.wallWeight
        let nut = self.nut, nuEffB = self.nuEffB, gK = self.gK, gW = self.gW, S2 = self.S2
        let Dk = self.Dk, Dw = self.Dw, srcK = self.srcK, spK = self.spK, srcW = self.srcW, spW = self.spW, wOm = self.wOm, nu = geometry.nu
        parallelFor(nC, threads) { cells in
            for c in cells {
                let q = 9 * c, V = vol[c], kk = k[c], ww = om[c], yy = y[c], rk = kk.squareRoot()
                let tr = gU[q] + gU[q + 4] + gU[q + 8]
                let s2 = S2[c], GbyNu0 = s2 - (2.0 / 3.0) * tr * tr
                var net = 0.0
                var G = nut[c] * GbyNu0, wallOmega = -1.0
                let weight = wallWeight[c]
                if weight > 0 { G = 0; wallOmega = 0 }
                for e in Int(cfOff[c])..<Int(cfOff[c + 1]) {
                    var f = Int(cf[e]); var s = 1.0
                    if f < 0 { f = ~f; s = -1 }
                    net += s * phi[f]
                    if cn[e] < 0, bcType[f - nI] == 4 {
                        let b = f - nI, yb = yFace[b]
                        let dx = U[3 * c] - bcU[3 * b], dy = U[3 * c + 1] - bcU[3 * b + 1], dz = U[3 * c + 2] - bcU[3 * b + 2]
                        let magGradU = (dx * dx + dy * dy + dz * dz).squareRoot() * g[f] / magSf[f]
                        G += weight * nuEffB[b] * magGradU * T.cmu25 * rk / (T.kappa * yb)
                        let vis = 6 * nu / (T.beta1 * yb * yb), log = rk / (T.cmu25 * T.kappa * yb)
                        wallOmega += weight * (vis * vis + log * log).squareRoot()
                    }
                }
                let divU = net / V
                let CD = 2 * T.alphaOmega2 * (gK[3 * c] * gW[3 * c] + gK[3 * c + 1] * gW[3 * c + 1] + gK[3 * c + 2] * gW[3 * c + 2]) / ww
                let arg1 = min(min(max(rk / (T.betaStar * ww * yy), 500 * nu / (yy * yy * ww)), 4 * T.alphaOmega2 * kk / (max(CD, 1e-10) * yy * yy)), 10)
                let a4 = arg1 * arg1 * arg1 * arg1, F1 = tanh(a4)
                let arg2 = min(max(2 * rk / (T.betaStar * ww * yy), 500 * nu / (yy * yy * ww)), 100), F2 = tanh(arg2 * arg2)
                let gamma = F1 * (T.gamma1 - T.gamma2) + T.gamma2, beta = F1 * (T.beta1 - T.beta2) + T.beta2
                Dk[c] = (F1 * (T.alphaK1 - T.alphaK2) + T.alphaK2) * nut[c] + nu
                Dw[c] = (F1 * (T.alphaOmega1 - T.alphaOmega2) + T.alphaOmega2) * nut[c] + nu
                // ω: γ·(production / νt, limited) − (2/3) γ (∇·U) ω − β ω² + (1 − F1)·cross-diffusion
                var src = gamma * min(GbyNu0, (T.c1 / T.a1) * T.betaStar * ww * max(T.a1 * ww, T.b1 * F2 * s2.squareRoot())), sp = beta * ww
                var t = (2.0 / 3.0) * gamma * divU
                if t > 0 { sp += t } else { src -= t * ww }
                t = (F1 - 1) * CD / ww
                if t > 0 { sp += t } else { src -= t * ww }
                srcW[c] = src * V; spW[c] = sp * V
                // k: production (limited) − (2/3)(∇·U) k − β* ω k
                src = min(G, T.c1 * T.betaStar * kk * ww); sp = T.betaStar * ww
                t = (2.0 / 3.0) * divU
                if t > 0 { sp += t } else { src -= t * kk }
                srcK[c] = src * V; spK[c] = sp * V
                wOm[c] = wallOmega
            }
        }
    }

    /// Build the under-relaxed transport equation of k or ω (upwind in the bounded form, diffusion
    /// with its non-orthogonal part) and make its first Jacobi sweep. Cells whose `held` value is
    /// not negative keep that value (ω at walls). Returns the equation's residual, as the momentum's.
    func scalarSetup(_ psi: D, diffusivity Dc: D, gradient gr: D, source src: D, sink sp: D, boundary bcVal: D, held: D, into out: D) -> Double {
        let cfOff = self.cfOff, cf = self.cf, cn = self.cn, w = self.w, sf = self.sf, g = self.g, dP = self.dP, dN = self.dN
        let bcType = self.bcType, nI = self.nI, phi = self.phi, aNs = self.aNs, aPs = self.aPs, Es = self.Es
        let alpha = options.alphaTurbulence, nonOrth = options.nonOrthogonalCorrection, res = self.cq
        parallelFor(nC, threads) { cells in
            for c in cells {
                let own = psi[c]
                var aP = 0.0, H = 0.0, E = src[c]
                for e in Int(cfOff[c])..<Int(cfOff[c + 1]) {
                    var f = Int(cf[e]); var s = 1.0
                    if f < 0 { f = ~f; s = -1 }
                    let o = Int(cn[e])
                    let F = s * phi[f]
                    if o >= 0 {
                        let wP = s > 0 ? w[f] : 1 - w[f], wN = 1 - wP
                        let gam = wP * Dc[c] + wN * Dc[o]
                        let a = gam * g[f] + max(-F, 0)
                        aNs[e] = a; aP += a; H += a * psi[o]
                        if nonOrth {
                            let kx = sf[3 * f] - g[f] * (dP[3 * f] - dN[3 * f]), ky = sf[3 * f + 1] - g[f] * (dP[3 * f + 1] - dN[3 * f + 1])
                            let kz = sf[3 * f + 2] - g[f] * (dP[3 * f + 2] - dN[3 * f + 2])
                            E += s * gam * ((wP * gr[3 * c] + wN * gr[3 * o]) * kx + (wP * gr[3 * c + 1] + wN * gr[3 * o + 1]) * ky + (wP * gr[3 * c + 2] + wN * gr[3 * o + 2]) * kz)
                        }
                    } else {
                        aNs[e] = 0
                        let k = f - nI
                        if bcType[k] == 0 { let cN = Dc[c] * g[f] + max(-F, 0); aP += cN; E += cN * bcVal[k] }
                        else if bcType[k] == 1, F < 0 { aP -= F; E -= F * bcVal[k] }
                    }
                }
                aP = max(aP + sp[c], 1e-300)
                aPs[c] = aP; Es[c] = E
                if held[c] >= 0 { out[c] = held[c]; res[c] = 0; continue }
                res[c] = H + E - aP * own
                out[c] = max((alpha / aP) * (H + E) + (1 - alpha) * own, 1e-15)
            }
        }
        let r2 = sumOver(nC) { res[$0] * res[$0] }, a2 = sumOver(nC) { let t = aPs[$0] * psi[$0]; return t * t }
        return a2 > 0 ? (r2 / a2).squareRoot() : r2.squareRoot()
    }

    func scalarSweep(_ input: D, old: D, held: D, into out: D) {
        let cfOff = self.cfOff, cn = self.cn, aNs = self.aNs, aPs = self.aPs, Es = self.Es, alpha = options.alphaTurbulence
        parallelFor(nC, threads) { cells in
            for c in cells {
                if held[c] >= 0 { out[c] = held[c]; continue }
                var H = Es[c]
                for e in Int(cfOff[c])..<Int(cfOff[c + 1]) {
                    let o = Int(cn[e]); if o < 0 { continue }
                    H += aNs[e] * input[o]
                }
                out[c] = max((alpha / aPs[c]) * H + (1 - alpha) * old[c], 1e-15)
            }
        }
    }

    /// One pass of the turbulence model, as OpenFOAM orders it: ω, then k, then νt.
    func correctTurbulence() {
        gradU(U, into: gU, storedLimiter: false)
        strainRate()
        gradScalar(k, fixed: bcK, fixedType: 0, into: gK)
        gradScalar(om, fixed: bcW, fixedType: 0, into: gW)
        turbulenceSources()
        func solve(_ psi: inout D, _ Dc: D, _ gr: D, _ src: D, _ sp: D, _ bc: D, _ held: D) -> Double {
            let r = scalarSetup(psi, diffusivity: Dc, gradient: gr, source: src, sink: sp, boundary: bc, held: held, into: s1)
            var input = s1, out = s2
            for _ in 1..<max(1, options.turbulenceSweeps) { scalarSweep(input, old: psi, held: held, into: out); swap(&input, &out) }
            let old = psi
            psi = input
            if input == s1 { s1 = old } else { s2 = old }
            return r
        }
        lastResW = solve(&om, Dw, gW, srcW, spW, bcW, wOm)
        lastResK = solve(&k, Dk, gK, srcK, spK, bcK, none)
        eddyViscosity()
        wallViscosity()
        gradUIsCurrent = true
    }

    /// Rhie–Chow face fluxes of U and p, and the pressure equation's face coefficients.
    func flux(_ U: D, _ p: D, into phi: D) {
        let owner = self.owner, neigh = self.neigh, w = self.w, sf = self.sf, g = self.g, dP = self.dP, dN = self.dN
        let bcType = self.bcType, bcU = self.bcU, bcP = self.bcP, nI = self.nI, gp = self.gp, rAU = self.rAU, rAUc = self.rAUc, Dp = self.Dp
        parallelFor(nF, threads) { faces in
            for f in faces {
                let o = Int(owner[f]), sx = sf[3 * f], sy = sf[3 * f + 1], sz = sf[3 * f + 2]
                if f < nI {
                    let n = Int(neigh[f]), wP = w[f], wN = 1 - wP
                    let coef = (wP * rAU[o] + wN * rAU[n]) * g[f]
                    let ufs = (wP * U[3 * o] + wN * U[3 * n]) * sx + (wP * U[3 * o + 1] + wN * U[3 * n + 1]) * sy + (wP * U[3 * o + 2] + wN * U[3 * n + 2]) * sz
                    let dg = (dP[3 * f] - dN[3 * f]) * (wP * gp[3 * o] + wN * gp[3 * n])
                           + (dP[3 * f + 1] - dN[3 * f + 1]) * (wP * gp[3 * o + 1] + wN * gp[3 * n + 1])
                           + (dP[3 * f + 2] - dN[3 * f + 2]) * (wP * gp[3 * o + 2] + wN * gp[3 * n + 2])
                    phi[f] = ufs - coef * ((p[n] - p[o]) - dg)
                    Dp[f] = (wP * rAUc[o] + wN * rAUc[n]) * g[f]
                } else {
                    let k = f - nI
                    if bcType[k] & 3 == 0 {
                        phi[f] = bcU[3 * k] * sx + bcU[3 * k + 1] * sy + bcU[3 * k + 2] * sz; Dp[f] = 0
                    } else if bcType[k] == 1 {
                        let coef = rAU[o] * g[f]
                        let dg = dP[3 * f] * gp[3 * o] + dP[3 * f + 1] * gp[3 * o + 1] + dP[3 * f + 2] * gp[3 * o + 2]
                        phi[f] = U[3 * o] * sx + U[3 * o + 1] * sy + U[3 * o + 2] * sz - coef * ((bcP[k] - p[o]) - dg)
                        Dp[f] = rAUc[o] * g[f]
                    } else { phi[f] = 0; Dp[f] = 0 }
                }
            }
        }
    }

    /// b = −(net flux out of each cell), the diagonal of the pressure-correction matrix, and the
    /// part of that diagonal that couples to no other cell (fixed-pressure faces, the held cell).
    func imbalance(_ phi: D) {
        let cfOff = self.cfOff, cf = self.cf, cn = self.cn, Dp = self.Dp, b = self.b, diag = self.diag, ext = self.ext, ref = Int(geometry.refCell)
        parallelFor(nC, threads) { cells in
            for c in cells {
                var sum = 0.0, d = 0.0, inner = 0.0
                for e in Int(cfOff[c])..<Int(cfOff[c + 1]) {
                    var f = Int(cf[e]); var s = 1.0
                    if f < 0 { f = ~f; s = -1 }
                    sum += s * phi[f]; d += Dp[f]
                    if cn[e] >= 0 { inner += Dp[f] }
                }
                if c == ref { d *= 2 }
                d = max(d, 1e-300)
                b[c] = -sum; diag[c] = d; ext[c] = d - inner
            }
        }
    }

    private func sumOver(_ n: Int, _ term: (Int) -> Double) -> Double {
        let pieces = min(threads, max(1, n / 2048))
        if pieces <= 1 { var s = 0.0; for i in 0..<n { s += term(i) }; return s }
        let part = D.allocate(capacity: pieces); defer { part.deallocate() }
        withoutActuallyEscaping(term) { term in
            DispatchQueue.concurrentPerform(iterations: pieces) { k in
                var s = 0.0
                for i in (k * n / pieces)..<((k + 1) * n / pieces) { s += term(i) }
                part[k] = s
            }
        }
        var s = 0.0; for k in 0..<pieces { s += part[k] }; return s
    }

    // MARK: Pressure solve

    /// xo = x + ω (r − A x) / diag on one level.
    private func jacobi(_ L: PressureHierarchy.Level, _ coef: D, _ diag: D, _ r: D, _ x: D, _ xo: D, _ omega: Double) {
        L.cfOff.withUnsafeBufferPointer { cfOff in L.cf.withUnsafeBufferPointer { cf in L.cn.withUnsafeBufferPointer { cn in
            parallelFor(L.nCells, threads) { cells in
                for c in cells {
                    var s = diag[c] * x[c]
                    for e in Int(cfOff[c])..<Int(cfOff[c + 1]) {
                        let o = Int(cn[e]); if o < 0 { continue }
                        let f = Int(cf[e])
                        s -= coef[f < 0 ? ~f : f] * x[o]
                    }
                    xo[c] = x[c] + omega * (r[c] - s) / diag[c]
                }
            }
        } } }
    }

    /// The matrix values of the coarse levels, summed from the present face coefficients.
    func multigridSetup() {
        guard let h = hierarchy else { return }
        var fineCoef = Dp, fineExt = ext
        for (k, M) in mg.enumerated() {
            let L = h.levels[k + 1]
            L.faceChildOff.withUnsafeBufferPointer { off in L.faceChild.withUnsafeBufferPointer { ch in
                parallelFor(L.nFaces, threads) { for F in $0 { var s = 0.0; for q in Int(off[F])..<Int(off[F + 1]) { s += fineCoef[Int(ch[q])] }; M.coef[F] = s } }
            } }
            L.childOff.withUnsafeBufferPointer { off in L.child.withUnsafeBufferPointer { ch in
                L.cfOff.withUnsafeBufferPointer { cfOff in L.cf.withUnsafeBufferPointer { cf in
                    parallelFor(L.nCells, threads) { cells in
                        for I in cells {
                            var e = 0.0
                            for q in Int(off[I])..<Int(off[I + 1]) { e += fineExt[Int(ch[q])] }
                            var d = e
                            for q in Int(cfOff[I])..<Int(cfOff[I + 1]) { d += M.coef[Int(cf[q])] }
                            M.ext[I] = e; M.diag[I] = max(d, 1e-300)
                        }
                    }
                } }
            } }
            fineCoef = M.coef; fineExt = M.ext
        }
    }

    /// z = M r: one multigrid V-cycle (or r / diag without multigrid). Returns where z is.
    private func precondition(_ r: D) -> D {
        guard let h = hierarchy, !mg.isEmpty else {
            let z = cz, diag = self.diag
            parallelFor(nC, threads) { for i in $0 { z[i] = r[i] / diag[i] } }
            return z
        }
        let omega = options.smoothingWeight, sweeps = max(1, options.smoothingSweeps), scale = options.coarseCorrection
        let nL = h.levels.count
        // per level: coefficients, diagonal, right-hand side and the two buffers of the sweeps
        let coef = [Dp] + mg.map(\.coef), diag = [self.diag] + mg.map(\.diag), rhs = [r] + mg.map(\.r)
        var x = [cz] + mg.map(\.x), t = [czt] + mg.map(\.t)
        func smooth(_ l: Int, fromZero: Bool, _ count: Int) {
            var left = count
            if fromZero {
                let xs = x[l], rs = rhs[l], ds = diag[l]
                parallelFor(h.levels[l].nCells, threads) { for i in $0 { xs[i] = omega * rs[i] / ds[i] } }
                left -= 1
            }
            for _ in 0..<max(0, left) { jacobi(h.levels[l], coef[l], diag[l], rhs[l], x[l], t[l], omega); swap(&x[l], &t[l]) }
        }
        for l in 0..<(nL - 1) {
            smooth(l, fromZero: true, sweeps)
            // the coarse right-hand side: the residual summed over each coarse cell's cells
            let F = h.levels[l], C = h.levels[l + 1], xs = x[l], rs = rhs[l], ds = diag[l], cs = coef[l], rc = rhs[l + 1]
            F.cfOff.withUnsafeBufferPointer { cfOff in F.cf.withUnsafeBufferPointer { cf in F.cn.withUnsafeBufferPointer { cn in
                C.childOff.withUnsafeBufferPointer { off in C.child.withUnsafeBufferPointer { ch in
                    parallelFor(C.nCells, threads) { cells in
                        for I in cells {
                            var sum = 0.0
                            for q in Int(off[I])..<Int(off[I + 1]) {
                                let c = Int(ch[q])
                                var s = ds[c] * xs[c]
                                for e in Int(cfOff[c])..<Int(cfOff[c + 1]) {
                                    let o = Int(cn[e]); if o < 0 { continue }
                                    let f = Int(cf[e])
                                    s -= cs[f < 0 ? ~f : f] * xs[o]
                                }
                                sum += rs[c] - s
                            }
                            rc[I] = sum
                        }
                    }
                } }
            } } }
        }
        smooth(nL - 1, fromZero: true, 8)
        for l in (0..<(nL - 1)).reversed() {
            let xs = x[l], xc = x[l + 1]
            h.levels[l + 1].parent.withUnsafeBufferPointer { parent in
                parallelFor(h.levels[l].nCells, threads) { for i in $0 { xs[i] += scale * xc[Int(parent[i])] } }
            }
            smooth(l, fromZero: false, sweeps)
        }
        // keep the levels' buffers where the sweeps left them
        cz = x[0]; czt = t[0]
        for (k, M) in mg.enumerated() { M.x = x[k + 1]; M.t = t[k + 1] }
        return x[0]
    }

    /// Preconditioned conjugate gradients on the pressure correction, from zero.
    func solvePressureCorrection() {
        let cfOff = self.cfOff, cf = self.cf, cn = self.cn, Dp = self.Dp, b = self.b, diag = self.diag
        let x = pc, r = cr, d = cd, q = cq, n = nC
        multigridSetup()
        parallelFor(n, threads) { for i in $0 { x[i] = 0; r[i] = b[i] } }
        var z = precondition(r)
        parallelFor(n, threads) { for i in $0 { d[i] = z[i] } }
        var rz = sumOver(n) { r[$0] * z[$0] }
        let stop = options.pressureTolerance * options.pressureTolerance * rz
        var used = 0
        for _ in 0..<options.pressureIterations {
            if rz <= stop || rz == 0 { break }
            parallelFor(n, threads) { cells in
                for c in cells {
                    var s = diag[c] * d[c]
                    for e in Int(cfOff[c])..<Int(cfOff[c + 1]) {
                        let o = Int(cn[e]); if o < 0 { continue }
                        let f = Int(cf[e])
                        s -= Dp[f < 0 ? ~f : f] * d[o]
                    }
                    q[c] = s
                }
            }
            let dq = sumOver(n) { d[$0] * q[$0] }
            let alpha = dq > 0 ? rz / dq : 0
            parallelFor(n, threads) { for i in $0 { x[i] += alpha * d[i]; r[i] -= alpha * q[i] } }
            z = precondition(r)
            let zz = z
            let rzNew = sumOver(n) { r[$0] * zz[$0] }
            let beta = rzNew / rz
            parallelFor(n, threads) { for i in $0 { d[i] = zz[i] + beta * d[i] } }
            rz = rzNew; used += 1
        }
        pressureIterationsUsed += used
        lastPressureReduction = stop > 0 ? (rz / (stop / (options.pressureTolerance * options.pressureTolerance))).squareRoot() : 0
    }

    /// Apply the pressure correction: fluxes, pressure and velocity.
    func correct(_ U: D, _ phi: D) {
        let owner = self.owner, neigh = self.neigh, bcType = self.bcType, nI = self.nI, Dp = self.Dp, pc = self.pc
        parallelFor(nF, threads) { faces in
            for f in faces {
                if f < nI { phi[f] -= Dp[f] * (pc[Int(neigh[f])] - pc[Int(owner[f])]) }
                else if bcType[f - nI] == 1 { phi[f] += Dp[f] * pc[Int(owner[f])] }
            }
        }
        let cfOff = self.cfOff, cf = self.cf, cn = self.cn, w = self.w, sf = self.sf, vol = self.vol, rAU = self.rAUc, p = self.p
        let alphaP = options.alphaP
        parallelFor(nC, threads) { cells in
            for c in cells {
                let pC = pc[c]
                var gx = 0.0, gy = 0.0, gz = 0.0
                for e in Int(cfOff[c])..<Int(cfOff[c + 1]) {
                    var f = Int(cf[e]); var s = 1.0
                    if f < 0 { f = ~f; s = -1 }
                    let o = Int(cn[e])
                    let pf: Double
                    if o >= 0 { let wP = s > 0 ? w[f] : 1 - w[f]; pf = wP * pC + (1 - wP) * pc[o] }
                    else { pf = bcType[f - nI] == 1 ? 0 : pC }
                    gx += s * pf * sf[3 * f]; gy += s * pf * sf[3 * f + 1]; gz += s * pf * sf[3 * f + 2]
                }
                let t = rAU[c] / vol[c]
                U[3 * c] -= t * gx; U[3 * c + 1] -= t * gy; U[3 * c + 2] -= t * gz
                p[c] += alphaP * pC
            }
        }
    }

    // MARK: Iterating

    /// One SIMPLE iteration, followed with a turbulence model by one pass of it.
    public func iterate() {
        gradP(p, into: gp)
        if !gradUIsCurrent { gradU(U, into: gU, storedLimiter: false) }
        momentumSetup(U, into: Ua, residual: true)
        var input = Ua, out = Ub
        for _ in 1..<max(1, options.momentumSweeps) { momentumSweep(input, old: U, into: out); swap(&input, &out) }
        // `input` holds the swept velocity; the old one becomes work space
        let old = U
        U = input
        if input == Ua { Ua = old } else { Ub = old }
        flux(U, p, into: phi)
        imbalance(phi)
        solvePressureCorrection()
        correct(U, phi)
        gradUIsCurrent = false
        if turbulent { correctTurbulence() }
        iterations += 1
    }

    /// The residuals of the present state (U, p and the coefficient fluxes phi) in double, with the
    /// viscosity as it stands. Leaves the momentum residual in `resU`, the state's own Rhie–Chow
    /// fluxes in `phiStar`, and aP, rAU and the gradients for whoever needs them next. The
    /// continuity residual is the imbalance of the Rhie–Chow fluxes, which vanishes with the
    /// pressure correction.
    @discardableResult
    public func evaluate() -> FlowResiduals {
        gradP(p, into: gp)
        gradU(U, into: gU, storedLimiter: false)
        gradUIsCurrent = false
        momentumSetup(U, into: Ua, residual: true)
        flux(U, p, into: phiStar)
        imbalance(phiStar)
        return residuals(flux: phiStar)
    }

    /// Take over a state (as from the GPU's 32-bit buffers).
    func load(U u: UnsafePointer<Float>, p q: UnsafePointer<Float>, phi f: UnsafePointer<Float>) {
        for i in 0..<(3 * nC) { U[i] = Double(u[i]) }
        for i in 0..<nC { p[i] = Double(q[i]) }
        for i in 0..<nF { phi[i] = Double(f[i]) }
    }

    /// The double-precision residuals of any velocity and pressure field on this case: the
    /// coefficient fluxes are taken from the field itself (its Rhie–Chow fluxes, settled twice).
    public func residuals(ofVelocity u: [Vec3], pressure q: [Double]) -> FlowResiduals {
        for c in 0..<nC { U[3 * c] = u[c].x; U[3 * c + 1] = u[c].y; U[3 * c + 2] = u[c].z; p[c] = q[c] }
        // each round improves the coefficient fluxes (and with them rAU) by orders of magnitude
        var r = FlowResiduals(momentum: 0, continuity: 0)
        for _ in 0..<8 {
            r = evaluate()
            for f in 0..<nF { phi[f] = phiStar[f] }
        }
        return r
    }

    /// The residuals left by the last iteration (of the state that iteration started from).
    public func residuals() -> FlowResiduals { residuals(flux: phi) }

    func residuals(flux: D) -> FlowResiduals {
        let resU = self.resU, aP = self.aP, U = self.U, b = self.b, nI = self.nI
        let r2 = sumOver(3 * nC) { resU[$0] * resU[$0] }
        let a2 = sumOver(3 * nC) { let t = aP[$0 / 3] * U[$0]; return t * t }
        let imb = sumOver(nC) { abs(b[$0]) }
        let through = sumOver(nF) { ($0 < nI ? 1 : 0.5) * abs(flux[$0]) }
        return FlowResiduals(momentum: a2 > 0 ? (r2 / a2).squareRoot() : r2.squareRoot(), continuity: through > 0 ? imb / through : imb,
                             k: turbulent ? lastResK : 0, omega: turbulent ? lastResW : 0)
    }

    /// Iterate until both residuals are below `tolerance`; returns the iterations taken.
    @discardableResult
    public func solve(tolerance: Double, maxIterations: Int, checkEvery: Int = 10) -> Int {
        let start = iterations
        while iterations - start < maxIterations {
            iterate()
            if (iterations - start) % checkEvery == 0, residuals().worst < tolerance { break }
        }
        return iterations - start
    }

    public var velocity: [Vec3] { (0..<nC).map { Vec3(U[3 * $0], U[3 * $0 + 1], U[3 * $0 + 2]) } }
    public var pressure: [Double] { (0..<nC).map { p[$0] } }
    public var fluxes: [Double] { (0..<nF).map { phi[$0] } }
    public var turbulentViscosity: [Double] { turbulent ? (0..<nC).map { nut[$0] } : [] }
    /// The effective viscosity at each boundary face (at walls with a turbulence model, from the wall function).
    public var boundaryViscosity: [Double] { (0..<(nF - nI)).map { nuEffB[$0] } }
    public var turbulentEnergy: [Double] { turbulent ? (0..<nC).map { k[$0] } : [] }
    public var specificDissipation: [Double] { turbulent ? (0..<nC).map { om[$0] } : [] }
    /// The wall shear stress over the density at each boundary face (0 where there is no wall).
    public var wallShear: [Double] {
        (0..<(nF - nI)).map { b in
            guard bcType[b] == 4 else { return 0 }
            let f = b + nI, c = Int(owner[f])
            let dx = U[3 * c] - bcU[3 * b], dy = U[3 * c + 1] - bcU[3 * b + 1], dz = U[3 * c + 2] - bcU[3 * b + 2]
            return nuEffB[b] * (dx * dx + dy * dy + dz * dz).squareRoot() * g[f] / magSf[f]
        }
    }
}
