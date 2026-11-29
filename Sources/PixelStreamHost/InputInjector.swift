#if os(macOS)
import AppKit
import CoreGraphics
import PixelStream

/// Replays input events on one display of this Mac, as if mouse and keyboard were connected to it.
public final class InputInjector {
    /// Marks every event of an injector, so that an event tap can tell them from the user's own.
    public static let marker: Int64 = 0x5049_5853
    /// Where the events go. The default is the system's input stream.
    public var post: (CGEvent) -> Void = { $0.post(tap: .cghidEventTap) }

    private let bounds: CGRect
    /// Stream pixels per point of the display.
    private let scale: Double
    private let queue: DispatchQueue
    private var buttons: PointerButtons = []
    private var keys = Set<UInt16>()
    private var last: CGPoint?
    private var scrollRest = CGPoint.zero
    private var repeating: (usage: UInt16, timer: DispatchSourceTimer)?

    private static let modifiers: [UInt16: CGEventFlags] = [0xE0: .maskControl, 0xE1: .maskShift, 0xE2: .maskAlternate, 0xE3: .maskCommand,
                                                            0xE4: .maskControl, 0xE5: .maskShift, 0xE6: .maskAlternate, 0xE7: .maskCommand]

    /// - Parameter queue: The queue that calls `apply`. Key repeat runs on it.
    public init(bounds: CGRect, scale: Double, queue: DispatchQueue) {
        self.bounds = bounds
        self.scale = scale
        self.queue = queue
    }

    /// True while a button or a key is down.
    public var holds: Bool { !buttons.isEmpty || !keys.isEmpty }

    private var flags: CGEventFlags { keys.reduce(into: CGEventFlags()) { if let flag = Self.modifiers[$1] { $0.insert(flag) } } }

    /// Replays one event. The process needs the Accessibility permission.
    public func apply(_ event: InputEvent) {
        switch event {
        case .pointer(let x, let y, let now, let clicks):
            let point = place(x, y)
            let pressed = now.subtracting(buttons), released = buttons.subtracting(now)
            // The pointer first arrives at the new place in the old button state. What lies under a press has then seen the pointer.
            if point != last { move(to: point) }
            last = point
            for (button, up, _) in Self.kinds where released.contains(button) { mouse(up, button, at: point, clicks: clicks) }
            for (button, _, down) in Self.kinds where pressed.contains(button) { mouse(down, button, at: point, clicks: clicks) }
            buttons = now
        case .scroll(let x, let y, let dx, let dy):
            let point = place(x, y)
            if point != last {
                move(to: point)
                last = point
            }
            // Whole points only: a scroll by whole pixels stays an exact copy in the stream.
            scrollRest.x += CGFloat(dx) / scale
            scrollRest.y += CGFloat(dy) / scale
            let wholeX = scrollRest.x.rounded(.towardZero), wholeY = scrollRest.y.rounded(.towardZero)
            guard wholeX != 0 || wholeY != 0 else { return }
            scrollRest.x -= wholeX
            scrollRest.y -= wholeY
            guard let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: Int32(wholeY), wheel2: Int32(wholeX), wheel3: 0) else { return }
            wheel.flags = flags
            send(wheel)
        case .key(let usage, let down):
            guard down != keys.contains(usage) else { return }
            if down { keys.insert(usage) } else { keys.remove(usage) }
            key(usage, down: down, repeated: false)
            stopRepeat()
            // The system repeats only keys of real keyboards. This repeats the newest held key at the user's own rate.
            if down, Self.modifiers[usage] == nil {
                let timer = DispatchSource.makeTimerSource(queue: queue)
                timer.schedule(deadline: .now() + NSEvent.keyRepeatDelay, repeating: max(0.015, NSEvent.keyRepeatInterval))
                timer.setEventHandler { [weak self] in self?.key(usage, down: true, repeated: true) }
                timer.resume()
                repeating = (usage, timer)
            }
        case .text(let text):
            for character in text {
                if character == "\n" || character == "\r\n" { tap(KeyMap.returnKey); continue }
                if character == "\t" { tap(KeyMap.tab); continue }
                let units = Array(String(character).utf16)
                for down in [true, false] {
                    guard let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down) else { continue }
                    event.flags = []
                    event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                    send(event)
                }
            }
        case .holding:
            break
        }
    }

    /// Lets go of every button and key. The host calls it when the viewer left or fell silent.
    public func releaseAll() {
        stopRepeat()
        for usage in keys.sorted() {
            keys.remove(usage)
            key(usage, down: false, repeated: false)
        }
        if !buttons.isEmpty, let last {
            for (button, up, _) in Self.kinds where buttons.contains(button) { mouse(up, button, at: last, clicks: 1) }
        }
        buttons = []
    }

    private static let kinds: [(PointerButtons, CGEventType, CGEventType)] = [(.left, .leftMouseUp, .leftMouseDown), (.right, .rightMouseUp, .rightMouseDown),
                                                                              (.middle, .otherMouseUp, .otherMouseDown)]

    private func place(_ x: Float, _ y: Float) -> CGPoint {
        // The last point of the display, not the first of its neighbour.
        CGPoint(x: bounds.minX + min(CGFloat(x) * bounds.width, bounds.width - 1), y: bounds.minY + min(CGFloat(y) * bounds.height, bounds.height - 1))
    }

    private func move(to point: CGPoint) {
        let type: CGEventType = buttons.contains(.left) ? .leftMouseDragged : buttons.contains(.right) ? .rightMouseDragged : buttons.contains(.middle) ? .otherMouseDragged : .mouseMoved
        let button: PointerButtons = buttons.contains(.left) ? .left : buttons.contains(.right) ? .right : buttons.contains(.middle) ? .middle : .left
        mouse(type, button, at: point, clicks: 1)
    }

    private func mouse(_ type: CGEventType, _ button: PointerButtons, at point: CGPoint, clicks: UInt8) {
        let name: CGMouseButton = button == .right ? .right : button == .middle ? .center : .left
        guard let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: name) else { return }
        event.setIntegerValueField(.mouseEventClickState, value: Int64(max(1, clicks)))
        if let last {
            event.setIntegerValueField(.mouseEventDeltaX, value: Int64((point.x - last.x).rounded()))
            event.setIntegerValueField(.mouseEventDeltaY, value: Int64((point.y - last.y).rounded()))
        }
        event.flags = flags
        send(event)
    }

    private func key(_ usage: UInt16, down: Bool, repeated: Bool) {
        guard let code = KeyMap.macKeyCode(usage: usage), let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: down) else { return }
        if Self.modifiers[usage] != nil { event.type = .flagsChanged }
        if repeated { event.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
        // The event keeps what marks an arrow or a function key. The modifiers are the viewer's, not this Mac's own keyboard's.
        event.flags = event.flags.intersection([.maskNumericPad, .maskSecondaryFn]).union(flags)
        send(event)
    }

    private func tap(_ usage: UInt16) {
        key(usage, down: true, repeated: false)
        key(usage, down: false, repeated: false)
    }

    private func stopRepeat() {
        repeating?.timer.cancel()
        repeating = nil
    }

    private func send(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: Self.marker)
        post(event)
    }
}
#endif
