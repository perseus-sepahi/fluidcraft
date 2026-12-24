import Foundation

/// The fixed part of the pressure multigrid: which cells are grouped together at each level, and
/// which fine faces make up each coarse face. Cells are paired along their strongest geometric
/// coupling, twice per level (groups of up to four), as in FluidCraft's OpenFOAM plug-in. The
/// matrix values change every iteration and are summed up the levels then; the grouping does not.
public final class PressureHierarchy: @unchecked Sendable {
    public struct Level {
        public var nCells = 0, nFaces = 0
        /// Faces of each cell and the cell across each (level 0: the mesh's own lists, where a
        /// neighbour's face is stored as ~f and a boundary face has no cell across, -1).
        public var cfOff: [Int32] = [], cf: [Int32] = [], cn: [Int32] = []
        /// Links to the next finer level (empty at level 0): the coarse cell of each finer cell,
        /// the finer cells of each cell, and the finer faces of each face.
        public var parent: [Int32] = []
        public var childOff: [Int32] = [], child: [Int32] = []
        public var faceChildOff: [Int32] = [], faceChild: [Int32] = []
    }
    public private(set) var levels: [Level] = []

    public init(_ G: FlowGeometry, coarsest: Int = 24, maxLevels: Int = 14) {
        var l0 = Level()
        l0.nCells = G.nCells; l0.nFaces = G.nFaces; l0.cfOff = G.cfOff; l0.cf = G.cf; l0.cn = G.cn
        levels = [l0]
        var n = G.nCells
        var ea = [Int32](G.owner[0..<G.nInternal]), eb = [Int32](G.neigh[0..<G.nInternal]), ew = [Double](G.g[0..<G.nInternal])
        while n > coarsest && levels.count < maxLevels {
            let (p1, n1) = Self.pair(n, ea, eb, ew)
            let mid = Self.coarsen(n1, ea, eb, ew, p1)
            let (p2, n2) = Self.pair(n1, mid.a, mid.b, mid.w)
            let parent = p1.map { p2[Int($0)] }
            guard n2 < n, Double(n2) < 0.85 * Double(n) else { break }
            let c = Self.coarsen(n2, ea, eb, ew, parent)
            var L = Level()
            L.nCells = n2; L.nFaces = c.a.count; L.parent = parent
            L.faceChildOff = c.childOff; L.faceChild = c.child
            // cells of each coarse cell
            var cnt = [Int32](repeating: 0, count: n2 + 1)
            for q in parent { cnt[Int(q) + 1] += 1 }
            for i in 0..<n2 { cnt[i + 1] += cnt[i] }
            var fill = cnt, ch = [Int32](repeating: 0, count: n)
            for i in 0..<n { let q = Int(parent[i]); ch[Int(fill[q])] = Int32(i); fill[q] += 1 }
            L.childOff = cnt; L.child = ch
            // faces of each coarse cell
            var fo = [Int32](repeating: 0, count: n2 + 1)
            for f in 0..<c.a.count { fo[Int(c.a[f]) + 1] += 1; fo[Int(c.b[f]) + 1] += 1 }
            for i in 0..<n2 { fo[i + 1] += fo[i] }
            var ff = fo, cf = [Int32](repeating: 0, count: 2 * c.a.count), cn = cf
            for f in 0..<c.a.count {
                let a = Int(c.a[f]), b = Int(c.b[f])
                cf[Int(ff[a])] = Int32(f); cn[Int(ff[a])] = Int32(b); ff[a] += 1
                cf[Int(ff[b])] = Int32(f); cn[Int(ff[b])] = Int32(a); ff[b] += 1
            }
            L.cfOff = fo; L.cf = cf; L.cn = cn
            levels.append(L)
            n = n2; ea = c.a; eb = c.b; ew = c.w
        }
    }

    /// Pair every cell with its most strongly coupled free neighbour.
    static func pair(_ n: Int, _ a: [Int32], _ b: [Int32], _ w: [Double]) -> ([Int32], Int) {
        var off = [Int32](repeating: 0, count: n + 1)
        for e in 0..<a.count { off[Int(a[e]) + 1] += 1; off[Int(b[e]) + 1] += 1 }
        for i in 0..<n { off[i + 1] += off[i] }
        var fill = off, other = [Int32](repeating: 0, count: 2 * a.count), weight = [Double](repeating: 0, count: 2 * a.count)
        for e in 0..<a.count {
            let x = Int(a[e]), y = Int(b[e])
            other[Int(fill[x])] = Int32(y); weight[Int(fill[x])] = w[e]; fill[x] += 1
            other[Int(fill[y])] = Int32(x); weight[Int(fill[y])] = w[e]; fill[y] += 1
        }
        var parent = [Int32](repeating: -1, count: n), count = 0
        for c in 0..<n where parent[c] < 0 {
            var best = -1, bestW = 0.0
            for k in Int(off[c])..<Int(off[c + 1]) where parent[Int(other[k])] < 0 && weight[k] > bestW { best = Int(other[k]); bestW = weight[k] }
            parent[c] = Int32(count)
            if best >= 0 { parent[best] = Int32(count) }
            count += 1
        }
        return (parent, count)
    }

    /// The coarse graph of a grouping: one coarse face per pair of groups that touch, its weight
    /// the sum of its fine faces', with the list of those faces.
    static func coarsen(_ nCoarse: Int, _ a: [Int32], _ b: [Int32], _ w: [Double], _ parent: [Int32])
        -> (a: [Int32], b: [Int32], w: [Double], childOff: [Int32], child: [Int32]) {
        var keyed: [(key: Int, face: Int32)] = []
        keyed.reserveCapacity(a.count)
        for e in 0..<a.count {
            let i = Int(parent[Int(a[e])]), j = Int(parent[Int(b[e])])
            if i != j { keyed.append((min(i, j) * nCoarse + max(i, j), Int32(e))) }
        }
        keyed.sort { $0.key < $1.key }
        var ca: [Int32] = [], cb: [Int32] = [], cw: [Double] = [], off: [Int32] = [0], child: [Int32] = []
        child.reserveCapacity(keyed.count)
        var k = 0
        while k < keyed.count {
            let key = keyed[k].key
            var sum = 0.0
            while k < keyed.count && keyed[k].key == key { sum += w[Int(keyed[k].face)]; child.append(keyed[k].face); k += 1 }
            ca.append(Int32(key / nCoarse)); cb.append(Int32(key % nCoarse)); cw.append(sum); off.append(Int32(child.count))
        }
        return (ca, cb, cw, off, child)
    }
}

/// One level of the multigrid in double, for the CPU solver.
final class CPUMultigridLevel {
    typealias D = UnsafeMutablePointer<Double>
    let n: Int, nFaces: Int
    let coef: D, diag: D, ext: D, r: D
    var x: D, t: D
    private let owned: [D]
    init(_ L: PressureHierarchy.Level) {
        n = L.nCells; nFaces = L.nFaces
        func z(_ k: Int) -> D { let q = D.allocate(capacity: max(k, 1)); q.initialize(repeating: 0, count: max(k, 1)); return q }
        coef = z(L.nFaces); diag = z(L.nCells); ext = z(L.nCells); r = z(L.nCells); x = z(L.nCells); t = z(L.nCells)
        owned = [coef, diag, ext, r, x, t]
    }
    deinit { for q in owned { q.deallocate() } }
}
