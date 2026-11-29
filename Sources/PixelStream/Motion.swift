import Foundation

/// Finds the translations that explain changed content, without any hint from the window system.
///
/// It slides an 8-pixel window over every row of the changed bands in the previous state and keeps
/// content-defined anchors (about one window in 64, never a flat one). Anchors found again in the
/// current frame vote for their displacement. Scrolls and window drags win by a wide margin.
func detectMotion(current: PixelFrame, previous: PixelFrame, bands: [PixelRect], limit: Int) -> [MotionVector] {
    let window = 8
    let base: UInt64 = 0x9E37_79B9_7F4A_7C15
    var basePower: UInt64 = 1           // base^window
    var flatSum: UInt64 = 0             // sum of base^i, the hash of a flat window divided by its pixel
    for _ in 0..<window { flatSum = flatSum &+ basePower; basePower = basePower &* base }

    let tableBits = 17, tableSize = 1 << tableBits, tableMask = tableSize - 1
    var keys = [UInt64](repeating: 0, count: tableSize)
    var positions = [UInt32](repeating: 0, count: tableSize)
    var stored = 0

    @inline(__always) func isAnchor(_ h: UInt64) -> Bool { ((h ^ (h >> 29)) &* 0xBF58_476D_1CE4_E5B9) >> 58 == 0 }

    for band in bands where band.width > window {
        for y in band.y..<band.maxY {
            let p = previous.pixels + y * previous.width
            var h: UInt64 = 0
            for i in 0..<window { h = h &* base &+ UInt64(p[band.x + i]) }
            var x = band.x
            let last = band.maxX - window
            while true {
                if isAnchor(h), h != UInt64(p[x]) &* flatSum, stored < tableSize / 2 {
                    var slot = Int(truncatingIfNeeded: mix64(h)) & tableMask
                    while keys[slot] != 0 && keys[slot] != h { slot = (slot + 1) & tableMask }
                    if keys[slot] == 0 { keys[slot] = h; positions[slot] = UInt32(x) | UInt32(y) << 16; stored += 1 }
                }
                if x >= last { break }
                h = h &* base &+ UInt64(p[x + window]) &- UInt64(p[x]) &* basePower
                x += 1
            }
        }
    }
    guard stored > 0 else { return [] }

    var votes = [Int64: Int]()
    var total = 0
    for band in bands where band.width > window {
        var y = band.y
        while y < band.maxY {
            let p = current.pixels + y * current.width
            var h: UInt64 = 0
            for i in 0..<window { h = h &* base &+ UInt64(p[band.x + i]) }
            var x = band.x
            let last = band.maxX - window
            while true {
                if isAnchor(h), h != UInt64(p[x]) &* flatSum {
                    var slot = Int(truncatingIfNeeded: mix64(h)) & tableMask
                    while keys[slot] != 0 && keys[slot] != h { slot = (slot + 1) & tableMask }
                    if keys[slot] == h {
                        let dx = Int(positions[slot] & 0xFFFF) - x, dy = Int(positions[slot] >> 16) - y
                        if dx != 0 || dy != 0 { votes[Int64(dx) << 32 | Int64(dy & 0xFFFF_FFFF), default: 0] += 1; total += 1 }
                    }
                }
                if x >= last { break }
                h = h &* base &+ UInt64(p[x + window]) &- UInt64(p[x]) &* basePower
                x += 1
            }
            y += 2
        }
    }
    let threshold = max(8, total / 40)
    return votes.filter { $0.value >= threshold }.sorted { $0.value > $1.value }.prefix(limit).map {
        MotionVector(dx: Int($0.key >> 32), dy: Int(Int32(truncatingIfNeeded: $0.key)))
    }
}
