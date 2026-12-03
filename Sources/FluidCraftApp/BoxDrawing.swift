import SwiftUI
import FluidCraftMesh
import FluidCraftSolver
import FluidCraftFoam

/// A region drawn over the 3D view while its settings are on screen.
enum OverlayShape: Equatable {
    case box(min: [Double], max: [Double])
    case sphere(centre: [Double], radius: Double)
    case cylinder(a: [Double], b: [Double], radius: Double)
}

extension FoamSetFieldsRegion {
    var overlay: OverlayShape {
        switch shape {
        case .box: return .box(min: a, max: b)
        case .sphere: return .sphere(centre: a, radius: radius)
        case .cylinder: return .cylinder(a: a, b: b, radius: radius)
        }
    }
}

extension Workspace {
    /// Show these shapes over the 3D view (redraws only when they change).
    func setOverlays(_ shapes: [OverlayShape]) {
        guard shapes != overlayShapes else { return }
        overlayShapes = shapes
        refreshDisplay()
    }

    /// Let the next drag in the 3D view set a box. The rectangle sets the two coordinates seen
    /// across the view; the one along the view keeps its value from `current` (or the mesh's).
    func startBoxDraw(_ label: String, current: (min: [Double], max: [Double])?, apply: @escaping ([Double], [Double]) -> Void) {
        guard let view = viewController?.view else { log("The 3D view is not available.", .warning); return }
        let fallback: (min: [Double], max: [Double]) = mesh.map { m in
            ([m.bounds.min.x, m.bounds.min.y, m.bounds.min.z], [m.bounds.max.x, m.bounds.max.y, m.bounds.max.z])
        } ?? ([0, 0, 0], [1, 1, 1])
        let base = current.flatMap { $0.min.count == 3 && $0.max.count == 3 ? $0 : nil } ?? fallback
        graphicsTab = .viewport
        boxDrawLabel = label
        boxDrawApply = apply
        view.boxDraw = { [weak self] p, q, forward in
            guard let self else { return }
            let f = [abs(forward.x), abs(forward.y), abs(forward.z)]
            let depth = f.firstIndex(of: f.max()!) ?? 2
            var lo = base.min, hi = base.max
            for a in 0..<3 where a != depth { lo[a] = Double(min(p[a], q[a])); hi[a] = Double(max(p[a], q[a])) }
            self.boxDrawApply?(lo, hi)
            self.log(String(format: "%@: x %.4g…%.4g, y %.4g…%.4g, z %.4g…%.4g m", label, lo[0], hi[0], lo[1], hi[1], lo[2], hi[2]))
            self.endBoxDraw()
        }
        view.boxDrawCancel = { [weak self] in self?.endBoxDraw() }
        view.window?.makeFirstResponder(view)
    }

    func endBoxDraw() {
        boxDrawLabel = nil
        boxDrawApply = nil
        viewController?.view?.boxDraw = nil
        viewController?.view?.boxDrawCancel = nil
    }
}

/// The hint over the 3D view while a box is being drawn.
struct BoxDrawHint: View {
    @Bindable var ws: Workspace
    var body: some View {
        if let label = ws.boxDrawLabel {
            VStack {
                HStack(spacing: 10) {
                    Image(systemName: "rectangle.dashed").foregroundStyle(.orange)
                    Text("Drag a rectangle to set \(label). The view direction keeps its extent.").font(.callout)
                    Button("Cancel") { ws.endBoxDraw() }
                }
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(.regularMaterial, in: Capsule())
                .padding(.top, 10)
                Spacer()
            }
        }
    }
}
