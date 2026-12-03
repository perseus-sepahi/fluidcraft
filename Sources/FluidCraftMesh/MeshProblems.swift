import Foundation

/// Cells that fail OpenFOAM checkMesh's limits, measured with checkMesh's own definitions
/// (primitiveMeshTools in OpenFOAM's source), so the counts here match what checkMesh reports.
public struct MeshProblemCells: Sendable {
    /// checkMesh's limits: faces more non-orthogonal than 70° are "severely non-orthogonal",
    /// faces with skewness above 4 are "highly skewed", cells with aspect ratio above 1000 are
    /// reported as high aspect ratio.
    public static let nonOrthogonalityLimit = 70.0
    public static let skewnessLimit = 4.0
    public static let aspectRatioLimit = 1000.0
    /// Fluent warns below this orthogonal quality.
    public static let orthogonalQualityLimit = 0.01

    public var nonOrthogonal: [Int32] = []
    public var skewed: [Int32] = []
    public var highAspectRatio: [Int32] = []
    /// Zero or negative volume, or a face whose pyramid to the cell centre is inverted.
    public var invalid: [Int32] = []
    public var poorOrthogonalQuality: [Int32] = []
    /// Faces over checkMesh's limits (checkMesh counts faces for these two).
    public var nonOrthogonalFaces = 0
    public var skewedFaces = 0
    /// Face pyramids pointing the wrong way, counted as checkMesh counts them (each side of a face).
    public var invertedPyramids = 0
    public var maxNonOrthogonality = 0.0
    public var maxSkewness = 0.0
    public var maxAspectRatio = 1.0

    /// Every flagged cell, once, ascending.
    public var all: [Int32] {
        Array(Set(nonOrthogonal + skewed + highAspectRatio + invalid + poorOrthogonalQuality)).sorted()
    }
    public var isEmpty: Bool { nonOrthogonal.isEmpty && skewed.isEmpty && highAspectRatio.isEmpty && invalid.isEmpty && poorOrthogonalQuality.isEmpty }

    /// One line per criterion, for the Mesh & Quality page and the console.
    public var lines: [(label: String, cells: Int, detail: String)] {
        [
            ("Non-orthogonality > 70°", nonOrthogonal.count, String(format: "%d faces, max %.1f°", nonOrthogonalFaces, maxNonOrthogonality)),
            ("Skewness > 4", skewed.count, String(format: "%d faces, max %.3g", skewedFaces, maxSkewness)),
            ("Aspect ratio > 1000", highAspectRatio.count, String(format: "max %.3g", maxAspectRatio)),
            ("Zero/negative volume or inverted face pyramids", invalid.count, invertedPyramids > 0 ? "\(invertedPyramids) pyramids" : ""),
            ("Orthogonal quality < 0.01 (Fluent)", poorOrthogonalQuality.count, ""),
        ]
    }
}

extension MeshQuality {
    /// Face centres, cell centres and volumes exactly as ESI OpenFOAM computes them
    /// (primitiveMeshTools::makeFaceCentresAndAreas / makeCellCentresAndVols). They differ from
    /// FluidCraft's own only on non-planar faces, which is where these checks matter.
    static func openFOAMGeometry(_ m: Mesh) -> (faceCentres: [Vec3], cellCentres: [Vec3], volumes: [Double]) {
        var fc = [Vec3](repeating: .zero, count: m.nFaces)
        for f in 0..<m.nFaces {
            let r = Array(m.faceNodeRange(f)).map { m.points[Int(m.faceNodes[$0])] }
            if r.count == 3 { fc[f] = (r[0] + r[1] + r[2]) / 3; continue }
            var est = Vec3.zero
            for p in r { est += p }
            est /= Double(r.count)
            var sumA = 0.0, sumAc = Vec3.zero
            for k in 0..<r.count {
                let a = r[k], b = r[(k + 1) % r.count]
                let w = norm(cross(b - a, est - a))
                sumA += w; sumAc += w * (a + b + est)
            }
            fc[f] = sumA < 1e-150 ? est : sumAc / (3 * sumA)
        }
        var est = [Vec3](repeating: .zero, count: m.nCells), n = [Int](repeating: 0, count: m.nCells)
        for f in 0..<m.nFaces {
            est[Int(m.owner[f])] += fc[f]; n[Int(m.owner[f])] += 1
            if f < m.nInternalFaces { est[Int(m.neighbour[f])] += fc[f]; n[Int(m.neighbour[f])] += 1 }
        }
        for c in 0..<m.nCells { est[c] /= Double(max(n[c], 1)) }
        var cc = [Vec3](repeating: .zero, count: m.nCells), vol = [Double](repeating: 0, count: m.nCells)
        for f in 0..<m.nFaces {
            let o = Int(m.owner[f])
            let v = dot(m.faceAreas[f], fc[f] - est[o])
            cc[o] += v * (0.75 * fc[f] + 0.25 * est[o]); vol[o] += v
            if f < m.nInternalFaces {
                let nb = Int(m.neighbour[f])
                let w = dot(m.faceAreas[f], est[nb] - fc[f])
                cc[nb] += w * (0.75 * fc[f] + 0.25 * est[nb]); vol[nb] += w
            }
        }
        for c in 0..<m.nCells {
            cc[c] = abs(vol[c]) > 1e-300 ? cc[c] / vol[c] : est[c]
            vol[c] /= 3
        }
        return (fc, cc, vol)
    }

    /// checkMesh's geometry checks, cell by cell.
    public static func problemCells(_ m: Mesh) -> MeshProblemCells {
        var r = MeshProblemCells()
        let tiny = 1e-150      // OpenFOAM's ROOTVSMALL
        let (faceCentres, cellCentres, cellVolumes) = openFOAMGeometry(m)
        var nonOrth = Set<Int32>(), skew = Set<Int32>(), invalid = Set<Int32>()
        let cosLimit = cos(MeshProblemCells.nonOrthogonalityLimit * .pi / 180)

        func skewness(_ f: Int, _ cP: Vec3, _ d: Vec3, boundary: Bool) -> Double {
            let S = m.faceAreas[f], fc = faceCentres[f]
            let cpf = fc - cP
            let sv = cpf - (dot(S, cpf) / (dot(S, d) + tiny)) * d
            let svMag = norm(sv)
            let svHat = (1 / (svMag + tiny)) * sv
            var fd = (boundary ? 0.4 : 0.2) * norm(d) + tiny
            for j in m.faceNodeRange(f) { fd = max(fd, abs(dot(svHat, m.points[Int(m.faceNodes[j])] - fc))) }
            return svMag / fd
        }

        for f in 0..<m.nFaces {
            let P = m.owner[f]
            let cP = cellCentres[Int(P)]
            let S = m.faceAreas[f], fc = faceCentres[f]
            if dot(S, fc - cP) <= 0 { invalid.insert(P); r.invertedPyramids += 1 }
            if f < m.nInternalFaces {
                let N = m.neighbour[f]
                let d = cellCentres[Int(N)] - cP
                if dot(S, cellCentres[Int(N)] - fc) <= 0 { invalid.insert(N); r.invertedPyramids += 1 }
                // non-orthogonality: angle between the face normal and the centre-to-centre line
                let c = dot(S, d) / (m.faceAreaMag[f] * norm(d) + tiny)
                r.maxNonOrthogonality = max(r.maxNonOrthogonality, acos(max(-1, min(1, c))) * 180 / .pi)
                if c < cosLimit { r.nonOrthogonalFaces += 1; nonOrth.insert(P); nonOrth.insert(N) }
                let s = skewness(f, cP, d, boundary: false)
                r.maxSkewness = max(r.maxSkewness, s)
                if s > MeshProblemCells.skewnessLimit { r.skewedFaces += 1; skew.insert(P); skew.insert(N) }
            } else {
                let n = (1 / (m.faceAreaMag[f] + tiny)) * S
                let d = dot(n, fc - cP) * n
                let s = skewness(f, cP, d, boundary: true)
                r.maxSkewness = max(r.maxSkewness, s)
                if s > MeshProblemCells.skewnessLimit { r.skewedFaces += 1; skew.insert(P) }
            }
        }

        // aspect ratio (primitiveMeshTools::cellClosedness): per-direction sums of |face area|
        var sumMag = [Vec3](repeating: .zero, count: m.nCells)
        for f in 0..<m.nFaces {
            let a = m.faceAreas[f]
            let am = Vec3(abs(a.x), abs(a.y), abs(a.z))
            sumMag[Int(m.owner[f])] = sumMag[Int(m.owner[f])] + am
            if f < m.nInternalFaces { sumMag[Int(m.neighbour[f])] = sumMag[Int(m.neighbour[f])] + am }
        }
        let dirs = (0..<3).filter { $0 != m.twoDimensionalAxis }
        var high: [Int32] = []
        for c in 0..<m.nCells {
            let s = sumMag[c]
            var lo = Double.greatestFiniteMagnitude, hi = -Double.greatestFiniteMagnitude
            for k in dirs { lo = min(lo, s[k]); hi = max(hi, s[k]) }
            var ar = hi / (lo + tiny)
            if dirs.count == 3 {
                let v = max(tiny, cellVolumes[c])
                ar = max(ar, (s.x + s.y + s.z) / 6 / pow(v, 2.0 / 3.0))
            }
            r.maxAspectRatio = max(r.maxAspectRatio, ar)
            if ar > MeshProblemCells.aspectRatioLimit { high.append(Int32(c)) }
            if cellVolumes[c] <= tiny { invalid.insert(Int32(c)) }
        }
        let oq = orthogonalQuality(m)
        r.poorOrthogonalQuality = oq.indices.filter { oq[$0] < MeshProblemCells.orthogonalQualityLimit }.map(Int32.init)
        r.nonOrthogonal = nonOrth.sorted()
        r.skewed = skew.sorted()
        r.highAspectRatio = high
        r.invalid = invalid.sorted()
        return r
    }
}
