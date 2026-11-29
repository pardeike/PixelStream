import XCTest

/// Drives the receiver app on a physical iPhone through the touch screen. `Scripts/test-input.sh --ui` starts the host and checks
/// its input log: the events of each test below must appear there. The tests run in the order of their names.
/// iOS can ask for the phone's passcode before it lets a UI test start. `ReceiverApp/Tests` holds the same gestures without that need.
final class InputUITests: XCTestCase {
    private var app: XCUIApplication!

    private func launch(mode: String, keyboard: Bool = false) {
        let environment = ProcessInfo.processInfo.environment
        // The app's identifier is this bundle's without its last part.
        let bundle = (Bundle(for: InputUITests.self).bundleIdentifier ?? "").replacingOccurrences(of: ".uitests", with: "")
        app = XCUIApplication(bundleIdentifier: bundle)
        app.launchArguments = ["-host", environment["PIXELSTREAM_HOST"] ?? "", "-port", "7447", "-key", environment["PIXELSTREAM_KEY"] ?? "", "-udp", "YES", "-autoconnect",
                               "-pointerMode", mode]
        if keyboard { app.launchArguments.append("-keyboard") }
        app.launch()
        let telemetry = app.staticTexts["telemetry"]
        if !telemetry.waitForExistence(timeout: 6) {
            // A new installation asks once if the app may use the local network.
            let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["Allow"]
            if allow.waitForExistence(timeout: 2) { allow.tap() }
        }
        XCTAssertTrue(telemetry.waitForExistence(timeout: 20), "The stream did not start.")
        // The first cursor state and the first frames are in after a moment.
        Thread.sleep(forTimeInterval: 2)
    }

    /// A place in the stream. The simulated desktop is 2560×1600 and fits the width of the portrait window.
    private func stream(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
        let window = app.windows.firstMatch
        let size = window.frame.size
        let height = size.width * 1600 / 2560
        return window.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x * size.width, dy: (size.height - height) / 2 + y * height))
    }

    private func pause() { Thread.sleep(forTimeInterval: 1) }

    func test1DirectTap() {
        launch(mode: "direct")
        stream(0.25, 0.25).tap()
        pause()
    }

    func test2DirectDoubleTap() {
        launch(mode: "direct")
        stream(0.75, 0.25).doubleTap()
        pause()
    }

    func test3DirectHeldFingerDrags() {
        launch(mode: "direct")
        stream(0.25, 0.5).press(forDuration: 0.8, thenDragTo: stream(0.75, 0.5))
        pause()
    }

    func test4DirectMovingFingerScrolls() {
        launch(mode: "direct")
        stream(0.5, 0.3).press(forDuration: 0.05, thenDragTo: stream(0.5, 0.8), withVelocity: .fast, thenHoldForDuration: 0.1)
        pause()
    }

    func test5DirectTwoFingers() {
        launch(mode: "direct")
        let surface = app.descendants(matching: .any)["stream"]
        surface.twoFingerTap()
        pause()
        surface.pinch(withScale: 2, velocity: 2)
        pause()
        // With the view zoomed about its centre, this place shows a point nearer to the stream's centre than 0.25.
        stream(0.25, 0.5).tap()
        pause()
    }

    func test6Trackpad() {
        launch(mode: "trackpad")
        let window = app.windows.firstMatch
        // The whole view is the trackpad, also outside the stream.
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.85)).press(forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.85)),
                                                                                    withVelocity: .slow, thenHoldForDuration: 0.1)
        pause()
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9)).tap()
        pause()
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.85)).press(forDuration: 0.8, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.85)))
        pause()
    }

    func test7OnScreenKeyboard() {
        launch(mode: "direct", keyboard: true)
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "The on-screen keyboard did not open.")
        app.keys["a"].tap()
        app.keys["b"].tap()
        pause()
        app.buttons["Escape"].tap()
        pause()
        app.buttons["Command"].tap()
        app.keys["c"].tap()
        pause()
        app.keys["delete"].tap()
        pause()
        app.buttons["Hide keyboard"].firstMatch.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5), "The on-screen keyboard did not close.")
    }

    func test8PhysicalKeys() {
        launch(mode: "direct")
        app.typeKey("a", modifierFlags: [])
        pause()
        app.typeKey("c", modifierFlags: .command)
        pause()
        app.typeKey(.leftArrow, modifierFlags: .shift)
        pause()
    }
}
