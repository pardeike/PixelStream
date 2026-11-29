import Foundation

/// Turns touches and a physical mouse into pointer events. It owns the viewer's pointer and its viewport, so that both react
/// in the same call as the finger, before the host knows.
///
/// Direct mode: the finger acts where it touches. A tap clicks there, a held finger drags from there, one moving finger
/// scrolls the content under it, and two fingers move and zoom the viewer's own view.
/// Trackpad mode: the view is a trackpad. One finger moves the pointer, a tap clicks at the pointer, a held finger or a tap
/// followed by a moving finger drags, two fingers scroll, and a pinch zooms the view. The view follows the pointer.
/// In both modes a tap with two fingers is a secondary click. A physical mouse moves the same pointer in either mode.
public struct PointerModel {
    /// What a touch means: it acts where it is, or it moves a pointer.
    public enum Mode: String, CaseIterable { case direct, trackpad }

    /// What one call produced: events for the host and feedback for the person.
    public struct Output: Equatable {
        public var events = [InputEvent]()
        /// A resting finger now holds the button. The viewer gives haptic feedback.
        public var held = false
        public init() {}
    }

    /// A finger that rests this long holds the primary button. A shorter touch that stays in place is a tap.
    public static let holdTime = 0.35
    /// The next tap within this time and distance continues a multiple click.
    public static let doubleTapTime = 0.35
    public static let doubleTapDistance = 40.0
    /// Travel in points that makes a touch a movement.
    public static let slop = 8.0

    public var mode = Mode.trackpad
    public var viewport: Viewport
    /// Stream pixels per point of the host's display. It scales a physical mouse.
    public var hostScale = 2.0
    /// The pointer's place in the stream, from 0 to 1. The viewer draws its cursor here.
    public private(set) var x = 0.5
    public private(set) var y = 0.5
    public private(set) var buttons: PointerButtons = []
    /// When `timePassed` must run because a resting finger becomes a hold.
    public private(set) var deadline: Double?

    private enum Phase { case idle, pending, moving, dragging, two, ignore }
    private enum TwoFingers { case undecided, scroll, zoom }
    private struct Touch { var x: Double, y: Double, startX: Double, startY: Double }
    private struct Pair { var x: Double, y: Double, distance: Double }
    private struct Tap { var time: Double, viewX: Double, viewY: Double, x: Double, y: Double, clicks: UInt8 }

    private var phase = Phase.idle
    private var touches = [Int: Touch]()
    private var order = [Int]()
    private var startTime = 0.0
    private var lastTime = 0.0
    private var clicks: UInt8 = 1
    private var lastTap: Tap?
    private var continuesTap = false
    private var twoFingers = TwoFingers.undecided
    private var pairStart = Pair(x: 0, y: 0, distance: 1)
    private var pairLast = Pair(x: 0, y: 0, distance: 1)
    private var secondaryTap = false
    private var lastMouseDown: Tap?

    public init(viewport: Viewport) { self.viewport = viewport }

    // MARK: Touch

    /// A finger came down. Places are in view points, times in seconds on one clock.
    public mutating func touchBegan(_ id: Int, x touchX: Double, y touchY: Double, time: Double) -> Output {
        let out = timePassed(time)
        touches[id] = Touch(x: touchX, y: touchY, startX: touchX, startY: touchY)
        order.append(id)
        switch order.count {
        case 1:
            phase = .pending
            startTime = time
            lastTime = time
            secondaryTap = false
            continuesTap = lastTap.map { time - $0.time <= Self.doubleTapTime && hypot(touchX - $0.viewX, touchY - $0.viewY) <= Self.doubleTapDistance } ?? false
            deadline = time + Self.holdTime
        case 2 where phase == .pending || phase == .moving:
            secondaryTap = phase == .pending
            phase = .two
            twoFingers = .undecided
            deadline = nil
            pairStart = pair
            pairLast = pairStart
        default:
            // A further finger beside a drag is ignored. Elsewhere it ends the gesture.
            if phase != .dragging {
                phase = .ignore
                secondaryTap = false
                deadline = nil
            }
        }
        return out
    }

    /// A finger moved.
    public mutating func touchMoved(_ id: Int, x touchX: Double, y touchY: Double, time: Double) -> Output {
        var out = timePassed(time)
        guard var touch = touches[id] else { return out }
        let dx = touchX - touch.x, dy = touchY - touch.y
        touch.x = touchX
        touch.y = touchY
        touches[id] = touch
        switch phase {
        case .pending:
            guard hypot(touchX - touch.startX, touchY - touch.startY) > Self.slop else { break }
            deadline = nil
            lastTime = time
            if mode == .trackpad, continuesTap, let lastTap {
                // A tap, then a finger that moves: a drag that starts with a double click, which selects by words.
                press(min(3, lastTap.clicks + 1), &out)
                phase = .dragging
            } else {
                // In direct mode the content under the finger's first place scrolls.
                if mode == .direct { placeAtView(touch.startX, touch.startY) }
                phase = .moving
            }
        case .moving:
            if mode == .trackpad {
                movePointer(dx, dy, seconds: time - lastTime)
                out.events.append(pointerEvent)
            } else {
                out.events.append(.scroll(x: Float(x), y: Float(y), dx: Float(dx / viewport.scale), dy: Float(dy / viewport.scale)))
            }
            lastTime = time
        case .dragging:
            guard id == order.first else { break }
            if mode == .trackpad { movePointer(dx, dy, seconds: time - lastTime) } else { placeAtView(touchX, touchY) }
            lastTime = time
            out.events.append(pointerEvent)
        case .two:
            pairMoved(&out)
        case .idle, .ignore:
            break
        }
        return out
    }

    /// A finger lifted. A cancelled touch clicks nothing.
    public mutating func touchEnded(_ id: Int, time: Double, cancelled: Bool = false) -> Output {
        var out = timePassed(time)
        guard let touch = touches.removeValue(forKey: id) else { return out }
        let wasFirst = order.first == id
        order.removeAll { $0 == id }
        switch phase {
        case .pending:
            deadline = nil
            if !cancelled {
                let count = continuesTap ? min(3, (lastTap?.clicks ?? 0) + 1) : 1
                if mode == .direct { placeDirect(touch) }
                press(count, &out)
                release(&out)
                lastTap = Tap(time: time, viewX: touch.startX, viewY: touch.startY, x: x, y: y, clicks: count)
            }
        case .dragging:
            guard wasFirst else { break }
            release(&out)
            lastTap = nil
            phase = .ignore
        case .two:
            if twoFingers != .undecided || cancelled || time - startTime > Self.holdTime { secondaryTap = false }
            phase = .ignore
        case .moving:
            lastTap = nil
            phase = .ignore
        case .idle, .ignore:
            break
        }
        if order.isEmpty {
            if secondaryTap, !cancelled, time - startTime <= Self.holdTime {
                if mode == .direct { placeAtView(pairStart.x, pairStart.y) }
                buttons = [.right]
                clicks = 1
                out.events.append(pointerEvent)
                release(&out)
            }
            secondaryTap = false
            phase = .idle
        }
        return out
    }

    /// Call at `deadline`. Every touch call runs it too, so a late timer loses nothing.
    public mutating func timePassed(_ time: Double) -> Output {
        var out = Output()
        guard let due = deadline, time >= due, phase == .pending else { return out }
        deadline = nil
        if mode == .direct, let first = order.first, let touch = touches[first] { placeDirect(touch) }
        press(continuesTap ? min(3, (lastTap?.clicks ?? 0) + 1) : 1, &out)
        out.held = true
        phase = .dragging
        lastTime = time
        return out
    }

    // MARK: Physical mouse

    /// A movement in the mouse's own counts, right and down positive. One count is one point of the host's display at low speed.
    public mutating func mouseMoved(dx: Double, dy: Double) -> Output {
        var out = Output()
        let gain = min(3, 0.9 + hypot(dx, dy) / 12) * hostScale
        place(x + dx * gain / viewport.streamWidth, y + dy * gain / viewport.streamHeight)
        viewport.keepVisible(x, y)
        out.events.append(pointerEvent)
        return out
    }

    /// A button of a physical mouse changed. It clicks at the pointer.
    public mutating func mouseButton(_ button: PointerButtons, down: Bool, time: Double) -> Output {
        var out = Output()
        if down {
            let near = lastMouseDown.map { time - $0.time <= 0.4 && hypot(($0.x - x) * viewport.streamWidth, ($0.y - y) * viewport.streamHeight) <= 4 * hostScale } ?? false
            clicks = button == .left && near ? min(3, (lastMouseDown?.clicks ?? 0) + 1) : 1
            lastMouseDown = button == .left ? Tap(time: time, viewX: 0, viewY: 0, x: x, y: y, clicks: clicks) : nil
            buttons.insert(button)
        } else {
            buttons.remove(button)
        }
        out.events.append(pointerEvent)
        return out
    }

    /// A scroll in points of the host's display. Positive values move the content right and down.
    public func mouseScrolled(dx: Double, dy: Double) -> Output {
        var out = Output()
        out.events.append(.scroll(x: Float(x), y: Float(y), dx: Float(dx * hostScale), dy: Float(dy * hostScale)))
        return out
    }

    // MARK: Host

    /// The host's own reading of the pointer. Call it only with a reading that includes every event sent so far.
    /// A finger or a button that is down keeps the viewer's position.
    public mutating func adopt(x hostX: Double, y hostY: Double) -> Bool {
        guard phase == .idle, buttons.isEmpty, hostX != x || hostY != y else { return false }
        place(hostX, hostY)
        return true
    }

    /// Lets go of every button, for a viewer that leaves the foreground.
    public mutating func releaseButtons() -> Output {
        var out = Output()
        release(&out)
        deadline = nil
        secondaryTap = false
        phase = order.isEmpty ? .idle : .ignore
        return out
    }

    // MARK: Internals

    private var pointerEvent: InputEvent { .pointer(x: Float(x), y: Float(y), buttons: buttons, clicks: clicks) }

    private var pair: Pair {
        guard order.count >= 2, let a = touches[order[0]], let b = touches[order[1]] else { return pairLast }
        return Pair(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2, distance: max(1, hypot(a.x - b.x, a.y - b.y)))
    }

    private mutating func place(_ newX: Double, _ newY: Double) {
        x = min(1, max(0, newX))
        y = min(1, max(0, newY))
    }

    private mutating func placeAtView(_ viewX: Double, _ viewY: Double) {
        let position = viewport.stream(fromView: viewX, viewY)
        place(position.x, position.y)
    }

    /// The pointer goes to the finger only when the touch acts on the Mac. A gesture on the view leaves it alone.
    /// The second tap of a double click lands on the pixel of the first one.
    private mutating func placeDirect(_ touch: Touch) {
        if continuesTap, let lastTap { place(lastTap.x, lastTap.y) } else { placeAtView(touch.startX, touch.startY) }
    }

    private mutating func press(_ count: UInt8, _ out: inout Output) {
        buttons = [.left]
        clicks = count
        out.events.append(pointerEvent)
    }

    private mutating func release(_ out: inout Output) {
        guard !buttons.isEmpty else { return }
        buttons = []
        out.events.append(pointerEvent)
    }

    /// The pointer moves on the viewer's screen like the finger, faster for a fast finger. A zoomed view therefore gives finer control.
    private mutating func movePointer(_ dx: Double, _ dy: Double, seconds: Double) {
        let speed = hypot(dx, dy) / max(seconds, 0.004)
        let gain = 1.35 * min(2.4, 1 + speed * 0.016 / 18)
        place(x + dx * gain / (viewport.scale * viewport.streamWidth), y + dy * gain / (viewport.scale * viewport.streamHeight))
        viewport.keepVisible(x, y)
    }

    private mutating func pairMoved(_ out: inout Output) {
        let now = pair
        if twoFingers == .undecided {
            let travel = hypot(now.x - pairStart.x, now.y - pairStart.y), spread = abs(now.distance - pairStart.distance)
            if mode == .direct {
                guard travel > Self.slop || spread > Self.slop else { return }
                twoFingers = .zoom
            } else if spread > 2 * Self.slop, spread > travel {
                twoFingers = .zoom
            } else if travel > Self.slop {
                twoFingers = .scroll
            } else {
                return
            }
            secondaryTap = false
            pairLast = now
            return
        }
        if twoFingers == .scroll {
            out.events.append(.scroll(x: Float(x), y: Float(y), dx: Float((now.x - pairLast.x) / viewport.scale), dy: Float((now.y - pairLast.y) / viewport.scale)))
        } else {
            viewport.transform(from: (pairLast.x, pairLast.y), to: (now.x, now.y), factor: now.distance / pairLast.distance)
        }
        pairLast = now
    }
}
