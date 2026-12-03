import Testing
import Foundation
@testable import FluidCraftMesh
@testable import FluidCraftSolver
@testable import FluidCraftFoam

@Suite struct ModesNoiseTests {
    /// The filtered DMD file (strongest first, positive frequencies) as OpenFOAM v2606 writes it;
    /// these numbers are from the cylinder tutorial, whose shedding mode is at St = 0.164.
    @Test func readsFilteredModes() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fc-dmd-\(UUID().uuidString.prefix(6))")
        defer { try? FileManager.default.removeItem(at: dir) }
        let d = dir.appendingPathComponent("postProcessing/dmd/140")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        try """
        # DMD output
        # Frequency\tMagnitude\tAmplitude (real)\tAmplitude (imag)\tEigenvalue (real)\tEigenvalue (imag)
        0.0000000000e+00\t1.0303e+02\t1.03e+02\t0\t1.0000000\t0
        2.0022000000e-02\t7.7730e+00\t1\t1\t0.9500000\t0.11
        1.6418000000e-01\t2.8790e+00\t1\t1\t0.5121000\t0.8587
        """.write(to: d.appendingPathComponent("filtered_dynamics_U.dat"), atomically: true, encoding: .utf8)
        try "1.9 1e-4 0 0 -0.99 0.05\n".write(to: d.appendingPathComponent("dynamics_U.dat"), atomically: true, encoding: .utf8)
        let m = FoamModes.read(caseDirectory: dir)
        #expect(m.count == 3)
        #expect(m[2].index == 2 && abs(m[2].frequency - 0.16418) < 1e-9)
        #expect(m[0].isSustained && m[2].isSustained && !m[1].isSustained)
    }

    /// Only plain names reach system/noiseDict, which OpenFOAM parses and could run code from.
    @Test func noiseDictOnlyTakesPlainNames() {
        for ok in ["0", "80", "1e-05", "2.5"] { #expect(FoamNoiseRun.isPlainTime(ok), "\(ok)") }
        for bad in ["nan", "inf", "0;", "1\"", "80 #codeStream", ""] { #expect(!FoamNoiseRun.isPlainTime(bad), "\(bad)") }
        for ok in ["observer0.dat", "observer12.dat", "observer3"] { #expect(FoamNoiseRun.isObserverFile(ok), "\(ok)") }
        for bad in ["observer0.dat\"", "observer#codeStream", "observer1.dat;", "observer.dat", "observerA.dat", "x.dat"] {
            #expect(!FoamNoiseRun.isObserverFile(bad), "\(bad)")
        }
    }

    /// A pure tone through OpenFOAM's noise utility, as FluidCraft drives it: the peak lands on the
    /// tone and the overall level is the tone's (rms pressure re 20 µPa).
    @Test(.enabled(if: hasOpenFOAM)) func noiseOfAToneHasItsLevel() throws {
        let env = try FoamMeshTools.environment()
        let dir = try FoamMeshTools.scratchCase("noise")
        defer { try? FileManager.default.removeItem(at: dir) }
        let rec = dir.appendingPathComponent("postProcessing/curle/0")
        try FileManager.default.createDirectory(at: rec, withIntermediateDirectories: true)
        let f0 = 0.25, dt = 0.05, A = 0.1          // kinematic pressure amplitude [m²/s²]
        var text = "# Curle\n# Position : (0 20 0)\n# Time p\n"
        for k in 0..<4000 { let t = Double(k) * dt; text += "\(t) \(A * sin(2 * .pi * f0 * t))\n" }
        try text.write(to: rec.appendingPathComponent("observer0.dat"), atomically: true, encoding: .utf8)
        var setup = CaseSetup()
        setup.general.time = .transient
        setup.openfoam.postProcessing.noise.enabled = true
        setup.openfoam.postProcessing.noise.observers = [[0, 20, 0]]
        var lines: [String] = []
        let spectra = FoamNoiseRun.run(caseDirectory: dir, setup: setup, environment: env) { lines.append($0) }
        let s = try #require(spectra.first, "\(lines)")
        let peak = try #require(s.peak)
        let rho = FoamCaseWriter.fluidMaterial(setup)?.density ?? 1.225
        let expected = 20 * log10(rho * A / 2.0.squareRoot() / 2e-5)
        print(String(format: "noise: tone %.4g Hz -> peak %.4g Hz; overall %.2f dB, expected %.2f dB", f0, peak.frequency, s.overall ?? .nan, expected))
        #expect(abs(peak.frequency - f0) < 0.02)
        #expect(abs((s.overall ?? 0) - expected) < 1.0)
    }
}
