import XCTest
@testable import PixelStream

/// A lossless stand-in for the hardware video layer, so that the tile logic is testable anywhere.
final class RawVideoLayer: VideoLayerEncoding, VideoLayerDecoding {
    var frames = 0
    func encode(_ frame: PixelFrame, qp: Int, timestamp: Double) throws -> [UInt8] {
        frames += 1
        return Array(UnsafeRawBufferPointer(start: frame.pixels, count: frame.count * 4))
    }
    func decode(_ packet: ArraySlice<UInt8>, into frame: PixelFrame) throws {
        packet.withUnsafeBytes { frame.pixels.update(from: $0.bindMemory(to: UInt32.self).baseAddress!, count: frame.count) }
    }
}

final class StreamRoundTripTests: XCTestCase {
    func testHardwareVideoPreservesSDRShadowsAndColourPatches() throws {
        let colours: [UInt32] = [0xff000000, 0xff101010, 0xff313131, 0xff808080,
                                 0xffebebeb, 0xffffffff, 0xffc83352, 0xff17ad73, 0xff3754d1]
        let source = PixelFrame(width: 64 * colours.count, height: 128)
        for (index, colour) in colours.enumerated() {
            source.fill(.init(x: index * 64, y: 0, width: 64, height: source.height), colour)
        }
        let encoder = try HEVCLayerEncoder(width: source.width, height: source.height)
        let packet = try encoder.encode(source, qp: 18, timestamp: 1)
        let decoded = PixelFrame(width: source.width, height: source.height)
        try HEVCLayerDecoder().decode(packet[...], into: decoded)
        for (index, colour) in colours.enumerated() {
            let actual = decoded.row(64)[index * 64 + 32]
            for shift in [0, 8, 16] {
                XCTAssertEqual(Int((actual >> shift) & 255), Int((colour >> shift) & 255),
                               accuracy: 3, "Patch \(index), channel \(shift / 8)")
            }
        }
    }

    var seed: UInt64 = 7
    func random() -> Int { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Int(seed >> 33) }

    /// Text-like content: few colours, long runs, repeated shapes.
    func textFrame(width: Int, height: Int, offset: Int = 0) -> PixelFrame {
        let frame = PixelFrame(width: width, height: height, fill: 0xFF20_2428)
        for line in stride(from: 6, to: height + offset - 14, by: 20) {
            var x = 10
            var state = UInt64(line) &* 0x9E37_79B9
            while x < width - 40 {
                state = state &* 6364136223846793005 &+ 1442695040888963407
                let length = 4 + Int(state >> 60), colour = 0xFF00_0000 | UInt32(truncatingIfNeeded: state >> 20) | 0x0080_8080
                for dy in 0..<12 where line + dy - offset >= 0 && line + dy - offset < height {
                    for dx in 0..<length where (dx + dy) % 3 != 0 { frame.pixels[(line + dy - offset) * width + x + dx] = colour }
                }
                x += length + 6
            }
        }
        return frame
    }

    func assertEqual(_ a: PixelFrame, _ b: PixelFrame, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(memcmp(a.pixels, b.pixels, a.count * 4), 0, file: file, line: line)
    }

    func testExactLayerReproducesEveryFrame() throws {
        var config = StreamConfig()
        config.videoLayer = false
        let encoder = StreamEncoder(width: 300, height: 200, config: config)
        let decoder = StreamDecoder(width: 300, height: 200, config: config)
        for step in 0..<12 {
            let frame = textFrame(width: 300, height: 200, offset: step * 7)
            if step % 4 == 3 { frame.fill(PixelRect(x: 40, y: 30, width: 90, height: 70), 0xFFFF_FFFF) }
            let update = try encoder.encode(frame, budget: 10_000_000, rate: 10_000_000, timestamp: Double(step) / 60)
            if let update { try decoder.apply(update.bytes) }
            assertEqual(decoder.frame, frame)
        }
    }

    func testScrollIsCopiedNotResent() throws {
        var config = StreamConfig()
        config.videoLayer = false
        let encoder = StreamEncoder(width: 640, height: 480, config: config)
        let decoder = StreamDecoder(width: 640, height: 480, config: config)
        let first = try XCTUnwrap(encoder.encode(textFrame(width: 640, height: 480), budget: 10_000_000, rate: 10_000_000, timestamp: 0))
        try decoder.apply(first.bytes)
        let scrolled = textFrame(width: 640, height: 480, offset: 37)
        let update = try XCTUnwrap(encoder.encode(scrolled, budget: 10_000_000, rate: 10_000_000, timestamp: 1.0 / 60))
        try decoder.apply(update.bytes)
        assertEqual(decoder.frame, scrolled)
        XCTAssertGreaterThan(update.stats.copyPixels, 640 * 480 * 6 / 10)
        XCTAssertLessThan(update.bytes.count, first.bytes.count / 4)
    }

    func testReplacedContentReturnsFromTheCache() throws {
        var config = StreamConfig()
        config.videoLayer = false
        config.saveAfterStableFrames = 2
        let encoder = StreamEncoder(width: 320, height: 256, config: config)
        let decoder = StreamDecoder(width: 320, height: 256, config: config)
        let a = textFrame(width: 320, height: 256), b = textFrame(width: 320, height: 256, offset: 1000)
        var sizes = [Int]()
        for (step, frame) in [a, a, a, a, b, b, b, b, a, b].enumerated() {
            let update = try encoder.encode(frame, budget: 10_000_000, rate: 10_000_000, timestamp: Double(step) / 60)
            if let update { try decoder.apply(update.bytes) }
            sizes.append(update?.bytes.count ?? 0)
            assertEqual(decoder.frame, frame)
        }
        XCTAssertLessThan(sizes[8], sizes[0] / 10, "the return to the first picture comes from the cache")
        XCTAssertLessThan(sizes[9], sizes[4] / 10, "the return to the second picture comes from the cache")
    }

    func testTightBudgetConvergesThroughTheVideoLayer() throws {
        let layer = RawVideoLayer()
        let encoder = StreamEncoder(width: 640, height: 384, config: StreamConfig(), video: layer)
        let decoder = StreamDecoder(width: 640, height: 384, config: StreamConfig(), video: layer)
        let frame = textFrame(width: 640, height: 384)
        var updates = 0
        for step in 0..<400 {
            guard let update = try encoder.encode(frame, budget: 1500, rate: 90_000, timestamp: Double(step) / 60) else { break }
            try decoder.apply(update.bytes)
            updates += 1
            // The raw stand-in is lossless, so the picture is complete from the first update on.
            assertEqual(decoder.frame, frame)
        }
        XCTAssertGreaterThan(updates, 3, "a tight budget spreads the exact tiles over several updates")
        XCTAssertEqual(encoder.inexactTiles, 0)
        XCTAssertEqual(decoder.videoTileCount, 0)
    }

    func testFineDetailOnAFlatBackgroundStaysExact() throws {
        let side = 64
        let picture = PixelFrame(width: side, height: side, fill: 0xFF20_2428)
        for y in 0..<side {
            for x in 0..<side {
                if y >= 32 {
                    picture.row(y)[x] = 0xFF44_4440 | UInt32((x + y) % 3)
                } else if x >= 32 || x % 16 >= 8 {
                    picture.row(y)[x] = 0xFF00_0000 | UInt32(y * side + x)
                }
            }
        }
        // All three regions defeat neighbour prediction. The upper left has fine detail
        // over a flat colour, the upper right has no dominant colour, and the bottom
        // has noise made out of a few shades.
        let layer = RawVideoLayer()
        let encoder = StreamEncoder(width: side, height: side, video: layer)
        let decoder = StreamDecoder(width: side, height: side, config: StreamConfig(), video: layer)
        let update = try XCTUnwrap(encoder.encode(picture, budget: 100_000, rate: 1_000_000, timestamp: 0))
        try decoder.apply(update.bytes)

        for (index, usesVideo) in decoder.isVideo.enumerated() {
            let flatBackground = index / decoder.cellColumns < 2 && index % decoder.cellColumns < 2
            XCTAssertEqual(usesVideo, !flatBackground, "Video cell \(index)")
        }
        assertEqual(decoder.frame, picture)
    }
}
