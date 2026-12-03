import SwiftUI
import WebKit
import FluidCraftMesh
import FluidCraftSolver
import FluidCraftPost
import FluidCraftFoam

// A report of the open case: setup, mesh, run, monitors, pictures and the extra analyses, as one
// self-contained HTML file (pictures embedded, charts as SVG) or a paginated PDF printed from it.

extension Workspace {
    /// Pictures for the report: the view as it is now, then contours of speed and pressure
    /// on the default surfaces (same camera). Drawn through the graphics window's renderer.
    func reportPictures() -> [(title: String, png: Data)] {
        guard let controller = viewController, let renderer = controller.renderer, let mesh else { return [] }
        var out: [(String, Data)] = []
        // pictures on the light background, which prints well; the window keeps its own
        let wasDark = renderer.dark
        renderer.dark = false
        defer { renderer.dark = wasDark; controller.view?.needsDisplay = true }
        func png(_ img: CGImage?) -> Data? { img.flatMap { NSBitmapImageRep(cgImage: $0).representation(using: .png, properties: [:]) } }
        if let d = png(controller.renderImage()) { out.append((scene.title.isEmpty ? "Graphics window" : scene.title, d)) }
        if hasResults, let post {
            for f in ["velocity-magnitude", "pressure"] where availableFields().contains(f) && !(display.mode == .contours && display.field == f) {
                var st = display
                st.mode = .contours; st.field = f; st.autoRange = true; st.surfaces = []
                let sc = SceneBuilder.build(post: post, mesh: mesh, settings: st, named: namedSurfaces)
                controller.renderer?.load(sc, refit: false)
                if let d = png(controller.renderImage()) { out.append(("Contours of \(f)", d)) }
            }
            refreshDisplay()
        }
        return out
    }

    func exportReport(to url: URL) {
        let html = ReportHTML.build(self, pictures: reportPictures())
        if url.pathExtension.lowercased() == "pdf" {
            log("Writing the report as PDF…")
            MainActor.assumeIsolated {
                ReportPDF.shared.write(html: html, to: url) { error in
                    if let error { self.log("Could not write the PDF: \(error.localizedDescription)", .error) }
                    else { self.log("Saved report \(url.path)") }
                }
            }
        } else {
            do { try html.write(to: url, atomically: true, encoding: .utf8); log("Saved report \(url.path)") }
            catch { log("Could not save the report: \(error)", .error) }
        }
    }

    func chooseReport() {
        let p = NSSavePanel()
        p.allowedContentTypes = [.pdf, .html]
        p.nameFieldStringValue = "\(setup.title == "Untitled" ? "FluidCraft" : setup.title) report.pdf"
        p.message = "PDF for printing and sharing, or HTML (.html) for a web page"
        if p.runModal() == .OK, let u = p.url { exportReport(to: u) }
    }
}

enum ReportHTML {
    /// Escapes text for HTML element content and quoted attribute values.
    static func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;").replacingOccurrences(of: "'", with: "&#39;")
    }
    static func num(_ v: Double) -> String { v.isFinite ? String(format: "%.5g", v) : "–" }

    /// A line chart as inline SVG; log scale on y for residuals.
    static func chart(_ series: [(name: String, points: [(Double, Double)])], xLabel: String, yLabel: String = "", logY: Bool = false) -> String {
        let w = 720.0, h = 240.0, l = 64.0, r = 12.0, t = 10.0, b = 34.0
        let pts = series.map { s in s.points.filter { $0.0.isFinite && $0.1.isFinite && (!logY || $0.1 > 0) }.map { ($0.0, logY ? log10($0.1) : $0.1) } }
        let all = pts.flatMap { $0 }
        guard let x0 = all.map(\.0).min(), let x1 = all.map(\.0).max(), var y0 = all.map(\.1).min(), var y1 = all.map(\.1).max() else { return "" }
        if logY { y0 = floor(y0); y1 = ceil(y1) }
        if y1 - y0 < 1e-12 { y0 -= 0.5; y1 += 0.5 }
        func X(_ x: Double) -> Double { l + (x - x0) / max(x1 - x0, 1e-300) * (w - l - r) }
        func Y(_ y: Double) -> Double { t + (1 - (y - y0) / (y1 - y0)) * (h - t - b) }
        let colors = ["#1f6feb", "#d1242f", "#1a7f37", "#9a6700", "#8250df", "#bf3989", "#0a7ea4", "#57606a"]
        var s = "<svg viewBox=\"0 0 \(Int(w)) \(Int(h))\" xmlns=\"http://www.w3.org/2000/svg\" class=\"chart\">"
        s += "<rect x=\"\(l)\" y=\"\(t)\" width=\"\(w - l - r)\" height=\"\(h - t - b)\" fill=\"none\" stroke=\"#d0d7de\"/>"
        let ticks = logY ? Array(stride(from: y0, through: y1, by: 1)) : (0...4).map { y0 + (y1 - y0) * Double($0) / 4 }
        for v in ticks {
            s += "<line x1=\"\(l)\" x2=\"\(w - r)\" y1=\"\(Y(v))\" y2=\"\(Y(v))\" stroke=\"#eaeef2\"/>"
            s += "<text x=\"\(l - 6)\" y=\"\(Y(v) + 4)\" text-anchor=\"end\" font-size=\"10\" fill=\"#57606a\">\(logY ? "1e\(Int(v))" : tick(v))</text>"
        }
        for k in 0...4 {
            let v = x0 + (x1 - x0) * Double(k) / 4
            s += "<text x=\"\(X(v))\" y=\"\(h - b + 14)\" text-anchor=\"middle\" font-size=\"10\" fill=\"#57606a\">\(tick(v))</text>"
        }
        s += "<text x=\"\((l + w - r) / 2)\" y=\"\(h - 4)\" text-anchor=\"middle\" font-size=\"11\" fill=\"#24292f\">\(esc(xLabel))</text>"
        if !yLabel.isEmpty {
            s += "<text transform=\"translate(12 \((t + h - b) / 2)) rotate(-90)\" text-anchor=\"middle\" font-size=\"11\" fill=\"#24292f\">\(esc(yLabel))</text>"
        }
        for (i, p) in pts.enumerated() where p.count > 1 {
            let step = max(1, p.count / 800)
            let path = Swift.stride(from: 0, to: p.count, by: step).map { String(format: "%.1f,%.1f", X(p[$0].0), Y(p[$0].1)) }.joined(separator: " ")
            s += "<polyline fill=\"none\" stroke=\"\(colors[i % colors.count])\" stroke-width=\"1.3\" points=\"\(path)\"/>"
        }
        s += "</svg><div class=\"legend\">" + series.enumerated().map { "<span><i style=\"background:\(colors[$0.offset % colors.count])\"></i>\(esc($0.element.name))</span>" }.joined() + "</div>"
        return s
    }

    static func table(_ head: [String], _ rows: [[String]]) -> String {
        let h = head.allSatisfy(\.isEmpty) ? "" : "<tr>" + head.map { "<th>\(esc($0))</th>" }.joined() + "</tr>"
        return "<table>" + h + rows.map { "<tr>" + $0.map { "<td>\(esc($0))</td>" }.joined() + "</tr>" }.joined() + "</table>"
    }
    static func tick(_ v: Double) -> String { v.isFinite ? String(format: "%.3g", v) : "" }

    static func build(_ ws: Workspace, pictures: [(title: String, png: Data)]) -> String {
        let s = ws.setup
        let app = FoamCaseWriter.resolvedApplication(s)
        let date = DateFormatter.localizedString(from: Date(), dateStyle: .long, timeStyle: .short)
        var b = """
        <!doctype html><html><head><meta charset="utf-8"><title>\(esc(s.title)) — FluidCraft report</title>
        <style>
        * { -webkit-print-color-adjust: exact; print-color-adjust: exact; }
        body { font: 13px/1.45 -apple-system, "Helvetica Neue", Arial, sans-serif; color: #24292f; max-width: 820px; margin: 28px auto; padding: 0 20px; }
        h1 { font-size: 24px; margin-bottom: 2px; } h2 { font-size: 17px; margin-top: 26px; border-bottom: 1px solid #d0d7de; padding-bottom: 3px; }
        .meta { color: #57606a; margin-top: 0; } table { border-collapse: collapse; width: 100%; margin: 8px 0; font-size: 12px; }
        th, td { text-align: left; padding: 4px 8px; border-bottom: 1px solid #eaeef2; vertical-align: top; } th { background: #f6f8fa; }
        figure { margin: 12px 0; page-break-inside: avoid; } figure img { width: 100%; border: 1px solid #d0d7de; border-radius: 4px; }
        figcaption { color: #57606a; font-size: 12px; } .chart { width: 100%; height: auto; } .legend { font-size: 11px; color: #57606a; }
        .legend span { margin-right: 12px; } .legend i { display: inline-block; width: 10px; height: 3px; margin-right: 4px; vertical-align: middle; }
        .note { color: #57606a; font-size: 11px; margin-top: 30px; border-top: 1px solid #d0d7de; padding-top: 8px; }
        section { page-break-inside: avoid; }
        </style></head><body>
        <h1>\(esc(s.title))</h1>
        <p class="meta">FluidCraft \(esc(Workspace.version)) report · \(esc(date)) · \(esc(ws.openFOAMSummary.text))</p>
        """
        // setup
        var setupRows: [[String]] = [
            ["Solver", "\(app.rawValue) (\(s.general.time == .transient ? "transient" : "steady"))"],
            ["Turbulence", s.models.viscous.displayName],
            ["Energy equation", s.models.energy ? "on" : "off"],
        ]
        if let m = FoamCaseWriter.fluidMaterial(s) {
            setupRows.append(["Fluid", "\(m.name): density \(num(m.density)) kg/m³, viscosity \(num(m.viscosity)) Pa·s"])
        }
        if s.general.time == .transient, let dt = s.openfoam.deltaT ?? Optional(s.run.timeStepSize) {
            setupRows.append(["Time step / end time", "\(num(dt)) s / \(num(s.openfoam.endTime ?? Double(s.run.numberOfTimeSteps) * dt)) s"])
        }
        let ref = s.reference
        setupRows.append(["Reference values", "length \(num(ref.length)) m, speed \(num(ref.velocity)) m/s, area \(num(ref.area)) m², density \(num(ref.density)) kg/m³"])
        b += "<section><h2>Setup</h2>" + table(["", ""], setupRows) + "</section>"
        if let mesh = ws.mesh {
            let rows = mesh.boundaryZones.filter { $0.kind != .empty }.map { z -> [String] in
                let bc = s.boundaries[z.name]
                let kind = bc?.type ?? z.kind
                var what = ""
                switch kind {
                case .velocityInlet: what = "\(bc?.velocityMagnitude.description ?? "") m/s"
                case .pressureOutlet, .pressureInlet: what = "gauge \(bc?.gaugePressure.description ?? "0") Pa"
                case .wall: what = s.models.energy ? "\(bc?.thermalCondition.rawValue ?? "")" : ""
                default: break
                }
                return [z.name, kind.displayName, what, "\(z.count)"]
            }
            b += "<section><h2>Boundary conditions</h2>" + table(["Zone", "Type", "Value", "Faces"], rows) + "</section>"
            // mesh
            var mrows: [[String]] = [["Cells", "\(mesh.nCells)"], ["Faces / nodes", "\(mesh.nFaces) / \(mesh.nPoints)"],
                                     ["Dimension", mesh.isTwoDimensional ? "2D slab" : "3D"],
                                     ["Cell shapes", mesh.cellShapeHistogram().sorted { $0.key < $1.key }.map { "\($0.value) \($0.key)" }.joined(separator: ", ")]]
            if let q = ws.meshQuality {
                mrows.append(["Orthogonal quality", String(format: "min %.4f, mean %.4f", q.minOrthogonalQuality, q.meanOrthogonalQuality)])
            }
            if let p = ws.problemCells {
                mrows.append(["checkMesh measures", String(format: "max non-orthogonality %.2f°, max skewness %.3g, max aspect ratio %.4g", p.maxNonOrthogonality, p.maxSkewness, p.maxAspectRatio)])
                for l in p.lines where l.cells > 0 { mrows.append([l.label, "\(l.cells) cells \(l.detail)"]) }
            }
            b += "<section><h2>Mesh</h2>" + table(["", ""], mrows) + "</section>"
        }
        // run
        let res = ws.residuals
        if !res.iterations.isEmpty {
            let series = res.names.enumerated().map { (i, n) in (n, res.iterations.indices.map { (Double(res.iterations[$0]), res.values[$0][i]) }) }
            b += "<section><h2>Residuals</h2>" + chart(series, xLabel: s.general.time == .transient ? "Time step" : "Iteration", yLabel: "Scaled residual", logY: true)
            let last = res.values.last ?? []
            b += table(["Equation", "Final scaled residual"], res.names.enumerated().map { [$0.element, last.indices.contains($0.offset) ? num(last[$0.offset]) : "–"] }) + "</section>"
        }
        let rep = ws.reportHistory
        if !rep.names.isEmpty {
            b += "<section><h2>Monitors</h2>"
            for n in rep.names {
                var series = [(n, rep.series(n))]
                if let o = ws.comparison?.reports, o.names.contains(n) { series.append(("\(n) (other run)", o.series(n))) }
                b += "<h3>\(esc(n))</h3>" + chart(series, xLabel: s.general.time == .transient ? "Flow time (s)" : "Iteration", yLabel: n)
            }
            b += "</section>"
        }
        if ws.hasResults, let sol = ws.solver, !s.reports.isEmpty {
            b += "<section><h2>Reports</h2>" + table(["Report", "Value"], s.reports.map { [$0.name, num(Reports.evaluate($0, solver: sol))] }) + "</section>"
        }
        // pictures
        if !pictures.isEmpty {
            b += "<h2>Pictures</h2>"
            for p in pictures {
                b += "<figure><img alt=\"\(esc(p.title))\" src=\"data:image/png;base64,\(p.png.base64EncodedString())\"><figcaption>\(esc(p.title))\(ws.resultTime.map { " · " + esc(ws.timeLabel($0)) } ?? "")</figcaption></figure>"
            }
        }
        if !ws.dmdModes.isEmpty {
            let r = s.reference
            b += "<section><h2>Flow modes (DMD)</h2>" + table(["Mode", "Frequency", "Strouhal", "Magnitude", ""], ws.dmdModes.map { m in
                ["\(m.index + 1)", m.frequency < 1e-9 ? "mean" : String(format: "%.5g Hz", m.frequency),
                 m.frequency > 1e-9 ? String(format: "%.4f", m.frequency * r.length / max(r.velocity, 1e-300)) : "",
                 num(m.magnitude), m.isSustained ? "" : (m.growth < 0 ? "dying out" : "growing")]
            }) + "</section>"
        }
        if !ws.noiseSpectra.isEmpty {
            b += "<section><h2>Far-field noise (Curle)</h2>" + chart(ws.noiseSpectra.map { sp in ("observer \(sp.observer + 1)", sp.frequency.indices.filter { sp.frequency[$0] > 0 }.map { (sp.frequency[$0], sp.spl[$0]) }) }, xLabel: "Frequency (Hz)", yLabel: "SPL (dB re 20 µPa)")
            b += table(["Observer", "Position (m)", "Overall", "Loudest"], ws.noiseSpectra.map { sp in
                ["\(sp.observer + 1)", sp.position.map(num).joined(separator: ", "), sp.overall.map { String(format: "%.1f dB", $0) } ?? "–",
                 sp.peak.map { String(format: "%.4g Hz, %.1f dB", $0.frequency, $0.level) } ?? "–"]
            }) + "</section>"
        }
        if let c = ws.comparison {
            b += "<section><h2>Compared with \(esc(c.caseDirectory.lastPathComponent))</h2><p>Time \(esc(c.time)); \(c.sameMesh ? "same mesh" : "mapped from a different mesh, \(c.matchedCells) of \(c.totalCells) cells").</p>"
            b += table(["Field", "Largest difference", "RMS difference"], c.differences.map { [$0.field, num($0.maxAbs), num($0.rms)] }) + "</section>"
        }
        b += """
        <p class="note">Computed with OpenFOAM; set up and reported by FluidCraft. OPENFOAM® is a registered trade mark of OpenCFD Limited, producer and distributor of the OpenFOAM software via www.openfoam.com. FluidCraft is not approved or endorsed by OpenCFD Limited.</p>
        </body></html>
        """
        return b
    }
}

/// Prints HTML to a paginated PDF with WebKit, off screen.
@MainActor final class ReportPDF: NSObject, WKNavigationDelegate {
    static let shared = ReportPDF()
    private var web: WKWebView?
    private var window: NSWindow?
    private var pending: (URL, (Error?) -> Void)?

    func write(html: String, to url: URL, done: @escaping (Error?) -> Void) {
        let frame = NSRect(x: 0, y: 0, width: 820, height: 1100)
        // the report has no scripts: run none, whatever text from the case ends up in it
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        let w = WKWebView(frame: frame, configuration: config)
        let win = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        win.contentView = w
        w.navigationDelegate = self
        web = w; window = win; pending = (url, done)
        w.loadHTMLString(html, baseURL: nil)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard let (url, done) = pending, let window else { return }
        let info = (NSPrintInfo.shared.copy() as? NSPrintInfo) ?? NSPrintInfo()
        info.jobDisposition = .save
        info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = url
        info.horizontalPagination = .fit
        info.verticalPagination = .automatic
        info.topMargin = 36; info.bottomMargin = 36; info.leftMargin = 36; info.rightMargin = 36
        info.isHorizontallyCentered = false
        let op = webView.printOperation(with: info)
        op.showsPrintPanel = false
        op.showsProgressPanel = false
        op.view?.frame = webView.bounds       // WebKit prints blank pages without a frame
        op.runModal(for: window, delegate: self, didRun: #selector(printed(_:success:contextInfo:)), contextInfo: nil)
        _ = done
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finish(error) }

    @objc func printed(_ op: NSPrintOperation, success: Bool, contextInfo: UnsafeMutableRawPointer?) {
        finish(success ? nil : NSError(domain: "FluidCraft", code: 1, userInfo: [NSLocalizedDescriptionKey: "printing to PDF failed"]))
    }

    private func finish(_ error: Error?) {
        let done = pending?.1
        pending = nil; web = nil; window = nil
        done?(error)
    }
}
