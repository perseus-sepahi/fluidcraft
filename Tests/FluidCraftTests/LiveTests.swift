import Testing
import Foundation
import Metal
@testable import FluidCraftMesh
@testable import FluidCraftSolver
@testable import FluidCraftFoam
@testable import FluidCraftLive

/// A Metal GPU (some virtual Macs, such as CI runners, have none).
let hasMetal = MTLCreateSystemDefaultDevice() != nil

/// The live preview's lattice Boltzmann solver on the Metal GPU, checked against exact and
/// published results.
@Suite(.serialized, .enabled(if: hasMetal)) struct LiveSolverTests {
    /// 2D channel between bounce-back walls, uniform inlet, fixed-pressure outlet: the developed
    /// profile is the Poiseuille parabola and every section carries the same flow.
    @Test func channelDevelopsPoiseuilleProfile() throws {
        let nx = 160, ny = 34, U: Float = 0.05
        var flags = [UInt8](repeating: LiveLattice.Node.fluid.rawValue, count: nx * ny)
        var vel = [SIMD4<Float>](repeating: .zero, count: nx * ny)
        for y in 0..<ny { for x in 0..<nx {
            let i = x + nx * y
            if y == 0 || y == ny - 1 { flags[i] = LiveLattice.Node.wall.rawValue }
            else if x == 0 { flags[i] = LiveLattice.Node.inlet.rawValue; vel[i] = SIMD4(U, 0, 0, 0) }
            else if x == nx - 1 { flags[i] = LiveLattice.Node.outlet.rawValue }
        }}
        let lat = LiveLattice(dimensions: 2, nx: nx, ny: ny, nz: 1, flags: flags, velocity: vel, tau: 0.65)
        let s = try LiveSolver(lattice: lat)
        s.smagorinsky = 0     // laminar: the exact solution has no eddy viscosity
        s.reset()
        s.run(steps: 30_000)
        let healthy = s.isHealthy
        #expect(healthy)
        // walls half-way between the ghost rows and the first fluid rows: y = 0.5 and ny - 1.5
        let H = Float(ny - 2)
        func flow(_ x: Int) -> Float { (1..<(ny - 1)).reduce(0) { $0 + s.node(x, $1).x } }
        let q40 = flow(40), q130 = flow(130)
        #expect(abs(q40 - q130) / q130 < 0.01, "flow \(q40) vs \(q130)")
        let mean = q130 / H
        let centre = (s.node(130, 16).x + s.node(130, 17).x) / 2
        #expect(abs(centre / mean - 1.5) < 0.03, "centre/mean \(centre / mean)")
        var worst: Float = 0
        for y in 1..<(ny - 1) {
            let eta = (Float(y) - 0.5) / H
            worst = max(worst, abs(s.node(130, y).x - 6 * mean * eta * (1 - eta)))
        }
        #expect(worst < 0.03 * 1.5 * mean, "largest deviation from the parabola \(worst / (1.5 * mean))")
    }

    /// The GPU's 32-bit arithmetic, with populations stored in 32 or 16 bits, against an
    /// independent double-precision CPU implementation of the same scheme (D2Q9, regularized BGK,
    /// the same boundary rules and start-up ramp) on the channel: how much the reduced precision
    /// changes the result, next to the scheme's own error.
    @Test func reducedPrecisionMatchesDoubleReference() throws {
        let nx = 160, ny = 34, n = nx * ny, U = 0.05, tau = 0.65, steps = 30_000, ramp = 1500
        var flags = [UInt8](repeating: 0, count: n)
        var vel = [SIMD4<Float>](repeating: .zero, count: n)
        for y in 0..<ny { for x in 0..<nx {
            let i = x + nx * y
            if y == 0 || y == ny - 1 { flags[i] = 1 }
            else if x == 0 { flags[i] = 2; vel[i] = SIMD4(Float(U), 0, 0, 0) }
            else if x == nx - 1 { flags[i] = 3 }
        }}
        func gpuRun(_ storage: LiveSolver.Storage) throws -> LiveSolver {
            let gpu = try LiveSolver(lattice: LiveLattice(dimensions: 2, nx: nx, ny: ny, nz: 1, flags: flags, velocity: vel, tau: tau),
                                     storage: storage)
            gpu.smagorinsky = 0; gpu.rampSteps = ramp; gpu.reset()
            gpu.run(steps: steps)
            return gpu
        }
        let gpu32 = try gpuRun(.float32), gpu16 = try gpuRun(.float16)

        // the same scheme in Double on the CPU
        let cx = [0, 1, -1, 0, 0, 1, -1, 1, -1], cy = [0, 0, 0, 1, -1, 1, -1, -1, 1]
        let w = [4.0 / 9] + [Double](repeating: 1.0 / 9, count: 4) + [Double](repeating: 1.0 / 36, count: 4)
        let opp = [0, 2, 1, 4, 3, 6, 5, 8, 7]
        func feq(_ q: Int, _ rho: Double, _ ux: Double, _ uy: Double) -> Double {
            let cu = Double(cx[q]) * ux + Double(cy[q]) * uy
            return w[q] * rho * (1 + 3 * cu + 4.5 * cu * cu - 1.5 * (ux * ux + uy * uy))
        }
        var fin = [Double](repeating: 0, count: 9 * n), fout = fin
        var mux = [Double](repeating: 0, count: n), muy = mux, mrho = [Double](repeating: 0, count: n)
        for i in 0..<n {
            for q in 0..<9 { fin[q * n + i] = feq(q, 1, 0, 0); fout[q * n + i] = fin[q * n + i] }
            if flags[i] == 0 { mrho[i] = 1 }
        }
        var f = [Double](repeating: 0, count: 9), fe = f
        for k in 0..<steps {
            let xr = min(1, Double(k) / Double(ramp)), scale = xr * xr * (3 - 2 * xr)
            for y in 1..<(ny - 1) { for x in 1..<(nx - 1) {
                let i = x + nx * y
                guard flags[i] == 0 else { continue }
                for q in 0..<9 {
                    let j = (x - cx[q]) + nx * (y - cy[q])
                    switch flags[j] {
                    case 0: f[q] = fin[q * n + j]
                    case 2: f[q] = feq(q, 1, U * scale, 0)
                    case 3: f[q] = feq(q, 1, mux[i], muy[i])
                    default: f[q] = fin[opp[q] * n + i]
                    }
                }
                var rho = 0.0, ux = 0.0, uy = 0.0
                for q in 0..<9 { rho += f[q]; ux += f[q] * Double(cx[q]); uy += f[q] * Double(cy[q]) }
                ux /= rho; uy /= rho
                var pxx = 0.0, pyy = 0.0, pxy = 0.0
                for q in 0..<9 {
                    fe[q] = feq(q, rho, ux, uy)
                    let d = f[q] - fe[q], a = Double(cx[q]), b = Double(cy[q])
                    pxx += a * a * d; pyy += b * b * d; pxy += a * b * d
                }
                let om = 1 / tau
                for q in 0..<9 {
                    let a = Double(cx[q]), b = Double(cy[q])
                    let fneq = 4.5 * w[q] * ((a * a - 1.0 / 3) * pxx + (b * b - 1.0 / 3) * pyy + 2 * a * b * pxy)
                    fout[q * n + i] = fe[q] + (1 - om) * fneq
                }
                mux[i] = ux; muy[i] = uy; mrho[i] = rho
            }}
            swap(&fin, &fout)
        }
        var diff32 = 0.0, diff16 = 0.0, exact = 0.0
        let H = Double(ny - 2)
        let mean = (1..<(ny - 1)).reduce(0.0) { $0 + mux[130 + nx * $1] } / H
        for y in 1..<(ny - 1) {
            let c = mux[130 + nx * y]
            diff32 = max(diff32, abs(Double(gpu32.node(130, y).x) - c))
            diff16 = max(diff16, abs(Double(gpu16.node(130, y).x) - c))
            let eta = (Double(y) - 0.5) / H
            exact = max(exact, abs(c - 6 * mean * eta * (1 - eta)))
        }
        for (name, diff) in [("32-bit", diff32), ("16-bit", diff16)] {
            print(String(format: "%@ storage vs double precision: max |Δu| = %.2e of U (%.1f %% of the scheme's own error, which is %.2e of U)",
                         name, diff / U, 100 * diff / max(exact, 1e-30), exact / U))
        }
        #expect(diff32 / U < 1e-3)
        // 16-bit storage costs about 0.2 % of U here: twice this laminar channel's tiny scheme error,
        // but far below the percent-level resolution error of real previews (the cylinder's
        // Strouhal number moves by 0.3-0.4 % between the two storages, against 2-8 % from 0.165).
        #expect(diff16 / U < 5e-3, "16-bit storage error \(diff16 / U) of U")
    }

    /// The lid-driven cavity at Re = 100, filled from FluidCraft's own cavity case: centreline
    /// velocities against Ghia et al. (1982), the benchmark the OpenFOAM validation uses.
    @Test(.enabled(if: hasOpenFOAM)) func cavityMatchesGhia() throws {
        let (mesh, setup) = try Benchmarks.cavityCase(re: 100, cells: 32)
        let lat = try LiveLattice.build(mesh: mesh, setup: setup, resolution: .coarse)
        #expect(lat.dimensions == 2)
        #expect(abs(lat.previewReynolds - 100) < 1, "preview Re \(lat.previewReynolds)")
        let s = try LiveSolver(lattice: lat)
        s.smagorinsky = 0
        s.reset()
        s.run(steps: 60_000)
        let healthy = s.isHealthy
        #expect(healthy)
        // u along the vertical centreline x = 0.5, linear between lattice nodes
        func u(atY yw: Double) -> Double {
            let fx = (0.5 - lat.origin.x) / lat.dx, fy = (yw - lat.origin.y) / lat.dx
            let x0 = Int(fx), y0 = Int(fy), ax = Float(fx - Double(x0)), ay = Float(fy - Double(y0))
            func n(_ x: Int, _ y: Int) -> Float { let v = s.node(x, y); return v.w == 0 ? 0 : v.x }
            let a = n(x0, y0) + (n(x0 + 1, y0) - n(x0, y0)) * ax
            let b = n(x0, y0 + 1) + (n(x0 + 1, y0 + 1) - n(x0, y0 + 1)) * ax
            return Double(a + (b - a) * ay) * lat.velocityScale
        }
        var worst = 0.0
        let ref = Benchmarks.ghiaU[100]!
        for (k, y) in Benchmarks.ghiaY.enumerated() where y > 0.02 && y < 0.98 && !ref[k].isNaN {
            worst = max(worst, abs(u(atY: y) - ref[k]))
        }
        #expect(worst < 0.03, "max |u - u_Ghia| = \(worst)")
    }

    /// Vortex shedding behind the cylinder tutorial (Re = 100), filled from its O-grid mesh:
    /// the Strouhal number against the published 0.164–0.166. The staircase cylinder is about
    /// ten lattice nodes across, so the preview is allowed a wider band.
    @Test(.enabled(if: hasOpenFOAM)) func cylinderSheds() throws {
        let (mesh, setup) = try Benchmarks.cylinderCase()
        let lat = try LiveLattice.build(mesh: mesh, setup: setup, resolution: .medium)
        #expect(abs(lat.previewReynolds - 100) < 1)
        let s = try LiveSolver(lattice: lat)
        s.run(steps: 40_000)
        // cross-stream velocity 2.5 diameters behind the cylinder, on the centreline
        let px = Int(((2.5 - lat.origin.x) / lat.dx).rounded()), py = Int(((0 - lat.origin.y) / lat.dx).rounded())
        var v: [Double] = []
        let every = 10
        for _ in 0..<1500 { s.run(steps: every); v.append(Double(s.node(px, py).y)) }
        let healthy = s.isHealthy
        #expect(healthy)
        let mean = v.reduce(0, +) / Double(v.count)
        var ups: [Int] = []
        for k in 1..<v.count where v[k - 1] - mean < 0 && v[k] - mean >= 0 { ups.append(k) }
        #expect(ups.count >= 6, "\(ups.count) oscillations")
        guard ups.count >= 2 else { return }
        let period = Double(ups.last! - ups.first!) / Double(ups.count - 1) * Double(every) * lat.timeStep
        let st = 1.0 / period     // D = 1 m, U = 1 m/s
        print(String(format: "live preview Strouhal number %.4f (lattice %d×%d, dx %.3f D)", st, lat.nx, lat.ny, lat.dx))
        #expect(st > 0.15 && st < 0.19, "St = \(st)")
    }

    /// A 3D duct with a solid block, from a block mesh: the lattice finds the fluid volume, the
    /// inlet and the outlet, treats the solid zone as a wall and runs stably.
    @Test(.enabled(if: hasOpenFOAM)) func ductFromMesh() throws {
        let mesh = try BlockMeshSpec(x: BlockAxis(from: 0, to: 1, cells: 20), y: BlockAxis(from: 0, to: 0.5, cells: 10),
                                     z: BlockAxis(from: 0, to: 0.3, cells: 6),
                                     sideKinds: ["x-min": .velocityInlet, "x-max": .pressureOutlet],
                                     cellZones: [.init(name: "block", kind: .solid, box: [0.4, 0, 0, 0.6, 0.25, 0.3])]).build()
        var setup = CaseSetup()
        setup.adopt(mesh: mesh)
        setup.boundaries["x-min"]?.velocityMagnitude = .constant(2)
        let lat = try LiveLattice.build(mesh: mesh, setup: setup, resolution: .coarse)
        #expect(lat.dimensions == 3)
        let fluidVolume = Double(lat.fluidNodes) * pow(lat.dx, 3)
        #expect(abs(fluidVolume - (0.15 - 0.015)) / 0.135 < 0.05, "fluid volume \(fluidVolume)")
        let flags = lat.flags
        #expect(flags.contains(LiveLattice.Node.inlet.rawValue) && flags.contains(LiveLattice.Node.outlet.rawValue))
        // inlet nodes sit on the x-min side, carrying 2 m/s along +x
        for i in 0..<flags.count where flags[i] == LiveLattice.Node.inlet.rawValue {
            #expect(i % lat.nx <= 1)
            #expect(abs(Double(lat.velocity[i].x) * lat.velocityScale - 2) < 1e-4)
        }
        let s = try LiveSolver(lattice: lat)
        s.run(steps: 2_000)
        let healthy = s.isHealthy
        #expect(healthy)
        // flow has reached the far end and goes the right way
        let mid = s.slice(.speed, normal: 2, at: lat.nz / 2)
        #expect(mid.values.contains { !$0.isNaN && $0 > 0.01 })
    }

    /// Sampling the lattice at arbitrary points (OpenFOAM's initial fields from the preview):
    /// exact at nodes, linear between them, the nearest fluid node beside walls, nothing far away.
    @Test func samplesAtPoints() throws {
        let nx = 60, ny = 20, U: Float = 0.05
        var flags = [UInt8](repeating: 0, count: nx * ny)
        var vel = [SIMD4<Float>](repeating: .zero, count: nx * ny)
        for y in 0..<ny { for x in 0..<nx {
            let i = x + nx * y
            if y == 0 || y == ny - 1 { flags[i] = 1 } else if x == 0 { flags[i] = 2; vel[i] = SIMD4(U, 0, 0, 0) } else if x == nx - 1 { flags[i] = 3 }
        }}
        let lat = LiveLattice(dimensions: 2, nx: nx, ny: ny, nz: 1, flags: flags, velocity: vel, tau: 0.65)
        let s = try LiveSolver(lattice: lat)
        s.run(steps: 3000)
        let a = s.node(30, 10), b = s.node(31, 10), c = s.node(30, 1)
        let r = s.sample([Vec3(30, 10, 0), Vec3(30.5, 10, 0), Vec3(30, 0.2, 0), Vec3(500, 10, 0)])
        let scale = lat.velocityScale
        let atNode = try #require(r[0]), between = try #require(r[1]), wall = try #require(r[2])
        #expect(abs(atNode.u.x - Double(a.x) * scale) < 1e-6)
        #expect(abs(atNode.p - Double(a.w - 1) / 3 * lat.pressureScale) < 1e-9)
        #expect(abs(between.u.x - Double(a.x + b.x) / 2 * scale) < 1e-6)
        #expect(abs(wall.u.x - Double(c.x) * scale) < 1e-6)       // inside the wall row: nearest fluid node
        #expect(r[3] == nil)
    }

    /// Every cell of the cylinder tutorial's mesh gets a value from its preview, and the far
    /// field carries the inlet speed.
    @Test(.enabled(if: hasOpenFOAM)) func previewCoversTheMesh() throws {
        let (mesh, setup) = try Benchmarks.cylinderCase()
        let lat = try LiveLattice.build(mesh: mesh, setup: setup, resolution: .coarse)
        let s = try LiveSolver(lattice: lat)
        s.run(steps: 6000)
        let r = s.sample(mesh.cellCentres)
        let missing = r.filter { $0 == nil }.count
        #expect(missing == 0, "\(missing) of \(r.count) cells without a value")
        // upstream, away from the body: close to the 1 m/s inlet
        let up = mesh.cellCentres.indices.filter { mesh.cellCentres[$0].x < -5 && abs(mesh.cellCentres[$0].y) < 3 }
        let mean = up.compactMap { r[$0]?.u.x }.reduce(0, +) / Double(max(up.count, 1))
        #expect(abs(mean - 1) < 0.1, "upstream mean u = \(mean)")
    }

    /// OpenFOAM started from the preview's flow sheds at once: within 40 s the lift oscillates at
    /// its developed amplitude (0.325; the case's own start, potential flow with a kick, needs
    /// about 70 s to get there, and 120 s when it had lost the kick)
    /// at the right frequency. Also guards against potentialFoam overwriting the preview's flow.
    @Test(.enabled(if: hasOpenFOAM)) func openFOAMStartsFromThePreview() throws {
        var (mesh, setup) = try Benchmarks.cylinderCase(dt: 0.05, endTime: 40)
        setup.openfoam.cores = 6
        setup.openfoam.caseDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("fc-warm-\(UUID().uuidString.prefix(6))").path
        defer { try? FileManager.default.removeItem(atPath: setup.openfoam.caseDirectory) }
        setup.adopt(mesh: mesh)
        let ls = try LiveSolver(lattice: try LiveLattice.build(mesh: mesh, setup: setup, resolution: .medium))
        ls.run(steps: 40_000)
        let sol = try Solution(mesh: mesh, setup: setup)
        sol.loadInitialFields()
        var u = sol.state.u, p = sol.state.p
        for (i, v) in ls.sample(mesh.cellCentres).enumerated() { if let v { u[i] = v.u; p[i] = v.p } }
        sol.adoptFlow(u: u, p: p)
        #expect(!FoamCaseWriter.runsPotentialFoam(setup, app: FoamCaseWriter.resolvedApplication(setup), mesh: mesh, initial: sol.state))
        let out = try FoamSolve(mesh: mesh, setup: setup).run(initial: sol.state, log: { _ in }, progress: { _, _, _, _ in })
        #expect(out.failure == nil)
        let cl = out.reports.series("cl")
        let late = cl.filter { $0.0 >= 10 }.map(\.1)
        let amp = ((late.max() ?? 0) - (late.min() ?? 0)) / 2
        let ups = (1..<cl.count).filter { cl[$0 - 1].1 < 0 && cl[$0].1 >= 0 && cl[$0].0 > 2 }.map { cl[$0].0 }
        let st = ups.count > 2 ? Double(ups.count - 1) / (ups.last! - ups.first!) : 0
        print(String(format: "warm start: lift amplitude %.3f over 10-40 s, Strouhal %.4f", amp, st))
        #expect(abs(amp - 0.325) < 0.03)
        #expect(st > 0.155 && st < 0.175)
    }

    @Test func throughput() throws {
        // a 1.2-million-node 3D box: report lattice updates per second on this GPU
        let nx = 160, ny = 96, nz = 80
        var flags = [UInt8](repeating: 0, count: nx * ny * nz)
        var vel = [SIMD4<Float>](repeating: .zero, count: flags.count)
        for z in 0..<nz { for y in 0..<ny { for x in 0..<nx {
            let i = x + nx * (y + ny * z)
            if y == 0 || y == ny - 1 || z == 0 || z == nz - 1 { flags[i] = 1 }
            else if x == 0 { flags[i] = 2; vel[i] = SIMD4(0.08, 0, 0, 0) }
            else if x == nx - 1 { flags[i] = 3 }
        }}}
        // and a 2D channel of the same size
        let mx = 1600, my = 768
        var flags2 = [UInt8](repeating: 0, count: mx * my)
        var vel2 = [SIMD4<Float>](repeating: .zero, count: flags2.count)
        for y in 0..<my { for x in 0..<mx {
            let i = x + mx * y
            if y == 0 || y == my - 1 { flags2[i] = 1 }
            else if x == 0 { flags2[i] = 2; vel2[i] = SIMD4(0.08, 0, 0, 0) }
            else if x == mx - 1 { flags2[i] = 3 }
        }}
        let cases = [(LiveLattice(dimensions: 3, nx: nx, ny: ny, nz: nz, flags: flags, velocity: vel, tau: 0.52), "3D"),
                     (LiveLattice(dimensions: 2, nx: mx, ny: my, nz: 1, flags: flags2, velocity: vel2, tau: 0.52), "2D")]
        for (lattice, dims) in cases { for storage in [LiveSolver.Storage.float32, .float16] {
            let s = try LiveSolver(lattice: lattice, storage: storage)
            s.run(steps: 50)
            var best = Double.infinity
            for _ in 0..<3 {
                let t0 = Date()
                s.run(steps: 300, batch: 100)
                best = min(best, Date().timeIntervalSince(t0))
            }
            let mlups = Double(lattice.count) * 300 / best / 1e6
            print(String(format: "live preview throughput, %@ %@ storage: %.0f million lattice updates/s (%.0f steps/s on %d nodes)",
                         dims, storage == .float16 ? "16-bit" : "32-bit", mlups, 300 / best, lattice.count))
            let healthy = s.isHealthy
            #expect(healthy)
            #expect(mlups > 50)
        }}
    }
}
