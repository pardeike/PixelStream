#if os(iOS)
import PixelStream
import SwiftUI

/// The stream and its input for SwiftUI.
public struct StreamView: UIViewRepresentable {
    let renderer: StreamRenderer
    let mode: PointerModel.Mode
    @Binding var keyboard: Bool

    /// - Parameters:
    ///   - mode: What a touch means: it acts where it is, or it moves a pointer.
    ///   - keyboard: True shows the on-screen keyboard. Its hide button sets it to false.
    public init(renderer: StreamRenderer, mode: PointerModel.Mode, keyboard: Binding<Bool>) {
        self.renderer = renderer
        self.mode = mode
        _keyboard = keyboard
    }

    public func makeUIView(context: Context) -> InputSurface {
        let surface = InputSurface(renderer: renderer)
        surface.onSoftKeyboard = { keyboard = $0 }
        return surface
    }

    public func updateUIView(_ surface: InputSurface, context: Context) {
        surface.mode = mode
        surface.softKeyboard = keyboard
    }
}
#endif
