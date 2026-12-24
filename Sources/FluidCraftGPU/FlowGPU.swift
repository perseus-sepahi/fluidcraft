import Foundation
import Metal
import Accelerate
import FluidCraftMesh

/// How far the GPU solver may be trusted to converge.
public enum FlowPrecision: String, Sendable, CaseIterable {
    /// Everything on the GPU in 32-bit. Converges until round-off stops it.
    case gpu32
    /// 32-bit on the GPU until round-off matters; from then on the CPU holds the flow in double
    /// and computes its residuals, and the GPU solves for the corrections.
    case hybrid
}

public struct FlowReport: Sendable {
    public struct Step: Sendable {
        public var iteration: Int
        public var residuals: FlowResiduals
        /// Whether the residuals were computed by the CPU in double.
        public var double: Bool
    }
    /// SIMPLE iterations run on the GPU.
    public var iterations = 0
    /// Double-precision residual evaluations on the CPU.
    public var cpuEvaluations = 0
    /// The iteration at which the double-precision coupling began; nil if it never did.
    public var switchedAt: Int?
    public var converged = false
    /// Stopped by the caller (the progress callback said so).
    public var stopped = false
    public var residuals = FlowResiduals(momentum: .infinity, continuity: .infinity)
    public var seconds = 0.0
    /// Of which on the CPU (double-precision residuals and copying).
    public var cpuSeconds = 0.0
    public var history: [Step] = []
}

/// The prototype flow solver on the Metal GPU: every operator of a SIMPLE iteration is a kernel,
/// and iterations are queued back to back with nothing read back between them.
public final class FlowGPU: @unchecked Sendable {
    public struct SolverError: Error, CustomStringConvertible { public var description: String }

    struct Params {
        var nCells: UInt32 = 0, nInternal: UInt32 = 0, nFaces: UInt32 = 0, refCell: Int32 = -1
        var nu: Float = 0, alphaU: Float = 0, alphaP: Float = 0, pTol2: Float = 0
        var flags: UInt32 = 0, k: UInt32 = 0, n: UInt32 = 0, slot: UInt32 = 0
    }

    /// What an iteration acts on: the flow itself, or a correction to the CPU's double state.
    struct Fields {
        var U: [MTLBuffer]
        var p: MTLBuffer, phi: MTLBuffer, phiCoef: MTLBuffer
        var bcU: MTLBuffer, bcP: MTLBuffer, srcU: MTLBuffer, srcC: MTLBuffer
        var dphi: MTLBuffer, Ubase: MTLBuffer, gUbase: MTLBuffer, phi0: MTLBuffer
        var correction: Bool
    }

    public let geometry: FlowGeometry
    public let options: FlowOptions
    public let device: MTLDevice
    let queue: MTLCommandQueue
    var pipes: [String: MTLComputePipelineState] = [:]
    let nC: Int, nF: Int, nI: Int, nPartial: Int
    let cfOff: MTLBuffer, cf: MTLBuffer, cn: MTLBuffer, owner: MTLBuffer, neigh: MTLBuffer, fg: MTLBuffer, vol: MTLBuffer
    let bcType: MTLBuffer, bcU: MTLBuffer, bcP: MTLBuffer
    let zeroBcU: MTLBuffer, zeroBcP: MTLBuffer, zeroCell3: MTLBuffer, zeroCell: MTLBuffer, zeroFace: MTLBuffer, zeroCell9: MTLBuffer
    let gp: MTLBuffer, gU: MTLBuffer, aP: MTLBuffer, rAU: MTLBuffer, Dp: MTLBuffer, b: MTLBuffer, diag: MTLBuffer, pc: MTLBuffer
    let r: MTLBuffer, d: MTLBuffer, q: MTLBuffer, partial: MTLBuffer, S: MTLBuffer, resU: MTLBuffer
    let aN: MTLBuffer, E: MTLBuffer, rAUc: MTLBuffer, ext: MTLBuffer
    var z: MTLBuffer, zt: MTLBuffer
    /// Effective viscosity of the cells and at the boundary faces; the velocity gradient's limiter.
    let nuEff: MTLBuffer, nuEffB: MTLBuffer, lim: MTLBuffer
    /// The momentum equation's diagonal per velocity component.
    let aD: MTLBuffer

    /// The k-ω SST model's fields on the GPU.
    final class Turbulence {
        let bcK: MTLBuffer, bcW: MTLBuffer, y: MTLBuffer, yFace: MTLBuffer, wallWeight: MTLBuffer
        var k: MTLBuffer, om: MTLBuffer, s1: MTLBuffer, s2: MTLBuffer
        let nut: MTLBuffer, gK: MTLBuffer, gW: MTLBuffer, Dk: MTLBuffer, Dw: MTLBuffer, srcK: MTLBuffer, spK: MTLBuffer
        let srcW: MTLBuffer, spW: MTLBuffer, wOm: MTLBuffer, S2: MTLBuffer, aNs: MTLBuffer, aPs: MTLBuffer, Es: MTLBuffer
        let resK: MTLBuffer, nrmK: MTLBuffer, resW: MTLBuffer, nrmW: MTLBuffer, none: MTLBuffer
        init(_ G: FlowGeometry, floats: ([Double]) throws -> MTLBuffer, make: (Int) throws -> MTLBuffer) throws {
            let n = G.nCells
            bcK = try floats(G.bcK.isEmpty ? [0] : G.bcK); bcW = try floats(G.bcOmega.isEmpty ? [0] : G.bcOmega)
            y = try floats(G.wallDistance); yFace = try floats(G.faceWallDistance.isEmpty ? [0] : G.faceWallDistance)
            wallWeight = try floats(G.wallWeight)
            k = try make(4 * n); om = try make(4 * n); s1 = try make(4 * n); s2 = try make(4 * n)
            nut = try make(4 * n); gK = try make(12 * n); gW = try make(12 * n); Dk = try make(4 * n); Dw = try make(4 * n)
            srcK = try make(4 * n); spK = try make(4 * n); srcW = try make(4 * n); spW = try make(4 * n); wOm = try make(4 * n)
            S2 = try make(4 * n); aNs = try make(4 * G.cf.count); aPs = try make(4 * n); Es = try make(4 * n)
            resK = try make(4 * n); nrmK = try make(4 * n); resW = try make(4 * n); nrmW = try make(4 * n)
            none = try floats([Double](repeating: -1, count: n))
        }
    }
    var turbulence: Turbulence?
    /// Whether `gU` holds the gradient of the present flow (a turbulence pass leaves it so).
    var gradUIsCurrent = false

    /// One coarse level of the pressure multigrid on the GPU.
    final class Level {
        let n: Int, nFaces: Int
        let cfOff: MTLBuffer, cf: MTLBuffer, cn: MTLBuffer
        let parent: MTLBuffer, childOff: MTLBuffer, child: MTLBuffer, faceChildOff: MTLBuffer, faceChild: MTLBuffer
        let coef: MTLBuffer, diag: MTLBuffer, ext: MTLBuffer, r: MTLBuffer
        var x: MTLBuffer, t: MTLBuffer
        init(_ L: PressureHierarchy.Level, ints: ([Int32]) throws -> MTLBuffer, make: (Int) throws -> MTLBuffer) throws {
            n = L.nCells; nFaces = L.nFaces
            cfOff = try ints(L.cfOff); cf = try ints(L.cf); cn = try ints(L.cn)
            parent = try ints(L.parent); childOff = try ints(L.childOff); child = try ints(L.child)
            faceChildOff = try ints(L.faceChildOff); faceChild = try ints(L.faceChild)
            coef = try make(4 * L.nFaces); diag = try make(4 * L.nCells); ext = try make(4 * L.nCells); r = try make(4 * L.nCells)
            x = try make(4 * L.nCells); t = try make(4 * L.nCells)
        }
    }
    public let hierarchy: PressureHierarchy?
    var coarse: [Level] = []
    var full: Fields
    var corr: Fields?
    /// The double state, once the coupling has begun.
    public private(set) var cpu: FlowCPU?
    public private(set) var iterations = 0
    /// Time and number of the CPU's double-precision passes since the coupling began.
    public private(set) var cpuSeconds = 0.0
    public private(set) var cpuEvaluations = 0

    public convenience init(_ c: FlowCase, options: FlowOptions = FlowOptions(), device: MTLDevice? = nil) throws {
        try self.init(geometry: FlowGeometry(c), options: options, device: device)
    }

    public init(geometry G: FlowGeometry, options: FlowOptions = FlowOptions(), device: MTLDevice? = nil, hierarchy: PressureHierarchy? = nil) throws {
        guard let dev = device ?? MTLCreateSystemDefaultDevice() else { throw SolverError(description: "This Mac has no Metal GPU.") }
        guard let queue = dev.makeCommandQueue() else { throw SolverError(description: "Could not create a Metal command queue.") }
        precondition(MemoryLayout<Params>.stride == 48, "Metal parameter layout changed")
        geometry = G; self.options = options; self.device = dev; self.queue = queue
        nC = G.nCells; nF = G.nFaces; nI = G.nInternal; nPartial = (G.nCells + 255) / 256
        let nB = max(G.nBoundary, 1), n = G.nCells, nf = G.nFaces
        func make(_ bytes: Int) throws -> MTLBuffer {
            guard let b = dev.makeBuffer(length: max(bytes, 16), options: .storageModeShared) else {
                throw SolverError(description: "Not enough GPU memory for \(n) cells.")
            }
            memset(b.contents(), 0, b.length)
            return b
        }
        func ints(_ a: [Int32]) throws -> MTLBuffer {
            let b = try make(a.count * 4)
            a.withUnsafeBytes { if let s = $0.baseAddress { b.contents().copyMemory(from: s, byteCount: $0.count) } }
            return b
        }
        func floats(_ a: [Double]) throws -> MTLBuffer {
            let b = try make(a.count * 4)
            if !a.isEmpty { vDSP_vdpsp(a, 1, b.contents().assumingMemoryBound(to: Float.self), 1, vDSP_Length(a.count)) }
            return b
        }
        cfOff = try ints(G.cfOff); cf = try ints(G.cf); cn = try ints(G.cn); owner = try ints(G.owner); neigh = try ints(G.neigh)
        var geom = [Double](repeating: 0, count: 12 * nf)
        for f in 0..<nf {
            for k in 0..<3 { geom[12 * f + k] = G.sf[3 * f + k]; geom[12 * f + 4 + k] = G.dP[3 * f + k]; geom[12 * f + 8 + k] = G.dN[3 * f + k] }
            geom[12 * f + 3] = G.g[f]; geom[12 * f + 7] = G.w[f]; geom[12 * f + 11] = G.magSf[f]
        }
        fg = try floats(geom); vol = try floats(G.vol)
        bcType = try ints(G.bcType.isEmpty ? [0] : G.bcType); bcU = try floats(G.bcU.isEmpty ? [0, 0, 0] : G.bcU)
        bcP = try floats(G.bcP.isEmpty ? [0] : G.bcP)
        zeroBcU = try make(12 * nB); zeroBcP = try make(4 * nB); zeroCell3 = try make(12 * n); zeroCell = try make(4 * n)
        zeroFace = try make(4 * nf); zeroCell9 = try make(36 * n)
        gp = try make(12 * n); gU = try make(36 * n); aP = try make(4 * n); rAU = try make(4 * n); Dp = try make(4 * nf)
        b = try make(4 * n); diag = try make(4 * n); pc = try make(4 * n); r = try make(4 * n); d = try make(4 * n); q = try make(4 * n)
        partial = try make(4 * nPartial); S = try make(32); resU = try make(12 * n)
        aN = try make(4 * G.cf.count); E = try make(12 * n); rAUc = try make(4 * n); ext = try make(4 * n)
        z = try make(4 * n); zt = try make(4 * n)
        nuEff = try make(4 * n); nuEffB = try make(4 * nB); lim = try make(12 * n); aD = try make(12 * n)
        if G.turbulence != nil { turbulence = try Turbulence(G, floats: floats, make: make) }
        self.hierarchy = options.multigrid ? (hierarchy ?? PressureHierarchy(G)) : nil
        if let h = self.hierarchy { coarse = try h.levels.dropFirst().map { try Level($0, ints: ints, make: make) } }
        let phi = try make(4 * nf)
        full = Fields(U: [try make(12 * n), try make(12 * n), try make(12 * n)], p: try make(4 * n), phi: phi, phiCoef: phi,
                      bcU: bcU, bcP: bcP, srcU: zeroCell3, srcC: zeroCell, dphi: zeroFace, Ubase: zeroCell3, gUbase: zeroCell9,
                      phi0: zeroFace, correction: false)
        let lib = try dev.makeLibrary(source: FlowKernels.source, options: MTLCompileOptions())
        for name in ["grad_p", "grad_u", "momentum", "momentum_sweep", "flux", "cg_start", "spmv", "sum_partial", "sum_final", "cg_xr",
                     "cg_d", "correct_faces", "correct_cells", "mg_coef", "mg_diag", "mg_jacobi0", "mg_jacobi", "mg_restrict", "mg_prolong",
                     "eddy_viscosity", "wall_viscosity", "turbulence_sources", "scalar_setup", "scalar_sweep"] {
            guard let f = lib.makeFunction(name: name) else { throw SolverError(description: "Missing Metal function \(name).") }
            pipes[name] = try dev.makeComputePipelineState(function: f)
        }
        // the starting state, exactly as the CPU solver sets it up (starting fluxes, and with a
        // turbulence model the eddy viscosity of the starting fields)
        let seed = FlowCPU(geometry: G, options: options, threads: nil, hierarchy: self.hierarchy)
        let nc = vDSP_Length(n)
        func put(_ src: UnsafeMutablePointer<Double>, _ dst: MTLBuffer, _ count: Int) {
            vDSP_vdpsp(src, 1, dst.contents().assumingMemoryBound(to: Float.self), 1, vDSP_Length(count))
        }
        put(seed.U, full.U[0], 3 * n); put(seed.p, full.p, n); put(seed.phi, full.phi, nf)
        put(seed.nuEff, nuEff, n); put(seed.nuEffB, nuEffB, G.nBoundary)
        if let t = turbulence {
            put(seed.k, t.k, n); put(seed.om, t.om, n); put(seed.nut, t.nut, n); put(seed.gU, gU, 9 * n); put(seed.lim, lim, 3 * n)
            gradUIsCurrent = true
        }
        _ = nc
    }

    var baseParams: Params {
        var P = Params()
        P.nCells = UInt32(nC); P.nInternal = UInt32(nI); P.nFaces = UInt32(nF); P.refCell = geometry.refCell
        P.nu = Float(geometry.nu); P.alphaU = Float(options.alphaU); P.alphaP = Float(options.alphaP)
        P.pTol2 = Float(options.pressureTolerance * options.pressureTolerance)
        P.flags = (options.linearUpwind ? 1 : 0) | (options.consistent ? 4 : 0) | (options.nonOrthogonalCorrection ? 16 : 0)
            | (options.limitedGradient ? 32 : 0)
        return P
    }

    private func run(_ enc: MTLComputeCommandEncoder, _ name: String, _ params: Params, _ buffers: [MTLBuffer], _ count: Int) {
        let pipe = pipes[name]!
        var P = params
        enc.setComputePipelineState(pipe)
        enc.setBytes(&P, length: MemoryLayout<Params>.stride, index: 0)
        for (i, buf) in buffers.enumerated() { enc.setBuffer(buf, offset: 0, index: i + 1) }
        enc.dispatchThreads(MTLSize(width: count, height: 1, depth: 1),
                            threadsPerThreadgroup: MTLSize(width: min(count, min(pipe.maxTotalThreadsPerThreadgroup, 512)), height: 1, depth: 1))
    }

    /// S[slot] = Σ a·b; `start` also keeps it as the starting value.
    private func sum(_ enc: MTLComputeCommandEncoder, _ a: MTLBuffer, _ b: MTLBuffer, slot: UInt32, start: Bool = false) {
        var P = baseParams
        P.flags = start ? 512 : 0
        P.n = UInt32(nPartial); P.slot = slot
        run(enc, "sum_partial", P, [a, b, partial], nPartial)
        run(enc, "sum_final", P, [partial, S], 1)
    }

    /// Queue z = M r: one multigrid V-cycle (or r / diag without multigrid). Returns where z will be.
    private func encodePrecondition(_ enc: MTLComputeCommandEncoder, _ rhs0: MTLBuffer) -> MTLBuffer {
        var P = baseParams
        guard !coarse.isEmpty else {
            P.n = UInt32(nC); P.nu = 1
            run(enc, "mg_jacobi0", P, [rhs0, diag, z], nC)
            return z
        }
        let sweeps = max(1, options.smoothingSweeps), nL = coarse.count + 1
        P.nu = Float(options.smoothingWeight); P.alphaU = Float(options.coarseCorrection)
        let size = [nC] + coarse.map(\.n)
        let cfo = [cfOff] + coarse.map(\.cfOff), cff = [cf] + coarse.map(\.cf), cnn = [cn] + coarse.map(\.cn)
        let coef = [Dp] + coarse.map(\.coef), dg = [diag] + coarse.map(\.diag), rhs = [rhs0] + coarse.map(\.r)
        var x = [z] + coarse.map(\.x), t = [zt] + coarse.map(\.t)
        func smooth(_ l: Int, fromZero: Bool, _ count: Int) {
            var Q = P
            Q.n = UInt32(size[l])
            var left = count
            if fromZero { run(enc, "mg_jacobi0", Q, [rhs[l], dg[l], x[l]], size[l]); left -= 1 }
            for _ in 0..<max(0, left) {
                run(enc, "mg_jacobi", Q, [cfo[l], cff[l], cnn[l], coef[l], dg[l], rhs[l], x[l], t[l]], size[l])
                swap(&x[l], &t[l])
            }
        }
        for l in 0..<(nL - 1) {
            smooth(l, fromZero: true, sweeps)
            var Q = P
            Q.n = UInt32(size[l + 1])
            let C = coarse[l]
            run(enc, "mg_restrict", Q, [C.childOff, C.child, cfo[l], cff[l], cnn[l], coef[l], dg[l], rhs[l], x[l], rhs[l + 1]], size[l + 1])
        }
        smooth(nL - 1, fromZero: true, 8)
        for l in (0..<(nL - 1)).reversed() {
            var Q = P
            Q.n = UInt32(size[l])
            run(enc, "mg_prolong", Q, [coarse[l].parent, x[l + 1], x[l]], size[l])
            smooth(l, fromZero: false, sweeps)
        }
        z = x[0]; zt = t[0]
        for (k, C) in coarse.enumerated() { C.x = x[k + 1]; C.t = t[k + 1] }
        return x[0]
    }

    /// Queue one SIMPLE iteration on `F`.
    private func encode(_ enc: MTLComputeCommandEncoder, _ F: inout Fields, residual: Bool) {
        var P = baseParams
        if F.correction { P.flags |= 8 }
        var Pg = P
        Pg.slot = 1                     // fixed pressure at outlets
        run(enc, "grad_p", Pg, [cfOff, cf, cn, fg, vol, bcType, F.bcP, F.p, gp], nC)
        if F.correction || !gradUIsCurrent { run(enc, "grad_u", P, [cfOff, cf, cn, fg, vol, bcType, F.bcU, F.U[0], gU, lim], nC) }
        var Q = P
        if residual { Q.flags |= 2 }
        run(enc, "momentum", Q, [cfOff, cf, cn, fg, vol, bcType, F.bcU, F.U[0], F.U[0], F.phiCoef, gp, gU, F.srcU,
                                 F.U[1], aP, rAU, resU, F.dphi, F.Ubase, F.gUbase, aN, E, rAUc, nuEff, nuEffB, aD], nC)
        var input = 1, out = 2
        for _ in 1..<max(1, options.momentumSweeps) {
            run(enc, "momentum_sweep", P, [cfOff, cn, aN, aD, E, F.U[input], F.U[0], F.U[out]], nC)
            swap(&input, &out)
        }
        F.U.swapAt(0, input)            // the swept velocity becomes the present one
        run(enc, "flux", P, [owner, neigh, fg, bcType, F.bcU, F.bcP, F.U[0], F.p, gp, rAU, F.phi, Dp, F.phi0, rAUc], nF)
        run(enc, "cg_start", P, [cfOff, cf, F.phi, Dp, F.srcC, b, diag, pc, r, cn, ext], nC)
        // the coarse levels' matrix values, summed from this iteration's face coefficients
        var fineCoef = Dp, fineExt = ext
        for C in coarse {
            var M = P
            M.n = UInt32(C.nFaces)
            run(enc, "mg_coef", M, [C.faceChildOff, C.faceChild, fineCoef, C.coef], C.nFaces)
            M.n = UInt32(C.n)
            run(enc, "mg_diag", M, [C.childOff, C.child, fineExt, C.cfOff, C.cf, C.coef, C.ext, C.diag], C.n)
            fineCoef = C.coef; fineExt = C.ext
        }
        var zz = encodePrecondition(enc, r)
        sum(enc, r, zz, slot: 0, start: true)
        var first = P
        first.flags = 1024
        run(enc, "cg_d", first, [S, zz, d], nC)
        var A = P
        A.n = UInt32(nC)
        for k in 0..<options.pressureIterations {
            var K = P
            K.slot = UInt32(k % 2)
            run(enc, "spmv", A, [cfOff, cf, cn, Dp, diag, d, q], nC)
            sum(enc, d, q, slot: 3)
            run(enc, "cg_xr", K, [S, d, q, pc, r], nC)
            if k == options.pressureIterations - 1 { break }
            zz = encodePrecondition(enc, r)
            sum(enc, r, zz, slot: 1 - K.slot)
            run(enc, "cg_d", K, [S, zz, d], nC)
        }
        run(enc, "correct_faces", P, [owner, neigh, bcType, Dp, pc, F.phi], nF)
        run(enc, "correct_cells", P, [cfOff, cf, cn, fg, vol, bcType, pc, rAUc, F.U[0], F.p], nC)
        gradUIsCurrent = false
        if !F.correction, turbulence != nil { encodeTurbulence(enc, velocity: F.U[0], flux: F.phi, residual: residual) }
    }

    /// Queue one pass of the turbulence model on the present flow: ω, then k, then νt.
    private func encodeTurbulence(_ enc: MTLComputeCommandEncoder, velocity U: MTLBuffer, flux phi: MTLBuffer, residual: Bool) {
        guard let t = turbulence else { return }
        let P = baseParams
        run(enc, "grad_u", P, [cfOff, cf, cn, fg, vol, bcType, bcU, U, gU, lim], nC)
        var Pg = P
        Pg.slot = 0                     // fixed k and ω at inlets
        run(enc, "grad_p", Pg, [cfOff, cf, cn, fg, vol, bcType, t.bcK, t.k, t.gK], nC)
        run(enc, "grad_p", Pg, [cfOff, cf, cn, fg, vol, bcType, t.bcW, t.om, t.gW], nC)
        run(enc, "turbulence_sources", P, [cfOff, cf, cn, fg, vol, bcType, bcU, phi, U, gU, t.k, t.om, t.y, t.yFace, t.wallWeight, t.nut,
                                           nuEffB, t.gK, t.gW, t.Dk, t.Dw, t.srcK, t.spK, t.srcW, t.spW, t.wOm, t.S2], nC)
        var Q = P
        Q.alphaU = Float(options.alphaTurbulence)
        var Qr = Q
        if residual { Qr.flags |= 2 }
        func solve(_ psi: MTLBuffer, _ Dc: MTLBuffer, _ gr: MTLBuffer, _ src: MTLBuffer, _ sp: MTLBuffer, _ bc: MTLBuffer, _ held: MTLBuffer,
                   _ res: MTLBuffer, _ nrm: MTLBuffer) -> MTLBuffer {
            run(enc, "scalar_setup", Qr, [cfOff, cf, cn, fg, bcType, phi, psi, Dc, gr, src, sp, bc, held, t.s1, t.aNs, t.aPs, t.Es, res, nrm], nC)
            var input = t.s1, out = t.s2
            for _ in 1..<max(1, options.turbulenceSweeps) {
                run(enc, "scalar_sweep", Q, [cfOff, cn, t.aNs, t.aPs, t.Es, held, input, psi, out], nC)
                swap(&input, &out)
            }
            // `input` holds the new field; the old one becomes work space
            if input === t.s1 { t.s1 = psi } else { t.s2 = psi }
            return input
        }
        t.om = solve(t.om, t.Dw, t.gW, t.srcW, t.spW, t.bcW, t.wOm, t.resW, t.nrmW)
        t.k = solve(t.k, t.Dk, t.gK, t.srcK, t.spK, t.bcK, t.none, t.resK, t.nrmK)
        run(enc, "eddy_viscosity", P, [t.k, t.om, t.y, t.S2, t.nut, nuEff], nC)
        run(enc, "wall_viscosity", P, [owner, fg, bcType, bcU, U, t.yFace, nuEff, nuEffB], nF - nI)
        gradUIsCurrent = true
    }

    private func runIterations(_ n: Int, on F: inout Fields) {
        guard n > 0, let cb = queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else { return }
        for k in 0..<n { encode(enc, &F, residual: k == n - 1) }
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        iterations += n
    }

    /// Run `n` iterations in 32-bit on the GPU and wait for them.
    public func iterate(_ n: Int = 1) { runIterations(n, on: &full) }

    private func f32(_ b: MTLBuffer) -> UnsafeMutablePointer<Float> { b.contents().assumingMemoryBound(to: Float.self) }

    /// The residuals left by the last 32-bit iteration (of the state that iteration started from),
    /// summed in double from the GPU's 32-bit values.
    public func residuals() -> FlowResiduals {
        let res = f32(resU), a = f32(aP), u = f32(full.U[0]), imb = f32(b), phi = f32(full.phi)
        var r2 = 0.0, a2 = 0.0, sumB = 0.0, through = 0.0
        for c in 0..<nC {
            for k in 0..<3 {
                let t = Double(res[3 * c + k]); r2 += t * t
                let v = Double(a[c]) * Double(u[3 * c + k]); a2 += v * v
            }
            sumB += abs(Double(imb[c]))
        }
        for f in 0..<nF { through += (f < nI ? 1 : 0.5) * abs(Double(phi[f])) }
        var out = FlowResiduals(momentum: a2 > 0 ? (r2 / a2).squareRoot() : r2.squareRoot(), continuity: through > 0 ? sumB / through : sumB)
        if let t = turbulence {
            func norm(_ res: MTLBuffer, _ nrm: MTLBuffer) -> Double {
                let r = f32(res), q = f32(nrm)
                var x = 0.0, y = 0.0
                for c in 0..<nC { x += Double(r[c]) * Double(r[c]); y += Double(q[c]) * Double(q[c]) }
                return y > 0 ? (x / y).squareRoot() : x.squareRoot()
            }
            out.k = norm(t.resK, t.nrmK); out.omega = norm(t.resW, t.nrmW)
        }
        return out
    }

    // MARK: Double-precision coupling

    private func makeCorrectionFields() throws -> Fields {
        func make(_ bytes: Int) throws -> MTLBuffer {
            guard let b = device.makeBuffer(length: max(bytes, 16), options: .storageModeShared) else {
                throw SolverError(description: "Not enough GPU memory for the double-precision coupling.")
            }
            memset(b.contents(), 0, b.length)
            return b
        }
        let n = nC, ephi = try make(4 * nF)
        return Fields(U: [try make(12 * n), try make(12 * n), try make(12 * n)], p: try make(4 * n), phi: ephi, phiCoef: try make(4 * nF),
                      bcU: zeroBcU, bcP: zeroBcP, srcU: try make(12 * n), srcC: try make(4 * n), dphi: ephi, Ubase: try make(12 * n),
                      gUbase: try make(36 * n), phi0: try make(4 * nF), correction: true)
    }

    /// Hand the flow to the CPU in double. From here on `correct` advances it.
    public func beginCoupling(threads: Int? = nil) throws {
        guard cpu == nil else { return }
        let c = FlowCPU(geometry: geometry, options: options, threads: threads, hierarchy: hierarchy)
        c.load(U: f32(full.U[0]), p: f32(full.p), phi: f32(full.phi))
        cpu = c
        corr = try makeCorrectionFields()
        takeViscosity()
    }

    /// The CPU's copy of the effective viscosity, which the GPU's turbulence passes own.
    private func takeViscosity() {
        guard let cpu else { return }
        vDSP_vspdp(f32(nuEff), 1, cpu.nuEff, 1, vDSP_Length(nC))
        vDSP_vspdp(f32(nuEffB), 1, cpu.nuEffB, 1, vDSP_Length(geometry.nBoundary))
    }

    /// With a turbulence model: `passes` passes of it in 32-bit on the CPU's flow, as it stands.
    private func turbulencePasses(_ passes: Int) {
        guard let cpu, turbulence != nil, passes > 0 else { return }
        vDSP_vdpsp(cpu.U, 1, f32(full.U[0]), 1, vDSP_Length(3 * nC))
        vDSP_vdpsp(cpu.phi, 1, f32(full.phi), 1, vDSP_Length(nF))
        guard let cb = queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else { return }
        for k in 0..<passes { encodeTurbulence(enc, velocity: full.U[0], flux: full.phi, residual: k == passes - 1) }
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        takeViscosity()
    }

    /// One cycle of the coupling: the CPU computes the residuals of its state in double; the GPU
    /// runs `iterations` SIMPLE iterations in 32-bit on the correction to that state; the CPU adds
    /// the correction in double. Returns the residuals the cycle started from.
    @discardableResult
    public func correct(iterations n: Int, unless stop: (FlowResiduals) -> Bool = { _ in false }) -> FlowResiduals {
        guard let cpu, var F = corr else { return FlowResiduals(momentum: .infinity, continuity: .infinity) }
        let c0 = Date()
        var res = cpu.evaluate()                       // resU, aP, rAU, gU, phiStar; b = imbalance of phiStar
        cpuEvaluations += 1
        if turbulence != nil { let t = residuals(); res.k = t.k; res.omega = t.omega }     // from the last turbulence pass, 32-bit
        if n <= 0 || stop(res) { cpuSeconds += Date().timeIntervalSince(c0); return res }
        let nc = vDSP_Length(nC), nf = vDSP_Length(nF)
        // the base state's Rhie–Chow flux minus its coefficient flux (cpu.Dp is free to hold it here)
        vDSP_vsubD(cpu.phi, 1, cpu.phiStar, 1, cpu.Dp, 1, nf)
        vDSP_vdpsp(cpu.Dp, 1, f32(F.phi0), 1, nf)
        cpu.imbalance(cpu.phi)                                           // b = −(net coefficient flux out)
        vDSP_vdpsp(cpu.b, 1, f32(F.srcC), 1, nc)
        vDSP_vdpsp(cpu.resU, 1, f32(F.srcU), 1, 3 * nc)
        vDSP_vdpsp(cpu.phi, 1, f32(F.phiCoef), 1, nf)
        vDSP_vdpsp(cpu.U, 1, f32(F.Ubase), 1, 3 * nc)
        vDSP_vdpsp(cpu.gU, 1, f32(F.gUbase), 1, 9 * nc)
        if options.limitedGradient { vDSP_vdpsp(cpu.lim, 1, f32(lim), 1, 3 * nc) }      // the corrections take the flow's limiter
        for buf in F.U { memset(buf.contents(), 0, 12 * nC) }
        memset(F.p.contents(), 0, 4 * nC)
        memset(F.phi.contents(), 0, 4 * nF)
        cpuSeconds += Date().timeIntervalSince(c0)
        runIterations(n, on: &F)
        corr = F
        // the state takes the correction, in double
        let c1 = Date()
        let eU = f32(F.U[0]), ep = f32(F.p), ephi = f32(F.phi)
        for i in 0..<(3 * nC) { cpu.U[i] += Double(eU[i]) }
        for i in 0..<nC { cpu.p[i] += Double(ep[i]) }
        for i in 0..<nF { cpu.phi[i] += Double(ephi[i]) }
        cpuSeconds += Date().timeIntervalSince(c1)
        turbulencePasses(n)
        return res
    }

    /// Iterate until both residuals are below `tolerance`.
    ///
    /// - `checkEvery`: 32-bit iterations between looks at the residuals.
    /// - `cycle`: GPU iterations per double-precision residual once the coupling has begun (at most
    ///   10 with a turbulence model: the eddy viscosity is frozen during a cycle and updated after it,
    ///   by as many turbulence passes in 32-bit).
    /// - `coupleBelow`: with `.hybrid`, the residual below which the coupling begins (it also
    ///   begins when the 32-bit residuals stop falling).
    /// - `progress`: called with every look at the residuals; return false to stop there.
    public func solve(tolerance: Double, maxIterations: Int, precision: FlowPrecision = .hybrid, checkEvery: Int = 20,
                      cycle: Int = 40, coupleBelow: Double = 1e-4, threads: Int? = nil,
                      progress: ((FlowReport.Step) -> Bool)? = nil) throws -> FlowReport {
        var report = FlowReport()
        let t0 = Date(), startIterations = iterations
        var recent: [Double] = []
        var stalled = false
        while cpu == nil && iterations - startIterations < maxIterations {
            iterate(min(checkEvery, maxIterations - (iterations - startIterations)))
            let r = residuals()
            report.residuals = r
            report.history.append(.init(iteration: iterations - startIterations, residuals: r, double: false))
            if let progress, !progress(report.history[report.history.count - 1]) { report.stopped = true; break }
            if r.worst < tolerance { report.converged = true; break }
            // not a tenth better than three looks ago: round-off has been reached
            recent.append(r.worst)
            if recent.count > 3, !(r.worst < 0.9 * recent[recent.count - 4]) { stalled = true }
            if !r.worst.isFinite { break }
            if precision == .hybrid, stalled || r.worst < coupleBelow {
                try beginCoupling(threads: threads)
                report.switchedAt = iterations - startIterations
            } else if stalled { break }
        }
        if cpu != nil, !report.converged, !report.stopped {
            let cpu0 = cpuSeconds, eval0 = cpuEvaluations
            var best = Double.infinity, sinceBest = 0
            while true {
                let n = max(0, min(turbulence != nil ? min(cycle, 10) : cycle, maxIterations - (iterations - startIterations)))
                var done = false
                let at = iterations - startIterations
                let r = correct(iterations: n) { r in
                    if r.worst < tolerance { report.converged = true; done = true }
                    if r.worst < 0.9 * best { best = r.worst; sinceBest = 0 } else { sinceBest += 1 }
                    // four cycles without gaining a tenth: as far as it goes
                    if sinceBest >= 4 || !r.worst.isFinite { done = true }
                    return done
                }
                report.residuals = r
                report.history.append(.init(iteration: at, residuals: r, double: true))
                if let progress, !progress(report.history[report.history.count - 1]) { report.stopped = true; break }
                if done || n == 0 { break }
            }
            report.cpuSeconds = cpuSeconds - cpu0
            report.cpuEvaluations = cpuEvaluations - eval0
        }
        report.iterations = iterations - startIterations
        report.seconds = Date().timeIntervalSince(t0)
        return report
    }

    public var velocity: [Vec3] {
        if let cpu { return cpu.velocity }
        let u = f32(full.U[0])
        return (0..<nC).map { Vec3(Double(u[3 * $0]), Double(u[3 * $0 + 1]), Double(u[3 * $0 + 2])) }
    }

    public var pressure: [Double] {
        if let cpu { return cpu.pressure }
        let q = f32(full.p)
        return (0..<nC).map { Double(q[$0]) }
    }

    public var turbulentViscosity: [Double] {
        guard let t = turbulence else { return [] }
        let q = f32(t.nut)
        return (0..<nC).map { Double(q[$0]) }
    }

    /// The face fluxes (m³/s, owner to neighbour).
    public var fluxes: [Double] {
        if let cpu { return cpu.fluxes }
        let q = f32(full.phi)
        return (0..<nF).map { Double(q[$0]) }
    }

    /// The effective viscosity at each boundary face (at walls with a turbulence model, from the wall function).
    public var boundaryViscosity: [Double] {
        let q = f32(nuEffB)
        return (0..<geometry.nBoundary).map { Double(q[$0]) }
    }

    public var turbulentEnergy: [Double] {
        guard let t = turbulence else { return [] }
        let q = f32(t.k)
        return (0..<nC).map { Double(q[$0]) }
    }

    public var specificDissipation: [Double] {
        guard let t = turbulence else { return [] }
        let q = f32(t.om)
        return (0..<nC).map { Double(q[$0]) }
    }

    /// The wall shear stress over the density at each boundary face (0 where there is no wall).
    public var wallShear: [Double] {
        let u = velocity, nb = f32(nuEffB), G = geometry
        return (0..<G.nBoundary).map { b in
            guard G.bcType[b] == 4 else { return 0 }
            let f = b + nI, d = u[Int(G.owner[f])] - Vec3(G.bcU[3 * b], G.bcU[3 * b + 1], G.bcU[3 * b + 2])
            return Double(nb[b]) * norm(d) * G.g[f] / G.magSf[f]
        }
    }
}
