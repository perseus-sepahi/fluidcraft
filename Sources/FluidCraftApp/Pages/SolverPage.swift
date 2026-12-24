import SwiftUI
import FluidCraftSolver
import FluidCraftFoam

/// The choice of solver, as it appears in the Solver module and on Run Calculation.
struct SolverChoiceRows: View {
    @Bindable var ws: Workspace
    var body: some View {
        Picker("Solve with", selection: $ws.moduleParams.solver.engine) {
            ForEach(SolverEngine.allCases) { Text($0.title).tag($0) }
        }
        .pickerStyle(.segmented)
        .disabled(ws.isRunning)
        if ws.moduleParams.solver.engine == .openFOAM {
            let app = FoamCaseWriter.resolvedApplication(ws.setup)
            LabeledContent("Application", value: "\(app.rawValue) on \(ws.setup.openfoam.cores) core\(ws.setup.openfoam.cores == 1 ? "" : "s")")
            Text("Case: \(ws.foamCaseDirectory.path)").font(.caption).foregroundStyle(.secondary)
            if ws.foamInstallations.isEmpty {
                Label("No OpenFOAM installation found yet (OpenFOAM page › Installation). Install it from FluidCraft › Settings › Tools to calculate.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange).font(.caption)
            }
            Button("OpenFOAM settings…") { ws.selection = .openfoam }.buttonStyle(.link)
        } else {
            let problems = ws.gpuUnsupported
            if ws.mesh == nil {
                Label("Build or load a case first.", systemImage: "info.circle").font(.caption)
            } else if problems.isEmpty {
                Label("The GPU solver can run this case (\(ws.mesh?.nCells ?? 0) cells).", systemImage: "checkmark.circle").foregroundStyle(.green)
            } else {
                Label("The GPU solver cannot run this case; choose OpenFOAM for it.", systemImage: "xmark.circle").foregroundStyle(.orange)
                ForEach(problems, id: \.self) { Text($0).font(.caption) }
            }
        }
    }
}

/// General CFD & CAD › Solver: OpenFOAM or GPU.
struct SolverPage: View {
    @Bindable var ws: Workspace
    var p: Binding<SolverSettings> { $ws.moduleParams.solver }

    var body: some View {
        Form {
            Section("Solver") {
                SolverChoiceRows(ws: ws)
                Text("Calculate (here, on Run Calculation and in the toolbar) solves the case with the solver chosen here. The choice is kept with the case.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if p.wrappedValue.engine == .openFOAM {
                Section("OpenFOAM") {
                    Text("FluidCraft writes the case for OpenFOAM, runs it on this Mac's cores and reads the results back. Every kind of case FluidCraft sets up runs this way: steady and transient, heat transfer, compressible flow, every turbulence model, solid, porous and rotating zones.")
                        .font(.caption)
                }
            } else {
                Section("GPU solver settings") {
                    Toggle("Double precision from the CPU when 32-bit is not enough", isOn: p.doublePrecision)
                    NumberField(label: "Stop when the residuals are below", value: p.tolerance)
                    IntField(label: "Most iterations (0: the case's \(ws.setup.run.iterations))", value: p.maxIterations)
                    Text("Boundary conditions, relaxation factors and schemes are the case's own, from the Setup and Solution pages. The GPU computes in 32-bit, which carries a flow to residuals near 1e-7; with double precision on, the CPU takes the flow over in double once that limit is close and the GPU solves for the corrections (k and ω stay in 32-bit).")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("Run") {
                HStack {
                    if ws.isRunning {
                        Button(role: .destructive) { ws.stop() } label: { Label("Stop", systemImage: "stop.fill") }
                        ProgressView().controlSize(.small)
                        Text(ws.statusText).foregroundStyle(.secondary)
                    } else {
                        Button { ws.calculate() } label: { Label("Calculate", systemImage: "play.fill") }
                            .buttonStyle(.borderedProminent)
                            .disabled(ws.mesh == nil || ws.isMeshing)
                    }
                }
                if p.wrappedValue.engine == .gpu {
                    if !ws.gpuStatus.isEmpty { Text(ws.gpuStatus).font(.caption).textSelection(.enabled) }
                    Text("The GPU solver's result becomes the current solution: the Results pages, reports and the residual plot show it as they show OpenFOAM's. It is not written to the OpenFOAM case folder.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if p.wrappedValue.engine == .gpu {
                Section("About the GPU solver") {
                    Text("A preview of a flow solver of FluidCraft's own that runs entirely on the Mac's GPU and needs no OpenFOAM. It uses simpleFoam's method (SIMPLE or SIMPLEC, Rhie–Chow fluxes, linear-upwind convection, k-ω SST with Spalding's wall function) on any mesh FluidCraft holds.")
                        .font(.caption)
                    Text("Checked against OpenFOAM v2606 on an M5 Max: on the turbulent-pipe tutorial (393,774 cells) the inlet pressure and wall shear agree within 0.004 %, about 10 times sooner than OpenFOAM on 18 cores; on laminar cavities of 0.26 and 1 million cells, 4 to 7 times sooner. Small cases (under about 10,000 cells) gain nothing.")
                        .font(.caption)
                    Text("It does steady, incompressible flow only: no heat transfer, transient runs, compressibility, other turbulence models, or solid, porous and rotating zones. Treat OpenFOAM as the reference for results you rely on.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }
}
