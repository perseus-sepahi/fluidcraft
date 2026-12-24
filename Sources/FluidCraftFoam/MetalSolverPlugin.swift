import Foundation
import FluidCraftSolver

/// The Metal GPU pressure solver for OpenFOAM (`metalAMGPCG` in `libmetalSolvers`), installed into
/// the user library folder (`FOAM_USER_LIBBIN`) of the OpenFOAM installation a case runs with.
///
/// FluidCraft comes with the plug-in ready-made for the OpenFOAM versions it was released for
/// (built by Scripts/build-app.sh, in Contents/Frameworks as `libmetalSolvers-<version>-<options>.dylib`),
/// so those versions need no compiler: the copy is checked with OpenFOAM's `foamHasLibrary` before a
/// run relies on it. Other versions compile it from the source FluidCraft ships, which needs Apple's
/// command line developer tools.
public enum MetalSolverPlugin {
    /// Bump when the plug-in changes what it does, so installed copies are replaced.
    /// 2: GAMG finishes a GPU solve that does not converge; plans follow mesh changes; asymmetric matrices go to GAMG.
    /// 3: after a pass without progress, a field's passes ask for at least a tenfold reduction.
    /// (Still 3 with OpenFOAM v2612's solver interface: the source then also compiles for v2612, and
    /// is unchanged for the versions that had a copy.)
    public static let version = "3"
    public static let solverName = "metalAMGPCG"
    public static let libraryName = "metalSolvers"

    public enum Status: Equatable, Sendable {
        case ready(URL)
        case needsBuild
        case unavailable(String)
    }

    /// The app bundle's Contents folder, for the app and for its command-line tool (Contents/Helpers).
    static var appContents: URL? {
        guard let exe = Bundle.main.executableURL?.resolvingSymlinksInPath() else { return nil }
        let dir = exe.deletingLastPathComponent()
        guard ["MacOS", "Helpers"].contains(dir.lastPathComponent),
              dir.deletingLastPathComponent().lastPathComponent == "Contents" else { return nil }
        return dir.deletingLastPathComponent()
    }

    /// The plug-in source: in the app bundle, or (development and tests) in the repository.
    public static var sourceDirectory: URL? {
        let fm = FileManager.default
        if let r = appContents?.appendingPathComponent("Resources/metalSolvers"),
           fm.fileExists(atPath: r.appendingPathComponent("build.sh").path) { return r }
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("OpenFOAM/metalSolvers")
        return fm.fileExists(atPath: repo.appendingPathComponent("build.sh").path) ? repo : nil
    }

    /// Where the ready-made plug-ins are (the app's Contents/Frameworks; tests point it elsewhere).
    nonisolated(unsafe) public static var readyMadeDirectory: URL? = appContents?.appendingPathComponent("Frameworks")

    static func readyMadeName(_ key: String) -> String { "libmetalSolvers-\(key).dylib" }

    /// The OpenFOAM versions FluidCraft has the plug-in ready-made for ("v2606-darwin64ClangDPInt32Opt").
    public static var readyMadeKeys: [String] {
        guard let dir = readyMadeDirectory,
              let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return [] }
        return names.filter { $0.hasPrefix("libmetalSolvers-") && $0.hasSuffix(".dylib") }
            .map { String($0.dropFirst("libmetalSolvers-".count).dropLast(".dylib".count)) }.sorted()
    }

    static func readyMade(forKey key: String?) -> URL? {
        guard let key, let dir = readyMadeDirectory else { return nil }
        let u = dir.appendingPathComponent(readyMadeName(key))
        return FileManager.default.fileExists(atPath: u.path) ? u : nil
    }

    /// What a plug-in has to match in an installation: its user library folder, and its version
    /// and build options (`WM_PROJECT_VERSION-WM_OPTIONS`, e.g. "v2606-darwin64ClangDPInt32Opt").
    struct InstallationInfo: Sendable {
        var userLibDir: URL
        var key: String?
    }

    nonisolated(unsafe) private static var infos: [FoamEnvironment: InstallationInfo] = [:]
    nonisolated(unsafe) private static var failures: [FoamEnvironment: String] = [:]
    private static let lock = NSLock()
    /// One install at a time. Runs that start together (a sweep's jobs, the tests) each find the
    /// plug-in missing; the first installs it and the others wait, then find it there.
    private static let installLock = NSRecursiveLock()

    /// Asked of the installation once.
    static func info(_ env: FoamEnvironment) -> InstallationInfo? {
        lock.lock(); if let i = infos[env] { lock.unlock(); return i }; lock.unlock()
        var lines: [String] = []
        let tmp = FileManager.default.temporaryDirectory
        let code = FoamProcess(environment: env, caseDirectory: tmp, command: "/bin/sh",
                               arguments: ["-c", "printf '%s\\n%s\\n%s\\n' \"$FOAM_USER_LIBBIN\" \"$WM_PROJECT_VERSION\" \"$WM_OPTIONS\""],
                               logURL: nil).run { lines.append($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        guard code == 0, let path = lines.first, path.hasPrefix("/") else { return nil }
        let version = lines.count > 1 ? lines[1] : "", options = lines.count > 2 ? lines[2] : ""
        let i = InstallationInfo(userLibDir: URL(fileURLWithPath: path),
                                 key: version.isEmpty || options.isEmpty ? nil : "\(version)-\(options)")
        lock.lock(); infos[env] = i; lock.unlock()
        return i
    }

    /// `FOAM_USER_LIBBIN` of an installation.
    static func userLibDir(_ env: FoamEnvironment) -> URL? { info(env)?.userLibDir }

    static func stamp(_ dir: URL) -> URL { dir.appendingPathComponent("libmetalSolvers.fluidcraft") }

    public static func status(_ env: FoamEnvironment) -> Status {
        #if !arch(arm64)
        return .unavailable("needs an Apple silicon Mac")
        #else
        guard let info = info(env) else { return .unavailable("could not ask OpenFOAM for its user library folder") }
        let lib = info.userLibDir.appendingPathComponent("libmetalSolvers.dylib")
        let ok = FileManager.default.fileExists(atPath: lib.path)
            && (try? String(contentsOf: stamp(info.userLibDir), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) == version
        if ok { return .ready(lib) }
        guard sourceDirectory != nil || readyMade(forKey: info.key) != nil else {
            return .unavailable("the plug-in is missing from this copy of FluidCraft")
        }
        return .needsBuild
        #endif
    }

    /// FluidCraft has the plug-in ready-made for this installation's OpenFOAM version: installing it
    /// needs no compiler.
    public static func hasReadyMade(_ env: FoamEnvironment) -> Bool {
        readyMade(forKey: info(env)?.key) != nil
    }

    /// The Xcode Command Line Tools provide the compiler OpenFOAM's wmake uses.
    public static var hasCompiler: Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        p.arguments = ["--find", "clang++"]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        do { try p.run(); p.waitUntilExit(); return p.terminationStatus == 0 } catch { return false }
    }

    /// Install the plug-in for this installation: the ready-made copy when FluidCraft has one for its
    /// OpenFOAM version (and it loads), otherwise built from source.
    @discardableResult
    public static func install(_ env: FoamEnvironment, log: (String) -> Void) throws -> URL {
        installLock.lock(); defer { installLock.unlock() }
        if hasReadyMade(env) {
            do { return try installReadyMade(env, log: log) } catch {
                log("\(error) Building it from source instead.")
            }
        }
        return try build(env, log: log)
    }

    /// Put a built plug-in into an installation's user library folder, replacing the copy there in
    /// one step, so a run that starts meanwhile loads the old copy or the new one, never none. The
    /// stamp goes first: it is written again once the new copy is known to be good.
    private static func place(_ built: URL, in userLibDir: URL) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: userLibDir, withIntermediateDirectories: true)
        let lib = userLibDir.appendingPathComponent("libmetalSolvers.dylib")
        try? fm.removeItem(at: stamp(userLibDir))
        // a new file rather than a copy: it carries no quarantine flag from a downloaded app (the
        // signature is inside the library, so it stays valid)
        try Data(contentsOf: built).write(to: lib, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lib.path)
        return lib
    }

    /// Copy the ready-made plug-in into the installation's user library folder and check that this
    /// OpenFOAM loads it.
    @discardableResult
    public static func installReadyMade(_ env: FoamEnvironment, log: (String) -> Void) throws -> URL {
        guard let info = info(env) else { throw SolverError("Could not ask OpenFOAM for its user library folder.") }
        guard let key = info.key, let source = readyMade(forKey: key) else {
            throw SolverError("FluidCraft has no ready-made GPU solver for this OpenFOAM (\(info.key ?? "unknown version")).")
        }
        installLock.lock(); defer { installLock.unlock() }
        let fm = FileManager.default
        let lib = try place(source, in: info.userLibDir)
        var output: [String] = []
        let code = FoamProcess(environment: env, caseDirectory: fm.temporaryDirectory, command: "foamHasLibrary",
                               arguments: ["-verbose", "lib" + libraryName], logURL: nil).run { output.append($0) }
        guard code == 0 else {
            try? fm.removeItem(at: lib)
            throw SolverError("The ready-made GPU solver for OpenFOAM \(key) does not load here (foamHasLibrary: \(output.suffix(3).joined(separator: " ")))." )
        }
        try version.write(to: stamp(info.userLibDir), atomically: true, encoding: .utf8)
        log("GPU pressure solver installed (ready-made for OpenFOAM \(key)): \(lib.path)")
        return lib
    }

    /// Build the plug-in from source (about half a minute): into the installation's user library
    /// folder, or into `outputDirectory` (no stamp; Scripts/build-app.sh makes the ready-made copy
    /// this way). Built for macOS 15, the oldest macOS FluidCraft runs on. The library is built in a
    /// folder of its own and put in place when it is complete, so the copy an installation has stays
    /// usable during a rebuild.
    @discardableResult
    public static func build(_ env: FoamEnvironment, outputDirectory: URL? = nil, log: (String) -> Void) throws -> URL {
        guard let src = sourceDirectory else { throw SolverError("The GPU solver's source is missing from this copy of FluidCraft.") }
        guard hasCompiler else {
            throw SolverError("Building the GPU solver needs Apple's command line developer tools: run xcode-select --install in Terminal, then try again.")
        }
        var userLib: URL? = nil
        if outputDirectory == nil {
            guard let d = userLibDir(env) else { throw SolverError("Could not ask OpenFOAM for its user library folder.") }
            userLib = d
        }
        // installs share the work folder (its log.build is what an error message points to)
        installLock.lock(); defer { installLock.unlock() }
        let fm = FileManager.default
        let work = outputDirectory == nil
            ? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("FluidCraft/plugins/metalSolvers-\(version)")
            : fm.temporaryDirectory.appendingPathComponent("fluidcraft-metalSolvers-\(UUID().uuidString.prefix(8))")
        defer { if outputDirectory != nil { try? fm.removeItem(at: work) } }
        try? fm.removeItem(at: work)
        try fm.createDirectory(at: work.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: src, to: work)
        for leftover in ["lnInclude"] { try? fm.removeItem(at: work.appendingPathComponent(leftover)) }
        for item in (try? fm.contentsOfDirectory(atPath: work.appendingPathComponent("Make").path)) ?? []
        where item.hasPrefix("darwin") || item.hasPrefix("fcmetal-") || item.hasPrefix("linux") {
            try? fm.removeItem(at: work.appendingPathComponent("Make").appendingPathComponent(item))
        }
        let builtIn = outputDirectory ?? work.appendingPathComponent("built")
        try fm.createDirectory(at: builtIn, withIntermediateDirectories: true)
        var buildEnv = env
        buildEnv.variables["FCMETAL_LIBBIN"] = builtIn.path    // build.sh writes the library here
        log("Building the GPU pressure solver for OpenFOAM (once per OpenFOAM installation)…")
        var tail: [String] = []
        let code = FoamProcess(environment: buildEnv, caseDirectory: work, command: "/bin/bash", arguments: ["build.sh"],
                               logURL: work.appendingPathComponent("log.build")).run { line in
            tail.append(line); if tail.count > 12 { tail.removeFirst() }
        }
        let built = builtIn.appendingPathComponent("libmetalSolvers.dylib")
        guard code == 0, fm.fileExists(atPath: built.path) else {
            throw SolverError("Building the GPU solver failed (\(work.appendingPathComponent("log.build").path)):\n" + tail.joined(separator: "\n"))
        }
        guard let userLib else { return built }
        let lib = try place(built, in: userLib)
        try version.write(to: stamp(userLib), atomically: true, encoding: .utf8)
        log("GPU pressure solver installed: \(lib.path)")
        return lib
    }

    /// Build the ready-made copy for this installation into `directory`, named for its OpenFOAM
    /// version and options (Scripts/build-app.sh, through `fluidcraft foam gpu-plugin`).
    @discardableResult
    public static func buildReadyMade(_ env: FoamEnvironment, into directory: URL, log: (String) -> Void) throws -> URL {
        guard let key = info(env)?.key else { throw SolverError("Could not read this OpenFOAM's version and build options.") }
        let fm = FileManager.default
        let stage = fm.temporaryDirectory.appendingPathComponent("fluidcraft-readymade-\(UUID().uuidString.prefix(8))")
        defer { try? fm.removeItem(at: stage) }
        let built = try build(env, outputDirectory: stage, log: log)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = directory.appendingPathComponent(readyMadeName(key))
        try? fm.removeItem(at: target)
        try fm.moveItem(at: built, to: target)
        return target
    }

    /// Whether a run should solve pressure on the GPU: the setting, the kind of run, and the plug-in
    /// (installed on first use; a failed install is remembered for the session and the run uses GAMG).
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
            installLock.lock(); defer { installLock.unlock() }
            if case .ready = status(env) { return true }    // a run that started just before this one installed it
            lock.lock(); let failed = failures[env]; lock.unlock()
            if let failed { if mode == .always { log(failed) }; return false }
            do { try install(env, log: log); return true } catch {
                lock.lock(); failures[env] = "GPU pressure solver not installed: \(error)"; lock.unlock()
                log("GPU pressure solver not installed (\(error)); using GAMG.")
                return false
            }
        }
    }
}
