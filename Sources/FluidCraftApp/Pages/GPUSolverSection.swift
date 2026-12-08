import SwiftUI
import FluidCraftFoam

/// Settings › Tools: the Metal GPU pressure solver for the default OpenFOAM installation.
struct GPUSolverSection: View {
    @State private var status = "Checking…"
    @State private var ready = false
    @State private var building = false
    /// FluidCraft has the plug-in ready-made for this OpenFOAM: Install copies it (no compiler).
    @State private var readyMade = false
    @State private var log: [String] = []

    var body: some View {
        Section {
            HStack {
                Image(systemName: ready ? "checkmark.circle.fill" : "circle.dashed").foregroundStyle(ready ? .green : .secondary)
                Text(status).font(.callout)
                Spacer()
                if building { ProgressView().controlSize(.small) }
                Button(readyMade ? (ready ? "Reinstall" : "Install") : (ready ? "Rebuild" : "Build")) { build() }.disabled(building)
            }
            Text("Solves pressure in OpenFOAM on the Mac's GPU. FluidCraft comes with it ready-made for \(Self.readyMadeVersions) and installs it into OpenFOAM's user library folder; for other versions it compiles it from the source it ships, which needs Apple's command line developer tools (xcode-select --install). Runs install it on first use when needed.")
                .font(.caption).foregroundStyle(.secondary)
            if !log.isEmpty {
                Text(log.suffix(8).joined(separator: "\n")).font(.system(.caption2, design: .monospaced)).textSelection(.enabled)
            }
        } header: {
            HStack {
                Text("GPU pressure solver (Metal)")
                Text("Optional").font(.caption2).padding(.horizontal, 5).padding(.vertical, 1)
                    .background(Color.secondary.opacity(0.15), in: Capsule())
            }
        }
        .onAppear { refresh() }
    }

    func environment() -> FoamEnvironment? { try? FoamDiscovery.discover().first?.resolve() }

    /// "OpenFOAM v2606", from the ready-made plug-ins in the app.
    static var readyMadeVersions: String {
        let versions = Array(Set(MetalSolverPlugin.readyMadeKeys.compactMap { $0.split(separator: "-").first.map(String.init) })).sorted()
        return versions.isEmpty ? "no OpenFOAM version in this build" : "OpenFOAM " + versions.joined(separator: ", ")
    }

    func refresh() {
        DispatchQueue.global(qos: .utility).async {
            let text: String, ok: Bool
            var prebuilt = false
            if let env = environment() {
                prebuilt = MetalSolverPlugin.hasReadyMade(env)
                switch MetalSolverPlugin.status(env) {
                case .ready(let u): (text, ok) = ("Installed: \(u.lastPathComponent) (plug-in version \(MetalSolverPlugin.version))", true)
                case .needsBuild:
                    if prebuilt { (text, ok) = ("Not installed yet for this OpenFOAM (comes with FluidCraft, no compiler needed)", false) }
                    else { (text, ok) = (MetalSolverPlugin.hasCompiler ? "Not built yet for this OpenFOAM" : "Not built: needs Apple's command line developer tools", false) }
                case .unavailable(let why): (text, ok) = ("Not available: \(why)", false)
                }
            } else { (text, ok) = ("Needs OpenFOAM (install it above)", false) }
            DispatchQueue.main.async { status = text; ready = ok; readyMade = prebuilt }
        }
    }

    func build() {
        guard let env = environment() else { return }
        building = true; log = []
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try MetalSolverPlugin.install(env) { m in DispatchQueue.main.async { log.append(m) } } }
            DispatchQueue.main.async {
                building = false
                if case .failure(let e) = result { log.append("\(e)") }
                refresh()
            }
        }
    }
}
