import SwiftUI
import FluidCraftSolver
import FluidCraftFoam

extension Workspace {
    /// Load another OpenFOAM run and set it against the results on screen.
    func compare(with dir: URL) {
        guard let current = solver, hasResults else { log("Load or run this case's results first.", .warning); return }
        let s = setup
        log("Comparing with \(dir.path)…")
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try FoamComparison.load(other: dir, current: current, setup: s) }
            DispatchQueue.main.async {
                switch result {
                case .success(let c):
                    self.applyComparison(c)
                    let how = c.sameMesh ? "same mesh, cell by cell" : "different mesh: each cell takes the value of the other mesh's cell around its centre"
                    self.log("Compared with \(dir.lastPathComponent) at time \(c.time) (\(how); \(c.matchedCells) of \(c.totalCells) cells).")
                    for d in c.differences { self.log(String(format: "  %@: largest difference %.4g, rms %.4g", d.field, d.maxAbs, d.rms)) }
                    if !c.reports.names.isEmpty { self.log("  Its monitors are drawn dashed in Report Plots.") }
                case .failure(let e):
                    self.log("Could not compare: \(e)", .error)
                }
            }
        }
    }

    func applyComparison(_ c: RunComparison) {
        clearComparison(refresh: false)
        comparison = c
        for (k, v) in c.fields { solver?.extraFields[k] = v }
        refreshDisplay()
    }

    func clearComparison(refresh: Bool = true) {
        if let old = comparison { for k in old.fields.keys { solver?.extraFields[k] = nil } }
        comparison = nil
        if refresh { refreshDisplay() }
    }
}

struct CompareSection: View {
    @Bindable var ws: Workspace
    var body: some View {
        Section("Compare with another run") {
            HStack {
                Button("Choose OpenFOAM Case…") {
                    let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false
                    p.message = "Choose the case folder of another run (same geometry; the mesh may differ)"
                    if p.runModal() == .OK, let u = p.url { ws.compare(with: u) }
                }
                .disabled(!ws.hasResults)
                if ws.comparison != nil { Button("Clear") { ws.clearComparison() } }
            }
            if let c = ws.comparison {
                Text("\(c.caseDirectory.lastPathComponent), time \(c.time) · \(c.sameMesh ? "same mesh" : "mapped from a different mesh (\(c.matchedCells) of \(c.totalCells) cells)")")
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(c.differences, id: \.field) { d in
                    HStack {
                        Text(d.field)
                        Spacer()
                        Text(String(format: "max |Δ| %.3g · rms %.3g", d.maxAbs, d.rms)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                        Button("Show Δ") { show(RunComparison.differenceName(d.field)) }.controlSize(.small)
                        Button("Other") { show(RunComparison.otherName(d.field)) }.controlSize(.small)
                    }
                }
            }
            Text("Loads the latest time of another OpenFOAM case (a finer mesh, other settings) and adds its fields and the differences to Contours; its monitors are drawn dashed in Report Plots. On a different mesh each cell takes the value of the other mesh's cell that contains its centre.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    func show(_ field: String) {
        ws.display.field = field
        ws.display.mode = .contours
        ws.graphicsTab = .viewport
        ws.refreshDisplay()
    }
}
