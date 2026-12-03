import SwiftUI
import AVFoundation
import FluidCraftMesh
import FluidCraftSolver
import FluidCraftPost
import FluidCraftFoam

// Stepping through the saved times of a transient run, playing them, and writing them to a movie.

extension Workspace {
    /// The case directory whose results are on screen.
    var resultsCaseDirectory: URL { foamLastCase ?? foamCaseDirectory }

    /// Re-read the list of saved times (after a run or after loading results).
    func refreshResultTimes(showing time: String?) {
        resultTimes = FoamTimes.list(resultsCaseDirectory).map(\.name)
        resultTime = time ?? resultTimes.last
    }

    var resultTimeIndex: Int? { resultTime.flatMap { resultTimes.firstIndex(of: $0) } }

    /// "t = 2.5 s" for transient runs; steady runs save by iteration ("iteration 696").
    func timeLabel(_ name: String) -> String {
        setup.general.time == .transient ? "t = \(name) s" : "iteration \(name)"
    }

    /// Show a saved time. While one is being read, the newest request waits and the ones in between
    /// are skipped, so dragging the slider never queues up reads.
    func showResultTime(_ name: String, completion: (() -> Void)? = nil) {
        guard let mesh, !isRunning else { return }
        if timeBusy { pendingTime = name; return }
        timeBusy = true
        let dir = resultsCaseDirectory, s = setup, res = residuals, rep = reportHistory
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try FoamSolve.load(caseDirectory: dir, mesh: mesh, setup: s, time: name) }
            DispatchQueue.main.async {
                self.timeBusy = false
                switch result {
                case .success(let (solver, time)):
                    solver.restoreHistory(residuals: res, reports: rep)
                    self.adoptExternalSolver(solver)
                    self.resultTime = time
                    self.foamStatus = "Results at time \(time) in \(dir.path)"
                case .failure(let error):
                    self.log("Could not read time \(name): \(error)", .error)
                    self.stopPlaying()
                }
                if let next = self.pendingTime, next != name {
                    self.pendingTime = nil
                    self.showResultTime(next, completion: completion)
                } else {
                    self.pendingTime = nil
                    completion?()
                }
            }
        }
    }

    func stepResultTime(by delta: Int) {
        guard !resultTimes.isEmpty else { return }
        let i = max(0, min(resultTimes.count - 1, (resultTimeIndex ?? resultTimes.count - 1) + delta))
        showResultTime(resultTimes[i])
    }

    /// Play the saved times in order, as fast as they can be read up to `fps` frames a second.
    func togglePlaying(fps: Double = 8) {
        if playing { stopPlaying(); return }
        guard resultTimes.count > 1 else { return }
        if resultTimeIndex == resultTimes.count - 1 { showResultTime(resultTimes[0]) }
        playing = true
        playTimer = Timer.scheduledTimer(withTimeInterval: 1 / fps, repeats: true) { [weak self] _ in
            guard let self, !self.timeBusy else { return }
            guard let i = self.resultTimeIndex, i + 1 < self.resultTimes.count else { self.stopPlaying(); return }
            self.showResultTime(self.resultTimes[i + 1])
        }
    }

    func stopPlaying() {
        playTimer?.invalidate(); playTimer = nil
        playing = false
    }

    // MARK: Movie

    /// Write every saved time, drawn as the graphics window shows it now (field, surfaces, view), to
    /// an H.264 movie. The colour range is fixed over the whole movie: the current fixed range, or
    /// the range over all times when the display picks it automatically.
    func exportMovie(to url: URL, fps: Int = 10, times: [String]? = nil) {
        guard let mesh, let controller = viewController, controller.renderer != nil, movieProgress == nil else { return }
        guard display.mode != .mesh else { log("Choose contours, vectors or pathlines before making a movie.", .warning); return }
        let frames = times ?? resultTimes
        guard frames.count > 1 else { log("A movie needs at least two saved times.", .warning); return }
        stopPlaying()
        let dir = resultsCaseDirectory, s = setup, settings = display, named = namedSurfaces
        let back = resultTime
        movieCancelled = false
        movieProgress = (0, frames.count)
        timeBusy = true
        log("Writing a movie of \(frames.count) saved times to \(url.path)…")

        func scene(_ name: String, range: ClosedRange<Float>?) throws -> SceneContent {
            let (sol, time) = try FoamSolve.load(caseDirectory: dir, mesh: mesh, setup: s, time: name)
            var st = settings
            if let range { st.autoRange = false; st.minValue = Double(range.lowerBound); st.maxValue = Double(range.upperBound) }
            var sc = SceneBuilder.build(post: PostProcessor(solver: sol), mesh: mesh, settings: st, named: named)
            sc.title += "   " + (s.general.time == .transient ? "t = \(time) s" : "iteration \(time)")
            return sc
        }

        Task { @MainActor in
            var writer: MovieWriter?
            do {
                // pass 1: the colour range over all frames
                var range: ClosedRange<Float>? = settings.autoRange ? nil : Float(settings.minValue)...Float(max(settings.maxValue, settings.minValue + 1e-12))
                if range == nil {
                    var lo = Float.infinity, hi = -Float.infinity
                    for name in frames {
                        if movieCancelled { break }
                        let sc = try await Task.detached { try scene(name, range: nil) }.value
                        lo = min(lo, sc.range.lowerBound); hi = max(hi, sc.range.upperBound)
                    }
                    if lo.isFinite && hi.isFinite { range = lo...max(hi, lo + max(abs(lo), 1) * 1e-6) }
                }
                // pass 2: draw and encode
                for (k, name) in frames.enumerated() {
                    if movieCancelled { break }
                    let sc = try await Task.detached { try scene(name, range: range) }.value
                    guard let r = controller.renderer else { break }
                    r.load(sc, refit: false)
                    guard let img = controller.renderImage() else { throw SolverError("Could not draw frame \(k + 1).") }
                    if writer == nil { writer = try MovieWriter(url: url, width: img.width, height: img.height, fps: fps) }
                    try writer?.append(img)
                    movieProgress = (k + 1, frames.count)
                }
                if let writer {
                    try await writer.finish()
                    log(movieCancelled ? "Movie cancelled; the frames written so far are in \(url.path)." : "Saved movie \(url.path) (\(frames.count) frames, \(fps) per second).")
                }
            } catch {
                writer?.cancel()
                log("Movie export failed: \(error)", .error)
            }
            movieProgress = nil
            timeBusy = false
            refreshDisplay()
            if let back { showResultTime(back) }
        }
    }
}

/// H.264 movie from CGImages.
final class MovieWriter {
    let writer: AVAssetWriter
    let input: AVAssetWriterInput
    let adaptor: AVAssetWriterInputPixelBufferAdaptor
    let width: Int, height: Int, fps: Int32
    var frame: Int64 = 0

    init(url: URL, width w: Int, height h: Int, fps: Int) throws {
        // H.264 wants even dimensions and at most 4096 wide
        let s = min(1.0, 4096.0 / Double(max(w, h)))
        width = Int(Double(w) * s) & ~1; height = Int(Double(h) * s) & ~1
        self.fps = Int32(max(1, fps))
        try? FileManager.default.removeItem(at: url)
        writer = try AVAssetWriter(outputURL: url, fileType: url.pathExtension.lowercased() == "mov" ? .mov : .mp4)
        input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: width * height * 6],
        ])
        input.expectsMediaDataInRealTime = false
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? SolverError("Could not start the movie.") }
        writer.startSession(atSourceTime: .zero)
    }

    func append(_ image: CGImage) throws {
        while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.005) }
        guard let pool = adaptor.pixelBufferPool else { throw writer.error ?? SolverError("No pixel buffer pool.") }
        var pb: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
        guard let buffer = pb else { throw SolverError("Could not allocate a frame.") }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { throw SolverError("Could not draw a frame.") }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard adaptor.append(buffer, withPresentationTime: CMTime(value: frame, timescale: fps)) else {
            throw writer.error ?? SolverError("Could not add frame \(frame + 1).")
        }
        frame += 1
    }

    func finish() async throws {
        input.markAsFinished()
        await writer.finishWriting()
        if writer.status == .failed { throw writer.error ?? SolverError("The movie could not be finished.") }
    }

    func cancel() { writer.cancelWriting() }
}

/// The saved-time bar under the 3D view: step, play, scrub and export a movie.
struct TimeBar: View {
    @Bindable var ws: Workspace
    var body: some View {
        HStack(spacing: 8) {
            if let p = ws.movieProgress {
                ProgressView(value: Double(p.done), total: Double(max(p.total, 1))).frame(maxWidth: 220)
                Text("Writing movie: frame \(p.done) of \(p.total)").font(.caption).monospacedDigit()
                Spacer()
                Button("Cancel") { ws.movieCancelled = true }
            } else {
                Button { ws.stepResultTime(by: -1) } label: { Image(systemName: "backward.frame.fill") }
                    .help("Previous saved time").disabled(ws.resultTimeIndex == 0)
                Button { ws.togglePlaying() } label: { Image(systemName: ws.playing ? "pause.fill" : "play.fill") }
                    .help(ws.playing ? "Pause" : "Play the saved times")
                Button { ws.stepResultTime(by: 1) } label: { Image(systemName: "forward.frame.fill") }
                    .help("Next saved time").disabled(ws.resultTimeIndex == ws.resultTimes.count - 1)
                Slider(value: Binding(get: { Double(ws.resultTimeIndex ?? ws.resultTimes.count - 1) },
                                      set: { v in
                                          let i = Int(v.rounded())
                                          if ws.resultTimes.indices.contains(i), ws.resultTimes[i] != ws.resultTime { ws.showResultTime(ws.resultTimes[i]) }
                                      }),
                       in: 0...Double(max(ws.resultTimes.count - 1, 1)))
                Text(ws.resultTime.map { ws.timeLabel($0) } ?? "–").font(.caption).monospacedDigit().frame(minWidth: 90, alignment: .leading)
                Text("\((ws.resultTimeIndex ?? 0) + 1)/\(ws.resultTimes.count)").font(.caption).foregroundStyle(.secondary).monospacedDigit()
                if ws.timeBusy { ProgressView().controlSize(.small) }
                Button("Movie…") { chooseMovie() }.help("Write all saved times to an MP4 movie, drawn as shown now")
            }
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 10).padding(.vertical, 5)
        .background(.bar)
    }

    func chooseMovie() {
        let p = NSSavePanel()
        p.allowedContentTypes = [.mpeg4Movie]
        p.nameFieldStringValue = "\(ws.setup.title == "Untitled" ? "fluidcraft" : ws.setup.title).mp4"
        if p.runModal() == .OK, let u = p.url { ws.exportMovie(to: u) }
    }
}
