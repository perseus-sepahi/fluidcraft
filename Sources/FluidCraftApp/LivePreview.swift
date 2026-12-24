import SwiftUI
import MetalKit
import Observation
import FluidCraftMesh
import FluidCraftSolver
import FluidCraftLive

/// State of the Live Preview tab: a lattice Boltzmann solver on the GPU, filled from the open
/// case, drawn as a slice that updates while it runs.
@Observable
final class LivePreviewModel {
    var solver: LiveSolver?
    var building = false
    var error: String?
    var notes: [String] = []

    var field: LiveSolver.Field = .speed
    /// Lattice axis normal to the slice (3D cases).
    var sliceNormal = 2
    /// Slice position along that axis, 0…1.
    var slicePosition = 0.5
    /// Multiplies every inlet and moving-wall speed.
    var speedScale = 1.0
    var resolution: LiveLattice.Resolution = .medium
    var running = true
    /// View: magnification and the lattice point at the centre (nil = whole slice).
    var zoom: Float = 1
    var centre: SIMD2<Float>? = nil
    /// Lattice rectangle on screen (h0, v0, h1, v1), for the colour range.
    @ObservationIgnored var visible: SIMD4<Float>? = nil

    /// Colour range in lattice units, smoothed between updates.
    var range: ClosedRange<Float> = 0...1
    var stepsPerSecond = 0.0
    var flowTime = 0.0
    var recoveries = 0

    /// What the lattice was built from, to tell when the case has changed since.
    @ObservationIgnored private var builtMesh: ObjectIdentifier?
    @ObservationIgnored private var builtSetup: CaseSetup?
    @ObservationIgnored private var extraViscosity = 1.0

    func isStale(_ ws: Workspace) -> Bool {
        guard solver != nil, let mesh = ws.mesh, let s = builtSetup else { return false }
        let now = ws.setup
        return builtMesh != ObjectIdentifier(mesh) || now.boundaries != s.boundaries || now.materials != s.materials
            || now.cellZones != s.cellZones || now.reference != s.reference
    }

    func build(_ ws: Workspace, keepViscosity: Bool = false) {
        guard let mesh = ws.mesh, !building else { return }
        let setup = ws.setup, res = resolution
        if !keepViscosity { extraViscosity = 1; recoveries = 0 }
        let extra = extraViscosity
        building = true; error = nil
        solver = nil
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let t0 = Date()
                let lat = try LiveLattice.build(mesh: mesh, setup: setup, resolution: res, extraViscosity: extra)
                let seconds = Date().timeIntervalSince(t0)
                let s = try LiveSolver(lattice: lat)
                DispatchQueue.main.async {
                    s.speedScale = Float(self.speedScale)
                    self.solver = s
                    self.notes = lat.notes
                    self.builtMesh = ObjectIdentifier(mesh); self.builtSetup = setup
                    self.building = false
                    self.range = 0...Float(lat.latticeSpeed)
                    let dims = lat.dimensions == 2 ? "\(lat.nx)×\(lat.ny)" : "\(lat.nx)×\(lat.ny)×\(lat.nz)"
                    ws.log(String(format: "Live preview: %@ lattice, %d fluid nodes on the GPU, Reynolds number %@ (filled in %.1f s)",
                                  dims, lat.fluidNodes, Self.format(lat.previewReynolds), seconds))
                    for n in lat.notes { ws.log("  \(n)") }
                }
            } catch {
                DispatchQueue.main.async { self.building = false; self.error = "\(error)"; ws.log("Live preview: \(error)", .error) }
            }
        }
    }

    /// The lattice became unstable: rebuild with twice the viscosity, at most three times.
    func recover(_ ws: Workspace) {
        guard recoveries < 3 else {
            running = false
            error = "The preview stayed unstable. Try a finer resolution or a lower inlet speed."
            return
        }
        recoveries += 1
        extraViscosity *= 2
        ws.log("Live preview became unstable; restarting with \(Int(extraViscosity))× the viscosity.", .warning)
        build(ws, keepViscosity: true)
    }

    func restart() { solver?.reset(); flowTime = 0 }

    /// Slice index along the normal for the current position.
    var sliceIndex: Int {
        guard let s = solver else { return 0 }
        let n = [s.lattice.nx, s.lattice.ny, s.lattice.nz][sliceNormal]
        return Int((slicePosition * Double(n - 3)).rounded()) + 1
    }

    /// Recompute the colour range from the part of the slice on screen (lattice units).
    func updateRange() {
        guard let s = solver else { return }
        let sl = s.slice(field, normal: s.lattice.dimensions == 2 ? 2 : sliceNormal, at: sliceIndex)
        var values: [Float] = []
        values.reserveCapacity(sl.values.count)
        let box = visible ?? SIMD4(0, 0, Float(sl.width), Float(sl.height))
        let h0 = max(0, Int(box.x)), v0 = max(0, Int(box.y)), h1 = min(sl.width - 1, Int(box.z)), v1 = min(sl.height - 1, Int(box.w))
        guard h1 > h0, v1 > v0 else { return }
        for v in v0...v1 { for h in h0...h1 { let x = sl.values[h + sl.width * v]; if !x.isNaN { values.append(x) } } }
        guard values.count > 8 else { return }
        let sorted = values.sorted()
        func pct(_ p: Double) -> Float { sorted[min(sorted.count - 1, max(0, Int(p * Double(sorted.count - 1))))] }
        var target: ClosedRange<Float>
        switch field {
        case .speed: target = 0...max(pct(0.998), 1e-6)
        case .pressure:
            let lo = pct(0.005), hi = pct(0.995)
            target = lo...max(hi, lo + 1e-7)
        case .vorticity:
            // vortices fill a small part of the view: scale to the strongest few per cent
            let m = max(abs(pct(0.003)), abs(pct(0.997)), 1e-7)
            target = -m...m
        }
        let a: Float = 0.25
        let lo = range.lowerBound + a * (target.lowerBound - range.lowerBound)
        let hi = range.upperBound + a * (target.upperBound - range.upperBound)
        range = lo...max(hi, lo + 1e-9)
    }

    static func format(_ v: Double) -> String {
        if v >= 1e4 { return String(format: "%.3g", v) }
        return String(format: "%.0f", v)
    }
}

/// The Live Preview tab.
struct LivePreviewView: View {
    @Bindable var ws: Workspace
    @Bindable var model: LivePreviewModel
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(spacing: 0) {
            if ws.mesh == nil {
                ContentUnavailableView {
                    Label("No case to preview", systemImage: "wind")
                } description: {
                    Text("Load a tutorial, a module or a mesh. The live preview then runs the flow on the GPU while you watch.")
                }
            } else {
                controls
                Divider()
                ZStack {
                    if let s = model.solver {
                        LiveMetalView(model: model, solver: s, dark: scheme == .dark, colormap: ws.display.colormap, ws: ws)
                        overlay(s)
                    } else if model.building {
                        ProgressView("Filling the lattice from the case…")
                    } else if let e = model.error {
                        ContentUnavailableView("The preview could not start", systemImage: "exclamationmark.triangle", description: Text(e))
                    } else {
                        VStack(spacing: 10) {
                            Image(systemName: "wind").font(.system(size: 40)).foregroundStyle(.secondary)
                            Text("A quick look at the flow, computed on the Apple GPU while you watch.")
                            Button("Start Live Preview") { model.build(ws) }.buttonStyle(.borderedProminent)
                            Text("It uses a lattice Boltzmann method: fast and approximate. OpenFOAM still gives the answer you report.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .padding()
                    }
                }
            }
        }
        .onAppear { if model.solver == nil && !model.building && ws.mesh != nil && model.error == nil { model.build(ws) } }
    }

    var controls: some View {
        HStack(spacing: 10) {
            Button { model.running.toggle() } label: { Image(systemName: model.running ? "pause.fill" : "play.fill") }
                .help(model.running ? "Pause" : "Run")
                .disabled(model.solver == nil)
            Button { model.restart() } label: { Image(systemName: "arrow.counterclockwise") }
                .help("Start the flow again from rest")
                .disabled(model.solver == nil)
            Picker("", selection: $model.field) {
                ForEach(LiveSolver.Field.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().frame(width: 220).fixedSize()
            if model.solver?.lattice.dimensions == 3 {
                Picker("Slice", selection: $model.sliceNormal) {
                    Text("X").tag(0); Text("Y").tag(1); Text("Z").tag(2)
                }
                .pickerStyle(.segmented).frame(width: 130).fixedSize()
                .help("Axis the slice is normal to")
                Slider(value: $model.slicePosition, in: 0...1).frame(minWidth: 60, maxWidth: 110).help("Slice position")
            }
            HStack(spacing: 4) {
                Text("Inlet speed").font(.caption).foregroundStyle(.secondary).fixedSize()
                Slider(value: $model.speedScale, in: 0.25...2).frame(minWidth: 60, maxWidth: 100)
                Text(String(format: "×%.2g", model.speedScale)).font(.caption.monospacedDigit()).frame(width: 34, alignment: .leading)
            }
            .help("Scales every inlet and moving-wall speed")
            Picker("", selection: $model.resolution) {
                ForEach(LiveLattice.Resolution.allCases) { Text($0.rawValue).tag($0) }
            }
            .labelsHidden().frame(width: 96)
            .onChange(of: model.resolution) { _, _ in model.build(ws) }
            .help("Lattice resolution")
            Spacer()
            if model.isStale(ws) {
                Button("Case Changed: Rebuild") { model.build(ws) }.fixedSize()
            }
            Button("Use as Initial Flow") { ws.initializeFromLivePreview() }
                .fixedSize()
                .disabled(ws.isRunning || model.solver == nil)
                .help("Write this flow as OpenFOAM's initial velocity and pressure, so a run starts from a developed flow")
            Button("Run with OpenFOAM") { ws.calculateInOpenFOAM() }
                .fixedSize()
                .disabled(ws.isRunning || ws.mesh == nil)
                .help("The live preview is approximate; OpenFOAM computes the result")
        }
        .controlSize(.small)
        .padding(.horizontal, 10).padding(.vertical, 6)
    }

    func overlay(_ s: LiveSolver) -> some View {
        let scale = Float(s.physicalScale(model.field))
        let r = (model.range.lowerBound * scale)...(model.range.upperBound * scale)
        let lat = s.lattice
        let size = lat.dimensions == 2 ? "\(lat.nx)×\(lat.ny)" : "\(lat.nx)×\(lat.ny)×\(lat.nz)"
        return VStack(alignment: .leading) {
            HStack(alignment: .top) {
                Legend(field: "\(model.field.title.lowercased()) [\(model.field.unit)]", range: r, colormap: ws.display.colormap, bands: 0)
                    .padding(10)
                Spacer()
            }
            Spacer()
            HStack(alignment: .bottom) {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(model.notes, id: \.self) { Text($0) }
                }
                .font(.caption2).foregroundStyle(.secondary).frame(maxWidth: 520, alignment: .leading)
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text("Live preview · lattice Boltzmann on the GPU").fontWeight(.medium)
                    Text("Scroll or pinch to zoom, drag to pan, double-click to fit").font(.caption2)
                    Text("\(size) lattice · \(lat.fluidNodes.formatted()) fluid nodes")
                    Text(String(format: "%.0f steps/s · %.3g s of flow · Re %@", model.stepsPerSecond, model.flowTime,
                                LivePreviewModel.format(lat.previewReynolds * model.speedScale)))
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            .padding(8)
        }
        .allowsHitTesting(false)
    }
}

/// MTKView that advances the lattice each frame and draws the slice into the drawable.
struct LiveMetalView: NSViewRepresentable {
    let model: LivePreviewModel
    let solver: LiveSolver
    let dark: Bool
    let colormap: Colormap
    let ws: Workspace

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> MTKView {
        let v = LiveMTKView(frame: .zero, device: solver.device)
        v.coordinator = context.coordinator
        v.framebufferOnly = false
        v.colorPixelFormat = .bgra8Unorm
        v.preferredFramesPerSecond = 60
        v.enableSetNeedsDisplay = false
        v.isPaused = false
        v.delegate = context.coordinator
        update(context.coordinator)
        return v
    }

    func updateNSView(_ v: MTKView, context: Context) {
        if v.device !== solver.device { v.device = solver.device }
        update(context.coordinator)
    }

    func update(_ c: Coordinator) {
        c.model = model; c.solver = solver; c.ws = ws
        c.stops = colormap.stops
        c.background = dark ? SIMD4(0.11, 0.11, 0.12, 1) : SIMD4(0.95, 0.95, 0.96, 1)
        c.solid = dark ? SIMD4(0.42, 0.42, 0.45, 1) : SIMD4(0.55, 0.55, 0.58, 1)
    }

    final class Coordinator: NSObject, MTKViewDelegate {
        var model: LivePreviewModel?
        var solver: LiveSolver?
        weak var ws: Workspace?
        var stops: [SIMD3<Float>] = []
        var background = SIMD4<Float>(0, 0, 0, 1), solid = SIMD4<Float>(0.5, 0.5, 0.5, 1)
        var stepsPerFrame = 8
        var frame = 0
        var lastTime = CACurrentMediaTime()
        var stepsSince = 0
        var appliedSpeed: Float = 1

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        var normal: Int { solver.map { $0.lattice.dimensions == 2 ? 2 : (model?.sliceNormal ?? 2) } ?? 2 }

        /// Lattice coordinates under a point of the view (points, origin bottom-left).
        func latticePoint(_ p: CGPoint, in view: MTKView) -> SIMD2<Float>? {
            guard let model, let solver else { return nil }
            let k = Float(view.drawableSize.width / max(view.bounds.width, 1))
            let t = solver.viewTransform(normal: normal, width: Float(view.drawableSize.width), height: Float(view.drawableSize.height),
                                         zoom: model.zoom, centre: model.centre)
            return SIMD2((Float(p.x) * k - t.ox) / t.scale, (Float(p.y) * k - t.oy) / t.scale)
        }

        /// Current centre of the view in lattice coordinates.
        func currentCentre() -> SIMD2<Float> {
            guard let solver else { return .zero }
            let (h, v) = solver.sliceAxes(normal: normal)
            return model?.centre ?? SIMD2(Float([solver.lattice.nx, solver.lattice.ny, solver.lattice.nz][h] - 1) / 2,
                                          Float([solver.lattice.nx, solver.lattice.ny, solver.lattice.nz][v] - 1) / 2)
        }

        func zoom(by f: Float, at p: CGPoint, in view: MTKView) {
            guard let model, let before = latticePoint(p, in: view) else { return }
            model.zoom = min(max(model.zoom * f, 1), 60)
            if model.zoom <= 1.0001 { model.centre = nil; return }
            // keep the lattice point under the cursor fixed
            guard let after = latticePoint(p, in: view) else { return }
            model.centre = currentCentre() + (before - after)
        }

        func pan(dx: CGFloat, dy: CGFloat, in view: MTKView) {
            guard let model, let solver else { return }
            let k = Float(view.drawableSize.width / max(view.bounds.width, 1))
            let t = solver.viewTransform(normal: normal, width: Float(view.drawableSize.width), height: Float(view.drawableSize.height),
                                         zoom: model.zoom, centre: model.centre)
            model.centre = currentCentre() - SIMD2(Float(dx) * k, Float(dy) * k) / t.scale
        }

        func draw(in view: MTKView) {
            guard let model, let solver, let drawable = view.currentDrawable, let cb = solver.makeCommandBuffer() else { return }
            // speed changes are eased in so the lattice is not shocked
            let target = Float(model.speedScale)
            appliedSpeed += (target - appliedSpeed) * 0.05
            solver.speedScale = appliedSpeed
            if model.running {
                solver.encodeSteps(stepsPerFrame, into: cb)
                stepsSince += stepsPerFrame
                let k = stepsPerFrame
                cb.addCompletedHandler { [weak self] b in
                    let gpu = b.gpuEndTime - b.gpuStartTime
                    guard gpu > 0 else { return }
                    // aim for ~11 ms of GPU work per frame
                    let next = max(1, min(600, Int(Double(k) * 0.011 / gpu)))
                    DispatchQueue.main.async { self?.stepsPerFrame = (self?.stepsPerFrame ?? k) / 2 + next / 2 }
                }
            }
            solver.encodeRender(into: drawable.texture, commandBuffer: cb, field: model.field, normal: normal, slice: model.sliceIndex,
                                range: model.range, stops: stops, background: background, solid: solid,
                                zoom: model.zoom, centre: model.centre)
            // the lattice rectangle on screen, for the colour range
            let W = Float(drawable.texture.width), H = Float(drawable.texture.height)
            let t = solver.viewTransform(normal: normal, width: W, height: H, zoom: model.zoom, centre: model.centre)
            model.visible = SIMD4(-t.ox / t.scale, -t.oy / t.scale, (W - t.ox) / t.scale, (H - t.oy) / t.scale)
            cb.present(drawable)
            cb.commit()

            frame += 1
            if frame % 10 == 0 { model.updateRange() }
            let now = CACurrentMediaTime()
            if now - lastTime > 0.5 {
                model.stepsPerSecond = Double(stepsSince) / (now - lastTime)
                model.flowTime = solver.flowTime
                stepsSince = 0; lastTime = now
                if model.running && !solver.isHealthy, let ws {
                    model.recover(ws)
                }
            }
        }
    }
}

/// The preview's view: scroll or pinch to zoom about the cursor, drag to pan, double-click to fit.
final class LiveMTKView: MTKView {
    weak var coordinator: LiveMetalView.Coordinator?

    override func scrollWheel(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        let dy = e.hasPreciseScrollingDeltas ? e.scrollingDeltaY * 0.01 : e.scrollingDeltaY * 0.1
        coordinator?.zoom(by: Float(exp(dy)), at: p, in: self)
    }

    override func magnify(with e: NSEvent) {
        coordinator?.zoom(by: Float(1 + e.magnification), at: convert(e.locationInWindow, from: nil), in: self)
    }

    override func mouseDragged(with e: NSEvent) {
        coordinator?.pan(dx: e.deltaX, dy: -e.deltaY, in: self)
    }

    override func mouseDown(with e: NSEvent) {
        if e.clickCount == 2 { coordinator?.model?.zoom = 1; coordinator?.model?.centre = nil }
    }
}
