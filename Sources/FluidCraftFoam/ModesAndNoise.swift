import Foundation
import FluidCraftMesh
import FluidCraftSolver

// Flow modes (OpenFOAM's DMD function object) and far-field noise (the Curle function object,
// then OpenFOAM's `noise` utility): the dictionaries FluidCraft writes and the results it reads.

extension FoamCaseWriter {
    /// The DMD and Curle function objects for controlDict (transient runs only).
    static func modeAndNoiseFunctions(_ post: FoamPostProcessing, transient: Bool, usesPrgh: Bool, mesh: Mesh) -> String {
        guard transient else { return "" }
        var out = ""
        let dmd = post.dmd
        if dmd.enabled {
            let field = dmd.field == "p" ? (usesPrgh ? "p_rgh" : "p") : "U"
            out += "    dmd\n    {\n"
            out += "        type            DMD;\n        libs            (fieldFunctionObjects);\n        DMDModel        STDMD;\n"
            out += "        field           \(field);\n        nModes          \(max(1, dmd.modes));\n"
            out += "        executeControl  timeStep;\n        executeInterval \(max(1, dmd.everySteps));\n        writeControl    onEnd;\n"
            if dmd.timeStart > 0 { out += "        timeStart       \(FoamNum.s(dmd.timeStart));\n" }
            out += "    }\n\n"
        }
        let noise = post.noise
        let observers = noise.observers.filter { $0.count == 3 }
        let walls = noise.patches.isEmpty ? mesh.boundaryZones.filter { $0.kind == .wall }.map(\.name) : noise.patches
        if noise.enabled && !observers.isEmpty && !walls.isEmpty {
            out += "    curle\n    {\n"
            out += "        type            Curle;\n        libs            (fieldFunctionObjects);\n"
            out += "        patches         (\(walls.map { MeshWriters.foamName($0) }.joined(separator: " ")));\n"
            out += "        c0              \(FoamNum.s(noise.speedOfSound));\n"
            out += "        p               \(usesPrgh ? "p_rgh" : "p");\n"
            out += "        input           point;\n        output          point;\n"
            out += "        observerPositions\n        (\n" + observers.map { "            \(FoamNum.vec($0))\n" }.joined() + "        );\n"
            out += "        executeControl  timeStep;\n        executeInterval 1;\n"
            if noise.timeStart > 0 { out += "        timeStart       \(FoamNum.s(noise.timeStart));\n" }
            out += "    }\n\n"
        }
        return out
    }
}

/// One mode of the flow from OpenFOAM's DMD: its frequency and how much of the flow it carries.
public struct DMDMode: Sendable, Equatable, Identifiable {
    public var id: Int { index }
    /// 0-based, as in the mode field names (modeRe_<index>_U_dmd).
    public var index: Int
    public var frequency: Double
    public var magnitude: Double
    /// Growth (positive) or decay (negative) per snapshot, from |eigenvalue| − 1.
    public var growth: Double
    /// Neither growing nor dying out (within 0.5 % per snapshot): part of the settled flow.
    public var isSustained: Bool { abs(growth) < 0.005 }
}

public enum FoamModes {
    /// The modes of the last DMD run in a case: postProcessing/dmd/<time>/filtered_dynamics_<field>,
    /// the kept modes, strongest first, in the order of the mode fields (modeRe_0, modeRe_1, …).
    /// (dynamics_<field> lists every raw mode, conjugate pairs included.)
    public static func read(caseDirectory dir: URL) -> [DMDMode] {
        let root = dir.appendingPathComponent("postProcessing/dmd")
        let fm = FileManager.default
        let times = ((try? fm.contentsOfDirectory(atPath: root.path)) ?? []).compactMap { n in Double(n).map { (n, $0) } }.sorted { $0.1 < $1.1 }
        guard let t = times.last else { return [] }
        let tdir = root.appendingPathComponent(t.0)
        guard let file = ((try? fm.contentsOfDirectory(atPath: tdir.path)) ?? []).sorted().first(where: { $0.hasPrefix("filtered_dynamics_") }),
              let text = try? String(contentsOf: tdir.appendingPathComponent(file), encoding: .utf8) else { return [] }
        var modes: [DMDMode] = []
        for line in text.split(separator: "\n") where !line.hasPrefix("#") {
            let v = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).compactMap { Double($0) }
            guard v.count >= 6 else { continue }
            modes.append(DMDMode(index: modes.count, frequency: v[0], magnitude: v[1], growth: (v[4] * v[4] + v[5] * v[5]).squareRoot() - 1))
        }
        return modes
    }

    /// The display name of mode `i`'s field component in FluidCraft (see FoamResults).
    public static func fieldName(mode i: Int, field: String, component: String?) -> String {
        "DMD mode \(i + 1) \(field)" + (component.map { " \($0)" } ?? "")
    }
}

/// The sound at one observer point: narrow-band and one-third-octave sound pressure levels.
public struct NoiseSpectrum: Sendable, Equatable, Identifiable {
    public var id: Int { observer }
    public var observer: Int
    public var position: [Double]
    public var frequency: [Double] = []
    public var spl: [Double] = []
    public var thirdOctaveFrequency: [Double] = []
    public var thirdOctaveSPL: [Double] = []
    /// Overall level [dB] summed over the narrow band (re 20 µPa).
    public var overall: Double? {
        guard !spl.isEmpty else { return nil }
        let e = spl.reduce(0) { $0 + pow(10, $1 / 10) }
        return e > 0 ? 10 * log10(e) : nil
    }
    /// The loudest narrow-band frequency (the tone, for vortex shedding).
    public var peak: (frequency: Double, level: Double)? {
        guard let i = spl.indices.filter({ frequency[$0] > 0 }).max(by: { spl[$0] < spl[$1] }) else { return nil }
        return (frequency[i], spl[i])
    }
}

public enum FoamNoiseRun {
    /// A time folder name OpenFOAM writes: digits, one point, an exponent.
    static func isPlainTime(_ n: String) -> Bool {
        !n.isEmpty && n.allSatisfy { $0.isASCII && ($0.isNumber || ".eE+-".contains($0)) } && Double(n) != nil
    }
    /// Curle's recording files: observer<n>.dat (or without the extension).
    static func isObserverFile(_ n: String) -> Bool {
        guard n.hasPrefix("observer") else { return false }
        var rest = n.dropFirst(8)
        if rest.hasSuffix(".dat") { rest = rest.dropLast(4) }
        return !rest.isEmpty && rest.allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// After a run with Curle observers: write system/noiseDict for the recorded samples, run
    /// OpenFOAM's `noise` (pointNoise, Hanning windows with 50 % overlap) and read the spectra.
    public static func run(caseDirectory dir: URL, setup: CaseSetup, environment env: FoamEnvironment,
                           log: (String) -> Void) -> [NoiseSpectrum] {
        let noise = setup.openfoam.postProcessing.noise
        let fm = FileManager.default
        let root = dir.appendingPathComponent("postProcessing/curle")
        // Names go into system/noiseDict, which OpenFOAM parses (where #codeStream and similar can run
        // code), so only plain names are accepted: a numeric time folder and observer<n>.dat files.
        let times = ((try? fm.contentsOfDirectory(atPath: root.path)) ?? []).filter(isPlainTime).compactMap { n in Double(n).map { (n, $0) } }.sorted { $0.1 < $1.1 }
        guard let t = times.first else { log("Noise: no Curle recordings were written (is the run transient, with observers?)."); return [] }
        let files = ((try? fm.contentsOfDirectory(atPath: root.appendingPathComponent(t.0).path)) ?? [])
            .filter(isObserverFile).sorted { (Int($0.dropFirst(8).prefix { $0.isNumber }) ?? 0) < (Int($1.dropFirst(8).prefix { $0.isNumber }) ?? 0) }
        guard let first = files.first, let text = try? String(contentsOf: root.appendingPathComponent(t.0).appendingPathComponent(first), encoding: .utf8) else {
            log("Noise: no observer files in postProcessing/curle/\(t.0)."); return []
        }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        let header = lines.prefix { $0.hasPrefix("#") }.count
        let samples = lines.dropFirst(header).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.count
        guard samples >= 64 else {
            log("Noise: only \(samples) samples were recorded; run longer (at least 64 time steps after the recording starts)."); return []
        }
        var N = 1
        while N * 2 <= samples / 2 { N *= 2 }      // at least three half-overlapping windows
        // the band OpenFOAM reports defaults to 25 Hz–10 kHz (audio); use the recording's own range
        let first2 = lines.dropFirst(header).prefix(2).compactMap { $0.split(whereSeparator: { $0 == " " || $0 == "\t" }).first.flatMap { Double($0) } }
        let dt = first2.count == 2 ? first2[1] - first2[0] : 0
        let nyquist = dt > 0 ? 0.5 / dt : 1e4
        let thermal = FoamCaseWriter.resolvedApplication(setup).isThermal
        let rhoRef = thermal ? 1 : (FoamCaseWriter.fluidMaterial(setup)?.density ?? 1.225)
        let dict = FoamFile.header("dictionary", "noiseDict", location: "system") + """
        noiseModel      pointNoise;

        pointNoiseCoeffs
        {
            windowModel     Hanning;
            HanningCoeffs { overlapPercent 50; symmetric yes; extended yes; }
            files
            (
        \(files.map { "        \"postProcessing/curle/\(t.0)/\($0)\"" }.joined(separator: "\n"))
            );
            nHeaderLine     \(header);
            refColumn       0;
            componentColumns (1);
            mergeSeparators yes;
            separator       " ";
            N               \(N);
            rhoRef          \(FoamNum.s(rhoRef));
            minFreq         0;
            maxFreq         \(FoamNum.s(nyquist));
        }

        """
        do { try dict.write(to: dir.appendingPathComponent("system/noiseDict"), atomically: true, encoding: .utf8) } catch {
            log("Noise: could not write system/noiseDict: \(error)"); return []
        }
        try? fm.removeItem(at: dir.appendingPathComponent("postProcessing/noise"))
        var output = ""
        let status = FoamProcess(environment: env, caseDirectory: dir, command: "noise", arguments: ["-dict", "system/noiseDict"],
                                 logURL: dir.appendingPathComponent("log.noise")).run { output += $0 + "\n" }
        guard status == 0 else { log("Noise: OpenFOAM's noise utility failed (see log.noise)."); return [] }
        let spectra = read(caseDirectory: dir, observers: noise.observers)
        let windows = (samples - N) / (N / 2) + 1
        log("Noise: \(samples) samples per observer, \(windows) Hanning windows of \(N); spectra in postProcessing/noise.")
        return spectra
    }

    /// The spectra `noise` wrote: postProcessing/noise/pointNoise/input<i>/…/SPL_dB_f and SPL13_dB_fm.
    public static func read(caseDirectory dir: URL, observers: [[Double]]) -> [NoiseSpectrum] {
        let base = dir.appendingPathComponent("postProcessing/noise")
        guard let e = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil) else { return [] }
        var narrow: [Int: URL] = [:], third: [Int: URL] = [:]
        for case let u as URL in e {
            let name = u.lastPathComponent
            guard name.hasPrefix("SPL_dB_f") || name.hasPrefix("SPL13_dB_fm") else { continue }
            guard let input = u.pathComponents.first(where: { $0.hasPrefix("input") }).flatMap({ Int($0.dropFirst(5)) }) else { continue }
            if name.hasPrefix("SPL13") { third[input] = u } else { narrow[input] = u }
        }
        func columns(_ u: URL?) -> ([Double], [Double]) {
            guard let u, let text = try? String(contentsOf: u, encoding: .utf8) else { return ([], []) }
            var x: [Double] = [], y: [Double] = []
            for line in text.split(separator: "\n") where !line.hasPrefix("#") {
                let v = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).compactMap { Double($0) }
                if v.count >= 2, v[1].isFinite { x.append(v[0]); y.append(v[1]) }
            }
            return (x, y)
        }
        return Set(narrow.keys).union(third.keys).sorted().map { i in
            var s = NoiseSpectrum(observer: i, position: i < observers.count ? observers[i] : [])
            (s.frequency, s.spl) = columns(narrow[i])
            (s.thirdOctaveFrequency, s.thirdOctaveSPL) = columns(third[i])
            return s
        }
    }
}
