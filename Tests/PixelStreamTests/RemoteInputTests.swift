import CoreGraphics
import XCTest
@testable import PixelStream
@testable import PixelStreamHost
@testable import PixelStreamLab

final class RemoteInputTests: XCTestCase {
    /// A view of 400×200 points on a stream of 2000×1000 pixels: 0.2 points per pixel.
    private func model(_ mode: PointerModel.Mode) -> PointerModel {
        var model = PointerModel(viewport: Viewport(viewWidth: 400, viewHeight: 200, streamWidth: 2000, streamHeight: 1000))
        model.mode = mode
        return model
    }

    private func pointer(_ x: Float, _ y: Float, _ buttons: PointerButtons = [], clicks: UInt8 = 1) -> InputEvent {
        .pointer(x: x, y: y, buttons: buttons, clicks: clicks)
    }

    func testEventsAndCursorSurviveTheWire() {
        let events: [InputEvent] = [pointer(0.25, 0.75, [.left, .right], clicks: 2), .scroll(x: 0.5, y: 0.5, dx: -3, dy: 120), .key(usage: 0xE3, down: true),
                                    .text("Grüße 👍"), .holding]
        for event in events { XCTAssertEqual(InputEvent(encoded: event.encoded), event) }
        XCTAssertNil(InputEvent(encoded: [9]))
        let shape = CursorShape(width: 3, height: 2, hotX: 1, hotY: 0, density: 3, pixels: [1, 2, 3, 0xFF00_00FF, 5, 6])
        let state = CursorState(x: 0.1, y: 0.9, appliedInputs: 77, scale: 1.5, shapeID: shape.id, shape: shape)
        XCTAssertEqual(CursorState(encoded: state.encoded), state)
        let bare = CursorState(x: 0.1, y: 0.9, appliedInputs: 78, scale: 1.5, shapeID: shape.id)
        XCTAssertEqual(CursorState(encoded: bare.encoded), bare)
        XCTAssertEqual(bare.encoded.count, 24)
    }

    func testKeyMapNamesTheSamePhysicalKeys() {
        XCTAssertEqual(KeyMap.macKeyCode(usage: 0x04), 0x00)
        XCTAssertEqual(KeyMap.macKeyCode(usage: 0x1D), 0x06)
        XCTAssertEqual(KeyMap.macKeyCode(usage: 0x27), 0x1D)
        XCTAssertEqual(KeyMap.macKeyCode(usage: KeyMap.returnKey), 0x24)
        XCTAssertEqual(KeyMap.macKeyCode(usage: KeyMap.up), 0x7E)
        XCTAssertEqual(KeyMap.macKeyCode(usage: 0x45), 0x6F)
        XCTAssertEqual(KeyMap.macKeyCode(usage: 0x64), 0x0A)
        XCTAssertEqual(KeyMap.macKeyCode(usage: 0xE7), 0x36)
        XCTAssertNil(KeyMap.macKeyCode(usage: 0x03))
        XCTAssertEqual(KeyMap.usage(for: "c"), 0x06)
        XCTAssertEqual(KeyMap.usage(for: "C"), 0x06)
        XCTAssertEqual(KeyMap.usage(for: "0"), 0x27)
        XCTAssertNil(KeyMap.usage(for: "é"))
    }

    func testViewportMapsBothWaysAndStaysOverTheView() {
        var viewport = Viewport(viewWidth: 400, viewHeight: 300, streamWidth: 2000, streamHeight: 1000)
        XCTAssertEqual(viewport.scale, 0.2)
        let place = viewport.stream(fromView: 100, 150)
        XCTAssertEqual(place.x, 0.25, accuracy: 1e-9)
        XCTAssertEqual(place.y, 0.5, accuracy: 1e-9)
        viewport.transform(from: (100, 150), to: (100, 150), factor: 2)
        XCTAssertEqual(viewport.zoom, 2)
        let after = viewport.stream(fromView: 100, 150)
        XCTAssertEqual(after.x, 0.25, accuracy: 1e-9)
        // A pan far beyond the edge stops at the edge.
        viewport.transform(from: (0, 150), to: (4000, 150), factor: 1)
        XCTAssertEqual(viewport.stream(fromView: 0, 150).x, 0, accuracy: 1e-9)
        let back = viewport.view(fromStream: 0.3, 0.4)
        let again = viewport.stream(fromView: back.x, back.y)
        XCTAssertEqual(again.x, 0.3, accuracy: 1e-9)
        XCTAssertEqual(again.y, 0.4, accuracy: 1e-9)
    }

    func testDirectTapClicksWhereTheFingerIs() {
        var model = model(.direct)
        // The pointer waits until the touch has shown what it is.
        XCTAssertEqual(model.touchBegan(1, x: 100, y: 50, time: 0).events, [])
        XCTAssertEqual(model.touchEnded(1, time: 0.1).events, [pointer(0.25, 0.25, .left), pointer(0.25, 0.25)])
        XCTAssertNil(model.deadline)
    }

    func testDirectDoubleTapHitsThePixelOfTheFirstTap() {
        var model = model(.direct)
        _ = model.touchBegan(1, x: 100, y: 50, time: 0)
        _ = model.touchEnded(1, time: 0.1)
        XCTAssertEqual(model.touchBegan(2, x: 106, y: 53, time: 0.25).events, [])
        XCTAssertEqual(model.touchEnded(2, time: 0.3).events, [pointer(0.25, 0.25, .left, clicks: 2), pointer(0.25, 0.25, clicks: 2)])
        // A tap elsewhere starts a new count.
        _ = model.touchBegan(3, x: 300, y: 50, time: 0.5)
        XCTAssertEqual(model.touchEnded(3, time: 0.55).events, [pointer(0.75, 0.25, .left), pointer(0.75, 0.25)])
    }

    func testDirectHeldFingerDragsFromItsPoint() {
        var model = model(.direct)
        _ = model.touchBegan(1, x: 100, y: 50, time: 0)
        XCTAssertEqual(model.deadline, PointerModel.holdTime)
        XCTAssertEqual(model.timePassed(0.2), PointerModel.Output())
        let hold = model.timePassed(0.35)
        XCTAssertTrue(hold.held)
        XCTAssertEqual(hold.events, [pointer(0.25, 0.25, .left)])
        XCTAssertEqual(model.touchMoved(1, x: 200, y: 100, time: 0.5).events, [pointer(0.5, 0.5, .left)])
        XCTAssertEqual(model.touchEnded(1, time: 0.6).events, [pointer(0.5, 0.5)])
        XCTAssertTrue(model.buttons.isEmpty)
    }

    func testDirectLateTimerStillHoldsBeforeTheMove() {
        var model = model(.direct)
        _ = model.touchBegan(1, x: 100, y: 50, time: 0)
        // The timer did not fire. The move at 0.5 s finds the hold overdue.
        let moved = model.touchMoved(1, x: 200, y: 100, time: 0.5)
        XCTAssertTrue(moved.held)
        XCTAssertEqual(moved.events, [pointer(0.25, 0.25, .left), pointer(0.5, 0.5, .left)])
    }

    func testDirectMovingFingerScrollsTheContentUnderIt() {
        var model = model(.direct)
        _ = model.touchBegan(1, x: 100, y: 50, time: 0)
        XCTAssertEqual(model.touchMoved(1, x: 100, y: 70, time: 0.02).events, [])
        // 20 points of the view are 100 pixels of the stream. The pointer stays where the finger landed.
        XCTAssertEqual(model.touchMoved(1, x: 100, y: 90, time: 0.04).events, [.scroll(x: 0.25, y: 0.25, dx: 0, dy: 100)])
        XCTAssertEqual(model.touchEnded(1, time: 0.1).events, [])
    }

    func testDirectTwoFingersMoveAndZoomTheViewOnly() {
        var model = model(.direct)
        XCTAssertEqual(model.touchBegan(1, x: 100, y: 100, time: 0).events, [])
        XCTAssertEqual(model.touchBegan(2, x: 300, y: 100, time: 0.01).events, [])
        XCTAssertEqual(model.touchMoved(2, x: 320, y: 100, time: 0.03).events, [])
        XCTAssertEqual(model.touchMoved(2, x: 540, y: 100, time: 0.05).events, [])
        XCTAssertEqual(model.viewport.zoom, 2, accuracy: 1e-9)
        XCTAssertEqual(model.touchEnded(2, time: 0.2).events, [])
        XCTAssertEqual(model.touchEnded(1, time: 0.3).events, [])
        XCTAssertNil(model.deadline)
        // The Mac's pointer did not move.
        XCTAssertEqual(model.x, 0.5)
    }

    func testTwoFingerTapIsASecondaryClick() {
        var direct = model(.direct)
        _ = direct.touchBegan(1, x: 80, y: 50, time: 0)
        _ = direct.touchBegan(2, x: 120, y: 50, time: 0.02)
        XCTAssertEqual(direct.touchEnded(1, time: 0.1).events, [])
        XCTAssertEqual(direct.touchEnded(2, time: 0.12).events, [pointer(0.25, 0.25, .right), pointer(0.25, 0.25)])

        var trackpad = model(.trackpad)
        _ = trackpad.touchBegan(1, x: 80, y: 50, time: 0)
        _ = trackpad.touchBegan(2, x: 120, y: 50, time: 0.02)
        _ = trackpad.touchEnded(2, time: 0.1)
        XCTAssertEqual(trackpad.touchEnded(1, time: 0.12).events, [pointer(0.5, 0.5, .right), pointer(0.5, 0.5)])
    }

    func testTrackpadFingerMovesThePointerAndATapClicksThere() {
        var model = model(.trackpad)
        XCTAssertEqual(model.touchBegan(1, x: 100, y: 100, time: 0).events, [])
        XCTAssertEqual(model.touchMoved(1, x: 120, y: 100, time: 0.016).events, [])
        // 10 points in 16 ms: gain 1.35 × (1 + 10 / 18). The view holds 400 points across the stream.
        let moved = model.touchMoved(1, x: 130, y: 100, time: 0.032)
        let expected = 0.5 + 10 * 1.35 * (1 + 10.0 / 18) / 400
        XCTAssertEqual(model.x, expected, accuracy: 1e-6)
        XCTAssertEqual(moved.events, [pointer(Float(expected), 0.5)])
        XCTAssertEqual(model.touchEnded(1, time: 0.1).events, [])
        // A tap anywhere clicks at the pointer.
        _ = model.touchBegan(2, x: 10, y: 10, time: 1)
        XCTAssertEqual(model.touchEnded(2, time: 1.05).events, [pointer(Float(expected), 0.5, .left), pointer(Float(expected), 0.5)])
    }

    func testTrackpadTapThenMovingFingerDragsWithADoubleClick() {
        var model = model(.trackpad)
        _ = model.touchBegan(1, x: 100, y: 100, time: 0)
        _ = model.touchEnded(1, time: 0.05)
        _ = model.touchBegan(2, x: 102, y: 100, time: 0.2)
        XCTAssertEqual(model.touchMoved(2, x: 120, y: 100, time: 0.25).events, [pointer(0.5, 0.5, .left, clicks: 2)])
        let dragged = model.touchMoved(2, x: 121, y: 100, time: 0.35).events
        XCTAssertEqual(dragged.count, 1)
        guard case .pointer(let x, _, let buttons, _) = dragged[0] else { return XCTFail() }
        XCTAssertGreaterThan(x, 0.5)
        XCTAssertEqual(buttons, .left)
        XCTAssertEqual(model.touchEnded(2, time: 0.5).events.last, pointer(x, 0.5, clicks: 2))
    }

    func testTrackpadHeldFingerDragsWithoutMovingFirst() {
        var model = model(.trackpad)
        _ = model.touchBegan(1, x: 100, y: 100, time: 0)
        let hold = model.timePassed(0.4)
        XCTAssertTrue(hold.held)
        XCTAssertEqual(hold.events, [pointer(0.5, 0.5, .left)])
        XCTAssertEqual(model.touchEnded(1, time: 0.6).events, [pointer(0.5, 0.5)])
    }

    func testTrackpadTwoFingersScrollAndAPinchZooms() {
        var scroll = model(.trackpad)
        _ = scroll.touchBegan(1, x: 100, y: 100, time: 0)
        _ = scroll.touchBegan(2, x: 140, y: 100, time: 0.01)
        XCTAssertEqual(scroll.touchMoved(1, x: 100, y: 120, time: 0.03).events, [])
        // The second finger follows: the middle moved 10 points, 50 pixels of the stream.
        XCTAssertEqual(scroll.touchMoved(2, x: 140, y: 120, time: 0.03).events, [.scroll(x: 0.5, y: 0.5, dx: 0, dy: 50)])
        _ = scroll.touchMoved(1, x: 100, y: 130, time: 0.05)
        let events = scroll.touchMoved(2, x: 140, y: 130, time: 0.05).events
        XCTAssertEqual(events, [.scroll(x: 0.5, y: 0.5, dx: 0, dy: 25)])
        XCTAssertEqual(scroll.viewport.zoom, 1)
        _ = scroll.touchEnded(1, time: 0.2)
        XCTAssertEqual(scroll.touchEnded(2, time: 0.2).events, [])

        var pinch = model(.trackpad)
        _ = pinch.touchBegan(1, x: 150, y: 100, time: 0)
        _ = pinch.touchBegan(2, x: 250, y: 100, time: 0.01)
        XCTAssertEqual(pinch.touchMoved(2, x: 270, y: 100, time: 0.03).events, [])
        XCTAssertEqual(pinch.touchMoved(2, x: 390, y: 100, time: 0.05).events, [])
        XCTAssertEqual(pinch.viewport.zoom, 2, accuracy: 1e-9)
    }

    func testTheViewFollowsThePointerWhenZoomed() {
        var model = model(.trackpad)
        model.viewport.transform(from: (200, 100), to: (200, 100), factor: 4)
        _ = model.touchBegan(1, x: 100, y: 100, time: 0)
        _ = model.touchMoved(1, x: 120, y: 100, time: 0.016)
        for step in 1...80 { _ = model.touchMoved(1, x: 120 + Double(step) * 8, y: 100, time: 0.016 + Double(step) * 0.016) }
        XCTAssertGreaterThan(model.viewport.centreX, 0.5)
        let place = model.viewport.view(fromStream: model.x, model.y)
        XCTAssertLessThanOrEqual(place.x, 400)
        XCTAssertGreaterThanOrEqual(place.x, 0)
        XCTAssertEqual(model.x, 1)
    }

    func testMouseMovesClicksCountAndTheHostPositionWaits() {
        var model = model(.direct)
        // One slow count is 0.9 points of the host, 1.8 pixels at two pixels per point.
        XCTAssertEqual(model.mouseMoved(dx: 1, dy: 0).events, [pointer(Float(0.5 + (0.9 + 1.0 / 12) * 2 / 2000), 0.5)])
        let x = Float(model.x)
        XCTAssertEqual(model.mouseButton(.left, down: true, time: 1).events, [pointer(x, 0.5, .left)])
        // The host's reading does not move a pointer whose button is down.
        XCTAssertFalse(model.adopt(x: 0.1, y: 0.1))
        XCTAssertEqual(model.mouseButton(.left, down: false, time: 1.05).events, [pointer(x, 0.5)])
        XCTAssertEqual(model.mouseButton(.left, down: true, time: 1.2).events, [pointer(x, 0.5, .left, clicks: 2)])
        _ = model.mouseButton(.left, down: false, time: 1.25)
        XCTAssertEqual(model.mouseButton(.right, down: true, time: 1.3).events, [pointer(x, 0.5, .right)])
        _ = model.mouseButton(.right, down: false, time: 1.35)
        XCTAssertEqual(model.mouseScrolled(dx: 0, dy: 10).events, [.scroll(x: x, y: 0.5, dx: 0, dy: 20)])
        XCTAssertTrue(model.adopt(x: 0.1, y: 0.2))
        XCTAssertEqual(model.x, 0.1)
    }

    func testCancelledTouchLetsGoOfTheButton() {
        var model = model(.direct)
        _ = model.touchBegan(1, x: 100, y: 50, time: 0)
        _ = model.timePassed(0.4)
        XCTAssertEqual(model.touchEnded(1, time: 0.5, cancelled: true).events, [pointer(0.25, 0.25)])
        // A cancelled tap clicks nothing.
        _ = model.touchBegan(2, x: 100, y: 50, time: 2)
        XCTAssertEqual(model.touchEnded(2, time: 2.05, cancelled: true).events, [])
    }

    // MARK: Replay on the Mac

    private func injector() -> (InputInjector, () -> [CGEvent]) {
        let injector = InputInjector(bounds: CGRect(x: 100, y: 0, width: 1000, height: 500), scale: 2, queue: .main)
        var posted = [CGEvent]()
        injector.post = { posted.append($0) }
        return (injector, { defer { posted.removeAll() }; return posted })
    }

    func testReplayedClickArrivesFirstAndCarriesItsCount() {
        let (injector, posted) = injector()
        injector.apply(pointer(0.5, 0.5, .left, clicks: 2))
        let events = posted()
        XCTAssertEqual(events.map(\.type), [.mouseMoved, .leftMouseDown])
        XCTAssertEqual(events[1].location, CGPoint(x: 600, y: 250))
        XCTAssertEqual(events[1].getIntegerValueField(.mouseEventClickState), 2)
        XCTAssertEqual(events[1].getIntegerValueField(.eventSourceUserData), InputInjector.marker)
        XCTAssertTrue(injector.holds)
        injector.apply(pointer(0.6, 0.5, .left, clicks: 2))
        XCTAssertEqual(posted().map(\.type), [.leftMouseDragged])
        injector.apply(pointer(0.6, 0.5, [], clicks: 2))
        XCTAssertEqual(posted().map(\.type), [.leftMouseUp])
        injector.apply(pointer(1, 1, .right, clicks: 1))
        let edge = posted()
        XCTAssertEqual(edge.map(\.type), [.mouseMoved, .rightMouseDown])
        XCTAssertEqual(edge[1].location, CGPoint(x: 1099, y: 499))
        injector.releaseAll()
        XCTAssertEqual(posted().map(\.type), [.rightMouseUp])
        XCTAssertFalse(injector.holds)
    }

    func testReplayedKeysCarryTheViewersModifiers() {
        let (injector, posted) = injector()
        injector.apply(.key(usage: KeyMap.shift, down: true))
        injector.apply(.key(usage: 0x04, down: true))
        injector.apply(.key(usage: 0x04, down: true))
        injector.apply(.key(usage: 0x04, down: false))
        let events = posted()
        XCTAssertEqual(events.map(\.type), [.flagsChanged, .keyDown, .keyUp])
        XCTAssertEqual(events[0].getIntegerValueField(.keyboardEventKeycode), 0x38)
        XCTAssertEqual(events[1].getIntegerValueField(.keyboardEventKeycode), 0x00)
        XCTAssertTrue(events[1].flags.contains(.maskShift))
        XCTAssertFalse(events[1].flags.contains(.maskCommand))
        // A click while Shift is down is a Shift-click.
        injector.apply(pointer(0.5, 0.5, .left, clicks: 1))
        XCTAssertTrue(posted().allSatisfy { $0.flags.contains(.maskShift) })
        injector.releaseAll()
        let released = posted()
        XCTAssertEqual(released.map(\.type), [.flagsChanged, .leftMouseUp])
        XCTAssertFalse(released[1].flags.contains(.maskShift))
    }

    func testReplayedTextIsItsCharactersAndScrollKeepsWholePoints() {
        let (injector, posted) = injector()
        injector.apply(.text("é\n"))
        let events = posted()
        XCTAssertEqual(events.map(\.type), [.keyDown, .keyUp, .keyDown, .keyUp])
        var length = 0
        var units = [UniChar](repeating: 0, count: 4)
        events[0].keyboardGetUnicodeString(maxStringLength: 4, actualStringLength: &length, unicodeString: &units)
        XCTAssertEqual(String(utf16CodeUnits: units, count: length), "é")
        XCTAssertEqual(events[2].getIntegerValueField(.keyboardEventKeycode), 0x24)

        // Three pixels of the stream are 1.5 points. One point scrolls now, the half waits for the next event.
        injector.apply(.scroll(x: 0.5, y: 0.5, dx: 0, dy: 3))
        let first = posted()
        XCTAssertEqual(first.map(\.type), [.mouseMoved, .scrollWheel])
        XCTAssertEqual(first[1].getIntegerValueField(.scrollWheelEventPointDeltaAxis1), 1)
        injector.apply(.scroll(x: 0.5, y: 0.5, dx: 0, dy: 1))
        XCTAssertEqual(posted().map { $0.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) }, [1])
        injector.apply(.scroll(x: 0.5, y: 0.5, dx: 0, dy: 1))
        XCTAssertEqual(posted().count, 0)
    }
}
