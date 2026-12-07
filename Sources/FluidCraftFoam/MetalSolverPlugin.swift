import Foundation
import FluidCraftSolver

/// The Metal GPU pressure solver for OpenFOAM (`metalAMGPCG` in `libmetalSolvers`): built from
/// the source FluidCraft ships, for the OpenFOAM installation a case runs with, into that
/// installation's user library folder (`FOAM_USER_LIBBIN`).
public enum MetalSolverPlugin {
    /// Bump when the plug-in source changes, so installed copies are rebuilt.
    /// 2: GAMG finishes a GPU solve that does not converge; plans follow mesh changes; asymmetric matrices go to GAMG.
    /// 3: after a pass without progress, a field's passes ask for at least a tenfold reduction.
    public static let version = "3"
    public static let solverName = "metalAMGPCG"
    public static let libraryName = "metalSolvers"

    public enum Status: Equatable, Sendable {
        case ready(URL)
        case needsBuild
        case unavailable(String)
    }

    /// The plug-in source: in the app bundle, or (development and tests) in the repository.
    public static var sourceDirectory: URL? {
        let fm = FileManager.default
        if let r = Bundle.main.resourceURL?.appendingPathComponent("metalSolvers"),
           fm.fileExists(atPath: r.appendingPathComponent("build.sh").path) { return r }
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("OpenFOAM/metalSolvers")
        return fm.fileExists(atPath: repo.appendingPathComponent("build.sh").path) ? repo : nil
    }

    nonisolated(unsafe) private static var libDirs: [FoamEnvironment: URL] = [:]
    nonisolated(unsafe) private static var failures: [FoamEnvironment: String] = [:]
    private static let lock = NSLock()

    /// `FOAM_USER_LIBBIN` of an installation (asked once).
    static func userLibDir(_ env: FoamEnvironment) -> URL? {
        lock.lock(); if let u = libDirs[env] { lock.unlock(); return u }; lock.unlock()
        var out = ""
        let tmp = FileManager.default.temporaryDirectory
        let code = FoamProcess(environment: env, caseDirectory: tmp, command: "printenv", arguments: ["FOAM_USER_LIBBIN"], logURL: nil)
            .run { out += $0 }
        let path = out.trimmingCharacters(in: .whitespacesAndNewlines)
        guard code == 0, path.hasPrefix("/") else { return nil }
        let u = URL(fileURLWithPath: path)
        lock.lock(); libDirs[env] = u; lock.unlock()
        return u
    }

    static func stamp(_ dir: URL) -> URL { dir.appendingPathComponent("libmetalSolvers.fluidcraft") }

    public static func status(_ env: FoamEnvironment) -> Status {
        #if !arch(arm64)
        return .unavailable("needs an Apple silicon Mac")
        #else
        guard sourceDirectory != nil else { return .unavailable("the plug-in source is missing from this copy of FluidCraft") }
        guard let dir = userLibDir(env) else { return .unavailable("could not ask OpenFOAM for its user library folder") }
        let lib = dir.appendingPathComponent("libmetalSolvers.dylib")
        let ok = FileManager.default.fileExists(atPath: lib.path)
            && (try? String(contentsOf: stamp(dir), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) == version
        return ok ? .ready(lib) : .needsBuild
        #endif
    }

    /// The Xcode Command Line Tools provide the compiler OpenFOAM's wmake uses.
    public static var hasCompiler: Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        p.arguments = ["--find", "clang++"]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        do { try p.run(); p.waitUntilExit(); return p.terminationStatus == 0 } catch { return false }
    }

    /// Build and install the plug-in for this installation (about half a minute).
    @discardableResult
    public static func build(_ env: FoamEnvironment, log: (String) -> Void) throws -> URL {
        guard let src = sourceDirectory else { throw SolverError("The GPU solver's source is missing from this copy of FluidCraft.") }
        guard hasCompiler else {
            throw SolverError("Building the GPU solver needs Apple's command line developer tools: run xcode-select --install in Terminal, then try again.")
        }
        guard let libDir = userLibDir(env) else { throw SolverError("Could not ask OpenFOAM for its user library folder.") }
        let fm = FileManager.default
        let work = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("FluidCraft/plugins/metalSolvers-\(version)")
        try? fm.removeItem(at: work)
        try fm.createDirectory(at: work.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: src, to: work)
        for leftover in ["lnInclude"] { try? fm.removeItem(at: work.appendingPathComponent(leftover)) }
        for item in (try? fm.contentsOfDirectory(atPath: work.appendingPathComponent("Make").path)) ?? []
        where item.hasPrefix("darwin") || item.hasPrefix("fcmetal-") || item.hasPrefix("linux") {
            try? fm.removeItem(at: work.appendingPathComponent("Make").appendingPathComponent(item))
        }
        log("Building the GPU pressure solver for OpenFOAM (once per OpenFOAM installation)…")
        var tail: [String] = []
        let code = FoamProcess(environment: env, caseDirectory: work, command: "/bin/bash", arguments: ["build.sh"],
                               logURL: work.appendingPathComponent("log.build")).run { line in
            tail.append(line); if tail.count > 12 { tail.removeFirst() }
        }
        let lib = libDir.appendingPathComponent("libmetalSolvers.dylib")
        guard code == 0, fm.fileExists(atPath: lib.path) else {
            throw SolverError("Building the GPU solver failed (\(work.appendingPathComponent("log.build").path)):\n" + tail.joined(separator: "\n"))
        }
        try version.write(to: stamp(libDir), atomically: true, encoding: .utf8)
        log("GPU pressure solver installed: \(lib.path)")
        return lib
    }

    /// Whether a run should solve pressure on the GPU: the setting, the kind of run, and the plug-in
    /// (built on first use; a failed build is remembered for the session and the run uses GAMG).
    public static func shouldUse(_ s: CaseSetup, application app: FoamApplication, environment env: FoamEnvironment,
                                 log: (String) -> Void) -> Bool {
        let mode = s.openfoam.gpuPressureSolver
        guard mode != .never, !app.isMultiRegion, app != .rhoCentralFoam, app != .potentialFoam else { return false }
        if mode == .automatic && !app.isTransient { return false }
        // Adaptive refinement (transient runs only) changes the mesh every few steps, and each change
        // makes the plug-in rebuild its global matrix and multigrid hierarchy on one CPU core. That has
        // not been measured to pay off, so GAMG solves those runs.
        if s.openfoam.adaptiveRefinement.enabled && app.isTransient {
            if mode == .always { log("GPU pressure solver not used with adaptive mesh refinement; using GAMG.") }
            return false
        }
        switch status(env) {
        case .ready: return true
        case .unavailable(let why):
            if mode == .always { log("GPU pressure solver not available (\(why)); using GAMG.") }
            return false
        case .needsBuild:
            lock.lock(); let failed = failures[env]; lock.unlock()
            if let failed { if mode == .always { log(failed) }; return false }
            do { try build(env, log: log); return true } catch {
                lock.lock(); failures[env] = "GPU pressure solver not built: \(error)"; lock.unlock()
                log("GPU pressure solver not built (\(error)); using GAMG.")
                return false
            }
        }
    }
}
