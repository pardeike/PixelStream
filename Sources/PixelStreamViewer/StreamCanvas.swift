#if os(iOS)
import MetalKit
import SwiftUI

/// The picture alone. The embedding app handles the pointer, keyboard and touch.
public struct StreamCanvas: UIViewRepresentable {
    private let renderer: StreamRenderer
    private let imageRect: CGRect?
    private let drawsAtStreamResolution: Bool
    private let onFirstFrame: (() -> Void)?

    /// Supply a rectangle in canvas points, or let the picture fit the view. Create a new
    /// renderer for each session. The callback runs on the main thread after the first frame appears.
    public init(renderer: StreamRenderer, imageRect: CGRect? = nil, onFirstFrame: (() -> Void)? = nil) {
        self.init(renderer: renderer, imageRect: imageRect, drawsAtStreamResolution: false, onFirstFrame: onFirstFrame)
    }

    /// Draw at the decoded resolution when the display has more pixels than the view's default drawable.
    public init(renderer: StreamRenderer, imageRect: CGRect? = nil, drawsAtStreamResolution: Bool, onFirstFrame: (() -> Void)? = nil) {
        self.renderer = renderer
        self.imageRect = imageRect
        self.drawsAtStreamResolution = drawsAtStreamResolution
        self.onFirstFrame = onFirstFrame
    }

    public func makeUIView(context: Context) -> MTKView {
        renderer.makeCanvasView(imageRect: imageRect, drawsAtStreamResolution: drawsAtStreamResolution, onFirstFrame: onFirstFrame)
    }

    public func updateUIView(_ view: MTKView, context: Context) {
        guard renderer.imageRect != imageRect else { return }
        renderer.imageRect = imageRect
        view.setNeedsDisplay()
    }
}
#endif
