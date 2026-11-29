import Foundation
import PixelStream
import PixelStreamHost

/// A pointer that only the session knows. It lets a viewer run its whole pointer path against a source that replays nothing.
struct VirtualPointer {
    var x: Float = 0.5, y: Float = 0.5
    mutating func apply(_ event: InputEvent) {
        if case .pointer(let newX, let newY, _, _) = event { x = newX; y = newY }
    }
}

/// Plays one lab workload in a loop, in real time. The whole live path runs without touching the real desktop.
public final class SimulatedSource: LiveSource {
    let desktop = StandardDesktop()
    let workload: Workload
    var index = 0
    public var width: Int { desktop.scene.width }
    public var height: Int { desktop.scene.height }

    private var virtual = VirtualPointer()
    private let arrow = CursorReader.arrow
    public var pointer: (x: Float, y: Float) { (virtual.x, virtual.y) }
    public let pointScale = 2.0
    public let holdsInput = false

    public init(workload: Workload) { self.workload = workload }

    public func cursorShape() -> CursorShape? { arrow }
    public func releaseInput() {}

    public func next() -> (frame: PixelFrame, hints: FrameHints)? {
        // One second of rest between two passes.
        let position = index % (workload.frames + 60)
        index += 1
        guard position < workload.frames else { return nil }
        let hints = workload.step(position, desktop)
        return (desktop.scene.render(), hints)
    }

    public func input(_ event: InputEvent) { virtual.apply(event) }
}
