import Testing
import Foundation
import Metal
@testable import FluidCraftGPU
import FluidCraftMesh


/// The prototype flow solver: its CPU reference in double, the same equations on the GPU in
/// 32-bit, and the coupling that lets the GPU converge as far as double precision does.
@Suite struct GPUFlowTests {
    static func largestDifference(_ a: [Vec3], _ b: [Vec3]) -> Double {
        var worst = 0.0, scale = 0.0
        for i in 0..<a.count { worst = max(worst, norm(a[i] - b[i])); scale = max(scale, norm(b[i])) }
        return worst / scale
    }

    // MARK: The reference (CPU, double)

    @Test func cavityMatchesGhia() throws {
        let c = try FlowCases.cavity(n: 64, reynolds: 100)
        let s = FlowCPU(c)
        s.solve(tolerance: 1e-8, maxIterations: 8000)
        #expect(s.residuals().worst < 1e-8)
        #expect(FlowCases.ghiaError(c.mesh, velocity: s.velocity) < 0.006, "against Ghia et al. 1982")
    }

    @Test func channelDevelopsPoiseuilleFlow() throws {
        let c = try FlowCases.channel(n: 24, length: 4, reynolds: 20)
        let s = FlowCPU(c)
        s.solve(tolerance: 1e-9, maxIterations: 20000)
        #expect(s.residuals().worst < 1e-9)
        // developed profile u = 6 y (1 − y) three quarters of the way down the channel
        let ys = stride(from: 0.1, through: 0.9, by: 0.1).map { $0 }
        let u = FlowCases.profile(c.mesh, s.velocity.map(\.x), x: 3, atY: ys)
        for (y, v) in zip(ys, u) { #expect(abs(v - 6 * y * (1 - y)) < 0.02, "u(\(y)) = \(v)") }
        // what goes in comes out
        let phi = s.fluxes, m = c.mesh
        let inflow = m.zone(named: "xmin")!.faceRange.reduce(0.0) { $0 + phi[$1] }
        let outflow = m.zone(named: "xmax")!.faceRange.reduce(0.0) { $0 + phi[$1] }
        #expect(abs(inflow + 4.0 / 48) < 1e-12, "speed 1 through an inlet of height 1 and depth 4/48")
        #expect(abs(inflow + outflow) < 1e-9 * abs(inflow))
        // pressure gradient −12 ν U / h² in the developed part
        let p = FlowCases.profile(c.mesh, s.pressure, x: 2.5, atY: [0.5])[0] - FlowCases.profile(c.mesh, s.pressure, x: 3.5, atY: [0.5])[0]
        #expect(abs(p - 12.0 / 20) < 0.02 * 12.0 / 20)
    }

    /// The developed flow on a mesh slanted by 20° is the same parabola. (This flow does not test
    /// the non-orthogonal diffusion term, which cancels for it; the next test does.)
    @Test func slantedMeshGivesTheSameChannelFlow() throws {
        let c = try FlowCases.channel(n: 24, length: 4, reynolds: 20, shear: 0.36)
        let s = FlowCPU(c)
        s.solve(tolerance: 1e-9, maxIterations: 30000)
        #expect(s.residuals().worst < 1e-9)
        let ys = stride(from: 0.1, through: 0.9, by: 0.1).map { $0 }
        // the mesh is shifted by 0.36 y in x: sample well inside it
        for (y, v) in zip(ys, FlowCases.profile(c.mesh, s.velocity.map(\.x), x: 2.6, atY: ys)) {
            #expect(abs(v - 6 * y * (1 - y)) < 0.03, "u(\(y)) = \(v)")
        }
    }

    /// The diffusion of u = x·y is zero. On a slanted mesh the face-normal differences alone do
    /// not give that; with the non-orthogonal term from the cell gradients they do, to round-off.
    @Test func nonOrthogonalDiffusionIsExactForAQuadraticField() throws {
        let mesh = try BlockMesh.box(nx: 16, ny: 16, nz: 1, size: Vec3(1, 1, 1.0 / 16), shear: 0.36,
                                     kinds: ["zmin": .empty, "zmax": .empty])
        func worstInside(_ o: FlowOptions) -> Double {
            let s = FlowCPU(FlowCase(mesh: mesh, nu: 1), options: o)
            for c in 0..<mesh.nCells { let x = mesh.cellCentres[c]; s.U[3 * c] = x.x * x.y }
            s.gradU(s.U, into: s.gU, storedLimiter: false)
            s.momentumSetup(s.U, into: s.Ua, residual: true)      // no flow through the faces, no pressure: diffusion only
            var worst = 0.0
            for c in 0..<mesh.nCells {
                let x = mesh.cellCentres[c]
                // away from the walls, whose values (zero) are not those of x·y
                guard x.y > 0.25, x.y < 0.75, x.x - 0.36 * x.y > 0.25, x.x - 0.36 * x.y < 0.75 else { continue }
                worst = max(worst, abs(s.resU[3 * c]) / mesh.cellVolumes[c])
            }
            return worst
        }
        var plain = FlowOptions(); plain.nonOrthogonalCorrection = false
        #expect(worstInside(FlowOptions()) < 1e-10)
        #expect(worstInside(plain) > 0.1, "without the term the slant shows: \(worstInside(plain))")
    }

    @Test func multigridAndJacobiGiveTheSameFlow() throws {
        let c = try FlowCases.cavity(n: 32, reynolds: 100)
        var plain = FlowOptions(); plain.multigrid = false; plain.pressureIterations = 60
        let a = FlowCPU(c), b = FlowCPU(c, options: plain)
        a.solve(tolerance: 1e-10, maxIterations: 6000)
        b.solve(tolerance: 1e-10, maxIterations: 6000)
        #expect(Self.largestDifference(a.velocity, b.velocity) < 1e-8)
        #expect(a.hierarchy!.levels.count >= 3)
    }

    // MARK: The GPU

    /// 32-bit alone: the right flow, but only as far as round-off lets it converge.
    @Test(.enabled(if: hasMetal)) func gpuAloneStopsAtRoundOff() throws {
        let c = try FlowCases.cavity(n: 32, reynolds: 100)
        let ref = FlowCPU(c)
        ref.solve(tolerance: 1e-11, maxIterations: 8000)
        let g = try FlowGPU(c)
        let rep = try g.solve(tolerance: 1e-10, maxIterations: 8000, precision: .gpu32)
        #expect(!rep.converged && rep.switchedAt == nil, "32-bit cannot reach 1e-10")
        #expect(rep.residuals.worst < 2e-6 && rep.residuals.worst > 1e-9)
        #expect(Self.largestDifference(g.velocity, ref.velocity) < 2e-5)
    }

    /// With the CPU holding the flow in double, the GPU converges as far as the CPU solver does,
    /// to the same flow, in about as many iterations.
    @Test(.enabled(if: hasMetal)) func couplingReachesDoublePrecision() throws {
        let c = try FlowCases.cavity(n: 32, reynolds: 100)
        let ref = FlowCPU(c)
        let refIterations = ref.solve(tolerance: 1e-10, maxIterations: 8000, checkEvery: 20)
        let g = try FlowGPU(c)
        let rep = try g.solve(tolerance: 1e-10, maxIterations: 8000, precision: .hybrid)
        #expect(rep.converged && rep.switchedAt != nil)
        #expect(rep.residuals.worst < 1e-10)
        #expect(abs(rep.iterations - refIterations) <= 80, "\(rep.iterations) against \(refIterations) on the CPU")
        #expect(Self.largestDifference(g.velocity, ref.velocity) < 1e-7)
        // the residuals of the result, recomputed from the velocity and pressure alone (the fluxes
        // are then the flow's own Rhie–Chow fluxes rather than the solver's corrected ones, which
        // costs an order of magnitude)
        let check = FlowCPU(c).residuals(ofVelocity: g.velocity, pressure: g.pressure)
        #expect(check.worst < 1e-8, "recomputed residuals \(check.momentum) / \(check.continuity)")
    }

    /// The same with inflow and outflow, on the slanted mesh, in 3D cells with slip planes.
    @Test(.enabled(if: hasMetal)) func couplingOnASlantedChannel() throws {
        let c = try FlowCases.channel(n: 16, length: 3, reynolds: 20, shear: 0.36)
        let ref = FlowCPU(c)
        ref.solve(tolerance: 1e-10, maxIterations: 30000)
        let g = try FlowGPU(c)
        let rep = try g.solve(tolerance: 1e-10, maxIterations: 30000, precision: .hybrid)
        #expect(rep.converged)
        #expect(Self.largestDifference(g.velocity, ref.velocity) < 1e-7)
    }

    @Test(.enabled(if: hasMetal)) func threeDimensionalCavity() throws {
        let c = try FlowCases.cavity(n: 16, reynolds: 100, threeD: true)
        let ref = FlowCPU(c)
        ref.solve(tolerance: 1e-9, maxIterations: 6000)
        let g = try FlowGPU(c)
        let rep = try g.solve(tolerance: 1e-9, maxIterations: 6000, precision: .hybrid)
        #expect(rep.converged)
        #expect(Self.largestDifference(g.velocity, ref.velocity) < 1e-6)
    }

    /// A tolerance that 32-bit can meet needs no coupling at all.
    @Test(.enabled(if: hasMetal)) func looseToleranceStaysOnTheGPU() throws {
        let c = try FlowCases.cavity(n: 32, reynolds: 100)
        let g = try FlowGPU(c)
        let rep = try g.solve(tolerance: 1e-3, maxIterations: 4000, precision: .hybrid)
        #expect(rep.converged && rep.switchedAt == nil && rep.cpuEvaluations == 0)
    }

    // MARK: Turbulence (k-ω SST with wall functions)

    static func turbulentOptions() -> FlowOptions { var o = FlowOptions.simplec; o.limitedGradient = true; return o }

    /// The skin friction at the end of a channel, from the pressure gradient there: τw = −(dp/dx)·H/2.
    static func skinFriction(_ c: FlowCase, _ p: [Double]) -> Double {
        let x0 = 0.7 * c.mesh.bounds.max.x, x1 = 0.9 * c.mesh.bounds.max.x
        return (FlowCases.profile(c.mesh, p, x: x0, atY: [0.5])[0] - FlowCases.profile(c.mesh, p, x: x1, atY: [0.5])[0]) / (x1 - x0)
    }

    /// Developed turbulent channel flow at Re = 10⁵ against Dean's correlation.
    @Test func turbulentChannelMatchesDean() throws {
        let c = try FlowCases.turbulentChannel(n: 20, reynolds: 1e5)
        let s = FlowCPU(c, options: Self.turbulentOptions())
        s.solve(tolerance: 1e-6, maxIterations: 1500)
        #expect(s.residuals().worst < 1e-6)
        let cf = Self.skinFriction(c, s.pressure), dean = FlowCases.deanSkinFriction(reynolds: 1e5)
        #expect(abs(cf / dean - 1) < 0.05, "skin friction \(cf) against \(dean)")
        #expect((s.turbulentViscosity.max() ?? 0) > 50 * c.nu, "the eddy viscosity dwarfs the fluid's")
        // the wall shear from the wall function agrees with the one the pressure gradient implies
        let m = c.mesh, shear = s.wallShear
        let near = m.zone(named: "ymin")!.faceRange.filter { m.faceCentres[$0].x > 0.7 * m.bounds.max.x && m.faceCentres[$0].x < 0.9 * m.bounds.max.x }
        let mean = near.reduce(0.0) { $0 + shear[$1 - m.nInternalFaces] } / Double(near.count)
        #expect(abs(mean / (0.5 * cf) - 1) < 0.03, "wall shear \(mean) against \(0.5 * cf)")
    }

    /// The same flow on the GPU in 32-bit is the CPU's flow.
    @Test(.enabled(if: hasMetal)) func turbulentChannelOnTheGPU() throws {
        let c = try FlowCases.turbulentChannel(n: 20, reynolds: 1e5)
        let ref = FlowCPU(c, options: Self.turbulentOptions())
        ref.solve(tolerance: 1e-7, maxIterations: 1500)
        let g = try FlowGPU(c, options: Self.turbulentOptions())
        let rep = try g.solve(tolerance: 1e-7, maxIterations: 1500, precision: .gpu32)
        #expect(rep.residuals.worst < 2e-6, "as far as 32-bit goes: \(rep.residuals.worst)")
        #expect(Self.largestDifference(g.velocity, ref.velocity) < 1e-4)
        #expect(abs(Self.skinFriction(c, g.pressure) / Self.skinFriction(c, ref.pressure) - 1) < 1e-3)
        let a = ref.turbulentViscosity, b = g.turbulentViscosity, top = a.max()!
        #expect(zip(a, b).map { abs($0 - $1) }.max()! < 1e-3 * top)
    }

    /// With the coupling the flow equations of a turbulent case converge past what 32-bit allows
    /// (k and ω stay in 32-bit on the GPU).
    @Test(.enabled(if: hasMetal)) func couplingWithTurbulence() throws {
        let c = try FlowCases.turbulentChannel(n: 20, reynolds: 1e5)
        let alone = try FlowGPU(c, options: Self.turbulentOptions()).solve(tolerance: 1e-12, maxIterations: 600, precision: .gpu32)
        let g = try FlowGPU(c, options: Self.turbulentOptions())
        let coupled = try g.solve(tolerance: 1e-12, maxIterations: 600, precision: .hybrid)
        #expect(coupled.switchedAt != nil)
        #expect(coupled.residuals.momentum < 0.3 * alone.residuals.momentum, "\(coupled.residuals.momentum) against \(alone.residuals.momentum)")
        #expect(coupled.residuals.continuity < 0.3 * alone.residuals.continuity, "\(coupled.residuals.continuity) against \(alone.residuals.continuity)")
        #expect(abs(Self.skinFriction(c, g.pressure) / FlowCases.deanSkinFriction(reynolds: 1e5) - 1) < 0.05)
    }

    /// SIMPLEC at the usual relaxation (0.9) converges, in fewer iterations than SIMPLE.
    /// The converged flow depends a little on the velocity relaxation factor, which enters the
    /// Rhie–Chow face fluxes (as it does in OpenFOAM's steady solvers); the difference shrinks
    /// with the mesh, and SIMPLE at the same factor gives SIMPLEC's flow. SIMPLEC also has to
    /// converge on meshes whose coordinates are not exact in binary (24 and 48 cells a side):
    /// there the damping at the 2D planes, once explicit, let the out-of-plane velocity grow.
    @Test func simplecGivesTheSameFlow() throws {
        func flows(_ n: Int) throws -> (simple07: [Vec3], simple09: [Vec3], simplec09: [Vec3], iterations: (Int, Int)) {
            let c = try FlowCases.cavity(n: n, reynolds: 400)
            var same = FlowOptions(); same.alphaU = 0.9; same.alphaP = 0.1
            let a = FlowCPU(c), b = FlowCPU(c, options: .simplec), d = FlowCPU(c, options: same)
            let plain = a.solve(tolerance: 1e-9, maxIterations: 20000), consistent = b.solve(tolerance: 1e-9, maxIterations: 20000)
            d.solve(tolerance: 1e-9, maxIterations: 40000)
            #expect(a.residuals().worst < 1e-9 && b.residuals().worst < 1e-9 && d.residuals().worst < 1e-9)
            return (a.velocity, d.velocity, b.velocity, (plain, consistent))
        }
        let coarse = try flows(24), fine = try flows(48)
        #expect(coarse.iterations.1 < coarse.iterations.0, "SIMPLEC in \(coarse.iterations.1) iterations, SIMPLE in \(coarse.iterations.0)")
        #expect(Self.largestDifference(coarse.simple09, coarse.simplec09) < 1e-6, "same relaxation factor, same flow")
        // averaged over the cells (the largest difference sits in the lid's corners, where the flow is singular)
        func mean(_ a: [Vec3], _ b: [Vec3]) -> Double { zip(a, b).reduce(0.0) { $0 + norm($1.0 - $1.1) } / Double(a.count) }
        let dCoarse = mean(coarse.simple07, coarse.simplec09), dFine = mean(fine.simple07, fine.simplec09)
        #expect(dFine < 0.6 * dCoarse && dFine < 2e-3, "relaxation 0.7 against 0.9: \(dCoarse) on 24², \(dFine) on 48²")
    }

    /// The limited gradient never predicts a face value beyond the neighbouring values.
    @Test func limitedGradientStaysWithinItsNeighbours() throws {
        let mesh = try BlockMesh.box(nx: 12, ny: 12, nz: 1, size: Vec3(1, 1, 1.0 / 12), kinds: ["zmin": .empty, "zmax": .empty])
        var o = FlowOptions(); o.limitedGradient = true
        let s = FlowCPU(FlowCase(mesh: mesh, nu: 1), options: o)
        // a step: 1 in the right half, 0 in the left
        for c in 0..<mesh.nCells { s.U[3 * c] = mesh.cellCentres[c].x > 0.5 ? 1 : 0 }
        s.gradU(s.U, into: s.gU, storedLimiter: false)
        for c in 0..<mesh.nCells where mesh.cellCentres[c].x > 0.1 && mesh.cellCentres[c].x < 0.9 {
            for k in mesh.cellFaceRange(c) {
                let d = mesh.faceCentres[Int(mesh.cellFaces[k])] - mesh.cellCentres[c]
                let face = s.U[3 * c] + s.gU[9 * c] * d.x + s.gU[9 * c + 1] * d.y + s.gU[9 * c + 2] * d.z
                #expect(face > -1e-12 && face < 1 + 1e-12)
            }
        }
    }
}
