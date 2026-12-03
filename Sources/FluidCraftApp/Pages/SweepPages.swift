import SwiftUI
import FluidCraftMesh
import FluidCraftSolver
import FluidCraftFoam

extension Workspace {
    func runSweep(_ p: SweepParameter, values: [Double]) {
        guard let mesh, !isRunning, !values.isEmpty else { return }
        guard approveFoamContent() else { return }
        isRunning = true; sweepRunning = true; sweepCancel = false
        sweepParameter = p; sweepRuns = []
        let s = setup
        log("Parameter sweep: \(p.label) = \(values.map { String(format: "%.6g", $0) }.joined(separator: ", ")) (\(values.count) OpenFOAM runs)", .command)
        DispatchQueue.global(qos: .userInitiated).async {
            _ = FoamSweep.run(mesh: mesh, setup: s, parameter: p, values: values,
                              log: { m in DispatchQueue.main.async { self.log(m) } },
                              isCancelled: { self.sweepCancel },
                              progress: { r in DispatchQueue.main.async { self.sweepRuns.append(r); self.statusText = "Sweep: \(self.sweepRuns.count) of \(values.count) runs" } },
                              started: { job in DispatchQueue.main.async { self.foamJob = job; if self.sweepCancel { job.cancel() } } })
            DispatchQueue.main.async {
                self.isRunning = false; self.sweepRunning = false; self.foamJob = nil; self.statusText = "Ready"
                self.log("Sweep finished: \(self.sweepRuns.filter { $0.failure == nil }.count) of \(values.count) runs succeeded.")
                self.plotSweep()
            }
        }
    }

    /// Each report against the swept parameter, in the XY Plot tab.
    func plotSweep() {
        guard let p = sweepParameter else { return }
        let ok = sweepRuns.filter { $0.failure == nil }
        let names = Array(Set(ok.flatMap { $0.reports.keys })).sorted()
        guard !names.isEmpty else { return }
        xyPlot = XYPlotData(title: "Parameter sweep", xLabel: p.label, yLabel: "report value",
                            series: names.map { n in .init(name: n, points: ok.compactMap { r in r.reports[n].map { XYPoint(id: r.id, x: r.value, y: $0) } }) })
        graphicsTab = .xy
    }

    func saveSweepCSV() {
        guard let p = sweepParameter else { return }
        let panel = NSSavePanel(); panel.allowedContentTypes = [.commaSeparatedText]; panel.nameFieldStringValue = "sweep.csv"
        if panel.runModal() == .OK, let u = panel.url {
            do { try FoamSweep.csv(sweepRuns, parameter: p).write(to: u, atomically: true, encoding: .utf8); log("Saved \(u.path)") }
            catch { log("\(error)", .error) }
        }
    }

    func computeGCI() {
        guard let mesh else { return }
        let cases = gciCases.compactMap { $0 }
        let s = setup
        DispatchQueue.global(qos: .userInitiated).async {
            let r = Result { try FoamGridConvergence.compute(cases: cases, mesh: mesh, setup: s) }
            DispatchQueue.main.async {
                switch r {
                case .success(let (cells, rows)):
                    self.gciCells = cells; self.gciRows = rows
                    self.log("Grid convergence (cells \(cells.map(String.init).joined(separator: " / "))):")
                    for row in rows {
                        if let g = row.result {
                            self.log(String(format: "  %@: order %.2f, extrapolated %.6g, GCI (fine) %.2f %%%@", row.report, g.order, g.extrapolated, 100 * g.gciFine, g.oscillatory ? " (oscillatory)" : ""))
                        } else { self.log("  \(row.report): no GCI (equal values, or not converging monotonically enough to extrapolate)") }
                    }
                case .failure(let e): self.log("Grid convergence: \(e)", .error)
                }
            }
        }
    }
}

struct SweepSection: View {
    @Bindable var ws: Workspace
    @State private var parameter: SweepParameter?
    @State private var from = 0.5
    @State private var to = 2.0
    @State private var count = 4
    var options: [SweepParameter] { ws.mesh.map { SweepParameter.available(ws.setup, mesh: $0) } ?? [] }
    var values: [Double] { count <= 1 ? [from] : (0..<count).map { from + (to - from) * Double($0) / Double(count - 1) } }
    var body: some View {
        Section("Parameter sweep") {
            Picker("Vary", selection: $parameter) {
                Text("Choose…").tag(SweepParameter?.none)
                ForEach(options) { Text($0.label).tag(SweepParameter?.some($0)) }
            }
            .onChange(of: parameter) { _, p in
                if let v = p?.current(in: ws.setup), v > 0 { from = v * 0.5; to = v * 2 }
            }
            if parameter != nil {
                NumberField(label: "From", value: $from)
                NumberField(label: "To", value: $to)
                Stepper("Runs: \(count)", value: $count, in: 1...20)
                Text("Values: " + values.map { String(format: "%.4g", $0) }.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button(ws.sweepRunning ? "Running…" : "Run Sweep") { if let p = parameter { ws.runSweep(p, values: values) } }
                        .disabled(ws.isRunning || ws.mesh == nil)
                    if ws.sweepRunning { Button("Stop") { ws.stop() } }
                }
            }
            if !ws.sweepRuns.isEmpty {
                let names = Array(Set(ws.sweepRuns.flatMap { $0.reports.keys })).sorted()
                ForEach(ws.sweepRuns) { r in
                    HStack(alignment: .top) {
                        Text(String(format: "%.4g", r.value)).monospacedDigit().frame(width: 70, alignment: .leading)
                        if let f = r.failure { Text(f).font(.caption).foregroundStyle(.red).lineLimit(2) }
                        else {
                            Text(names.compactMap { n in r.reports[n].map { String(format: "%@ %.5g", n, $0) } }.joined(separator: " · "))
                                .font(.caption).monospacedDigit()
                        }
                        Spacer()
                        Text(String(format: "%.0f s", r.seconds)).font(.caption).foregroundStyle(.secondary)
                    }
                }
                HStack { Button("Plot") { ws.plotSweep() }; Button("Save CSV…") { ws.saveSweepCSV() } }
            }
            Text("Runs the case once per value with OpenFOAM, each in its own case folder next to this one (…_sweep1, _sweep2, …), and collects every report definition's final value (steady) or its mean over the last quarter (transient).")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct GCISection: View {
    @Bindable var ws: Workspace
    let labels = ["Fine mesh", "Medium mesh", "Coarse mesh"]
    var body: some View {
        Section("Grid convergence (GCI)") {
            ForEach(0..<3, id: \.self) { i in
                HStack {
                    Text(labels[i]).frame(width: 96, alignment: .leading)
                    Text(ws.gciCases[i]?.lastPathComponent ?? "—").foregroundStyle(ws.gciCases[i] == nil ? .secondary : .primary).lineLimit(1)
                    Spacer()
                    if let u = ws.gciCases[i], let n = FoamGridConvergence.cellCount(u) { Text("\(n) cells").font(.caption).foregroundStyle(.secondary) }
                    Button("This Case") { ws.gciCases[i] = ws.resultsCaseDirectory }.controlSize(.small)
                    Button("Choose…") {
                        let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false
                        if p.runModal() == .OK { ws.gciCases[i] = p.url }
                    }.controlSize(.small)
                }
            }
            Button("Compute") { ws.computeGCI() }.disabled(ws.gciCases.contains(where: { $0 == nil }) || ws.mesh == nil)
            ForEach(ws.gciRows, id: \.report) { row in
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.report).fontWeight(.medium)
                    if let g = row.result {
                        Text(String(format: "values %.6g / %.6g / %.6g · order %.2f · extrapolated %.6g", g.values[0], g.values[1], g.values[2], g.order, g.extrapolated))
                            .font(.caption).monospacedDigit()
                        Text(String(format: "GCI (fine mesh) %.2f %% · fine-mesh error %.2f %%%@", 100 * g.gciFine, 100 * g.extrapolatedError, g.oscillatory ? " · oscillatory: indicative only" : ""))
                            .font(.caption).foregroundStyle(g.oscillatory ? .orange : .secondary)
                    } else {
                        Text("No estimate: the values do not change monotonically enough to extrapolate.").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Text("Three runs of this case on systematically refined meshes (each about 1.3× finer or more in every direction). From each run's cell count and its monitors, the ASME procedure (Celik et al. 2008) gives the apparent order, the Richardson-extrapolated value and the fine-mesh convergence index: the numerical uncertainty of the fine-mesh result.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
