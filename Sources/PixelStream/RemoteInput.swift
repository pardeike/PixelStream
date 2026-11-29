import Foundation

/// The buttons of the pointer that are down.
public struct PointerButtons: OptionSet, Hashable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static let left = PointerButtons(rawValue: 1)
    public static let right = PointerButtons(rawValue: 2)
    public static let middle = PointerButtons(rawValue: 4)
}

/// What the viewer's pointing device and keyboard do, in the form the host replays.
///
/// Touch, a trackpad surface and a physical mouse all become the same events. The mode exists only on the viewer.
public enum InputEvent: Equatable {
    /// The pointer's state: its place in the stream from 0 to 1, the buttons that are down and the click count of a press.
    case pointer(x: Float, y: Float, buttons: PointerButtons, clicks: UInt8)
    /// A scroll at a place by stream pixels. Positive values move the content right and down.
    case scroll(x: Float, y: Float, dx: Float, dy: Float)
    /// A key of a physical keyboard by its USB HID usage. The host's keyboard layout gives it its character.
    case key(usage: UInt16, down: Bool)
    /// Text from an on-screen keyboard. It arrives as these characters whatever the host's layout is.
    case text(String)
    /// The viewer still holds a button or a key. It repeats this while it does. A host that hears nothing for a while releases everything,
    /// so that a viewer that vanished leaves no key repeating and no button down.
    case holding

    public var encoded: [UInt8] {
        var writer = LiveWriter()
        switch self {
        case .pointer(let x, let y, let buttons, let clicks):
            writer.u8(0); writer.f32(x); writer.f32(y); writer.u8(buttons.rawValue); writer.u8(clicks)
        case .scroll(let x, let y, let dx, let dy):
            writer.u8(1); writer.f32(x); writer.f32(y); writer.f32(dx); writer.f32(dy)
        case .key(let usage, let down):
            writer.u8(2); writer.u16(Int(usage)); writer.u8(down ? 1 : 0)
        case .text(let text):
            writer.u8(3); writer.bytes.append(contentsOf: Array(text.utf8))
        case .holding:
            writer.u8(4)
        }
        return writer.bytes
    }

    /// The event from its bytes on the wire, or nil.
    public init?(encoded bytes: [UInt8]) {
        var reader = LiveReader(bytes)
        switch reader.u8() {
        case 0 where bytes.count == 11:
            self = .pointer(x: reader.f32(), y: reader.f32(), buttons: PointerButtons(rawValue: reader.u8()), clicks: reader.u8())
        case 1 where bytes.count == 17:
            self = .scroll(x: reader.f32(), y: reader.f32(), dx: reader.f32(), dy: reader.f32())
        case 2 where bytes.count == 4:
            self = .key(usage: UInt16(reader.u16()), down: reader.u8() == 1)
        case 3:
            guard let text = String(bytes: bytes.dropFirst(), encoding: .utf8) else { return nil }
            self = .text(text)
        case 4 where bytes.count == 1:
            self = .holding
        default:
            return nil
        }
    }
}

extension InputEvent: CustomStringConvertible {
    /// One line for logs and tests: `pointer 0.2500 0.7500 buttons 1 clicks 2`, `scroll 0.5000 0.5000 0.0 -12.0`, `key 0x29 down`, `text "a"`, `holding`.
    public var description: String {
        switch self {
        case .pointer(let x, let y, let buttons, let clicks): return String(format: "pointer %.4f %.4f buttons %d clicks %d", x, y, buttons.rawValue, clicks)
        case .scroll(let x, let y, let dx, let dy): return String(format: "scroll %.4f %.4f %.1f %.1f", x, y, dx, dy)
        case .key(let usage, let down): return String(format: "key 0x%02X %@", usage, down ? "down" : "up")
        case .text(let text): return "text \(text.debugDescription)"
        case .holding: return "holding"
        }
    }
}

/// The picture of the host's pointer. The viewer draws it, so the stream itself carries no pointer.
public struct CursorShape: Equatable {
    /// Names the picture. The host sends each picture once and its name afterwards.
    public var id: UInt64
    public var width: Int
    public var height: Int
    /// The pixel of the picture that sits on the pointer's position.
    public var hotX: Int
    public var hotY: Int
    /// Pixels of the picture per point of the host's display.
    public var density: Int
    /// Premultiplied BGRA, one `UInt32` per pixel.
    public var pixels: [UInt32]

    public init(width: Int, height: Int, hotX: Int, hotY: Int, density: Int, pixels: [UInt32]) {
        self.width = width
        self.height = height
        self.hotX = hotX
        self.hotY = hotY
        self.density = density
        self.pixels = pixels
        var hash = UInt64(width) << 48 ^ UInt64(height) << 32 ^ UInt64(hotX) << 16 ^ UInt64(hotY)
        for pixel in pixels { hash = mix64(hash ^ UInt64(pixel)) }
        id = hash == 0 ? 1 : hash
    }
}

/// Both sides remember this many pictures. At the limit both forget all of them with the next new one, so their memory stays the same.
public let cursorShapeMemory = 256

/// Host to viewer: where the pointer is, and its picture.
public struct CursorState: Equatable {
    public var x: Float
    public var y: Float
    /// How many input events the host had replayed when it read this position. A viewer that has sent more keeps its own position.
    public var appliedInputs: UInt32
    /// Stream pixels per point of the host's display.
    public var scale: Float
    /// The picture to show. Zero keeps the current one.
    public var shapeID: UInt64
    /// The picture itself, when the viewer does not hold it yet.
    public var shape: CursorShape?

    public init(x: Float, y: Float, appliedInputs: UInt32, scale: Float, shapeID: UInt64 = 0, shape: CursorShape? = nil) {
        self.x = x
        self.y = y
        self.appliedInputs = appliedInputs
        self.scale = scale
        self.shapeID = shapeID
        self.shape = shape
    }

    public var encoded: [UInt8] {
        var writer = LiveWriter()
        writer.f32(x); writer.f32(y); writer.u32(appliedInputs); writer.f32(scale); writer.u64(shapeID)
        guard let shape else { return writer.bytes }
        writer.u16(shape.width); writer.u16(shape.height); writer.u16(shape.hotX); writer.u16(shape.hotY); writer.u8(UInt8(clamping: shape.density))
        let raw = shape.pixels.withUnsafeBytes { Array($0) }
        if let packed = Entropy.compress(raw) {
            writer.u8(1)
            writer.bytes.append(contentsOf: packed)
        } else {
            writer.u8(0)
            writer.bytes.append(contentsOf: raw)
        }
        return writer.bytes
    }

    public init?(encoded bytes: [UInt8]) {
        guard bytes.count >= 24 else { return nil }
        var reader = LiveReader(bytes)
        x = reader.f32(); y = reader.f32(); appliedInputs = reader.u32(); scale = reader.f32(); shapeID = reader.u64()
        guard bytes.count > 24 else { return }
        let width = reader.u16(), height = reader.u16(), hotX = reader.u16(), hotY = reader.u16(), density = Int(reader.u8())
        let packed = reader.u8() == 1
        guard width > 0, height > 0, width <= 1024, height <= 1024, density > 0 else { return nil }
        var raw = reader.rest
        if packed {
            guard let unpacked = try? Entropy.decompress(raw[...], rawCount: width * height * 4) else { return nil }
            raw = unpacked
        }
        guard raw.count == width * height * 4 else { return nil }
        var pixels = [UInt32](repeating: 0, count: width * height)
        pixels.withUnsafeMutableBytes { $0.copyBytes(from: raw) }
        shape = CursorShape(width: width, height: height, hotX: hotX, hotY: hotY, density: density, pixels: pixels)
    }
}

/// USB HID keyboard usages and the macOS virtual key codes of the same physical keys.
public enum KeyMap {
    public static let returnKey: UInt16 = 0x28, escape: UInt16 = 0x29, backspace: UInt16 = 0x2A, tab: UInt16 = 0x2B
    public static let right: UInt16 = 0x4F, left: UInt16 = 0x50, down: UInt16 = 0x51, up: UInt16 = 0x52
    public static let control: UInt16 = 0xE0, shift: UInt16 = 0xE1, option: UInt16 = 0xE2, command: UInt16 = 0xE3

    private static let codes: [UInt16: UInt16] = {
        var map = [UInt16: UInt16]()
        // Letters a to z from usage 0x04.
        let letters: [UInt16] = [0x00, 0x0B, 0x08, 0x02, 0x0E, 0x03, 0x05, 0x04, 0x22, 0x26, 0x28, 0x25, 0x2E, 0x2D, 0x1F, 0x23, 0x0C, 0x0F, 0x01, 0x11, 0x20, 0x09, 0x0D, 0x07, 0x10, 0x06]
        for (index, code) in letters.enumerated() { map[0x04 + UInt16(index)] = code }
        // Digits 1 to 9 and 0 from usage 0x1E, then Return to Slash from 0x28.
        let digits: [UInt16] = [0x12, 0x13, 0x14, 0x15, 0x17, 0x16, 0x1A, 0x1C, 0x19, 0x1D]
        for (index, code) in digits.enumerated() { map[0x1E + UInt16(index)] = code }
        let row: [UInt16] = [0x24, 0x35, 0x33, 0x30, 0x31, 0x1B, 0x18, 0x21, 0x1E, 0x2A, 0x2A, 0x29, 0x27, 0x32, 0x2B, 0x2F, 0x2C, 0x39]
        for (index, code) in row.enumerated() { map[0x28 + UInt16(index)] = code }
        // F1 to F12 from 0x3A. Print Screen, Scroll Lock and Pause are F13 to F15 on a Mac.
        let functions: [UInt16] = [0x7A, 0x78, 0x63, 0x76, 0x60, 0x61, 0x62, 0x64, 0x65, 0x6D, 0x67, 0x6F, 0x69, 0x6B, 0x71]
        for (index, code) in functions.enumerated() { map[0x3A + UInt16(index)] = code }
        // Insert (Help on a Mac), Home, Page Up, Forward Delete, End, Page Down, the arrows, then the keypad from Clear to the decimal point.
        let navigation: [UInt16] = [0x72, 0x73, 0x74, 0x75, 0x77, 0x79, 0x7C, 0x7B, 0x7D, 0x7E,
                                    0x47, 0x4B, 0x43, 0x4E, 0x45, 0x4C, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5B, 0x5C, 0x52, 0x41, 0x0A]
        for (index, code) in navigation.enumerated() { map[0x49 + UInt16(index)] = code }
        map[0x67] = 0x51
        let moreFunctions: [UInt16] = [0x69, 0x6B, 0x71, 0x6A, 0x40, 0x4F, 0x50, 0x5A]
        for (index, code) in moreFunctions.enumerated() { map[0x68 + UInt16(index)] = code }
        // Left Control, Shift, Option, Command, then the right ones.
        let modifiers: [UInt16] = [0x3B, 0x38, 0x3A, 0x37, 0x3E, 0x3C, 0x3D, 0x36]
        for (index, code) in modifiers.enumerated() { map[0xE0 + UInt16(index)] = code }
        return map
    }()

    /// The macOS virtual key code of a USB HID keyboard usage, or nil.
    public static func macKeyCode(usage: UInt16) -> UInt16? { codes[usage] }

    /// The key that types this character on a US layout, for shortcuts from an on-screen keyboard. Letters, digits and the common shortcut punctuation.
    public static func usage(for character: Character) -> UInt16? {
        guard let scalar = character.lowercased().unicodeScalars.first, character.unicodeScalars.count == 1, scalar.isASCII else { return nil }
        switch scalar.value {
        case 97...122: return UInt16(scalar.value - 97) + 0x04
        case 49...57: return UInt16(scalar.value - 49) + 0x1E
        case 48: return 0x27
        case 32: return 0x2C
        default: return ["-": 0x2D, "=": 0x2E, "[": 0x2F, "]": 0x30, "\\": 0x31, ";": 0x33, "'": 0x34, "`": 0x35, ",": 0x36, ".": 0x37, "/": 0x38][String(character)]
        }
    }
}

/// Where the stream sits in the viewer's view. Zoom 1 fits the whole stream into the view.
public struct Viewport: Equatable {
    /// The part of the view that shows the stream, in points.
    public var viewWidth: Double
    public var viewHeight: Double
    public var streamWidth: Double
    public var streamHeight: Double
    public var zoom = 1.0
    /// The stream position at the centre of the view, from 0 to 1.
    public var centreX = 0.5
    public var centreY = 0.5
    public static let maximumZoom = 8.0

    public init(viewWidth: Double, viewHeight: Double, streamWidth: Double, streamHeight: Double) {
        self.viewWidth = viewWidth
        self.viewHeight = viewHeight
        self.streamWidth = streamWidth
        self.streamHeight = streamHeight
    }

    /// View points per stream pixel.
    public var scale: Double { min(viewWidth / streamWidth, viewHeight / streamHeight) * zoom }

    /// A point of the view as a place in the stream, from 0 to 1.
    public func stream(fromView x: Double, _ y: Double) -> (x: Double, y: Double) {
        (centreX + (x - viewWidth / 2) / (scale * streamWidth), centreY + (y - viewHeight / 2) / (scale * streamHeight))
    }

    /// A place in the stream as a point of the view.
    public func view(fromStream x: Double, _ y: Double) -> (x: Double, y: Double) {
        (viewWidth / 2 + (x - centreX) * scale * streamWidth, viewHeight / 2 + (y - centreY) * scale * streamHeight)
    }

    /// Keeps the stream over the whole view where it is larger than the view, and centred where it is smaller.
    public mutating func settle() {
        zoom = min(Self.maximumZoom, max(1, zoom))
        let halfX = viewWidth / (scale * streamWidth) / 2, halfY = viewHeight / (scale * streamHeight) / 2
        centreX = halfX >= 0.5 ? 0.5 : min(1 - halfX, max(halfX, centreX))
        centreY = halfY >= 0.5 ? 0.5 : min(1 - halfY, max(halfY, centreY))
    }

    /// Zooms by `factor` and pans so that the stream position under `from` lies under `to` afterwards.
    public mutating func transform(from: (x: Double, y: Double), to: (x: Double, y: Double), factor: Double) {
        let anchor = stream(fromView: from.x, from.y)
        zoom = min(Self.maximumZoom, max(1, zoom * factor))
        centreX = anchor.x - (to.x - viewWidth / 2) / (scale * streamWidth)
        centreY = anchor.y - (to.y - viewHeight / 2) / (scale * streamHeight)
        settle()
    }

    /// Pans so that a stream position lies inside the view with a margin of this fraction of the view.
    public mutating func keepVisible(_ x: Double, _ y: Double, margin: Double = 0.12) {
        let point = view(fromStream: x, y)
        let insetX = viewWidth * margin, insetY = viewHeight * margin
        let shiftX = min(0, point.x - insetX) + max(0, point.x - (viewWidth - insetX))
        let shiftY = min(0, point.y - insetY) + max(0, point.y - (viewHeight - insetY))
        centreX += shiftX / (scale * streamWidth)
        centreY += shiftY / (scale * streamHeight)
        settle()
    }
}
