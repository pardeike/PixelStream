#if os(macOS)
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import PixelStream
import ScreenCaptureKit

/// Captures a real display with ScreenCaptureKit at its native pixels, or reduced by an integer factor.
public final class DisplaySource: NSObject, LiveSource, SCStreamOutput, SCStreamDelegate {
    public let width: Int
    public let height: Int
    private let capture: PixelFrame
    private let current: PixelFrame
    private let lock = NSLock()
    private var dirty = false
    private var stream: SCStream?
    private let bounds: CGRect
    private let injector: InputInjector?
    private let cursor = CursorReader()
    public let pointScale: Double
    private let captureQueue = DispatchQueue(label: "pixelstream.capture", qos: .userInteractive)
    public private(set) var capturedFrames = 0

    /// Starts the capture. The process needs the Screen Recording permission to capture and the Accessibility permission to replay input.
    /// - Parameters:
    ///   - displayIndex: The display's place in `SCShareableContent.displays`.
    ///   - reduction: 1 streams the display's own pixels, 2 every second one in each direction. Only whole factors keep scrolls exact.
    ///   - input: `.replay` lets the viewer control this Mac.
    ///   - queue: The queue that delivers input. Key repeat runs on it.
    public init(displayIndex: Int = 0, reduction: Int = 1, input: InputMode = .none, queue: DispatchQueue = LiveHost.queue) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard displayIndex < content.displays.count else { throw StreamError.invalid("display \(displayIndex) of \(content.displays.count)") }
        let display = content.displays[displayIndex]
        bounds = CGDisplayBounds(display.displayID)
        let mode = CGDisplayCopyDisplayMode(display.displayID)
        let pixelWidth = mode?.pixelWidth ?? display.width, pixelHeight = mode?.pixelHeight ?? display.height
        width = pixelWidth / reduction / 2 * 2
        height = pixelHeight / reduction / 2 * 2
        capture = PixelFrame(width: width, height: height)
        current = PixelFrame(width: width, height: height)
        pointScale = Double(width) / Double(bounds.width)
        injector = input == .replay ? InputInjector(bounds: bounds, scale: pointScale, queue: queue) : nil
        super.init()
        let configuration = SCStreamConfiguration()
        configuration.width = width
        configuration.height = height
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        configuration.queueDepth = 3
        // The viewer draws the pointer itself, at once and sharp. Without it the stream also has less to code.
        configuration.showsCursor = false
        configuration.colorSpaceName = CGColorSpace.sRGB
        let stream = SCStream(filter: SCContentFilter(display: display, excludingWindows: []), configuration: configuration, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
        try await stream.startCapture()
        self.stream = stream
    }

    public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let image = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        CVPixelBufferLockBaseAddress(image, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(image) else { return }
        let stride = CVPixelBufferGetBytesPerRow(image)
        let rows = min(height, CVPixelBufferGetHeight(image)), columns = min(width, CVPixelBufferGetWidth(image))
        lock.lock()
        for line in 0..<rows {
            let source = (base + line * stride).assumingMemoryBound(to: UInt32.self)
            let target = capture.pixels + line * width
            for i in 0..<columns { target[i] = source[i] | 0xFF00_0000 }
        }
        dirty = true
        capturedFrames += 1
        lock.unlock()
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) { FileHandle.standardError.write(Data("capture stopped: \(error)\n".utf8)) }

    /// Ends the capture and releases the viewer's input.
    public func stop() async {
        releaseInput()
        try? await stream?.stopCapture()
        stream = nil
    }

    public func next() -> (frame: PixelFrame, hints: FrameHints)? {
        lock.lock()
        defer { lock.unlock() }
        guard dirty else { return nil }
        dirty = false
        current.pixels.update(from: capture.pixels, count: capture.count)
        var hints = FrameHints()
        let place = pointer
        hints.pointerX = Int(place.x * Float(width))
        hints.pointerY = Int(place.y * Float(height))
        return (current, hints)
    }

    /// The Mac's own pointer, also when the viewer may not move it. On another display it shows at the nearest edge.
    public var pointer: (x: Float, y: Float) {
        guard let location = CGEvent(source: nil)?.location else { return (0.5, 0.5) }
        return (Float(min(1, max(0, (location.x - bounds.minX) / bounds.width))), Float(min(1, max(0, (location.y - bounds.minY) / bounds.height))))
    }

    public func cursorShape() -> CursorShape? { cursor.shape() }

    public func input(_ event: InputEvent) { injector?.apply(event) }

    public var holdsInput: Bool { injector?.holds ?? false }
    public func releaseInput() { injector?.releaseAll() }
}
#endif
