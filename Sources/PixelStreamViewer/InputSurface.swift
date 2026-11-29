#if os(iOS)
import GameController
import MetalKit
import PixelStream
import UIKit

/// The stream with the pointer on top. It turns touches, a physical mouse and both keyboards into input events.
///
/// The pointer and the view react inside the touch callback. The host hears about it afterwards.
/// A physical mouse and a physical keyboard work whenever they are connected. The on-screen keyboard opens on request.
public final class InputSurface: UIView, UIKeyInput {
    private let renderer: StreamRenderer
    private let client: LiveClient
    private let metal: MTKView
    private let cursorView = UIImageView()
    private var model = PointerModel(viewport: Viewport(viewWidth: 1, viewHeight: 1, streamWidth: 1, streamHeight: 1))
    private var shape: CursorShape?
    private var holdTimer: Timer?
    private var holdDeadline = 0.0
    private var aliveTimer: Timer?
    private var heldKeys = Set<UInt16>()
    /// Modifiers that a key event reported although their own key press never arrived, such as one held while the app opened.
    private var assumed = Set<UInt16>()
    private var keyboardOverlap: CGFloat = 0
    private var mouse: GCMouse?
    private let haptic = UIImpactFeedbackGenerator(style: .medium)
    private let noKeyboard = UIView()
    private lazy var keyRow = KeyRow(key: { [weak self] in self?.chord($0) }, hide: { [weak self] in self?.onSoftKeyboard?(false) })
    /// The key row's hide button asks to close the on-screen keyboard.
    public var onSoftKeyboard: ((Bool) -> Void)?

    /// What a touch means: it acts where it is, or it moves a pointer.
    public var mode: PointerModel.Mode {
        get { model.mode }
        set { if model.mode != newValue { model.mode = newValue } }
    }

    /// Shows the on-screen keyboard with its row of extra keys.
    public var softKeyboard = false {
        didSet { if softKeyboard != oldValue { reloadInputViews() } }
    }

    public init(renderer: StreamRenderer) {
        self.renderer = renderer
        let client = renderer.client
        self.client = client
        metal = MTKView(frame: .zero, device: renderer.device)
        super.init(frame: .zero)
        metal.colorPixelFormat = .bgra8Unorm
        metal.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        metal.isPaused = true
        metal.enableSetNeedsDisplay = true
        metal.delegate = renderer
        metal.isUserInteractionEnabled = false
        renderer.view = metal
        renderer.onConfigured = { [weak self] in self?.fit() }
        addSubview(metal)
        cursorView.isHidden = true
        addSubview(cursorView)
        isMultipleTouchEnabled = true
        // VoiceOver passes touches straight through, as the gestures here need. UI tests find the surface by this name.
        isAccessibilityElement = true
        accessibilityIdentifier = "stream"
        accessibilityLabel = "Mac screen"
        accessibilityTraits = .allowsDirectInteraction
        client.queue.async { [weak self] in
            client.onCursor = { state, shape in DispatchQueue.main.async { self?.cursor(state, shape) } }
        }
        let centre = NotificationCenter.default
        centre.addObserver(self, selector: #selector(keyboardMoved), name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        centre.addObserver(self, selector: #selector(letGo), name: UIApplication.willResignActiveNotification, object: nil)
        centre.addObserver(self, selector: #selector(bindMouse), name: .GCMouseDidConnect, object: nil)
        centre.addObserver(self, selector: #selector(bindMouse), name: .GCMouseDidDisconnect, object: nil)
        bindMouse()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    deinit {
        holdTimer?.invalidate()
        aliveTimer?.invalidate()
    }

    // MARK: Layout

    public override func layoutSubviews() {
        super.layoutSubviews()
        metal.frame = bounds
        fit()
    }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { becomeFirstResponder() }
    }

    /// The stream uses the part of the view that the keyboard leaves free.
    private func fit() {
        var viewport = model.viewport
        viewport.viewWidth = max(1, bounds.width)
        viewport.viewHeight = max(1, bounds.height - keyboardOverlap)
        viewport.streamWidth = renderer.streamSize.width
        viewport.streamHeight = renderer.streamSize.height
        viewport.settle()
        if softKeyboard, mode == .trackpad { viewport.keepVisible(model.x, model.y) }
        model.viewport = viewport
        refresh()
    }

    @objc private func keyboardMoved(_ note: Notification) {
        guard let frame = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue, let window else { return }
        let overlap = max(0, bounds.maxY - convert(frame, from: window.screen.coordinateSpace).minY)
        if overlap != keyboardOverlap {
            keyboardOverlap = overlap
            fit()
        }
    }

    private func run(_ output: PointerModel.Output) {
        for event in output.events { client.send(event) }
        if output.held { haptic.impactOccurred() }
        refresh()
    }

    private func refresh() {
        if renderer.viewport != model.viewport {
            renderer.viewport = model.viewport
            metal.setNeedsDisplay()
        }
        placeCursor()
        if let deadline = model.deadline {
            if holdTimer == nil || deadline != holdDeadline {
                holdTimer?.invalidate()
                holdDeadline = deadline
                holdTimer = Timer.scheduledTimer(withTimeInterval: max(0, deadline - ProcessInfo.processInfo.systemUptime) + 0.002, repeats: false) { [weak self] _ in
                    guard let self else { return }
                    self.holdTimer = nil
                    self.run(self.model.timePassed(ProcessInfo.processInfo.systemUptime))
                }
            }
        } else if holdTimer != nil {
            holdTimer?.invalidate()
            holdTimer = nil
        }
        // While a key or a button is down the host hears from the viewer three times a second. Silence makes it let go.
        let holds = !heldKeys.isEmpty || !model.buttons.isEmpty
        if holds, aliveTimer == nil {
            aliveTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in self?.client.send(.holding) }
        } else if !holds, aliveTimer != nil {
            aliveTimer?.invalidate()
            aliveTimer = nil
        }
    }

    // MARK: Pointer picture

    private func cursor(_ state: CursorState, _ fresh: CursorShape?) {
        model.hostScale = Double(state.scale)
        if let fresh, fresh.id != shape?.id {
            shape = fresh
            cursorView.image = Self.image(fresh)
        }
        // A reading that has not seen every event of this viewer is older than the viewer's own pointer.
        if state.appliedInputs == client.inputsSent { _ = model.adopt(x: Double(state.x), y: Double(state.y)) }
        placeCursor()
    }

    private static func image(_ shape: CursorShape) -> UIImage? {
        let data = shape.pixels.withUnsafeBytes { Data($0) }
        guard let provider = CGDataProvider(data: data as CFData),
              let image = CGImage(width: shape.width, height: shape.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: shape.width * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        return UIImage(cgImage: image)
    }

    /// The pointer keeps at least its size on the Mac in points, however small the stream is on the phone.
    private func placeCursor() {
        guard let shape else { return }
        let place = model.viewport.view(fromStream: model.x, model.y)
        let factor = CGFloat(max(1, model.hostScale * model.viewport.scale)) / CGFloat(shape.density)
        let frame = CGRect(x: place.x - CGFloat(shape.hotX) * factor, y: place.y - CGFloat(shape.hotY) * factor,
                           width: CGFloat(shape.width) * factor, height: CGFloat(shape.height) * factor)
        if cursorView.frame != frame { cursorView.frame = frame }
        if cursorView.isHidden { cursorView.isHidden = false }
    }

    // MARK: Touch

    public override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches { self.touch(.began, id: touch.hash, at: touch.location(in: self), time: touch.timestamp) }
    }

    public override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches { self.touch(.moved, id: touch.hash, at: touch.location(in: self), time: touch.timestamp) }
    }

    public override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches { self.touch(.ended, id: touch.hash, at: touch.location(in: self), time: touch.timestamp) }
    }

    public override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches { self.touch(.cancelled, id: touch.hash, at: touch.location(in: self), time: touch.timestamp) }
    }

    /// What a finger did.
    public enum TouchStep { case began, moved, ended, cancelled }

    /// One step of one finger, as the touch screen reports it. The touch callbacks end here.
    /// A test that runs inside the app calls it too: such a test needs no UI automation session on the phone.
    /// - Parameters:
    ///   - id: The same number for every step of one finger.
    ///   - point: The finger's place in this view.
    ///   - time: Seconds on the clock of `ProcessInfo.systemUptime`.
    public func touch(_ step: TouchStep, id: Int, at point: CGPoint, time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        switch step {
        case .began: run(model.touchBegan(id, x: point.x, y: point.y, time: time))
        case .moved: run(model.touchMoved(id, x: point.x, y: point.y, time: time))
        case .ended: run(model.touchEnded(id, time: time))
        case .cancelled: run(model.touchEnded(id, time: time, cancelled: true))
        }
    }

    // MARK: Physical mouse

    /// A mouse that iOS shows no pointer for reports here. With AssistiveTouch its pointer acts as a finger instead.
    @objc private func bindMouse() {
        mouse?.mouseInput?.mouseMovedHandler = nil
        mouse = GCMouse.mice().first
        guard let mouse, let input = mouse.mouseInput else { return }
        mouse.handlerQueue = .main
        input.mouseMovedHandler = { [weak self] _, dx, dy in
            guard let self, self.mouseActive else { return }
            self.run(self.model.mouseMoved(dx: Double(dx), dy: -Double(dy)))
        }
        let buttons: [(GCControllerButtonInput?, PointerButtons)] = [(input.leftButton, .left), (input.rightButton, .right), (input.middleButton, .middle)]
        for (button, name) in buttons {
            button?.pressedChangedHandler = { [weak self] _, _, pressed in
                guard let self, self.mouseActive || !pressed else { return }
                self.run(self.model.mouseButton(name, down: pressed, time: ProcessInfo.processInfo.systemUptime))
            }
        }
        // One step of a wheel becomes ten points on the Mac. Up moves the content down, as a wheel does.
        input.scroll.valueChangedHandler = { [weak self] _, x, y in
            guard let self, self.mouseActive else { return }
            self.run(self.model.mouseScrolled(dx: Double(x) * 10, dy: Double(y) * 10))
        }
    }

    private var mouseActive: Bool { window != nil && UIApplication.shared.applicationState == .active && !UIAccessibility.isAssistiveTouchRunning }

    // MARK: Keyboards

    public override var canBecomeFirstResponder: Bool { true }
    /// An empty input view keeps the on-screen keyboard away while this view takes the keys of a physical keyboard.
    public override var inputView: UIView? { softKeyboard ? nil : noKeyboard }
    public override var inputAccessoryView: UIView? { softKeyboard ? keyRow : nil }

    public var autocorrectionType = UITextAutocorrectionType.no
    public var autocapitalizationType = UITextAutocapitalizationType.none
    public var spellCheckingType = UITextSpellCheckingType.no
    public var smartQuotesType = UITextSmartQuotesType.no
    public var smartDashesType = UITextSmartDashesType.no
    public var smartInsertDeleteType = UITextSmartInsertDeleteType.no
    public var keyboardAppearance = UIKeyboardAppearance.dark
    public var hasText: Bool { true }

    /// The on-screen keyboard sends characters. With a modifier of the key row armed, a character becomes that key's shortcut.
    public func insertText(_ text: String) {
        if !keyRow.armed.isEmpty, text.count == 1, let character = text.first, let usage = KeyMap.usage(for: character) {
            chord(usage, shift: character.isUppercase)
        } else {
            keyRow.disarm()
            client.send(.text(text))
        }
    }

    public func deleteBackward() { chord(KeyMap.backspace) }

    private func chord(_ usage: UInt16, shift: Bool = false) {
        var modifiers = keyRow.armed
        if shift { modifiers.insert(KeyMap.shift) }
        for modifier in modifiers.sorted() { client.send(.key(usage: modifier, down: true)) }
        client.send(.key(usage: usage, down: true))
        client.send(.key(usage: usage, down: false))
        for modifier in modifiers.sorted().reversed() { client.send(.key(usage: modifier, down: false)) }
        keyRow.disarm()
    }

    /// A physical keyboard sends its keys. The Mac's layout gives them their characters, as if the keyboard were connected there.
    public override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) { keys(presses, down: true) { super.pressesBegan($0, with: event) } }
    public override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) { keys(presses, down: false) { super.pressesEnded($0, with: event) } }
    public override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) { keys(presses, down: false) { super.pressesCancelled($0, with: event) } }

    private func keys(_ presses: Set<UIPress>, down: Bool, rest: (Set<UIPress>) -> Void) {
        var other = Set<UIPress>()
        for press in presses {
            if let key = press.key { self.key(usage: UInt16(key.keyCode.rawValue), down: down, modifiers: key.modifierFlags) } else { other.insert(press) }
        }
        // A key that UIKit also gets would arrive a second time as text.
        if !other.isEmpty { rest(other) }
    }

    /// One key of a physical keyboard, as UIKit reports it. The press callbacks end here, and a test inside the app calls it too.
    /// - Parameters:
    ///   - usage: The key's USB HID usage.
    ///   - modifiers: The modifiers that the key event reports as held.
    public func key(usage: UInt16, down: Bool, modifiers: UIKeyModifierFlags = []) {
        let isModifier = (0xE0...0xE7).contains(usage)
        guard down != heldKeys.contains(usage) else { return }
        if down, !isModifier { assume(modifiers) }
        if down { heldKeys.insert(usage) } else { heldKeys.remove(usage) }
        client.send(.key(usage: usage, down: down))
        // The chord is over: assumed modifiers do not outlive the key they came with.
        if !down, !isModifier, heldKeys.subtracting(assumed).allSatisfy({ (0xE0...0xE7).contains($0) }) { assume([]) }
        refresh()
    }

    private func assume(_ flags: UIKeyModifierFlags) {
        let modifiers: [(UIKeyModifierFlags, UInt16)] = [(.control, KeyMap.control), (.shift, KeyMap.shift), (.alternate, KeyMap.option), (.command, KeyMap.command)]
        for (flag, usage) in modifiers {
            if flags.contains(flag), !heldKeys.contains(usage), !heldKeys.contains(usage + 4) {
                heldKeys.insert(usage)
                assumed.insert(usage)
                client.send(.key(usage: usage, down: true))
            } else if !flags.contains(flag), assumed.contains(usage) {
                assumed.remove(usage)
                heldKeys.remove(usage)
                client.send(.key(usage: usage, down: false))
            }
        }
    }

    /// The app leaves the foreground: nothing stays down on the Mac.
    @objc private func letGo() {
        for usage in heldKeys.sorted() { client.send(.key(usage: usage, down: false)) }
        heldKeys.removeAll()
        assumed.removeAll()
        run(model.releaseButtons())
    }
}
#endif
