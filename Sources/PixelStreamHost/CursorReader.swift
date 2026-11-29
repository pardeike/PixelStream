#if os(macOS)
import AppKit
import CoreGraphics
import PixelStream

/// Reads the picture of the system's pointer, whichever app set it.
public final class CursorReader {
    public init() {}
    /// Pixels per point of the pictures. A phone shows a cursor at up to three pixels per point.
    static let density = 3
    private var calls = 0
    private var current: CursorShape?

    private static func draw(width: Int, height: Int, _ body: (CGContext) -> Void) -> [UInt32]? {
        var pixels = [UInt32](repeating: 0, count: width * height)
        let drawn: Bool = pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return false }
            context.interpolationQuality = .high
            body(context)
            return true
        }
        return drawn ? pixels : nil
    }

    static func render(_ cursor: NSCursor) -> CursorShape? {
        let size = cursor.image.size
        let width = Int((size.width * CGFloat(density)).rounded()), height = Int((size.height * CGFloat(density)).rounded())
        guard width > 0, height > 0, width <= 1024, height <= 1024 else { return nil }
        var rect = CGRect(x: 0, y: 0, width: width, height: height)
        guard let image = cursor.image.cgImage(forProposedRect: &rect, context: nil, hints: nil),
              let pixels = draw(width: width, height: height, { $0.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height)) }) else { return nil }
        return CursorShape(width: width, height: height, hotX: Int((cursor.hotSpot.x * CGFloat(density)).rounded()), hotY: Int((cursor.hotSpot.y * CGFloat(density)).rounded()),
                           density: density, pixels: pixels)
    }

    /// A plain arrow for a source without a real pointer.
    public static let arrow: CursorShape? = {
        let width = 17 * density, height = 23 * density
        let outline: [(CGFloat, CGFloat)] = [(1.5, 1.5), (1.5, 17.5), (5.2, 13.9), (8.1, 20.6), (10.7, 19.5), (7.8, 12.9), (13, 12.9)]
        guard let pixels = draw(width: width, height: height, { context in
            // The context's origin is at the bottom. The outline is given from the top.
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: CGFloat(density), y: -CGFloat(density))
            context.move(to: CGPoint(x: outline[0].0, y: outline[0].1))
            for point in outline.dropFirst() { context.addLine(to: CGPoint(x: point.0, y: point.1)) }
            context.closePath()
            context.setFillColor(CGColor(gray: 0, alpha: 1))
            context.setStrokeColor(CGColor(gray: 1, alpha: 1))
            context.setLineWidth(1.2)
            context.setLineJoin(.round)
            context.drawPath(using: .fillStroke)
        }) else { return nil }
        return CursorShape(width: width, height: height, hotX: Int(1.5 * Double(density)), hotY: Int(1.5 * Double(density)), density: density, pixels: pixels)
    }()

    /// The current picture. It looks at the system every third call: a read costs about 0.4 ms.
    public func shape() -> CursorShape? {
        calls += 1
        if calls % 3 == 1, let cursor = NSCursor.currentSystem, let fresh = Self.render(cursor), fresh.id != current?.id { current = fresh }
        return current
    }

    /// The picture as text, one character for two by four pixels: `#` dark, `W` light, `.` clear.
    public static func text(_ shape: CursorShape) -> String {
        stride(from: 0, to: shape.height, by: 4).map { y in
            String(stride(from: 0, to: shape.width, by: 2).map { x -> Character in
                let pixel = shape.pixels[y * shape.width + x]
                return pixel >> 24 < 60 ? "." : pixel & 0xFF > 128 ? "W" : "#"
            })
        }.joined(separator: "\n")
    }
}
#endif
