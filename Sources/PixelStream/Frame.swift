import Foundation

/// A BGRA 8-bit frame with tightly packed rows. A pixel is a little-endian `UInt32` (0xAARRGGBB).
/// Alpha is always 0xFF so that two frames with equal colours compare equal as words.
public final class PixelFrame {
    public let width: Int
    public let height: Int
    public let pixels: UnsafeMutablePointer<UInt32>
    public var count: Int { width * height }

    public init(width: Int, height: Int, fill: UInt32 = 0xFF00_0000) {
        self.width = width
        self.height = height
        pixels = .allocate(capacity: width * height)
        pixels.initialize(repeating: fill, count: width * height)
    }

    deinit { pixels.deallocate() }

    /// A frame of its own with the same pixels.
    public func copy() -> PixelFrame {
        let frame = PixelFrame(width: width, height: height)
        frame.pixels.update(from: pixels, count: count)
        return frame
    }

    @inline(__always) public func row(_ y: Int) -> UnsafeMutablePointer<UInt32> { pixels + y * width }

    /// Copies a rectangle from `source`. The caller guarantees that both rectangles are inside their frames.
    @inline(__always)
    public func blit(from source: PixelFrame, sourceX: Int, sourceY: Int, x: Int, y: Int, width w: Int, height h: Int) {
        for line in 0..<h {
            (pixels + (y + line) * width + x).update(from: source.pixels + (sourceY + line) * source.width + sourceX, count: w)
        }
    }

    public func fill(_ rect: PixelRect, _ colour: UInt32) {
        for line in rect.y..<(rect.y + rect.height) { (pixels + line * width + rect.x).update(repeating: colour, count: rect.width) }
    }
}

/// A rectangle of whole pixels.
public struct PixelRect: Equatable, Hashable, Sendable {
    public var x: Int, y: Int, width: Int, height: Int
    public init(x: Int, y: Int, width: Int, height: Int) { self.x = x; self.y = y; self.width = width; self.height = height }
    public var maxX: Int { x + width }
    public var maxY: Int { y + height }
    public var isEmpty: Bool { width <= 0 || height <= 0 }
    public func union(_ other: PixelRect) -> PixelRect {
        if isEmpty { return other }
        if other.isEmpty { return self }
        let x0 = min(x, other.x), y0 = min(y, other.y)
        return PixelRect(x: x0, y: y0, width: max(maxX, other.maxX) - x0, height: max(maxY, other.maxY) - y0)
    }
}

/// A translation of content between two frames.
public struct MotionVector: Equatable, Hashable, Sendable {
    /// The content at (x, y) now was at (x + dx, y + dy) in the previous state.
    public var dx: Int, dy: Int
    public init(dx: Int, dy: Int) { self.dx = dx; self.dy = dy }
}

/// The fixed tile grid over a frame. Edge tiles can be smaller than `tile`.
public struct TileGrid: Sendable {
    public let width: Int, height: Int, tile: Int
    public let columns: Int, rows: Int
    public var count: Int { columns * rows }

    public init(width: Int, height: Int, tile: Int) {
        self.width = width; self.height = height; self.tile = tile
        columns = (width + tile - 1) / tile
        rows = (height + tile - 1) / tile
    }

    @inline(__always) public func rect(_ index: Int) -> PixelRect {
        let x = (index % columns) * tile, y = (index / columns) * tile
        return PixelRect(x: x, y: y, width: min(tile, width - x), height: min(tile, height - y))
    }
}

@inline(__always) func mix64(_ value: UInt64) -> UInt64 {
    var z = value &* 0x9E37_79B9_7F4A_7C15
    z ^= z >> 32
    z = z &* 0xD6E8_FEB8_6659_FD93
    z ^= z >> 32
    return z
}

/// 64-bit content hash of a rectangle. The encoder trusts it as an identity for cached tiles.
func hashRect(_ frame: PixelFrame, _ rect: PixelRect) -> UInt64 {
    var h: UInt64 = 0x51_7C_C1_B7_27_22_0A_95 ^ UInt64(rect.width) << 32 ^ UInt64(rect.height)
    for line in rect.y..<rect.maxY {
        let p = frame.pixels + line * frame.width + rect.x
        var i = 0
        while i + 1 < rect.width {
            h = (h ^ (UInt64(p[i]) | UInt64(p[i + 1]) << 32)) &* 0x0000_0100_0000_01B3
            h ^= h >> 29
            i += 2
        }
        if i < rect.width { h = (h ^ UInt64(p[i])) &* 0x0000_0100_0000_01B3; h ^= h >> 29 }
    }
    return mix64(h)
}

@inline(__always)
func rectsEqual(_ a: PixelFrame, _ ax: Int, _ ay: Int, _ b: PixelFrame, _ bx: Int, _ by: Int, _ w: Int, _ h: Int) -> Bool {
    for line in 0..<h where memcmp(a.pixels + (ay + line) * a.width + ax, b.pixels + (by + line) * b.width + bx, w * 4) != 0 { return false }
    return true
}

// MARK: - Byte streams

struct ByteWriter {
    var bytes = [UInt8]()
    mutating func u8(_ v: UInt8) { bytes.append(v) }
    mutating func u16(_ v: Int) { bytes.append(UInt8(truncatingIfNeeded: v)); bytes.append(UInt8(truncatingIfNeeded: v >> 8)) }
    mutating func u32(_ v: UInt32) { for shift in stride(from: 0, to: 32, by: 8) { bytes.append(UInt8(truncatingIfNeeded: v >> UInt32(shift))) } }
    mutating func varint(_ value: Int) {
        var v = UInt64(value)
        while v >= 0x80 { bytes.append(UInt8(v & 0x7F) | 0x80); v >>= 7 }
        bytes.append(UInt8(v))
    }
    mutating func append(_ other: [UInt8]) { bytes.append(contentsOf: other) }
    mutating func append(_ data: Data) { bytes.append(contentsOf: data) }
}

/// What can go wrong with an update: it ends early, it does not follow the format, or the video codec failed.
public enum StreamError: Error { case truncated, invalid(String), codec(String) }

struct ByteReader {
    let bytes: [UInt8]
    var offset = 0
    init(_ bytes: [UInt8]) { self.bytes = bytes }
    var isAtEnd: Bool { offset >= bytes.count }
    mutating func u8() throws -> UInt8 {
        guard offset < bytes.count else { throw StreamError.truncated }
        defer { offset += 1 }
        return bytes[offset]
    }
    mutating func u16() throws -> Int { let lo = try u8(), hi = try u8(); return Int(lo) | Int(hi) << 8 }
    mutating func i16() throws -> Int { Int(Int16(bitPattern: UInt16(try u16()))) }
    mutating func u32() throws -> UInt32 {
        var v: UInt32 = 0
        for shift in stride(from: 0, to: 32, by: 8) { v |= UInt32(try u8()) << UInt32(shift) }
        return v
    }
    mutating func varint() throws -> Int {
        var v: UInt64 = 0, shift: UInt64 = 0
        while true {
            let byte = try u8()
            v |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 { break }
            shift += 7
            guard shift < 64 else { throw StreamError.invalid("varint") }
        }
        return Int(v)
    }
    mutating func take(_ count: Int) throws -> ArraySlice<UInt8> {
        guard count >= 0, offset + count <= bytes.count else { throw StreamError.truncated }
        defer { offset += count }
        return bytes[offset..<(offset + count)]
    }
}
