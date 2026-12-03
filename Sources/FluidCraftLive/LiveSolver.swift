import Foundation
import Metal
import FluidCraftMesh

/// The live preview's GPU solver: runs the lattice on Metal and draws slices of it.
public final class LiveSolver: @unchecked Sendable {
    public enum Field: Int, CaseIterable, Identifiable, Sendable {
        case speed = 0, vorticity = 1, pressure = 2
        public var id: Int { rawValue }
        public var title: String {
            switch self {
            case .speed: return "Speed"
            case .vorticity: return "Vorticity"
            case .pressure: return "Pressure"
            }
        }
        public var unit: String {
            switch self {
            case .speed: return "m/s"
            case .vorticity: return "1/s"
            case .pressure: return "Pa"
            }
        }
    }

    public struct SolverError: Error, CustomStringConvertible { public var description: String }

    /// How the populations are kept in GPU memory. Arithmetic is 32-bit either way; 16-bit storage
    /// halves the memory a step reads and writes (the step is limited by memory bandwidth) and the
    /// memory a lattice needs.
    public enum Storage: Sendable {
        case float32, float16
        var bytes: Int { self == .float16 ? 2 : 4 }
    }

    struct Params {
        var nx: UInt32, ny: UInt32, nz: UInt32, n: UInt32
        var tau0: Float, cs2: Float, uScale: Float, writeMacro: UInt32 = 1
    }

    struct RenderParams {
        var nx: UInt32, ny: UInt32, nz: UInt32, dims: UInt32
        var normal: UInt32, slice: UInt32, field: UInt32, nstops: UInt32
        var vmin: Float, vmax: Float, ox: Float, oy: Float
        var scale: Float, width: UInt32, height: UInt32, pad: UInt32 = 0
        var background: SIMD4<Float>
        var solid: SIMD4<Float>
    }

    public let lattice: LiveLattice
    public let device: MTLDevice
    let queue: MTLCommandQueue
    let stepPipeline: MTLComputePipelineState
    let initPipeline: MTLComputePipelineState
    let renderPipeline: MTLComputePipelineState
    var fA: MTLBuffer, fB: MTLBuffer
    let flagBuffer: MTLBuffer, velocityBuffer: MTLBuffer, axisBuffer: MTLBuffer, spongeBuffer: MTLBuffer
    /// Per node: velocity (lattice axes) and density; density 0 marks a non-fluid node.
    public let macro: MTLBuffer
    let q: Int
    public let storage: Storage

    /// Multiplies every boundary velocity (the inlet-speed slider).
    public var speedScale: Float = 1
    /// Boundary velocities rise smoothly from zero over this many steps after a reset, so the
    /// flow starts without the pressure shock of an impulsive start.
    public var rampSteps = 1500
    /// Smagorinsky constant.
    public var smagorinsky: Float = 0.15
    public private(set) var steps = 0

    public init(lattice: LiveLattice, storage: Storage = .float16, device: MTLDevice? = nil) throws {
        guard let dev = device ?? MTLCreateSystemDefaultDevice() else { throw SolverError(description: "This Mac has no Metal GPU.") }
        precondition(MemoryLayout<Params>.size == 32 && MemoryLayout<RenderParams>.size == 96, "Metal parameter layout changed")
        self.lattice = lattice
        self.storage = storage
        self.device = dev
        guard let queue = dev.makeCommandQueue() else { throw SolverError(description: "Could not create a Metal command queue.") }
        self.queue = queue
        let options = MTLCompileOptions()
        options.preprocessorMacros = ["FP16": NSNumber(value: storage == .float16 ? 1 : 0)]
        let lib = try dev.makeLibrary(source: LiveKernels.source, options: options)
        func pipeline(_ name: String) throws -> MTLComputePipelineState {
            guard let f = lib.makeFunction(name: name) else { throw SolverError(description: "Missing Metal function \(name).") }
            return try dev.makeComputePipelineState(function: f)
        }
        stepPipeline = try pipeline(lattice.dimensions == 2 ? "step2" : "step3")
        initPipeline = try pipeline("initialize")
        renderPipeline = try pipeline("renderSlice")
        q = lattice.dimensions == 2 ? 9 : 19
        let n = lattice.count
        func buffer(_ length: Int) throws -> MTLBuffer {
            guard let b = dev.makeBuffer(length: max(length, 16), options: .storageModeShared) else {
                throw SolverError(description: "Not enough GPU memory for a \(n)-node lattice.")
            }
            return b
        }
        fA = try buffer(n * q * storage.bytes)
        fB = try buffer(n * q * storage.bytes)
        flagBuffer = try buffer(n)
        velocityBuffer = try buffer(n * 16)
        axisBuffer = try buffer(n)
        spongeBuffer = try buffer(n * 4)
        macro = try buffer(n * 16)
        lattice.flags.withUnsafeBytes { flagBuffer.contents().copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
        lattice.velocity.withUnsafeBytes { velocityBuffer.contents().copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
        lattice.normalAxis.withUnsafeBytes { axisBuffer.contents().copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
        lattice.sponge.withUnsafeBytes { spongeBuffer.contents().copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
        reset()
    }

    var params: Params { params(atStep: steps) }

    func params(atStep k: Int) -> Params {
        let x = rampSteps > 0 ? min(1, Float(k) / Float(rampSteps)) : 1
        let ramp = x * x * (3 - 2 * x)
        return Params(nx: UInt32(lattice.nx), ny: UInt32(lattice.ny), nz: UInt32(lattice.nz), n: UInt32(lattice.count),
                      tau0: Float(lattice.tau), cs2: smagorinsky * smagorinsky, uScale: speedScale * ramp)
    }

    func dispatch1D(_ e: MTLComputeCommandEncoder, _ p: MTLComputePipelineState) {
        let w = min(p.maxTotalThreadsPerThreadgroup, 256)
        e.dispatchThreads(MTLSize(width: lattice.count, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: w, height: 1, depth: 1))
    }

    /// Start again from the initial state (uniform inlet velocity, or rest).
    public func reset() {
        guard let cb = queue.makeCommandBuffer(), let e = cb.makeComputeCommandEncoder() else { return }
        steps = 0
        var p = params
        // from rest when the boundaries ramp up; otherwise from the mean inlet velocity
        var u0 = SIMD4<Float>(rampSteps > 0 ? .zero : lattice.initialVelocity * speedScale, 0)
        var nine: UInt32 = q == 9 ? 1 : 0
        e.setComputePipelineState(initPipeline)
        e.setBuffer(fA, offset: 0, index: 0); e.setBuffer(fB, offset: 0, index: 1)
        e.setBuffer(flagBuffer, offset: 0, index: 2); e.setBuffer(macro, offset: 0, index: 3)
        e.setBytes(&p, length: MemoryLayout<Params>.size, index: 4)
        e.setBytes(&u0, length: 16, index: 5)
        e.setBytes(&nine, length: 4, index: 6)
        dispatch1D(e, initPipeline)
        e.endEncoding()
        cb.commit(); cb.waitUntilCompleted()
        steps = 0
    }

    /// Add `n` lattice steps to a command buffer.
    public func encodeSteps(_ n: Int, into cb: MTLCommandBuffer) {
        guard n > 0, let e = cb.makeComputeCommandEncoder() else { return }
        e.setComputePipelineState(stepPipeline)
        e.setBuffer(flagBuffer, offset: 0, index: 2); e.setBuffer(velocityBuffer, offset: 0, index: 3)
        e.setBuffer(axisBuffer, offset: 0, index: 4); e.setBuffer(macro, offset: 0, index: 5)
        e.setBuffer(spongeBuffer, offset: 0, index: 7)
        for k in 0..<n {
            var p = params(atStep: steps + k)
            p.writeMacro = k == n - 1 ? 1 : 0     // velocity and density for drawing and reading back
            e.setBytes(&p, length: MemoryLayout<Params>.size, index: 6)
            e.setBuffer(fA, offset: 0, index: 0); e.setBuffer(fB, offset: 0, index: 1)
            dispatch1D(e, stepPipeline)
            swap(&fA, &fB)
        }
        e.endEncoding()
        steps += n
    }

    public func makeCommandBuffer() -> MTLCommandBuffer? { queue.makeCommandBuffer() }

    /// Run `n` steps and wait (tests, batch use).
    public func run(steps n: Int, batch: Int = 400) {
        var left = n
        while left > 0 {
            let k = min(batch, left)
            guard let cb = queue.makeCommandBuffer() else { return }
            encodeSteps(k, into: cb)
            cb.commit(); cb.waitUntilCompleted()
            left -= k
        }
    }

    /// Lattice axes shown on a slice with the given normal (2D: always x across, y up).
    public func sliceAxes(normal: Int) -> (h: Int, v: Int) {
        if lattice.dimensions == 2 { return (0, 1) }
        switch normal { case 0: return (1, 2); case 1: return (0, 2); default: return (0, 1) }
    }

    func count(_ axis: Int) -> Int { [lattice.nx, lattice.ny, lattice.nz][axis] }

    /// Pixels per lattice spacing and the pixel position of lattice point (0, 0) for a view of
    /// the slice: aspect-fit at zoom 1, magnified `zoom` times about `centre` (lattice units).
    public func viewTransform(normal: Int, width: Float, height: Float, zoom: Float, centre: SIMD2<Float>?) -> (scale: Float, ox: Float, oy: Float) {
        let (h, v) = sliceAxes(normal: normal)
        let nh = Float(count(h) - 1), nv = Float(count(v) - 1)
        let scale = min(width / max(nh, 1), height / max(nv, 1)) * 0.96 * max(zoom, 0.1)
        let c = centre ?? SIMD2(nh / 2, nv / 2)
        return (scale, width / 2 - c.x * scale, height / 2 - c.y * scale)
    }

    /// Draw a slice into `texture`. `range` is in lattice units (see `physicalScale`).
    public func encodeRender(into texture: MTLTexture, commandBuffer cb: MTLCommandBuffer, field: Field, normal: Int, slice: Int,
                             range: ClosedRange<Float>, stops: [SIMD3<Float>], background: SIMD4<Float>, solid: SIMD4<Float>,
                             zoom: Float = 1, centre: SIMD2<Float>? = nil) {
        guard let e = cb.makeComputeCommandEncoder(), stops.count >= 2 else { return }
        let W = Float(texture.width), H = Float(texture.height)
        let t = viewTransform(normal: normal, width: W, height: H, zoom: zoom, centre: centre)
        var r = RenderParams(nx: UInt32(lattice.nx), ny: UInt32(lattice.ny), nz: UInt32(lattice.nz), dims: UInt32(lattice.dimensions),
                             normal: UInt32(normal), slice: UInt32(max(0, min(slice, count(normal) - 1))), field: UInt32(field.rawValue),
                             nstops: UInt32(stops.count), vmin: range.lowerBound, vmax: range.upperBound,
                             ox: t.ox, oy: t.oy, scale: t.scale,
                             width: UInt32(texture.width), height: UInt32(texture.height), background: background, solid: solid)
        var s = stops.map { SIMD4<Float>($0, 1) }
        e.setComputePipelineState(renderPipeline)
        e.setBuffer(macro, offset: 0, index: 0)
        e.setBytes(&s, length: s.count * 16, index: 1)
        e.setBytes(&r, length: MemoryLayout<RenderParams>.size, index: 2)
        e.setTexture(texture, index: 0)
        let tg = MTLSize(width: 16, height: 16, depth: 1)
        e.dispatchThreads(MTLSize(width: texture.width, height: texture.height, depth: 1), threadsPerThreadgroup: tg)
        e.endEncoding()
    }

    // MARK: Reading values (CPU)

    public var macroValues: UnsafeBufferPointer<SIMD4<Float>> {
        UnsafeBufferPointer(start: macro.contents().bindMemory(to: SIMD4<Float>.self, capacity: lattice.count), count: lattice.count)
    }

    /// Lattice velocity and density at a node (density 0: not fluid).
    public func node(_ x: Int, _ y: Int, _ z: Int = 0) -> SIMD4<Float> { macroValues[lattice.index(x, y, z)] }

    /// Values of a field on a slice, lattice units, NaN at non-fluid nodes; row-major, `h` fastest.
    public func slice(_ field: Field, normal: Int, at index: Int) -> (values: [Float], width: Int, height: Int) {
        let (h, v) = sliceAxes(normal: normal)
        let nh = count(h), nv = count(v)
        let m = macroValues
        func at(_ a: Int, _ b: Int) -> SIMD4<Float> {
            var c = [0, 0, 0]; c[h] = a; c[v] = b
            if lattice.dimensions == 3 { c[normal] = max(0, min(index, count(normal) - 1)) }
            return m[lattice.index(c[0], c[1], c[2])]
        }
        func comp(_ s: SIMD4<Float>, _ axis: Int) -> Float { axis == 0 ? s.x : (axis == 1 ? s.y : s.z) }
        var out = [Float](repeating: .nan, count: nh * nv)
        for b in 0..<nv { for a in 0..<nh {
            let s = at(a, b)
            guard s.w != 0 else { continue }
            switch field {
            case .speed: out[a + nh * b] = (s.x * s.x + s.y * s.y + s.z * s.z).squareRoot()
            case .pressure: out[a + nh * b] = (s.w - 1) / 3
            case .vorticity:
                var a0 = max(a - 1, 0), a1 = min(a + 1, nh - 1), b0 = max(b - 1, 0), b1 = min(b + 1, nv - 1)
                var l = at(a0, b), r = at(a1, b), d = at(a, b0), u = at(a, b1)
                if l.w == 0 { l = s; a0 = a }; if r.w == 0 { r = s; a1 = a }
                if d.w == 0 { d = s; b0 = b }; if u.w == 0 { u = s; b1 = b }
                let dvdh = a1 > a0 ? (comp(r, v) - comp(l, v)) / Float(a1 - a0) : 0
                let dudv = b1 > b0 ? (comp(u, h) - comp(d, h)) / Float(b1 - b0) : 0
                out[a + nh * b] = dvdh - dudv
            }
        }}
        return (out, nh, nv)
    }

    /// Multiply a lattice-unit value of `field` by this to get SI units.
    public func physicalScale(_ field: Field) -> Double {
        switch field {
        case .speed: return lattice.velocityScale
        case .vorticity: return lattice.velocityScale / lattice.dx
        case .pressure: return lattice.pressureScale
        }
    }

    /// Velocity [m/s, world axes] and gauge pressure [Pa] at world points: trilinear between the
    /// surrounding fluid nodes (solid ones left out and the weights renormalised), or the nearest
    /// fluid node within two spacings; nil farther from the fluid. Uses the last drawn step.
    public func sample(_ points: [Vec3]) -> [(u: Vec3, p: Double)?] {
        let L = lattice, m = macroValues
        let d = L.dimensions == 3 ? 3 : 2
        func value(_ x: Int, _ y: Int, _ z: Int) -> SIMD4<Float>? {
            guard x >= 0, y >= 0, z >= 0, x < L.nx, y < L.ny, z < L.nz else { return nil }
            let v = m[L.index(x, y, z)]
            return v.w != 0 ? v : nil
        }
        func physical(_ u: SIMD3<Double>, _ rho: Double) -> (u: Vec3, p: Double) {
            var U = Vec3.zero
            for k in 0..<d { U[L.axes[k]] = u[k] * L.velocityScale }
            return (U, (rho - 1) / 3 * L.pressureScale)
        }
        return points.map { pt in
            var c = [0.0, 0.0, 0.0]
            for k in 0..<d { c[k] = (pt[L.axes[k]] - L.origin[L.axes[k]]) / L.dx }
            let base = c.map { Int(floor($0)) }, f = (0..<3).map { c[$0] - Double(base[$0]) }
            var wsum = 0.0, rho = 0.0, u = SIMD3<Double>(0, 0, 0)
            for dk in 0...(d == 3 ? 1 : 0) { for dj in 0...1 { for di in 0...1 {
                guard let v = value(base[0] + di, base[1] + dj, d == 3 ? base[2] + dk : 0) else { continue }
                let w = (di == 0 ? 1 - f[0] : f[0]) * (dj == 0 ? 1 - f[1] : f[1]) * (d == 3 ? (dk == 0 ? 1 - f[2] : f[2]) : 1)
                wsum += w; rho += w * Double(v.w); u += w * SIMD3(Double(v.x), Double(v.y), Double(v.z))
            }}}
            if wsum > 1e-9 { return physical(u / wsum, rho / wsum) }
            // next to a wall the surrounding nodes can all be solid: take the nearest fluid node
            let r = (0..<3).map { Int(c[$0].rounded()) }
            var best: (SIMD4<Float>, Double)? = nil
            for dz in (d == 3 ? -2 : 0)...(d == 3 ? 2 : 0) { for dy in -2...2 { for dx in -2...2 {
                guard let v = value(r[0] + dx, r[1] + dy, d == 3 ? r[2] + dz : 0) else { continue }
                let dist = pow(Double(r[0] + dx) - c[0], 2) + pow(Double(r[1] + dy) - c[1], 2) + (d == 3 ? pow(Double(r[2] + dz) - c[2], 2) : 0)
                if best == nil || dist < best!.1 { best = (v, dist) }
            }}}
            guard let v = best?.0 else { return nil }
            return physical(SIMD3(Double(v.x), Double(v.y), Double(v.z)), Double(v.w))
        }
    }

    /// Seconds of flow simulated so far.
    public var flowTime: Double { Double(steps) * lattice.timeStep }

    /// False once the lattice has blown up (NaN or runaway density at sampled nodes).
    public var isHealthy: Bool {
        let m = macroValues
        let stride = max(1, lattice.count / 4096)
        for i in Swift.stride(from: 0, to: m.count, by: stride) where m[i].w != 0 {
            let s = m[i]
            if !(s.w.isFinite && s.w > 0.2 && s.w < 5 && s.x.isFinite && s.y.isFinite && s.z.isFinite) { return false }
        }
        return true
    }
}
