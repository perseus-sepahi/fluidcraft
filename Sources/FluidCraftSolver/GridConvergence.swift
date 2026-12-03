import Foundation

/// Grid convergence index (GCI) of one quantity from three systematically refined meshes, by the
/// ASME procedure of Celik et al. (2008), J. Fluids Eng. 130, 078001.
public struct GridConvergence: Sendable, Equatable {
    /// Fine, medium, coarse.
    public var cells: [Int]
    public var values: [Double]
    /// Refinement ratios h2/h1 and h3/h2 (h = (1/N)^(1/d) on the same domain).
    public var r21: Double, r32: Double
    /// Apparent order of accuracy.
    public var order: Double
    /// Richardson-extrapolated value from the two finest meshes.
    public var extrapolated: Double
    /// Relative difference fine–medium, relative error of the fine value against the extrapolation,
    /// and the fine-mesh convergence index (a 95 % uncertainty band, as a fraction).
    public var approximateError: Double, extrapolatedError: Double, gciFine: Double
    /// The differences change sign: the solution oscillates with refinement, and the GCI is only indicative.
    public var oscillatory: Bool

    /// `cells` and `values` ordered fine to coarse (any order is sorted here); `dimensions` 2 or 3.
    public static func compute(cells: [Int], values: [Double], dimensions: Int) -> GridConvergence? {
        guard cells.count == 3, values.count == 3 else { return nil }
        let order = cells.indices.sorted { cells[$0] > cells[$1] }
        let N = order.map { Double(cells[$0]) }, f = order.map { values[$0] }
        guard N[0] > N[1], N[1] > N[2], N[2] > 0 else { return nil }
        let d = Double(max(1, dimensions))
        let h = N.map { pow(1 / $0, 1 / d) }
        let r21 = h[1] / h[0], r32 = h[2] / h[1]
        let e21 = f[1] - f[0], e32 = f[2] - f[1]
        guard abs(e21) > 0, abs(e32) > 0 else { return nil }
        let s: Double = (e32 / e21) >= 0 ? 1 : -1
        // fixed-point iteration for p (Celik eq. 3)
        var p = abs(log(abs(e32 / e21))) / log(r21)
        for _ in 0..<200 {
            let q = log((pow(r21, p) - s) / (pow(r32, p) - s))
            let np = abs(log(abs(e32 / e21)) + q) / log(r21)
            guard np.isFinite else { break }
            if abs(np - p) < 1e-12 { p = np; break }
            p = np
        }
        guard p.isFinite, p > 0 else { return nil }
        let rp = pow(r21, p)
        let ext = (rp * f[0] - f[1]) / (rp - 1)
        let ea = abs((f[0] - f[1]) / f[0])
        let eext = abs((ext - f[0]) / ext)
        return GridConvergence(cells: order.map { cells[$0] }, values: f, r21: r21, r32: r32, order: p, extrapolated: ext,
                               approximateError: ea, extrapolatedError: eext, gciFine: 1.25 * ea / (rp - 1), oscillatory: s < 0)
    }
}
