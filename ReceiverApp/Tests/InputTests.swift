import Network
import PixelStream
import PixelStreamViewer
import SwiftUI
import UIKit
import XCTest

/// Drives the viewer on a physical iPhone from inside the app's process.
///
/// A UI test needs a UI automation session, and for that the phone asks for its passcode about once a day.
/// These tests need none: they hand touches and keys to the input surface as the touch screen and the keyboard would.
/// The way from the surface to the Mac is the real one. What they leave out is UIKit's own delivery of a touch to the view.
///
/// `Scripts/test-input.sh` starts the host and checks its input log: the events of each test below must appear there.
/// The tests run in the order of their names, and each one is a connection of its own.
final class InputTests: XCTestCase {
    private var client: LiveClient!
    private var renderer: StreamRenderer!
    private var surface: InputSurface!
    private var window: UIWindow!
    private var link = "no state yet"
    private var fingers = 0

    override func tearDown() {
        client?.disconnect()
        window?.isHidden = true
        window = nil
        surface = nil
        renderer = nil
        client = nil
        pause(0.5)
    }

    // MARK: Session

    /// Lets time pass while timers and the link keep running.
    private func pause(_ seconds: TimeInterval = 1) { RunLoop.current.run(until: Date(timeIntervalSinceNow: seconds)) }

    private func start(_ mode: PointerModel.Mode) throws {
        let environment = ProcessInfo.processInfo.environment
        let host = try XCTUnwrap(environment["PIXELSTREAM_HOST"], "Scripts/test-input.sh gives the host's address.")
        let key = try XCTUnwrap(SessionKey.data(hex: environment["PIXELSTREAM_KEY"] ?? ""), "Scripts/test-input.sh gives the session key.")
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first, "The app has no window scene.")
        client = LiveClient()
        renderer = StreamRenderer(client: client)
        client.onState = { [weak self] text in DispatchQueue.main.async { self?.link = text } }
        surface = InputSurface(renderer: renderer)
        surface.mode = mode
        let controller = UIViewController()
        controller.view = surface
        window = UIWindow(windowScene: scene)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        let pixels = scene.screen.nativeBounds
        client.connect(host: host, port: 7447, key: key, drawableWidth: Int(max(pixels.width, pixels.height)), drawableHeight: Int(min(pixels.width, pixels.height)))
        let deadline = Date(timeIntervalSinceNow: 20)
        while renderer.streamSize.width <= 1, Date() < deadline { pause(0.1) }
        guard renderer.streamSize.width > 1 else { throw Failure(text: "The stream did not start. The link says: \(link)") }
        // The first frames and the host's pointer are in after a moment.
        pause(2)
    }

    private struct Failure: Error, CustomStringConvertible {
        let text: String
        var description: String { text }
    }

    // MARK: Places

    /// A place in the stream as a point of the surface. The stream fits the view and sits in its middle.
    private func stream(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
        let size = surface.bounds.size, picture = renderer.streamSize
        let scale = min(size.width / picture.width, size.height / picture.height)
        return CGPoint(x: (size.width - picture.width * scale) / 2 + x * picture.width * scale,
                       y: (size.height - picture.height * scale) / 2 + y * picture.height * scale)
    }

    /// A place in the view, from 0 to 1.
    private func view(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x * surface.bounds.width, y: y * surface.bounds.height) }

    // MARK: Fingers

    private func finger() -> Int {
        fingers += 1
        return fingers
    }

    /// Fingers that come down side by side around a point and lift again.
    private func tap(_ point: CGPoint, fingers count: Int = 1) {
        let touches = (0..<count).map { index in (id: finger(), place: CGPoint(x: point.x + CGFloat(2 * index - (count - 1)) * 20, y: point.y)) }
        for touch in touches { surface.touch(.began, id: touch.id, at: touch.place) }
        pause(0.05)
        for touch in touches { surface.touch(.ended, id: touch.id, at: touch.place) }
    }

    /// One finger: down, a rest, a move in small steps, a rest, up.
    private func drag(from start: CGPoint, to end: CGPoint, rest: TimeInterval, duration: TimeInterval) {
        let id = finger()
        surface.touch(.began, id: id, at: start)
        pause(rest)
        let steps = max(2, Int(duration / 0.016))
        for step in 1...steps {
            let part = CGFloat(step) / CGFloat(steps)
            surface.touch(.moved, id: id, at: CGPoint(x: start.x + (end.x - start.x) * part, y: start.y + (end.y - start.y) * part))
            pause(duration / Double(steps))
        }
        pause(0.1)
        surface.touch(.ended, id: id, at: end)
    }

    /// Two fingers that move apart, from a distance of twice `near` to twice `far`.
    private func spread(at centre: CGPoint, from near: CGFloat, to far: CGFloat) {
        let left = finger(), right = finger()
        surface.touch(.began, id: left, at: CGPoint(x: centre.x - near, y: centre.y))
        surface.touch(.began, id: right, at: CGPoint(x: centre.x + near, y: centre.y))
        for step in 1...24 {
            let half = near + (far - near) * CGFloat(step) / 24
            surface.touch(.moved, id: left, at: CGPoint(x: centre.x - half, y: centre.y))
            surface.touch(.moved, id: right, at: CGPoint(x: centre.x + half, y: centre.y))
            pause(0.016)
        }
        surface.touch(.ended, id: left, at: CGPoint(x: centre.x - far, y: centre.y))
        surface.touch(.ended, id: right, at: CGPoint(x: centre.x + far, y: centre.y))
    }

    // MARK: Tests

    @MainActor
    func testCanvasPreservesCaptureResolutionAndColourSpace() throws {
        client = LiveClient()
        renderer = StreamRenderer(client: client)
        let view = renderer.makeCanvasView(drawsAtStreamResolution: true)
        view.frame = CGRect(x: 0, y: 0, width: 64, height: 64)
        let channel = try PictureChannel()
        client.connect(over: channel, drawableWidth: 64, drawableHeight: 64)
        let deadline = Date(timeIntervalSinceNow: 5)
        while view.drawableSize != CGSize(width: 128, height: 128), Date() < deadline { pause(0.02) }
        XCTAssertEqual(view.drawableSize, CGSize(width: 128, height: 128))
        XCTAssertFalse(view.autoResizeDrawable)
        XCTAssertEqual((view.layer as? CAMetalLayer)?.colorspace?.name, CGColorSpace.sRGB)
        XCTAssertEqual(view.colorPixelFormat, .bgra8Unorm)
    }

    @MainActor
    func test9PassiveCanvasPresentsWithoutTakingKeyboardFocus() throws {
        let displayed = expectation(description: "The canvas presents a decoded frame")
        client = LiveClient()
        renderer = StreamRenderer(client: client)
        let picture = UIHostingController(rootView: StreamCanvas(renderer: renderer) { displayed.fulfill() })
        let controller = UIViewController()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        window = UIWindow(windowScene: scene)
        window.rootViewController = controller
        let editor = UITextField(frame: CGRect(x: 20, y: 60, width: 200, height: 44))
        controller.view.addSubview(editor)
        window.makeKeyAndVisible()
        XCTAssertTrue(editor.becomeFirstResponder())
        controller.addChild(picture)
        picture.view.frame = controller.view.bounds
        picture.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        controller.view.insertSubview(picture.view, belowSubview: editor)
        picture.didMove(toParent: controller)
        let channel = try PictureChannel()
        client.connect(over: channel, drawableWidth: 128, drawableHeight: 128)
        wait(for: [displayed], timeout: 8)
        XCTAssertTrue(editor.isFirstResponder)
        XCTAssertEqual(client.inputsSent, 0)
    }

    @MainActor
    func test9ReplacementPresentsUnderThePreviousCanvas() throws {
        let first = expectation(description: "The original picture presents")
        let replacement = expectation(description: "The replacement presents below the stopped original")
        client = LiveClient()
        renderer = StreamRenderer(client: client)
        let next = LiveClient()
        defer { next.disconnect() }
        let nextRenderer = StreamRenderer(client: next)
        let controller = UIHostingController(rootView: ZStack {
            StreamCanvas(renderer: nextRenderer) { replacement.fulfill() }
            StreamCanvas(renderer: renderer) { first.fulfill() }
        })
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        window = UIWindow(windowScene: scene)
        window.rootViewController = controller
        window.makeKeyAndVisible()

        client.connect(over: try PictureChannel(), drawableWidth: 128, drawableHeight: 128)
        wait(for: [first], timeout: 8)
        let retired = expectation(description: "The stopped client releases the decoder and video frame")
        let previous = try XCTUnwrap(client)
        previous.disconnect(discardDecodedFrames: true)
        previous.queue.async {
            XCTAssertNil(previous.decoder)
            XCTAssertNil(previous.videoBuffer)
            retired.fulfill()
        }
        wait(for: [retired], timeout: 2)
        next.connect(over: try PictureChannel(), drawableWidth: 128, drawableHeight: 128)
        wait(for: [replacement], timeout: 8)
    }

    func test1DirectTap() throws {
        try start(.direct)
        tap(stream(0.25, 0.25))
        pause()
    }

    func test2DirectDoubleTap() throws {
        try start(.direct)
        tap(stream(0.75, 0.25))
        pause(0.1)
        tap(stream(0.75, 0.25))
        pause()
    }

    func test3DirectHeldFingerDrags() throws {
        try start(.direct)
        drag(from: stream(0.25, 0.5), to: stream(0.75, 0.5), rest: 0.8, duration: 0.5)
        pause()
    }

    func test4DirectMovingFingerScrolls() throws {
        try start(.direct)
        drag(from: stream(0.5, 0.3), to: stream(0.5, 0.8), rest: 0.05, duration: 0.3)
        pause()
    }

    func test5DirectTwoFingers() throws {
        try start(.direct)
        tap(stream(0.5, 0.5), fingers: 2)
        pause()
        spread(at: stream(0.5, 0.5), from: 40, to: 80)
        pause()
        // With the view zoomed about its centre, this place shows a point nearer to the stream's centre than 0.25.
        tap(stream(0.25, 0.5))
        pause()
    }

    func test6Trackpad() throws {
        try start(.trackpad)
        // The whole view is the trackpad, also outside the stream.
        drag(from: view(0.3, 0.85), to: view(0.6, 0.85), rest: 0.05, duration: 0.6)
        pause()
        tap(view(0.5, 0.9))
        pause()
        drag(from: view(0.6, 0.85), to: view(0.4, 0.85), rest: 0.8, duration: 0.5)
        pause()
    }

    func test7OnScreenKeyboard() throws {
        try start(.direct)
        let opened = expectation(forNotification: UIResponder.keyboardDidChangeFrameNotification, object: nil) { note in
            ((note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue.height ?? 0) > 100
        }
        surface.softKeyboard = true
        wait(for: [opened], timeout: 10)
        surface.insertText("a")
        surface.insertText("b")
        pause()
        try press("Escape")
        pause()
        try press("Command")
        surface.insertText("c")
        pause()
        surface.deleteBackward()
        pause()
        var asked: Bool?
        surface.onSoftKeyboard = { asked = $0 }
        try press("Hide keyboard")
        XCTAssertEqual(asked, false, "The key row's hide key did not ask to close the keyboard.")
        surface.softKeyboard = false
        pause(0.5)
    }

    /// Presses a key of the row above the on-screen keyboard.
    private func press(_ name: String) throws {
        func buttons(_ view: UIView) -> [UIButton] { view.subviews.flatMap { ($0 as? UIButton).map { [$0] } ?? buttons($0) } }
        let row = try XCTUnwrap(surface.inputAccessoryView, "The on-screen keyboard has no key row.")
        let key = try XCTUnwrap(buttons(row).first { $0.accessibilityLabel == name }, "The key row has no key \(name).")
        key.sendActions(for: .primaryActionTriggered)
    }

    func test8PhysicalKeys() throws {
        try start(.direct)
        // A plain key, then two chords whose modifier arrives only as a flag of the key, as a keyboard shortcut does.
        surface.key(usage: 0x04, down: true)
        surface.key(usage: 0x04, down: false)
        pause()
        surface.key(usage: 0x06, down: true, modifiers: .command)
        surface.key(usage: 0x06, down: false, modifiers: .command)
        pause()
        surface.key(usage: KeyMap.left, down: true, modifiers: .shift)
        surface.key(usage: KeyMap.left, down: false, modifiers: .shift)
        pause()
    }
}

/// One exact frame for the passive canvas. No network or real desktop access.
private final class PictureChannel: MessageChannel {
    var onMessage: ((LiveMessage, [UInt8]) -> Void)?
    var onState: ((NWConnection.State) -> Void)?
    private let configuration: [UInt8]
    private let update: [UInt8]

    init() throws {
        let size = 128
        var codec = StreamConfig()
        codec.videoLayer = false
        let encoder = StreamEncoder(width: size, height: size, config: codec)
        let frame = PixelFrame(width: size, height: size, fill: 0xFF56_3412)
        let encoded = try XCTUnwrap(encoder.encode(frame, budget: 64_000, rate: 256_000, timestamp: 0))
        var config = LiveWriter()
        config.u8(liveProtocolVersion)
        config.u16(size)
        config.u16(size)
        config.u16(codec.tile)
        config.u16(codec.minBlock)
        config.u16(codec.cacheSlots)
        configuration = config.bytes
        var message = LiveWriter()
        message.u32(encoded.sequence)
        message.f64(0)
        message.bytes += encoded.bytes
        update = message.bytes
    }

    func start() { onState?(.ready) }
    func send(_ type: LiveMessage, _ payload: [UInt8]) {
        guard type == .hello else { return }
        onMessage?(.config, configuration)
        onMessage?(.update, update)
    }
    func cancel() {}
}
