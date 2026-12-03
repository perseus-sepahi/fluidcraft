import Testing
@testable import FluidCraftSolver

@Suite struct GridConvergenceTests {
    /// The worked example of Celik et al. (2008), Table 1 (φ = dimensionless reattachment length,
    /// 2D, 18 000 / 8 000 / 4 500 cells): p = 1.53, φ_ext = 6.1685, e_a = 1.5 %, e_ext = 1.7 %, GCI = 2.2 %.
    @Test func reproducesCelikTable1() throws {
        let g = try #require(GridConvergence.compute(cells: [18_000, 8_000, 4_500], values: [6.063, 5.972, 5.863], dimensions: 2))
        #expect(abs(g.r21 - 1.5) < 1e-9 && abs(g.r32 - 1.3333) < 1e-4)
        #expect(abs(g.order - 1.53) < 0.01, "p = \(g.order)")
        #expect(abs(g.extrapolated - 6.1685) < 0.002, "ext = \(g.extrapolated)")
        #expect(abs(g.approximateError - 0.015) < 0.001)
        #expect(abs(g.extrapolatedError - 0.017) < 0.001)
        #expect(abs(g.gciFine - 0.022) < 0.001, "GCI = \(g.gciFine)")
        #expect(!g.oscillatory)
    }

    @Test func detectsOscillatoryConvergence() throws {
        let g = try #require(GridConvergence.compute(cells: [8_000, 4_000, 2_000], values: [1.00, 1.02, 0.99], dimensions: 3))
        #expect(g.oscillatory)
    }
}
