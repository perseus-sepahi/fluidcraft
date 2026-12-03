import SwiftUI
import MetalKit

/// MTKView subclass with orbit / pan / zoom mouse handling.
final class InteractiveMTKView: MTKView {
    var renderer: Renderer?
    private var lastPoint = CGPoint.zero
    private var panning = false
    /// Set while a box is being drawn: called with the two opposite corners (world, on the plane
    /// through the view centre) and the viewing direction when the drag ends.
    var boxDraw: ((SIMD3<Float>, SIMD3<Float>, SIMD3<Float>) -> Void)?
    var boxDrawCancel: (() -> Void)?
    private var bandStart: CGPoint?
    private lazy var band: CAShapeLayer = {
        let l = CAShapeLayer()
        l.fillColor = NSColor.systemOrange.withAlphaComponent(0.12).cgColor
        l.strokeColor = NSColor.systemOrange.cgColor
        l.lineWidth = 1.5
        l.lineDashPattern = [5, 3]
        return l
    }()

    func world(at p: CGPoint) -> (SIMD3<Float>, SIMD3<Float>)? {
        guard let r = renderer, bounds.width > 0, bounds.height > 0 else { return nil }
        let ndc = SIMD2<Float>(Float(2 * p.x / bounds.width - 1), Float(2 * p.y / bounds.height - 1))
        return r.camera.unproject(ndc: ndc, aspect: Float(bounds.width / bounds.height))
    }

    override func keyDown(with e: NSEvent) {
        if e.keyCode == 53, boxDraw != nil { endBand(); boxDrawCancel?(); return }   // Esc
        super.keyDown(with: e)
    }

    private func endBand() { bandStart = nil; band.removeFromSuperlayer() }

    /// Finish a box drawing from a rectangle given in fractions of the view (0…1, y up), exactly
    /// as a mouse drag over it would (console scripts and tests).
    func drawBand(fromFraction a: CGPoint, toFraction b: CGPoint) {
        guard let draw = boxDraw,
              let p = world(at: CGPoint(x: a.x * bounds.width, y: a.y * bounds.height)),
              let q = world(at: CGPoint(x: b.x * bounds.width, y: b.y * bounds.height)) else { return }
        draw(p.0, q.0, p.1)
    }

    override func mouseUp(with e: NSEvent) {
        guard let start = bandStart, let draw = boxDraw else { return }
        let end = convert(e.locationInWindow, from: nil)
        endBand()
        guard abs(end.x - start.x) > 3, abs(end.y - start.y) > 3, let a = world(at: start), let b = world(at: end) else { return }
        draw(a.0, b.0, a.1)
    }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with e: NSEvent) {
        lastPoint = convert(e.locationInWindow, from: nil)
        if boxDraw != nil {
            window?.makeFirstResponder(self)
            bandStart = lastPoint
            wantsLayer = true
            band.path = nil
            layer?.addSublayer(band)
            return
        }
        panning = e.modifierFlags.contains(.option) || e.modifierFlags.contains(.shift) || renderer?.camera.lockedAxis != nil
    }
    override func rightMouseDown(with e: NSEvent) { lastPoint = convert(e.locationInWindow, from: nil); panning = true }
    override func otherMouseDown(with e: NSEvent) { lastPoint = convert(e.locationInWindow, from: nil); panning = true }

    override func mouseDragged(with e: NSEvent) {
        if let s = bandStart {
            let p = convert(e.locationInWindow, from: nil)
            band.frame = bounds
            band.path = CGPath(rect: CGRect(x: min(s.x, p.x), y: min(s.y, p.y), width: abs(p.x - s.x), height: abs(p.y - s.y)), transform: nil)
            return
        }
        drag(e)
    }
    override func rightMouseDragged(with e: NSEvent) { drag(e) }
    override func otherMouseDragged(with e: NSEvent) { drag(e) }

    private func drag(_ e: NSEvent) {
        guard let r = renderer else { return }
        let p = convert(e.locationInWindow, from: nil)
        let dx = Float(p.x - lastPoint.x), dy = Float(p.y - lastPoint.y)
        lastPoint = p
        if panning {
            let scale = 2.2 / Float(max(bounds.height, 1)) / r.camera.zoom
            r.camera.pan.x -= dx * scale
            r.camera.pan.y -= dy * scale
        } else {
            r.camera.yaw -= dx * 0.008
            r.camera.pitch = max(-1.55, min(1.55, r.camera.pitch - dy * 0.008))
        }
        needsDisplay = true
    }

    override func scrollWheel(with e: NSEvent) {
        guard let r = renderer else { return }
        let d = Float(e.hasPreciseScrollingDeltas ? e.scrollingDeltaY * 0.01 : e.scrollingDeltaY * 0.1)
        r.camera.zoom = max(0.02, min(500, r.camera.zoom * exp(d)))
        needsDisplay = true
    }
    override func magnify(with e: NSEvent) {
        guard let r = renderer else { return }
        r.camera.zoom = max(0.02, min(500, r.camera.zoom * Float(1 + e.magnification)))
        needsDisplay = true
    }
}

enum ViewPreset: String, CaseIterable, Identifiable {
    case fit = "Fit", front = "+Z", back = "-Z", top = "+Y", bottom = "-Y", right = "+X", left = "-X", iso = "Iso"
    var id: String { rawValue }
}

final class ViewController: ObservableObject {
    weak var view: InteractiveMTKView?
    var renderer: Renderer? { view?.renderer }
    func apply(_ p: ViewPreset) {
        guard let r = renderer else { return }
        switch p {
        case .fit: r.camera.fit(r.scene.bounds, twoD: r.scene.twoDimensionalAxis)
        case .front: r.camera.yaw = 0; r.camera.pitch = 0
        case .back: r.camera.yaw = .pi; r.camera.pitch = 0
        case .top: r.camera.yaw = 0; r.camera.pitch = 1.5707
        case .bottom: r.camera.yaw = 0; r.camera.pitch = -1.5707
        case .right: r.camera.yaw = .pi / 2; r.camera.pitch = 0
        case .left: r.camera.yaw = -.pi / 2; r.camera.pitch = 0
        case .iso: r.camera.yaw = -0.6; r.camera.pitch = 0.45
        }
        if p != .fit { r.camera.pan = .zero }
        view?.needsDisplay = true
    }
    func toggleProjection() {
        guard let r = renderer else { return }
        r.camera.orthographic.toggle()
        view?.needsDisplay = true
    }
    /// Render the current view to a PNG.
    func snapshot(to url: URL, scale: CGFloat = 2) throws {
        guard let img = renderImage() else { return }
        let bmp = NSBitmapImageRep(cgImage: img)
        try bmp.representation(using: .png, properties: [:])?.write(to: url)
    }

    /// The current view as an image at the drawable's resolution, with the legend and title drawn on.
    func renderImage() -> CGImage? {
        guard let v = view, let r = v.renderer else { return nil }
        let w = Int(v.drawableSize.width), h = Int(v.drawableSize.height)
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        td.usage = [.renderTarget, .shaderRead]
        td.storageMode = .shared
        guard let colorTex = r.device.makeTexture(descriptor: td) else { return nil }
        let ms = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        ms.textureType = .type2DMultisample; ms.sampleCount = 4; ms.usage = .renderTarget; ms.storageMode = .private
        let dd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float, width: w, height: h, mipmapped: false)
        dd.textureType = .type2DMultisample; dd.sampleCount = 4; dd.usage = .renderTarget; dd.storageMode = .private
        guard let msTex = r.device.makeTexture(descriptor: ms), let depth = r.device.makeTexture(descriptor: dd) else { return nil }
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = msTex
        rpd.colorAttachments[0].resolveTexture = colorTex
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].storeAction = .multisampleResolve
        rpd.depthAttachment.texture = depth
        rpd.depthAttachment.clearDepth = 1
        rpd.depthAttachment.loadAction = .clear
        r.drawScene(rpd: rpd, size: CGSize(width: w, height: h), present: nil)
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        colorTex.getBytes(&bytes, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        // BGRA -> RGBA
        for i in stride(from: 0, to: bytes.count, by: 4) { bytes.swapAt(i, i + 2) }
        let provider = CGDataProvider(data: Data(bytes) as CFData)!
        let img = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                          provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
        return Legend.composite(img, scene: r.scene, dark: r.dark) ?? img
    }
}

struct MetalView: NSViewRepresentable {
    var scene: SceneContent
    var resetToken: Int
    var dark: Bool
    var controller: ViewController

    final class Coordinator { var version: UUID? = nil; var reset = -1 }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> InteractiveMTKView {
        let v = InteractiveMTKView()
        v.isPaused = true
        v.enableSetNeedsDisplay = true
        if let r = Renderer(view: v) {
            v.renderer = r
            v.delegate = r
        }
        controller.view = v
        return v
    }

    func updateNSView(_ v: InteractiveMTKView, context: Context) {
        guard let r = v.renderer else { return }
        r.dark = dark
        if context.coordinator.version != scene.version {
            let refit = context.coordinator.reset != resetToken || context.coordinator.version == nil
            r.load(scene, refit: refit)
            context.coordinator.version = scene.version
            context.coordinator.reset = resetToken
        } else if context.coordinator.reset != resetToken {
            r.camera.fit(r.scene.bounds, twoD: r.scene.twoDimensionalAxis)
            context.coordinator.reset = resetToken
        }
        controller.view = v
        v.needsDisplay = true
    }
}
