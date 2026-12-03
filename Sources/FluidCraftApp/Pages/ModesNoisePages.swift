import SwiftUI
import FluidCraftSolver
import FluidCraftFoam

extension Workspace {
    /// Noise spectra in the XY Plot tab: narrow-band SPL per observer.
    func showNoiseSpectra() {
        guard !noiseSpectra.isEmpty else { return }
        let series = noiseSpectra.map { s in
            XYPlotData.Series(name: "observer \(s.observer + 1)",
                              points: s.frequency.indices.filter { s.frequency[$0] > 0 }.map { XYPoint(id: $0, x: s.frequency[$0], y: s.spl[$0]) })
        }
        xyPlot = XYPlotData(title: "Far-field sound pressure level (Curle)", xLabel: "Frequency (Hz)", yLabel: "SPL (dB re 20 µPa)", series: series)
        graphicsTab = .xy
    }

    /// Run OpenFOAM's noise utility again on the recordings of the last run (e.g. after a change of
    /// observers' analysis settings), without solving again.
    func recomputeNoise() {
        // the same approval as a run: the case may come from someone else
        guard approveFoamContent() else { return }
        let dir = resultsCaseDirectory, s = setup
        do { try FoamLocations.validate(dir) } catch { log("\(error)", .error); return }
        log("Computing noise spectra from the recordings in \(dir.path)…")
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let env = try FoamLocations.installation(for: s).resolve()
                let spectra = FoamNoiseRun.run(caseDirectory: dir, setup: s, environment: env) { m in DispatchQueue.main.async { self.log(m) } }
                DispatchQueue.main.async {
                    self.noiseSpectra = spectra
                    for sp in spectra {
                        if let o = sp.overall, let p = sp.peak {
                            self.log(String(format: "  observer %d: overall %.1f dB, loudest at %.4g Hz (%.1f dB)", sp.observer + 1, o, p.frequency, p.level))
                        }
                    }
                    self.showNoiseSpectra()
                }
            } catch { DispatchQueue.main.async { self.log("Noise: \(error)", .error) } }
        }
    }

    /// Show a DMD mode as contours (cross-stream velocity for U modes, which shows shedding best).
    func showMode(_ m: DMDMode) {
        let field = setup.openfoam.postProcessing.dmd.field == "p" ? (FoamCaseWriter.resolvedApplication(setup).usesPrgh ? "p_rgh" : "p") : "U"
        let candidates = field == "U" ? ["y", "x", "z", "magnitude"].map { FoamModes.fieldName(mode: m.index, field: field, component: $0) }
                                      : [FoamModes.fieldName(mode: m.index, field: field, component: nil)]
        guard let name = candidates.first(where: { availableFields().contains($0) }) else {
            log("Mode \(m.index + 1) is not in the loaded results: load the final time (OpenFOAM writes the modes there).", .warning); return
        }
        display.field = name
        display.mode = .contours
        graphicsTab = .viewport
        refreshDisplay()
    }
}

struct DMDSection: View {
    @Bindable var ws: Workspace
    var dmd: Binding<FoamDMD> { $ws.setup.openfoam.postProcessing.dmd }
    var body: some View {
        Section("Flow modes (DMD, transient runs)") {
            Toggle("Find the flow's dominant oscillating patterns", isOn: dmd.enabled)
            if dmd.wrappedValue.enabled {
                Picker("Field", selection: dmd.field) { Text("Velocity (U)").tag("U"); Text("Pressure (p)").tag("p") }.pickerStyle(.segmented)
                Stepper("Modes kept: \(dmd.wrappedValue.modes)", value: dmd.modes, in: 1...50)
                Stepper("Snapshot every \(dmd.wrappedValue.everySteps) time steps", value: dmd.everySteps, in: 1...1000)
                NumberField(label: "Start after", value: dmd.timeStart, unit: "s")
            }
            if !ws.dmdModes.isEmpty {
                let ref = ws.setup.reference
                ForEach(ws.dmdModes) { m in
                    HStack {
                        Text("Mode \(m.index + 1)").frame(width: 62, alignment: .leading)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(m.frequency < 1e-9 ? (m.isSustained ? "mean flow" : "non-oscillating, dying out") : String(format: "%.5g Hz", m.frequency) + (m.isSustained ? "" : (m.growth < 0 ? " · dying out" : " · growing")))
                            if m.frequency > 1e-9 && ref.length > 0 && ref.velocity > 0 {
                                Text(String(format: "Strouhal %.4f (reference length and speed)", m.frequency * ref.length / ref.velocity)).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Text(String(format: "%.3g", m.magnitude)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                        Button("Show") { ws.showMode(m) }.controlSize(.small)
                    }
                }
            }
            Text("OpenFOAM's DMD function object (streaming total DMD) decomposes the run's snapshots into modes, each with one frequency. Modes are written at the end of the run and appear under Contours as “DMD mode …”.")
                .font(.caption).foregroundStyle(.secondary)
        }
        if !ws.noiseSpectra.isEmpty {
            Section("Noise results") {
                ForEach(ws.noiseSpectra) { s in
                    HStack {
                        Text("Observer \(s.observer + 1)")
                        Spacer()
                        if let o = s.overall { Text(String(format: "%.1f dB overall", o)).monospacedDigit() }
                        if let p = s.peak { Text(String(format: "tone %.4g Hz (%.1f dB)", p.frequency, p.level)).font(.caption).foregroundStyle(.secondary) }
                    }
                }
                HStack {
                    Button("Plot Spectra") { ws.showNoiseSpectra() }
                    Button("Recompute") { ws.recomputeNoise() }.help("Run OpenFOAM's noise utility again on the recordings, without solving again")
                }
            }
        }
    }
}

struct NoiseSection: View {
    @Bindable var ws: Workspace
    var noise: Binding<FoamNoise> { $ws.setup.openfoam.postProcessing.noise }
    var body: some View {
        Section("Far-field noise (Curle, transient runs)") {
            Toggle("Predict the sound radiated by walls", isOn: noise.enabled)
            if noise.wrappedValue.enabled {
                ForEach(Array(noise.wrappedValue.observers.enumerated()), id: \.offset) { i, _ in
                    HStack {
                        VectorField(label: "Observer \(i + 1)", value: Binding(get: { ws.setup.openfoam.postProcessing.noise.observers[safe: i] ?? [0, 0, 0] },
                                                                           set: { if ws.setup.openfoam.postProcessing.noise.observers.indices.contains(i) { ws.setup.openfoam.postProcessing.noise.observers[i] = $0 } }),
                                    unit: "m")
                        Button(role: .destructive) { ws.setup.openfoam.postProcessing.noise.observers.remove(at: i) } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless)
                    }
                }
                Button("Add Observer") {
                    var p = [0.0, 0.0, 0.0]
                    if let b = ws.mesh?.bounds { let c = 0.5 * (b.min + b.max); p = [c.x, c.y + 0.4 * (b.max.y - b.min.y), c.z] }
                    ws.setup.openfoam.postProcessing.noise.observers.append(p)
                }
                TextField("Sound sources (walls; empty = all walls)", text: Binding(
                    get: { noise.wrappedValue.patches.joined(separator: " ") },
                    set: { noise.wrappedValue.patches = $0.split(whereSeparator: { $0 == " " || $0 == "," }).map(String.init) }))
                    .textFieldStyle(.roundedBorder)
                NumberField(label: "Speed of sound", value: noise.speedOfSound, unit: "m/s")
                NumberField(label: "Start recording after", value: noise.timeStart, unit: "s")
            }
            Text("Curle's acoustic analogy from the wall pressure (compact sources, free field, no reflections). OpenFOAM's noise utility then gives the narrow-band and one-third-octave spectra, with Hanning windows. Record long enough after the start-up for several periods of the lowest frequency you want.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
