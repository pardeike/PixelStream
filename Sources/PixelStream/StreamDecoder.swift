import Foundation

/// Holds the viewer's picture and applies updates to it.
public final class StreamDecoder {
    public let grid: TileGrid
    /// The picture the client shows.
    public let frame: PixelFrame
    public private(set) var sequence: UInt32 = 0
    /// Tiles that changed in the last update, for partial texture uploads.
    public private(set) var touched = [Int]()
    /// The last update carried a video frame, so every video cell changed.
    public private(set) var videoApplied = false

    let scratch: PixelFrame
    let videoFrame: PixelFrame
    /// Per 16-pixel cell: the cell shows the video layer.
    public private(set) var isVideo: [Bool]
    public let cell: Int
    public let cellColumns: Int
    /// The set of video cells changed in the last update.
    public private(set) var videoCellsChanged = false
    /// A renderer that composes the video layer on the GPU takes the packets here. The decoder then leaves the video cells of `frame` alone,
    /// which is safe because no operation ever reads a video cell.
    public var videoSink: ((ArraySlice<UInt8>) throws -> Void)?
    var cache = [Int: [UInt32]]()
    let video: VideoLayerDecoding?
    let tile: Int
    let minBlock: Int

    /// - Parameter config: The tile size, block size and cache slots of the host's encoder.
    public init(width: Int, height: Int, config: StreamConfig = StreamConfig(), video: VideoLayerDecoding? = nil) {
        grid = TileGrid(width: width, height: height, tile: config.tile)
        tile = config.tile
        minBlock = config.minBlock
        frame = PixelFrame(width: width, height: height)
        scratch = PixelFrame(width: width, height: height)
        videoFrame = PixelFrame(width: width, height: height)
        cell = config.minBlock
        cellColumns = (width + cell - 1) / cell
        isVideo = Array(repeating: false, count: cellColumns * ((height + cell - 1) / cell))
        self.video = video
    }

    public var videoTileCount: Int { isVideo.lazy.filter { $0 }.count }

    private func setVideo(_ value: Bool, x: Int, y: Int, width: Int, height: Int) {
        for row in (y / cell)...((y + height - 1) / cell) {
            for column in (x / cell)...((x + width - 1) / cell) where isVideo[row * cellColumns + column] != value {
                isVideo[row * cellColumns + column] = value
                videoCellsChanged = true
            }
        }
    }

    private func apply(_ reader: inout ByteReader, raw: [UInt8], rawOffset: inout Int, vectors: [MotionVector],
                       x: Int, y: Int, width: Int, height: Int, size: Int, tileIndex: Int, top: Bool, partOfCut: Bool = false) throws {
        let head = try reader.u8()
        if head != Op.keep, head != Op.split, !partOfCut { setVideo(head == Op.video, x: x, y: y, width: width, height: height) }
        switch head {
        case Op.keep:
            break
        case Op.video:
            guard !partOfCut else { throw StreamError.invalid("video inside a cut") }
        case Op.copy:
            let index = Int(try reader.u8())
            guard index < vectors.count else { throw StreamError.invalid("vector index") }
            let sx = x + vectors[index].dx, sy = y + vectors[index].dy
            guard sx >= 0, sy >= 0, sx + width <= frame.width, sy + height <= frame.height else { throw StreamError.invalid("copy source") }
            scratch.blit(from: frame, sourceX: sx, sourceY: sy, x: x, y: y, width: width, height: height)
        case Op.cache:
            let slot = try reader.varint()
            guard top, let saved = cache[slot], saved.count == width * height else { throw StreamError.invalid("cache slot \(slot)") }
            saved.withUnsafeBufferPointer { buffer in
                for line in 0..<height { (scratch.pixels + (y + line) * scratch.width + x).update(from: buffer.baseAddress! + line * width, count: width) }
            }
        case Op.fill:
            let b = UInt32(try reader.u8()), g = UInt32(try reader.u8()), r = UInt32(try reader.u8())
            scratch.fill(PixelRect(x: x, y: y, width: width, height: height), 0xFF00_0000 | r << 16 | g << 8 | b)
        case Op.fresh:
            guard rawOffset + width * height * 3 <= raw.count else { throw StreamError.truncated }
            raw.withUnsafeBufferPointer { buffer in
                var source = buffer.baseAddress! + rawOffset
                for line in y..<(y + height) {
                    let p = scratch.pixels + line * scratch.width + x
                    for i in 0..<width {
                        p[i] = 0xFF00_0000 | UInt32(source[2]) << 16 | UInt32(source[1]) << 8 | UInt32(source[0])
                        source += 3
                    }
                }
            }
            rawOffset += width * height * 3
        case Op.xor:
            let prediction = Int(try reader.u8())
            guard prediction <= vectors.count else { throw StreamError.invalid("prediction index") }
            let sx = x + (prediction > 0 ? vectors[prediction - 1].dx : 0), sy = y + (prediction > 0 ? vectors[prediction - 1].dy : 0)
            guard sx >= 0, sy >= 0, sx + width <= frame.width, sy + height <= frame.height else { throw StreamError.invalid("prediction source") }
            guard rawOffset + width * height * 3 <= raw.count else { throw StreamError.truncated }
            raw.withUnsafeBufferPointer { buffer in
                var source = buffer.baseAddress! + rawOffset
                for line in 0..<height {
                    let p = scratch.pixels + (y + line) * scratch.width + x
                    let q = frame.pixels + (sy + line) * frame.width + sx
                    for i in 0..<width {
                        p[i] = (q[i] ^ (UInt32(source[2]) << 16 | UInt32(source[1]) << 8 | UInt32(source[0]))) | 0xFF00_0000
                        source += 3
                    }
                }
            }
            rawOffset += width * height * 3
        case Op.cutRows, Op.cutColumns:
            let at = Int(try reader.u8())
            let rows = head == Op.cutRows
            guard !partOfCut, at > 0, at < (rows ? height : width) else { throw StreamError.invalid("cut position") }
            try apply(&reader, raw: raw, rawOffset: &rawOffset, vectors: vectors, x: x, y: y, width: rows ? width : at, height: rows ? at : height,
                      size: size, tileIndex: tileIndex, top: false, partOfCut: true)
            try apply(&reader, raw: raw, rawOffset: &rawOffset, vectors: vectors, x: rows ? x : x + at, y: rows ? y + at : y, width: rows ? width : width - at,
                      height: rows ? height - at : height, size: size, tileIndex: tileIndex, top: false, partOfCut: true)
        case Op.split:
            guard size > minBlock else { throw StreamError.invalid("split below the minimum block") }
            for quadrant in quadrants(x: x, y: y, width: width, height: height, size: size) {
                try apply(&reader, raw: raw, rawOffset: &rawOffset, vectors: vectors, x: quadrant.x, y: quadrant.y, width: quadrant.width,
                          height: quadrant.height, size: size / 2, tileIndex: tileIndex, top: false)
            }
        default:
            throw StreamError.invalid("operation \(head)")
        }
    }

    /// Applies one update. Updates must arrive complete and in sequence order.
    public func apply(_ bytes: [UInt8]) throws {
        var reader = ByteReader(bytes)
        guard try reader.u8() == Op.magic, try reader.u8() == Op.version else { throw StreamError.invalid("header") }
        let incoming = try reader.u32()
        guard incoming == sequence else { throw StreamError.invalid("sequence \(incoming), expected \(sequence)") }
        var vectors = [MotionVector]()
        for _ in 0..<Int(try reader.u8()) { vectors.append(MotionVector(dx: try reader.i16(), dy: try reader.i16())) }
        touched.removeAll(keepingCapacity: true)
        videoApplied = false
        videoCellsChanged = false

        // Saves read the old state, so they run before any operation.
        var saveTile = 0
        for _ in 0..<(try reader.varint()) {
            saveTile += try reader.varint()
            let slot = try reader.varint()
            guard saveTile < grid.count else { throw StreamError.invalid("save tile") }
            let rect = grid.rect(saveTile)
            var saved = [UInt32](repeating: 0, count: rect.width * rect.height)
            saved.withUnsafeMutableBufferPointer { buffer in
                for line in 0..<rect.height { (buffer.baseAddress! + line * rect.width).update(from: frame.pixels + (rect.y + line) * frame.width + rect.x, count: rect.width) }
            }
            cache[slot] = saved
        }

        for _ in 0..<(try reader.varint()) {
            var ops = ByteReader(Array(try reader.take(try reader.varint())))
            let rawCount = try reader.varint(), packedCount = try reader.varint()
            let raw = packedCount == 0 ? Array(try reader.take(rawCount)) : try Entropy.decompress(try reader.take(packedCount), rawCount: rawCount)
            var rawOffset = 0
            var tileIndex = 0
            while !ops.isAtEnd {
                tileIndex += try ops.varint()
                guard tileIndex < grid.count else { throw StreamError.invalid("tile index") }
                let rect = grid.rect(tileIndex)
                // Operations read the old state from `frame` and write the new tile into `scratch`.
                scratch.blit(from: frame, sourceX: rect.x, sourceY: rect.y, x: rect.x, y: rect.y, width: rect.width, height: rect.height)
                try apply(&ops, raw: raw, rawOffset: &rawOffset, vectors: vectors, x: rect.x, y: rect.y, width: rect.width, height: rect.height,
                          size: tile, tileIndex: tileIndex, top: true)
                touched.append(tileIndex)
            }
        }
        for index in touched {
            let rect = grid.rect(index)
            frame.blit(from: scratch, sourceX: rect.x, sourceY: rect.y, x: rect.x, y: rect.y, width: rect.width, height: rect.height)
        }

        let videoCount = try reader.varint()
        if videoCount > 0, let videoSink {
            try videoSink(try reader.take(videoCount))
            videoApplied = true
        } else if videoCount > 0 {
            guard let video else { throw StreamError.invalid("video packet without a video decoder") }
            try video.decode(try reader.take(videoCount), into: videoFrame)
            for index in 0..<isVideo.count where isVideo[index] {
                let x = (index % cellColumns) * cell, y = (index / cellColumns) * cell
                frame.blit(from: videoFrame, sourceX: x, sourceY: y, x: x, y: y, width: min(cell, frame.width - x), height: min(cell, frame.height - y))
            }
            videoApplied = true
        }
        sequence &+= 1
    }
}
