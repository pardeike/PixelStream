import Foundation

/// Tuning of the hybrid state-synchronising codec. The defaults are the hybrid; the flags carve out the baselines.
public struct StreamConfig: Sendable {
    public var tile = 64
    public var minBlock = 16
    /// Exact tile operations. Off gives a video-only stream.
    public var exactLayer = true
    /// Video layer for natural content and for synthetic content that exceeds the budget.
    public var videoLayer = true
    /// Show a tile from the video layer while its exact pixels wait for budget. Off keeps the old pixels instead.
    public var placeholderVideo = true
    public var copy = true
    public var cache = true
    public var cacheSlots = 4096
    /// A tile's content enters the cache when something replaces it after it stayed unchanged this long.
    public var saveAfterStableFrames = 6
    /// A cell with more colours than this is natural if no colour fills a quarter of it.
    /// With fewer colours, use neighbour prediction to catch fine noise such as window translucency.
    public var naturalColours = 24
    public var naturalUnpredicted = 0.45
    public var qpStart = 38
    public var qpFloor = 12
    public var qpCeiling = 51
    /// Fresh estimate over budget above which the video layer takes the main share of the update.
    public var overloadFactor = 1.5
    /// Share of the spare budget that exact upgrades may take while the video layer also has moving content.
    public var upgradeShare = 0.5
    /// Upper bound of one refinement frame, in seconds of link rate.
    public var refinementWindow = 0.1
    /// Code a changed block as its difference from an exact prediction: the same place or a moved copy.
    public var predict = true
    /// Most upgrades of inexact tiles that one update examines.
    public var upgradesPerUpdate = 96
    /// A still natural cell at this quantiser or better counts as finished.
    public var goodQP = 18
    /// While exact pixels are still owed, the video layer refines only down to this quantiser. Further bytes go to exact pixels.
    public var placeholderRefineQP = 30
    /// Sharpen video tiles while nothing moves. Off models a rate-controlled encoder that never refines.
    public var refine = true
    public init() {}
}

/// What the host knows about a frame beyond its pixels. Every hint is optional.
public struct FrameHints: Sendable {
    /// Translations the host already knows, for example from window geometry or its own scroll events.
    public var vectors: [MotionVector] = []
    /// The pointer's place in the frame, or -1. Exact pixels arrive nearest to it first.
    public var pointerX = -1
    public var pointerY = -1
    public init() {}
}

/// What one update contains, for telemetry.
public struct UpdateStats: Sendable {
    public var exactBytes = 0
    public var videoBytes = 0
    public var copyPixels = 0
    public var cachePixels = 0
    public var fillPixels = 0
    public var freshPixels = 0
    public var changedTiles = 0
    public var staleTiles = 0
    public var videoTiles = 0
    public var placeholderTiles = 0
    public var videoQP = -1
    /// The video frame's byte target and the size the encoder expected, split into new text, new natural content, motion and sharpening.
    public var videoTarget = 0
    public var videoExpected = [0, 0, 0, 0]
    /// Cells of the video frame that changed, and how many of them the codec could not predict from its last picture.
    public var videoMovingCells = 0, videoNewCells = 0
    public var vectors = 0
    public init() {}
}

/// One update for the viewer's `StreamDecoder`, with its number in the session.
public struct EncodedUpdate {
    public let sequence: UInt32
    public let bytes: [UInt8]
    public let stats: UpdateStats
}

/// The video codec under the stream encoder. `HEVCLayerEncoder` is the one for Apple hardware.
public protocol VideoLayerEncoding: AnyObject {
    /// Encodes one frame at a fixed quantiser, to sharpen a still picture. The packet is self-contained for `VideoLayerDecoding`.
    func encode(_ frame: PixelFrame, qp: Int, timestamp: Double) throws -> [UInt8]
}

/// The video codec under the stream decoder.
public protocol VideoLayerDecoding: AnyObject {
    func decode(_ packet: ArraySlice<UInt8>, into frame: PixelFrame) throws
}

enum Op {
    static let split: UInt8 = 0, copy: UInt8 = 1, cache: UInt8 = 2, fill: UInt8 = 3, fresh: UInt8 = 4, video: UInt8 = 5, keep: UInt8 = 6, xor: UInt8 = 7
    static let cutRows: UInt8 = 8, cutColumns: UInt8 = 9
    static let magic: UInt8 = 0x50
    static let version: UInt8 = 2
}

indirect enum Node {
    case keep, copy(Int), cache(Int), fill(UInt32), fresh, video
    /// The block's difference from a prediction: 0 is the same place, 1 + n is vector n.
    case xor(Int)
    case split([Node])
    /// A cell in two parts, cut after `at` rows or columns. A scroll boundary inside a cell needs no pixel data this way.
    case cut(rows: Bool, at: Int, Node, Node)
}

/// A tile's planned operations, the quality they leave on the client and what they cost.
struct Built {
    var node: Node
    /// 0 is exact. Otherwise the quantiser of the video frame that the client's pixels come from.
    var quality: UInt8
    /// Pixels that no prediction covers. They drive the size estimate.
    var cost: Int
    /// Pixels that travel in the data stream.
    var raw: Int
    /// The plan hands moved content to the video layer because the client's copy of it is too coarse to move as it is.
    var coarseMove = false
}

struct Quadrant { let x: Int, y: Int, width: Int, height: Int }

@inline(__always) func quadrants(x: Int, y: Int, width: Int, height: Int, size: Int) -> [Quadrant] {
    let half = size / 2
    var result = [Quadrant]()
    result.reserveCapacity(4)
    for index in 0..<4 {
        let ox = (index & 1) * half, oy = (index >> 1) * half
        if ox >= width || oy >= height { continue }
        result.append(Quadrant(x: x + ox, y: y + oy, width: min(half, width - ox), height: min(half, height - oy)))
    }
    return result
}

/// Encodes each frame as the difference between the state the client holds and the newest frame.
///
/// The client holds one picture. Each pixel of it is exact or an approximation of known quality, and each
/// 16-pixel cell is either still or live from the video layer. Copies and cache loads cost a few bytes
/// whatever the quality, so motion never waits for the budget. Exact pixels follow in priority order.
public final class StreamEncoder {
    public let config: StreamConfig
    public let grid: TileGrid
    public private(set) var sequence: UInt32 = 0

    /// The content that each client pixel represents. Where `quality` is 0 these are the client's pixels.
    let model: PixelFrame
    /// The video layer's input: current content in the live cells, older content elsewhere.
    let mask: PixelFrame
    /// Per pixel: 0 is exact, otherwise the quantiser of the video frame that the client's pixel comes from.
    let quality: UnsafeMutablePointer<UInt8>
    let qualityScratch: UnsafeMutablePointer<UInt8>
    let cell: Int
    let cellColumns: Int
    let cellRows: Int
    /// Per cell: the client composes this cell from every video frame.
    var live: [Bool]
    var liveScratch: [Bool]
    /// Per cell: the cell joined the video layer in this update and has no video pixels yet.
    var entered: [Bool]
    /// Per cell: the quantiser level of the content that the cell has in the video encoder's picture. Zero is blank.
    /// A cell that left the video layer keeps its content there until a finer frame would pay to sharpen it.
    var heldLevel: [UInt8]
    /// Per cell: -1 unknown, 0 synthetic, 1 natural. Valid for the current frame's content.
    var natural: [Int8]
    var stable: [Int]
    var saveCandidate: [Bool]
    var cacheMap = [UInt64: Int]()
    var slotHash: [UInt64]
    var slotClock: [UInt64]
    var slotFrame: [UInt64]
    var slotQuality: [UInt8]
    var frameCounter: UInt64 = 0
    var clock: UInt64 = 0
    var bytesPerCostPixel = 0.25
    /// Bytes that one still video cell costs to reach a quantiser from the coarsest one, before the learned factor.
    /// Measured on photographs and wallpaper: one step costs 2.7 bytes per cell at quantiser 28 and doubles every eight steps down.
    static let reachCost: [Double] = {
        var table = [Double](repeating: 0, count: 52)
        for qp in stride(from: 50, through: 0, by: -1) { table[qp] = table[qp + 1] + 2.7 * pow(2, (28 - Double(qp)) / 8) }
        return table
    }()
    /// What this content costs to sharpen, relative to `reachCost`.
    var refineFactor = 1.0
    /// Bytes at quantiser 0 for one pixel that moves inside the codec's picture, within its search range.
    var videoCostMoving = 0.6
    /// Quantiser and time of the last frame that carried motion. The next one may be only a few steps finer:
    /// the size model is exact for small steps only, and each frame corrects it.
    var lastMotionQP = 51
    var lastMotionTime = -Double.infinity
    /// Bytes that the last motion frames left unused. A frame may spend them on a finer quantiser: one step sharpens every
    /// moving cell at once and seldom fits a single frame's share.
    var videoCredit = 0.0
    /// Bytes at quantiser 0 for one pixel that joins the video layer, and for one pixel that moves inside it.
    /// The encoder knows both counts, so it can pick the quantiser that fits the budget before it encodes.
    var videoCostEntering = 3.0
    /// The same for natural content that joins. It costs less than text, and a phase of one must not mislead the estimate for the other.
    var videoCostEnteringNatural = 1.0
    var hadVideoFrame = false
    /// The hardware encoder dropped the last frame, so the next update sends the live cells again.
    var videoOwed = false
    var owed = Set<Int>()
    var firstFrame = true
    let video: VideoLayerEncoding?

    /// One encoder serves one viewer for one session. Without `video` every pixel travels as an exact pixel.
    public init(width: Int, height: Int, config: StreamConfig = StreamConfig(), video: VideoLayerEncoding? = nil) {
        precondition(config.tile % config.minBlock == 0)
        self.config = config
        grid = TileGrid(width: width, height: height, tile: config.tile)
        model = PixelFrame(width: width, height: height)
        mask = PixelFrame(width: width, height: height, fill: 0xFF80_8080)
        quality = .allocate(capacity: width * height)
        quality.initialize(repeating: 0, count: width * height)
        qualityScratch = .allocate(capacity: width * height)
        qualityScratch.initialize(repeating: 0, count: width * height)
        cell = config.minBlock
        cellColumns = (width + cell - 1) / cell
        cellRows = (height + cell - 1) / cell
        live = Array(repeating: false, count: cellColumns * cellRows)
        liveScratch = live
        entered = live
        heldLevel = [UInt8](repeating: 0, count: live.count)
        natural = Array(repeating: -1, count: cellColumns * cellRows)
        saveCandidate = Array(repeating: false, count: grid.count)
        stable = Array(repeating: 0, count: grid.count)
        slotHash = Array(repeating: 0, count: config.cacheSlots)
        slotClock = Array(repeating: 0, count: config.cacheSlots)
        slotFrame = Array(repeating: 0, count: config.cacheSlots)
        slotQuality = Array(repeating: 0, count: config.cacheSlots)
        self.video = config.videoLayer ? video : nil
    }

    deinit {
        quality.deallocate()
        qualityScratch.deallocate()
    }

    /// Number of tiles that hold at least one pixel that is not the exact newest content.
    public var inexactTiles: Int { (0..<grid.count).filter { worstQuality(grid.rect($0)) > 0 }.count }

    /// After an encode, every tile matches and has waited long enough to be cached on change.
    package var hasSettledExactPicture: Bool {
        guard !live.contains(true) else { return false }
        let minimumStableFrames = max(1, config.saveAfterStableFrames)
        return stable.allSatisfy { $0 >= minimumStableFrames }
            && !(0..<grid.count).contains { worstQuality(grid.rect($0)) > 0 }
    }

    /// The tiles that are exact on the client, one bit per tile, and a hash of their pixels.
    /// A client that computes the same hash over its own picture has the Mac's pixels, bit for bit.
    public func verification() -> (bits: [UInt8], hash: UInt64) {
        var bits = [UInt8](repeating: 0, count: (grid.count + 7) / 8)
        for tile in 0..<grid.count where worstQuality(grid.rect(tile)) == 0 { bits[tile / 8] |= 1 << UInt8(tile % 8) }
        return (bits, exactTilesHash(model, grid: grid, bits: bits))
    }

    // MARK: Analysis

    private func worstQuality(_ rect: PixelRect) -> UInt8 { worstQuality(x: rect.x, y: rect.y, width: rect.width, height: rect.height) }

    private func worstQuality(x: Int, y: Int, width: Int, height: Int) -> UInt8 {
        var worst: UInt8 = 0
        for line in y..<(y + height) {
            let q = quality + line * grid.width + x
            for i in 0..<width where q[i] > worst { worst = q[i] }
        }
        return worst
    }

    /// Calls `body` with the index of every cell that a block covers. Blocks are aligned to cells.
    @inline(__always) private func cells(x: Int, y: Int, width: Int, height: Int, _ body: (Int) -> Void) {
        for row in (y / cell)...((y + height - 1) / cell) {
            for column in (x / cell)...((x + width - 1) / cell) { body(row * cellColumns + column) }
        }
    }

    private func anyLive(x: Int, y: Int, width: Int, height: Int) -> Bool {
        var found = false
        cells(x: x, y: y, width: width, height: height) { if live[$0] { found = true } }
        return found
    }

    private func uniformColour(_ frame: PixelFrame, x: Int, y: Int, width: Int, height: Int) -> UInt32? {
        let first = frame.pixels[y * frame.width + x]
        for line in y..<(y + height) {
            let p = frame.pixels + line * frame.width + x
            for i in 0..<width where p[i] != first { return nil }
        }
        return first
    }

    private func matching(_ current: PixelFrame, x: Int, y: Int, sx: Int, sy: Int, width: Int, height: Int) -> Int {
        var count = 0
        for line in 0..<height {
            let a = current.pixels + (y + line) * current.width + x, b = model.pixels + (sy + line) * model.width + sx
            for i in 0..<width where a[i] == b[i] { count += 1 }
        }
        return count
    }

    /// Natural content is what a video codec codes well and a string matcher codes badly: photographs, film, blur, gradients.
    private func isNatural(_ frame: PixelFrame, cellIndex: Int) -> Bool {
        if natural[cellIndex] >= 0 { return natural[cellIndex] == 1 }
        let x = (cellIndex % cellColumns) * cell, y = (cellIndex / cellColumns) * cell
        let width = min(cell, grid.width - x), height = min(cell, grid.height - y)
        // Fine edges can fail neighbour prediction even over a flat background.
        // Only use that test for low-colour noise.
        var unpredicted = 0, distinct = 0, top = 0
        var colours = [UInt32](repeating: 0, count: 256)
        var counts = [Int](repeating: 0, count: 256)
        for line in y..<(y + height) {
            let p = frame.pixels + line * frame.width + x
            for i in 0..<width {
                let value = p[i]
                if i > 0, line > y, value != p[i - 1], value != (p - frame.width)[i] { unpredicted += 1 }
                var slot = Int(truncatingIfNeeded: (UInt64(value) &* 0x9E37_79B9_7F4A_7C15) >> 56)
                while colours[slot] != 0 && colours[slot] != value { slot = (slot + 1) & 255 }
                if colours[slot] == 0 {
                    if distinct >= 200 { continue }
                    colours[slot] = value
                    distinct += 1
                }
                counts[slot] += 1
                if counts[slot] > top { top = counts[slot] }
            }
        }
        let pixels = width * height
        let result = distinct > config.naturalColours
            ? top * 4 < pixels
            : Double(unpredicted) > config.naturalUnpredicted * Double(pixels)
        natural[cellIndex] = result ? 1 : 0
        return result
    }

    private func allNatural(_ frame: PixelFrame, x: Int, y: Int, width: Int, height: Int) -> Bool {
        var all = true
        cells(x: x, y: y, width: width, height: height) { if all, !isNatural(frame, cellIndex: $0) { all = false } }
        return all
    }

    // MARK: Planning

    /// Plans the operations for one block.
    /// - Parameter exactOnly: Plan an upgrade of a still tile. Moved or cached approximations are not allowed.
    private func build(_ current: PixelFrame, x: Int, y: Int, width: Int, height: Int, size: Int, top: Bool, vectors: [MotionVector], exactOnly: Bool) -> Built {
        let pixels = width * height
        let unchanged = rectsEqual(current, x, y, model, x, y, width, height)
        let own = worstQuality(x: x, y: y, width: width, height: height)
        let hasLive = anyLive(x: x, y: y, width: width, height: height)
        if unchanged {
            // Nothing to do where the client is exact, and nothing either where a natural cell stays live or is good enough.
            if own == 0 { return Built(node: .keep, quality: 0, cost: 0, raw: 0) }
            if !exactOnly { return Built(node: .keep, quality: own, cost: 0, raw: 0) }
        }
        let naturalBlock = video != nil && allNatural(current, x: x, y: y, width: width, height: height)
        if naturalBlock {
            var allLive = true
            cells(x: x, y: y, width: width, height: height) { if !live[$0] { allLive = false } }
            if allLive { return Built(node: .keep, quality: own, cost: 0, raw: 0) }
            if unchanged, Int(own) <= config.goodQP { return Built(node: .keep, quality: own, cost: 0, raw: 0) }
        }
        if config.copy, !unchanged {
            for (index, vector) in vectors.enumerated() {
                let sx = x + vector.dx, sy = y + vector.dy
                guard sx >= 0, sy >= 0, sx + width <= grid.width, sy + height <= grid.height else { continue }
                if rectsEqual(current, x, y, model, sx, sy, width, height) {
                    let source = worstQuality(x: sx, y: sy, width: width, height: height)
                    // Only exact pixels move as pixels. The client never reads back what the video layer drew.
                    if source == 0 { return Built(node: .copy(index), quality: 0, cost: 0, raw: 0) }
                    // The video layer follows the motion itself and keeps refining what it shows.
                    if !exactOnly, video != nil { return Built(node: .video, quality: UInt8(config.qpCeiling), cost: 0, raw: 0, coarseMove: true) }
                }
            }
        }
        if top, config.cache, let slot = cacheMap[hashRect(current, PixelRect(x: x, y: y, width: width, height: height))] {
            clock += 1
            slotClock[slot] = clock
            slotFrame[slot] = frameCounter
            return Built(node: .cache(slot), quality: slotQuality[slot], cost: 0, raw: 0)
        }
        if naturalBlock { return Built(node: .video, quality: UInt8(config.qpCeiling), cost: 0, raw: 0) }
        if let colour = uniformColour(current, x: x, y: y, width: width, height: height) { return Built(node: .fill(colour), quality: 0, cost: 0, raw: 0) }

        guard size > config.minBlock else { return leaf(current, x: x, y: y, width: width, height: height, vectors: vectors, own: own, hasLive: hasLive, exactOnly: exactOnly) }
        let children = quadrants(x: x, y: y, width: width, height: height, size: size).map {
            build(current, x: $0.x, y: $0.y, width: $0.width, height: $0.height, size: size / 2, top: false, vectors: vectors, exactOnly: exactOnly)
        }
        if children.allSatisfy({ if case .fresh = $0.node { return true } else { return false } }) { return Built(node: .fresh, quality: 0, cost: pixels, raw: pixels) }
        if children.allSatisfy({ if case .keep = $0.node { return true } else { return false } }) {
            return Built(node: .keep, quality: children.map(\.quality).max() ?? 0, cost: 0, raw: 0)
        }
        return Built(node: .split(children.map(\.node)), quality: children.map(\.quality).max() ?? 0, cost: children.reduce(0) { $0 + $1.cost },
                     raw: children.reduce(0) { $0 + $1.raw }, coarseMove: children.contains { $0.coarseMove })
    }

    /// Pixel data for a rectangle: its difference from the best exact prediction, or the pixels themselves.
    private func data(_ current: PixelFrame, x: Int, y: Int, width: Int, height: Int, vectors: [MotionVector], keepValid: Bool) -> Built {
        let pixels = width * height
        var best = -1, bestMatch = 0
        if config.predict {
            if keepValid { best = 0; bestMatch = matching(current, x: x, y: y, sx: x, sy: y, width: width, height: height) }
            for (index, vector) in vectors.enumerated() {
                let sx = x + vector.dx, sy = y + vector.dy
                guard sx >= 0, sy >= 0, sx + width <= grid.width, sy + height <= grid.height, worstQuality(x: sx, y: sy, width: width, height: height) == 0 else { continue }
                let match = matching(current, x: x, y: y, sx: sx, sy: sy, width: width, height: height)
                if match > bestMatch { best = index + 1; bestMatch = match }
            }
        }
        if best >= 0, bestMatch * 4 >= pixels { return Built(node: .xor(best), quality: 0, cost: pixels - bestMatch, raw: pixels) }
        return Built(node: .fresh, quality: 0, cost: pixels, raw: pixels)
    }

    /// Plans one cell that no single operation explains. A cut explains the rows or columns on each side of a boundary separately.
    private func leaf(_ current: PixelFrame, x: Int, y: Int, width: Int, height: Int, vectors: [MotionVector], own: UInt8, hasLive: Bool, exactOnly: Bool) -> Built {
        // Sources: index 0 is the same place, 1 + n is vector n.
        var sources = [(dx: Int, dy: Int)]([(0, 0)])
        for vector in vectors where x + vector.dx >= 0 && y + vector.dy >= 0 && x + vector.dx + width <= grid.width && y + vector.dy + height <= grid.height {
            sources.append((vector.dx, vector.dy))
        }
        func part(_ source: Int, x px: Int, y py: Int, width pw: Int, height ph: Int) -> Built {
            if source == 0 { return Built(node: .keep, quality: worstQuality(x: px, y: py, width: pw, height: ph), cost: 0, raw: 0) }
            let vector = sources[source]
            let index = vectors.firstIndex { $0.dx == vector.dx && $0.dy == vector.dy }!
            return Built(node: .copy(index), quality: worstQuality(x: px + vector.dx, y: py + vector.dy, width: pw, height: ph), cost: 0, raw: 0)
        }
        var bestCut: (rows: Bool, at: Int, first: Built, second: Built)?
        var bestExplained = 0
        for rows in [true, false] {
            let length = rows ? height : width
            var bestPrefix = 0, prefixSource = 0, bestSuffix = 0, suffixSource = 0
            for (index, source) in sources.enumerated() {
                func lineEqual(_ line: Int) -> Bool {
                    let sx = rows ? x + source.dx : x + line + source.dx, sy = rows ? y + line + source.dy : y + source.dy
                    let w = rows ? width : 1, h = rows ? 1 : height
                    guard rectsEqual(current, rows ? x : x + line, rows ? y + line : y, model, sx, sy, w, h) else { return false }
                    // A moved line must be exact at its source. A line that stays in place keeps what the client has, unless this is an upgrade.
                    let source = worstQuality(x: sx, y: sy, width: w, height: h)
                    return source == 0 || (index == 0 && !exactOnly && !hasLive)
                }
                var prefix = 0
                while prefix < length, lineEqual(prefix) { prefix += 1 }
                var suffix = 0
                while suffix < length - prefix, lineEqual(length - 1 - suffix) { suffix += 1 }
                if prefix > bestPrefix { bestPrefix = prefix; prefixSource = index }
                if suffix > bestSuffix { bestSuffix = suffix; suffixSource = index }
            }
            let explained = min(length, bestPrefix + bestSuffix)
            guard explained > bestExplained, explained * 4 >= length else { continue }
            func rect(_ from: Int, _ count: Int) -> (Int, Int, Int, Int) { rows ? (x, y + from, width, count) : (x + from, y, count, height) }
            if bestPrefix + bestSuffix >= length, bestPrefix > 0, bestPrefix < length {
                let (ax, ay, aw, ah) = rect(0, bestPrefix), (bx, by, bw, bh) = rect(bestPrefix, length - bestPrefix)
                bestCut = (rows, bestPrefix, part(prefixSource, x: ax, y: ay, width: aw, height: ah), part(suffixSource, x: bx, y: by, width: bw, height: bh))
                bestExplained = explained
            } else if bestPrefix >= bestSuffix, bestPrefix > 0, bestPrefix < length {
                let (ax, ay, aw, ah) = rect(0, bestPrefix), (bx, by, bw, bh) = rect(bestPrefix, length - bestPrefix)
                bestCut = (rows, bestPrefix, part(prefixSource, x: ax, y: ay, width: aw, height: ah),
                           data(current, x: bx, y: by, width: bw, height: bh, vectors: vectors, keepValid: false))
                bestExplained = bestPrefix
            } else if bestSuffix > 0, bestSuffix < length {
                let (ax, ay, aw, ah) = rect(0, length - bestSuffix), (bx, by, bw, bh) = rect(length - bestSuffix, bestSuffix)
                bestCut = (rows, length - bestSuffix, data(current, x: ax, y: ay, width: aw, height: ah, vectors: vectors, keepValid: false),
                           part(suffixSource, x: bx, y: by, width: bw, height: bh))
                bestExplained = bestSuffix
            }
        }
        if let cut = bestCut {
            return Built(node: .cut(rows: cut.rows, at: cut.at, cut.first.node, cut.second.node), quality: max(cut.first.quality, cut.second.quality),
                         cost: cut.first.cost + cut.second.cost, raw: cut.first.raw + cut.second.raw)
        }
        return data(current, x: x, y: y, width: width, height: height, vectors: vectors, keepValid: own == 0 && !hasLive)
    }

    /// The same plan with every block of pixel data handed to the video layer instead.
    private func degraded(_ node: Node) -> Node {
        switch node {
        case .fresh, .xor: return .video
        case .split(let children): return .split(children.map(degraded))
        // A cell is live as a whole, so a cut with pixel data becomes one video cell.
        case .cut(_, _, let first, let second):
            func hasData(_ node: Node) -> Bool { if case .fresh = node { return true }; if case .xor = node { return true }; return false }
            return hasData(first) || hasData(second) ? .video : node
        default: return node
        }
    }

    private func account(_ node: Node, width: Int, height: Int, size: Int, _ stats: inout UpdateStats) {
        switch node {
        case .keep, .video, .fresh, .xor: break
        case .copy: stats.copyPixels += width * height
        case .cache: stats.cachePixels += width * height
        case .fill: stats.fillPixels += width * height
        case .split(let children):
            for (child, quadrant) in zip(children, quadrants(x: 0, y: 0, width: width, height: height, size: size)) {
                account(child, width: quadrant.width, height: quadrant.height, size: size / 2, &stats)
            }
        case .cut(let rows, let at, let first, let second):
            account(first, width: rows ? width : at, height: rows ? at : height, size: size, &stats)
            account(second, width: rows ? width : width - at, height: rows ? height - at : height, size: size, &stats)
        }
    }

    private func write(_ node: Node, _ current: PixelFrame, x: Int, y: Int, width: Int, height: Int, size: Int, vectors: [MotionVector],
                       ops: inout ByteWriter, raw: inout [UInt8]) {
        switch node {
        case .keep: ops.u8(Op.keep)
        case .video: ops.u8(Op.video)
        case .copy(let vector): ops.u8(Op.copy); ops.u8(UInt8(vector))
        case .cache(let cached): ops.u8(Op.cache); ops.varint(cached)
        case .fill(let colour):
            ops.u8(Op.fill); ops.u8(UInt8(truncatingIfNeeded: colour)); ops.u8(UInt8(truncatingIfNeeded: colour >> 8)); ops.u8(UInt8(truncatingIfNeeded: colour >> 16))
        case .fresh, .xor:
            var dx = 0, dy = 0
            var predicted = false
            if case .xor(let prediction) = node {
                ops.u8(Op.xor)
                ops.u8(UInt8(prediction))
                predicted = true
                if prediction > 0 { dx = vectors[prediction - 1].dx; dy = vectors[prediction - 1].dy }
            } else {
                ops.u8(Op.fresh)
            }
            let start = raw.count
            raw.append(contentsOf: repeatElement(0, count: width * height * 3))
            raw.withUnsafeMutableBufferPointer { buffer in
                var out = buffer.baseAddress! + start
                for line in y..<(y + height) {
                    let p = current.pixels + line * current.width + x
                    let q = model.pixels + (line + dy) * model.width + x + dx
                    for i in 0..<width {
                        let value = predicted ? p[i] ^ q[i] : p[i]
                        out[0] = UInt8(truncatingIfNeeded: value); out[1] = UInt8(truncatingIfNeeded: value >> 8); out[2] = UInt8(truncatingIfNeeded: value >> 16)
                        out += 3
                    }
                }
            }
        case .split(let children):
            ops.u8(Op.split)
            for (child, quadrant) in zip(children, quadrants(x: x, y: y, width: width, height: height, size: size)) {
                write(child, current, x: quadrant.x, y: quadrant.y, width: quadrant.width, height: quadrant.height, size: size / 2, vectors: vectors, ops: &ops, raw: &raw)
            }
        case .cut(let rows, let at, let first, let second):
            ops.u8(rows ? Op.cutRows : Op.cutColumns)
            ops.u8(UInt8(at))
            write(first, current, x: x, y: y, width: rows ? width : at, height: rows ? at : height, size: size, vectors: vectors, ops: &ops, raw: &raw)
            write(second, current, x: rows ? x : x + at, y: rows ? y + at : y, width: rows ? width : width - at, height: rows ? height - at : height, size: size,
                  vectors: vectors, ops: &ops, raw: &raw)
        }
    }

    /// Writes the quality and the live state that a plan leaves, reading the old state. `commit` makes them current.
    private func stage(_ node: Node, x: Int, y: Int, width: Int, height: Int, size: Int, vectors: [MotionVector]) {
        func fill(_ value: UInt8) { for line in y..<(y + height) { (qualityScratch + line * grid.width + x).update(repeating: value, count: width) } }
        switch node {
        case .keep:
            for line in y..<(y + height) { (qualityScratch + line * grid.width + x).update(from: quality + line * grid.width + x, count: width) }
            cells(x: x, y: y, width: width, height: height) { liveScratch[$0] = live[$0] }
        case .copy(let index):
            let vector = vectors[index]
            for line in y..<(y + height) { (qualityScratch + line * grid.width + x).update(from: quality + (line + vector.dy) * grid.width + x + vector.dx, count: width) }
            cells(x: x, y: y, width: width, height: height) { liveScratch[$0] = false }
        case .cache(let slot):
            fill(slotQuality[slot])
            cells(x: x, y: y, width: width, height: height) { liveScratch[$0] = false }
        case .fill, .fresh, .xor:
            fill(0)
            cells(x: x, y: y, width: width, height: height) { liveScratch[$0] = false }
        case .video:
            fill(UInt8(config.qpCeiling))
            cells(x: x, y: y, width: width, height: height) { liveScratch[$0] = true; entered[$0] = true }
        case .split(let children):
            for (child, quadrant) in zip(children, quadrants(x: x, y: y, width: width, height: height, size: size)) {
                stage(child, x: quadrant.x, y: quadrant.y, width: quadrant.width, height: quadrant.height, size: size / 2, vectors: vectors)
            }
        case .cut(let rows, let at, let first, let second):
            stage(first, x: x, y: y, width: rows ? width : at, height: rows ? at : height, size: size, vectors: vectors)
            stage(second, x: rows ? x : x + at, y: rows ? y + at : y, width: rows ? width : width - at, height: rows ? height - at : height, size: size, vectors: vectors)
            // A cut cell holds still pixels. It is never live.
            cells(x: x, y: y, width: width, height: height) { liveScratch[$0] = false }
        }
    }

    private func allocateSlot(for hash: UInt64) -> Int? {
        var slot = -1
        var oldest = UInt64.max
        for index in 0..<slotHash.count {
            if slotHash[index] == 0 { slot = index; break }
            // A slot that this update loads from must keep its content until the update is applied.
            if slotFrame[index] != frameCounter, slotClock[index] < oldest { oldest = slotClock[index]; slot = index }
        }
        guard slot >= 0 else { return nil }
        if slotHash[slot] != 0 { cacheMap[slotHash[slot]] = nil }
        slotHash[slot] = hash
        clock += 1
        slotClock[slot] = clock
        slotFrame[slot] = frameCounter
        cacheMap[hash] = slot
        return slot
    }

    /// Decides whether the content that a tile is about to lose goes into the client cache.
    private func saveSlot(for tile: Int) -> Int? {
        guard config.cache, saveCandidate[tile] else { return nil }
        saveCandidate[tile] = false
        let rect = grid.rect(tile)
        guard uniformColour(model, x: rect.x, y: rect.y, width: rect.width, height: rect.height) == nil else { return nil }
        let hash = hashRect(model, rect)
        guard cacheMap[hash] == nil, let slot = allocateSlot(for: hash) else { return nil }
        slotQuality[slot] = worstQuality(rect)
        return slot
    }

    // MARK: Encoding

    /// Encodes the difference from the client state to `current`.
    /// - Parameters:
    ///   - budget: Bytes this update may use. The encoder may exceed it slightly to guarantee progress.
    ///   - rate: Link rate in bytes per second. It bounds one refinement frame.
    /// - Returns: `nil` when the client state already matches and nothing remains to refine.
    public func encode(_ current: PixelFrame, hints: FrameHints = FrameHints(), budget: Int, rate: Int, timestamp: Double) throws -> EncodedUpdate? {
        precondition(current.width == grid.width && current.height == grid.height)
        var stats = UpdateStats()
        var changed = [Int]()
        var saves = [(tile: Int, slot: Int)]()
        frameCounter += 1
        func noteSave(_ tile: Int) { if let slot = saveSlot(for: tile) { saves.append((tile, slot)) } }
        for tile in 0..<grid.count {
            let rect = grid.rect(tile)
            if rectsEqual(current, rect.x, rect.y, model, rect.x, rect.y, rect.width, rect.height) {
                stable[tile] += 1
            } else {
                // Content that stayed for a while is likely to come back: a closed menu, the other tab, the desktop under a window.
                if stable[tile] >= config.saveAfterStableFrames, worstQuality(rect) == 0 { saveCandidate[tile] = true }
                stable[tile] = 0
                cells(x: rect.x, y: rect.y, width: rect.width, height: rect.height) { natural[$0] = -1 }
                changed.append(tile)
            }
        }
        stats.changedTiles = changed.count

        var vectors = [MotionVector]()
        var groups = [(ops: [UInt8], raw: [UInt8], packed: [UInt8]?)]()
        var staged = [Int]()
        var remaining = budget - 16
        var enteringVideo = false
        /// Vectors of this frame, for the video layer's cost estimate. The video-only stream finds them but does not send them.
        var videoVectors = [MotionVector]()

        func priority(_ tile: Int) -> Double {
            guard hints.pointerX >= 0 else { return Double(tile) }
            let rect = grid.rect(tile)
            let dx = Double(rect.x + rect.width / 2 - hints.pointerX), dy = Double(rect.y + rect.height / 2 - hints.pointerY)
            return dx * dx + dy * dy
        }
        func containsVideo(_ node: Node) -> Bool {
            switch node {
            case .video: return true
            case .split(let children): return children.contains(where: containsVideo)
            default: return false
            }
        }
        func emit(_ tile: Int, _ node: Node, ops: inout ByteWriter, raw: inout [UInt8], last: inout Int) {
            let rect = grid.rect(tile)
            ops.varint(tile - last)
            last = tile
            noteSave(tile)
            write(node, current, x: rect.x, y: rect.y, width: rect.width, height: rect.height, size: config.tile, vectors: vectors, ops: &ops, raw: &raw)
            account(node, width: rect.width, height: rect.height, size: config.tile, &stats)
            stage(node, x: rect.x, y: rect.y, width: rect.width, height: rect.height, size: config.tile, vectors: vectors)
            staged.append(tile)
            if containsVideo(node) { enteringVideo = true }
        }

        if config.exactLayer {
            if config.copy, !firstFrame, !changed.isEmpty {
                vectors = hints.vectors
                var bands = [PixelRect]()
                var index = 0
                while index < changed.count {
                    let row = changed[index] / grid.columns
                    var last = index
                    while last + 1 < changed.count, changed[last + 1] / grid.columns == row { last += 1 }
                    let first = grid.rect(changed[index]), final = grid.rect(changed[last])
                    bands.append(PixelRect(x: first.x, y: first.y, width: final.maxX - first.x, height: first.height))
                    index = last + 1
                }
                for vector in detectMotion(current: current, previous: model, bands: bands, limit: 6) where !vectors.contains(vector) { vectors.append(vector) }
                if vectors.count > 12 { vectors.removeSubrange(12...) }
            }
            stats.vectors = vectors.count

            struct Candidate { let tile: Int; let built: Built; let priority: Double; var fallback: Node? = nil }
            var cheap = [(tile: Int, node: Node)]()
            var fresh = [Candidate]()       // new content: it goes out exact, or the video layer shows it
            var upgrades = [Candidate]()    // content the client already shows approximately
            var coarse = [(tile: Int, node: Node, priority: Double)]()
            var liveChanged = false

            for tile in changed {
                let rect = grid.rect(tile)
                if !liveChanged, anyLive(x: rect.x, y: rect.y, width: rect.width, height: rect.height) { liveChanged = true }
                let built = build(current, x: rect.x, y: rect.y, width: rect.width, height: rect.height, size: config.tile, top: true, vectors: vectors, exactOnly: false)
                if case .keep = built.node { continue }
                if built.raw > 0 {
                    fresh.append(Candidate(tile: tile, built: built, priority: priority(tile)))
                } else if built.coarseMove {
                    coarse.append((tile, built.node, priority(tile)))
                } else {
                    cheap.append((tile, built.node))
                }
            }
            let estimate = Double(fresh.reduce(0) { $0 + max($1.built.cost, $1.built.raw / 64) }) * bytesPerCostPixel
            // New content beyond the budget: the video layer carries the whole change and every byte goes to it.
            let overload = video != nil && config.placeholderVideo && estimate > Double(max(budget, 1)) * config.overloadFactor

            // Moving content that the client holds only coarsely stays with the video layer. Spare budget makes the tiles nearest to the pointer exact.
            coarse.sort { $0.priority < $1.priority }
            for (index, move) in coarse.enumerated() {
                var exact: Built?
                if !overload, index < config.upgradesPerUpdate / 2 {
                    let rect = grid.rect(move.tile)
                    exact = build(current, x: rect.x, y: rect.y, width: rect.width, height: rect.height, size: config.tile, top: true, vectors: vectors, exactOnly: true)
                }
                if let exact, exact.raw > 0, exact.quality == 0 {
                    upgrades.append(Candidate(tile: move.tile, built: exact, priority: move.priority, fallback: move.node))
                } else {
                    cheap.append((move.tile, move.node))
                }
            }
            // Still tiles with approximate pixels ask for their final pixels, nearest to the pointer first.
            if !overload {
                var waiting = [(tile: Int, priority: Double)]()
                for tile in 0..<grid.count where stable[tile] > 0 && worstQuality(grid.rect(tile)) > 0 { waiting.append((tile, priority(tile))) }
                waiting.sort { $0.priority < $1.priority }
                var examined = 0
                for entry in waiting {
                    let rect = grid.rect(entry.tile)
                    let built = build(current, x: rect.x, y: rect.y, width: rect.width, height: rect.height, size: config.tile, top: true, vectors: vectors, exactOnly: true)
                    if case .keep = built.node { continue }
                    if built.raw == 0 { cheap.append((entry.tile, built.node)); continue }
                    upgrades.append(Candidate(tile: entry.tile, built: built, priority: entry.priority + 1e9))
                    examined += 1
                    if examined >= config.upgradesPerUpdate { break }
                }
            }

            /// Sends candidates in priority order while they fit `room`. Returns how many it sent.
            func send(_ list: [Candidate], room: inout Int, mustProgress: Bool) -> Int {
                var next = 0
                var sentAny = false
                while next < list.count {
                    if room < 256, sentAny || !mustProgress { break }
                    var take = 0, cost = 0
                    let target = max(config.tile * config.tile / 4, Int(Double(max(room, 0)) / bytesPerCostPixel * 0.9))
                    while next + take < list.count, take < 256 {
                        let extra = max(list[next + take].built.cost, list[next + take].built.raw / 64)
                        if take > 0, cost + extra > target { break }
                        cost += extra
                        take += 1
                    }
                    var accepted = false
                    while take > 0 {
                        let chosen = list[next..<(next + take)].sorted { $0.tile < $1.tile }
                        var ops = ByteWriter()
                        var raw = [UInt8]()
                        var last = 0
                        for candidate in chosen {
                            let rect = grid.rect(candidate.tile)
                            ops.varint(candidate.tile - last)
                            last = candidate.tile
                            write(candidate.built.node, current, x: rect.x, y: rect.y, width: rect.width, height: rect.height, size: config.tile, vectors: vectors, ops: &ops, raw: &raw)
                        }
                        let packed = Entropy.compress(raw)
                        let size = ops.bytes.count + (packed?.count ?? raw.count) + 8
                        if size <= Int(Double(max(room, 0)) * 1.3) || (mustProgress && !sentAny && take == 1) {
                            // The plan is final: record the saves and the state it leaves. The bytes are already written.
                            for candidate in chosen {
                                let rect = grid.rect(candidate.tile)
                                noteSave(candidate.tile)
                                account(candidate.built.node, width: rect.width, height: rect.height, size: config.tile, &stats)
                                stage(candidate.built.node, x: rect.x, y: rect.y, width: rect.width, height: rect.height, size: config.tile, vectors: vectors)
                                staged.append(candidate.tile)
                                if containsVideo(candidate.built.node) { enteringVideo = true }
                            }
                            groups.append((ops.bytes, raw, packed))
                            room -= size
                            remaining -= size
                            stats.freshPixels += cost
                            bytesPerCostPixel = min(4, max(0.01, 0.8 * bytesPerCostPixel + 0.2 * Double(packed?.count ?? raw.count) / Double(max(cost, 1))))
                            sentAny = true
                            accepted = true
                            break
                        }
                        if take == 1 { break }
                        take /= 2
                        cost = list[next..<(next + take)].reduce(0) { $0 + max($1.built.cost, $1.built.raw / 64) }
                    }
                    if !accepted { break }
                    next += take
                }
                return next
            }

            fresh.sort { $0.priority < $1.priority }
            upgrades.sort { $0.priority < $1.priority }
            remaining -= cheap.count * 3
            var sentFresh = 0
            if !overload {
                var room = remaining
                // Without a video layer the exact layer must make progress on its own, however small the budget is.
                sentFresh = send(fresh, room: &room, mustProgress: video == nil || !config.placeholderVideo)
                let videoBusy = liveChanged || sentFresh < fresh.count || !coarse.isEmpty
                room = videoBusy ? Int(Double(max(remaining, 0)) * config.upgradeShare) : remaining
                let sentUpgrades = send(upgrades, room: &room, mustProgress: !videoBusy && sentFresh == fresh.count)
                for candidate in upgrades[sentUpgrades...] { if let fallback = candidate.fallback { cheap.append((candidate.tile, fallback)) } }
            } else {
                for candidate in upgrades { if let fallback = candidate.fallback { cheap.append((candidate.tile, fallback)) } }
            }

            // Changed tiles that did not fit keep their free operations and show the video layer where pixel data is missing.
            for candidate in fresh[sentFresh...] {
                if video != nil, config.placeholderVideo { cheap.append((candidate.tile, degraded(candidate.built.node))) } else { stats.staleTiles += 1 }
            }
            cheap.sort { $0.tile < $1.tile }
            if !cheap.isEmpty {
                var ops = ByteWriter()
                var unused = [UInt8]()
                var last = 0
                for (tile, node) in cheap { emit(tile, node, ops: &ops, raw: &unused, last: &last) }
                // Operations without pixel data go first: the decoder applies groups in order and all of them read the old state.
                groups.insert((ops.bytes, [], nil), at: 0)
                remaining -= ops.bytes.count + 4 - cheap.count * 3
            }
        } else if !firstFrame, !changed.isEmpty {
            // Video only: content that no vector explains is new to the video layer and costs like a cell that joins it.
            var bands = [PixelRect]()
            var index = 0
            while index < changed.count {
                let row = changed[index] / grid.columns
                var last = index
                while last + 1 < changed.count, changed[last + 1] / grid.columns == row { last += 1 }
                let first = grid.rect(changed[index]), final = grid.rect(changed[last])
                bands.append(PixelRect(x: first.x, y: first.y, width: final.maxX - first.x, height: first.height))
                index = last + 1
            }
            vectors = hints.vectors
            for vector in detectMotion(current: current, previous: model, bands: bands, limit: 4) where !vectors.contains(vector) { vectors.append(vector) }
            videoVectors = vectors
            vectors = []
        } else if firstFrame {
            // Video only: every tile shows the video layer from the first update on.
            var ops = ByteWriter()
            var unused = [UInt8]()
            var last = 0
            for tile in 0..<grid.count { emit(tile, .video, ops: &ops, raw: &unused, last: &last) }
            groups.append((ops.bytes, [], nil))
        }

        // The staged plans become the state on both sides.
        for tile in staged {
            let rect = grid.rect(tile)
            model.blit(from: current, sourceX: rect.x, sourceY: rect.y, x: rect.x, y: rect.y, width: rect.width, height: rect.height)
            for line in rect.y..<rect.maxY { (quality + line * grid.width + rect.x).update(from: qualityScratch + line * grid.width + rect.x, count: rect.width) }
            cells(x: rect.x, y: rect.y, width: rect.width, height: rect.height) { live[$0] = liveScratch[$0] }
        }

        // Video layer: one hardware frame carries all live cells.
        var videoPacket = [UInt8]()
        if let video {
            var any = false, motion = videoOwed || enteringVideo, placeholders = false
            var worst = 0
            var moving = [Int]()
            // How many live cells the codec holds at each quantiser level: a frame at a finer level also sharpens every cell above it.
            var levels = [Int](repeating: 0, count: 52)
            for index in 0..<live.count where live[index] {
                any = true
                let x = (index % cellColumns) * cell, y = (index / cellColumns) * cell
                let width = min(cell, grid.width - x), height = min(cell, grid.height - y)
                let tile = (y / config.tile) * grid.columns + x / config.tile
                if !isNatural(current, cellIndex: index) { placeholders = true; stats.placeholderTiles += 1 }
                let fresh = entered[index]
                entered[index] = false
                if stable[tile] == 0 || fresh {
                    if !rectsEqual(current, x, y, mask, x, y, width, height) || fresh {
                        motion = true
                        moving.append(index)
                    }
                    model.blit(from: current, sourceX: x, sourceY: y, x: x, y: y, width: width, height: height)
                }
                let level = Int(quality[y * grid.width + x])
                worst = max(worst, level)
                if moving.last != index { levels[min(level, 51)] += 1 }
            }
            // A moving cell costs little if its content sits in the encoder's last picture at one of the frame's vectors.
            // Other moving cells are new content to the video codec.
            if videoVectors.isEmpty { videoVectors = vectors }
            var newCells = 0, newNaturalCells = 0
            for index in moving {
                let x = (index % cellColumns) * cell, y = (index / cellColumns) * cell
                let width = min(cell, grid.width - x), height = min(cell, grid.height - y)
                // Content that moved brings its sharpness along from where it was in the codec's picture.
                // The hardware encoder finds a move of up to 64 pixels vertically and 128 horizontally. Farther moves cost like new content.
                var source = rectsEqual(current, x, y, mask, x, y, width, height) ? index : -1
                for vector in videoVectors where source < 0 && abs(vector.dy) <= 64 && abs(vector.dx) <= 128 {
                    let sx = x + vector.dx, sy = y + vector.dy
                    if sx >= 0, sy >= 0, sx + width <= grid.width, sy + height <= grid.height, rectsEqual(current, x, y, mask, sx, sy, width, height) {
                        source = (sy / cell) * cellColumns + sx / cell
                    }
                }
                if source < 0 {
                    newCells += 1
                    if isNatural(current, cellIndex: index) { newNaturalCells += 1 }
                } else {
                    levels[Int(min(heldLevel[source] > 0 ? heldLevel[source] : quality[y * grid.width + x], 51))] += 1
                }
            }
            for index in moving {
                let x = (index % cellColumns) * cell, y = (index / cellColumns) * cell
                mask.blit(from: current, sourceX: x, sourceY: y, x: x, y: y, width: min(cell, grid.width - x), height: min(cell, grid.height - y))
                heldLevel[index] = 51
            }
            // A cell that left the video layer keeps its content in the encoder's picture. That content predicts what comes next:
            // a scroll goes on, a window uncovers the wallpaper. But a finer frame sharpens it like every other cell, and nobody sees that.
            var leftovers = [Int](repeating: 0, count: 52)
            for index in 0..<live.count where !live[index] && heldLevel[index] > 0 { leftovers[Int(min(heldLevel[index], 51))] += 1 }
            /// Blanks the leftovers that a frame at `qp` would sharpen. Blank costs almost nothing.
            func blankLeftovers(finerThan qp: Int) {
                for index in 0..<live.count where !live[index] && heldLevel[index] > qp {
                    let x = (index % cellColumns) * cell, y = (index / cellColumns) * cell
                    mask.fill(PixelRect(x: x, y: y, width: min(cell, grid.width - x), height: min(cell, grid.height - y)), 0xFF80_8080)
                    heldLevel[index] = 0
                }
                for level in min(qp + 1, 52)..<52 { leftovers[level] = 0 }
            }
            stats.videoTiles = live.lazy.filter { $0 }.count * cell * cell / (config.tile * config.tile)
            stats.placeholderTiles = stats.placeholderTiles * cell * cell / (config.tile * config.tile)
            func mark(_ cellsToMark: [Int], _ qp: Int, onlyBetter: Bool) {
                for index in cellsToMark {
                    let x = (index % cellColumns) * cell, y = (index / cellColumns) * cell
                    let width = min(cell, grid.width - x), height = min(cell, grid.height - y)
                    for line in y..<(y + height) {
                        let q = quality + line * grid.width + x
                        for i in 0..<width where !onlyBetter || q[i] > UInt8(qp) { q[i] = UInt8(max(qp, 1)) }
                    }
                    if !onlyBetter || heldLevel[index] > UInt8(qp) { heldLevel[index] = UInt8(max(qp, 1)) }
                }
            }
            /// A frame at `qp` went out. Every cell that the codec holds is at least that sharp now, whether it moved or not.
            func sharpened(to qp: Int) {
                mark((0..<live.count).filter { live[$0] }, qp, onlyBetter: true)
                for index in 0..<live.count where !live[index] && heldLevel[index] > UInt8(qp) { heldLevel[index] = UInt8(max(qp, 1)) }
            }
            // Size falls by half for every six quantiser steps.
            func scale(_ qp: Int) -> Double { pow(2, -Double(qp) / 6) }
            /// Bytes to sharpen the cells counted in `held` to `qp`.
            func sharpening(_ held: [Int], to qp: Int) -> Double {
                guard qp < 51 else { return 0 }
                var sum = 0.0
                for level in (qp + 1)...51 where held[level] > 0 { sum += Double(held[level]) * (Self.reachCost[qp] - Self.reachCost[level]) }
                return sum * refineFactor
            }
            /// Learn fast from a frame that came out too large, slowly from one that came out small.
            func correction(_ actual: Int, _ predicted: Double) -> Double {
                let ratio = Double(actual) / max(predicted, 1)
                return ratio > 1 ? ratio : 0.75 + 0.25 * ratio
            }
            let floor = placeholders && config.exactLayer ? config.placeholderRefineQP : config.qpFloor
            if any, motion {
                let target = Double(max(remaining, budget / 4, 512))
                // Content that is new to the codec and content that moves inside its picture cost by their size.
                // Every live cell that the codec already holds is also sharpened to the frame's quantiser.
                let textPixels = Double((newCells - newNaturalCells) * cell * cell), naturalPixels = Double(newNaturalCells * cell * cell)
                let movingPixels = Double((moving.count - newCells) * cell * cell)
                let units = videoCostEntering * textPixels + videoCostEnteringNatural * naturalPixels + videoCostMoving * movingPixels
                let held = levels
                // The finest quantiser at which all of that fits the target together.
                let finest = timestamp - lastMotionTime < 0.5 ? max(config.goodQP + 2, lastMotionQP - 3) : config.goodQP + 2
                var qp = config.qpCeiling
                if timestamp - lastMotionTime >= 0.5 { videoCredit = 0 }
                for candidate in min(finest, config.qpCeiling)..<config.qpCeiling
                where units * scale(candidate) + sharpening(held, to: candidate) <= target + videoCredit {
                    qp = candidate
                    break
                }
                let textBytes = videoCostEntering * textPixels * scale(qp), naturalBytes = videoCostEnteringNatural * naturalPixels * scale(qp)
                let movingBytes = videoCostMoving * movingPixels * scale(qp)
                var heldBytes = sharpening(held, to: qp)
                // The leftovers ride along if the frame has room for their sharpening. Otherwise they turn blank.
                let leftoverBytes = sharpening(leftovers, to: qp)
                if leftoverBytes > max(target, target - textBytes - naturalBytes - movingBytes - heldBytes) { blankLeftovers(finerThan: qp) } else { heldBytes += leftoverBytes }
                lastMotionQP = qp
                lastMotionTime = timestamp
                stats.videoTarget = Int(target)
                stats.videoExpected = [Int(textBytes), Int(naturalBytes), Int(movingBytes), Int(heldBytes)]
                stats.videoMovingCells = moving.count
                stats.videoNewCells = newCells
                videoPacket = try video.encode(mask, qp: qp, timestamp: timestamp)
                videoOwed = videoPacket.isEmpty
                owed.formUnion(moving)
                if !videoPacket.isEmpty {
                    videoCredit = min(target, max(0, videoCredit + target - Double(videoPacket.count)))
                    // Each part of the estimate takes the share of the correction that it had in the estimate.
                    let total = max(textBytes + naturalBytes + movingBytes + heldBytes, 1)
                    let learned = correction(videoPacket.count, total)
                    videoCostEntering = min(40, max(0.05, videoCostEntering * pow(learned, textBytes / total)))
                    videoCostEnteringNatural = min(40, max(0.05, videoCostEnteringNatural * pow(learned, naturalBytes / total)))
                    videoCostMoving = min(40, max(0.01, videoCostMoving * pow(learned, movingBytes / total)))
                    refineFactor = min(20, max(0.02, refineFactor * pow(learned, heldBytes / total)))
                    mark(Array(owed), qp, onlyBetter: false)
                    sharpened(to: qp)
                    owed.removeAll()
                    stats.videoQP = qp
                }
            } else if any, config.refine, worst > floor, remaining > 0 {
                // Nothing moves: sharpen the video cells as far as the refinement window pays for.
                // One refinement frame must not hold the link for long. A step that costs more than two windows waits for a faster link.
                let window = Double(max(remaining, Int(Double(rate) * config.refinementWindow)))
                var qp = worst - 1
                var predicted = 0.0
                let coarsest = leftovers.lastIndex { $0 > 0 } ?? 0
                if coarsest > worst, sharpening(leftovers, to: worst) <= 20 * window {
                    // The leftovers are coarser than what the client shows, and the next finer frame would sharpen all of them at once.
                    // Small frames bring them level first. The client sees no change from these frames.
                    qp = coarsest - 1
                    while qp > worst, sharpening(leftovers, to: qp - 1) <= window { qp -= 1 }
                    predicted = sharpening(leftovers, to: qp)
                } else {
                    // A link that cannot pay for the leftovers gives them up, as long as the visible cells are still coarse.
                    // Once those are good, the leftovers are worth more than the last steps: they make the next motion cheap and sharp.
                    if coarsest > worst { blankLeftovers(finerThan: worst) }
                    var held = levels
                    for level in 0..<52 { held[level] += leftovers[level] }
                    if sharpening(held, to: qp) > 2 * window, worst > config.goodQP + 6, sharpening(levels, to: qp) <= 2 * window {
                        blankLeftovers(finerThan: qp)
                        held = levels
                        for level in 0..<52 { held[level] += leftovers[level] }
                    }
                    if sharpening(held, to: qp) <= 2 * window {
                        while qp > max(floor, worst - 6), sharpening(held, to: qp - 1) <= window { qp -= 1 }
                        predicted = max(sharpening(held, to: qp), 1)
                    }
                }
                if predicted > 0 {
                    stats.videoTarget = Int(window)
                    stats.videoExpected = [0, 0, 0, Int(predicted)]
                    videoPacket = try video.encode(mask, qp: qp, timestamp: timestamp)
                    if !videoPacket.isEmpty {
                        refineFactor = min(20, max(0.02, refineFactor * correction(videoPacket.count, predicted)))
                        sharpened(to: qp)
                        stats.videoQP = qp
                    }
                }
            }
        }
        firstFrame = false
        guard !groups.isEmpty || !videoPacket.isEmpty else { return nil }

        var out = ByteWriter()
        out.u8(Op.magic)
        out.u8(Op.version)
        out.u32(sequence)
        out.u8(UInt8(vectors.count))
        for vector in vectors { out.u16(vector.dx); out.u16(vector.dy) }
        saves.sort { $0.tile < $1.tile }
        out.varint(saves.count)
        var lastSave = 0
        for save in saves { out.varint(save.tile - lastSave); out.varint(save.slot); lastSave = save.tile }
        out.varint(groups.count)
        for group in groups {
            out.varint(group.ops.count)
            out.append(group.ops)
            out.varint(group.raw.count)
            out.varint(group.packed?.count ?? 0)
            out.append(group.packed ?? group.raw)
        }
        stats.exactBytes = out.bytes.count
        out.varint(videoPacket.count)
        out.append(videoPacket)
        stats.videoBytes = videoPacket.count
        defer { sequence &+= 1 }
        return EncodedUpdate(sequence: sequence, bytes: out.bytes, stats: stats)
    }
}
