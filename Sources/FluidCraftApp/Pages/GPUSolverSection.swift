import SwiftUI
import FluidCraftFoam

/// Settings › Tools: the Metal GPU pressure solver for the default OpenFOAM installation.
struct GPUSolverSection: View {
    @State private var status = "Checking…"
    @State private var ready = false
    @State private var building = false
    @State private var log: [String] = []

    var body: some View {
        Section {
            HStack {
                Image(systemName: ready ? "checkmark.circle.fill" : "circle.dashed").foregroundStyle(ready ? .green : .secondary)
                Text(status).font(.callout)
                Spacer()
                if building { ProgressView().controlSize(.small) }
                Button(ready ? "Rebuild" : "Build") { build() }.disabled(building)
            }
            Text("Solves pressure in OpenFOAM on the Mac's GPU. FluidCraft compiles it from the source it ships, with OpenFOAM's own build tools and Apple's command line developer tools (xcode-select --install), and installs it into OpenFOAM's user library folder. Runs build it on first use when needed.")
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

    func refresh() {
        DispatchQueue.global(qos: .utility).async {
            let text: String, ok: Bool
            if let env = environment() {
                switch MetalSolverPlugin.status(env) {
                case .ready(let u): (text, ok) = ("Installed: \(u.lastPathComponent) (plug-in version \(MetalSolverPlugin.version))", true)
                case .needsBuild: (text, ok) = (MetalSolverPlugin.hasCompiler ? "Not built yet for this OpenFOAM" : "Not built: needs Apple's command line developer tools", false)
                case .unavailable(let why): (text, ok) = ("Not available: \(why)", false)
                }
            } else { (text, ok) = ("Needs OpenFOAM (install it above)", false) }
            DispatchQueue.main.async { status = text; ready = ok }
        }
    }

    func build() {
        guard let env = environment() else { return }
        building = true; log = []
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try MetalSolverPlugin.build(env) { m in DispatchQueue.main.async { log.append(m) } } }
            DispatchQueue.main.async {
                building = false
                if case .failure(let e) = result { log.append("\(e)") }
                refresh()
            }
        }
    }
}
