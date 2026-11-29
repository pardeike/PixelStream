import Foundation
import PixelStream

/// A codec arrangement under test. The runner only sees bytes going out and a picture coming back.
public protocol Pipeline: AnyObject {
    func encode(_ frame: PixelFrame, hints: FrameHints, budget: Int, rate: Int, timestamp: Double, tick: Int) throws -> (bytes: [UInt8], stats: UpdateStats)?
    func apply(_ bytes: [UInt8]) throws
    /// The picture on the phone at full source resolution.
    var display: PixelFrame { get }
}

func downsample2(_ source: PixelFrame, into target: PixelFrame) {
    for y in 0..<target.height {
        let a = source.pixels + (2 * y) * source.width, b = a + source.width
        let out = target.pixels + y * target.width
        for x in 0..<target.width {
            let p0 = a[2 * x], p1 = a[2 * x + 1], p2 = b[2 * x], p3 = b[2 * x + 1]
            let rb = ((p0 & 0x00FF_00FF) + (p1 & 0x00FF_00FF) + (p2 & 0x00FF_00FF) + (p3 & 0x00FF_00FF) + 0x0002_0002) >> 2 & 0x00FF_00FF
            let g = ((p0 & 0x0000_FF00) + (p1 & 0x0000_FF00) + (p2 & 0x0000_FF00) + (p3 & 0x0000_FF00) + 0x0000_0200) >> 2 & 0x0000_FF00
            out[x] = 0xFF00_0000 | rb | g
        }
    }
}

/// Bilinear 2x enlargement, as a phone shows a reduced stream.
func upsample2(_ source: PixelFrame, into target: PixelFrame) {
    @inline(__always) func mix(_ a: UInt32, _ b: UInt32, _ c: UInt32, _ d: UInt32, _ wa: UInt32, _ wb: UInt32, _ wc: UInt32, _ wd: UInt32) -> UInt32 {
        let rb = ((a & 0x00FF_00FF) * wa + (b & 0x00FF_00FF) * wb + (c & 0x00FF_00FF) * wc + (d & 0x00FF_00FF) * wd + 0x0008_0008) >> 4 & 0x00FF_00FF
        let g = ((a & 0x0000_FF00) * wa + (b & 0x0000_FF00) * wb + (c & 0x0000_FF00) * wc + (d & 0x0000_FF00) * wd + 0x0000_0800) >> 4 & 0x0000_FF00
        return 0xFF00_0000 | rb | g
    }
    for y in 0..<target.height {
        let sy = y / 2, other = min(max(sy + (y & 1 == 0 ? -1 : 1), 0), source.height - 1)
        let near = source.pixels + sy * source.width, far = source.pixels + other * source.width
        let out = target.pixels + y * target.width
        for x in 0..<target.width {
            let sx = x / 2, ox = min(max(sx + (x & 1 == 0 ? -1 : 1), 0), source.width - 1)
            out[x] = mix(near[sx], near[ox], far[sx], far[ox], 9, 3, 3, 1)
        }
    }
}

public struct PipelineSpec {
    public var name: String
    public var config = StreamConfig()
    public var chroma444 = true
    public var useHints = true
    public var baseline = false

    public init(name: String) { self.name = name }

    public static func named(_ name: String) -> PipelineSpec? {
        var spec = PipelineSpec(name: name)
        switch name {
        case "hybrid": break
        case "hybrid-nohints": spec.useHints = false
        case "hybrid-stale": spec.config.placeholderVideo = false
        case "hybrid-nocopy": spec.config.copy = false
        case "hybrid-nocache": spec.config.cache = false
        case "exact-only": spec.config.videoLayer = false
        case "video444": spec.config.exactLayer = false
        case "video420": spec.config.exactLayer = false; spec.chroma444 = false
        case "baseline": spec.baseline = true
        default: return nil
        }
        return spec
    }

    public static let allNames = ["hybrid", "hybrid-nohints", "hybrid-stale", "hybrid-nocopy", "hybrid-nocache", "exact-only", "video444", "video420", "baseline"]

    public func make(width: Int, height: Int) throws -> Pipeline {
        baseline ? try BaselinePipeline(width: width, height: height) : try StreamPipeline(width: width, height: height, spec: self)
    }
}

public final class StreamPipeline: Pipeline {
    let encoder: StreamEncoder
    let decoder: StreamDecoder
    let spec: PipelineSpec

    init(width: Int, height: Int, spec: PipelineSpec) throws {
        self.spec = spec
        let needsVideo = spec.config.videoLayer
        encoder = StreamEncoder(width: width, height: height, config: spec.config,
                                video: needsVideo ? try HEVCLayerEncoder(width: width, height: height, chroma444: spec.chroma444) : nil)
        decoder = StreamDecoder(width: width, height: height, config: spec.config, video: needsVideo ? HEVCLayerDecoder() : nil)
    }

    public func encode(_ frame: PixelFrame, hints: FrameHints, budget: Int, rate: Int, timestamp: Double, tick: Int) throws -> (bytes: [UInt8], stats: UpdateStats)? {
        var used = hints
        if !spec.useHints { used.vectors = [] }
        guard let update = try encoder.encode(frame, hints: used, budget: budget, rate: rate, timestamp: timestamp) else { return nil }
        return (update.bytes, update.stats)
    }

    public func apply(_ bytes: [UInt8]) throws { try decoder.apply(bytes) }
    public var display: PixelFrame { decoder.frame }
}

/// A conventional design for comparison: half resolution, 4:2:0, 15 frames per second, and one exact picture
/// 400 ms after the screen stops changing. It uses this lab's quantiser control, so it is an optimistic stand-in.
public final class BaselinePipeline: Pipeline {
    let videoEncoder: StreamEncoder, videoDecoder: StreamDecoder
    let exactEncoder: StreamEncoder, exactDecoder: StreamDecoder
    let small: PixelFrame, previous: PixelFrame
    public let display: PixelFrame
    var quiet = 0
    var exactShown = false

    init(width: Int, height: Int) throws {
        var video = StreamConfig()
        video.exactLayer = false
        video.refine = false
        var exact = StreamConfig()
        exact.videoLayer = false
        exact.copy = false
        exact.cache = false
        let w = width / 2, h = height / 2
        videoEncoder = StreamEncoder(width: w, height: h, config: video, video: try HEVCLayerEncoder(width: w, height: h, chroma444: false))
        videoDecoder = StreamDecoder(width: w, height: h, config: video, video: HEVCLayerDecoder())
        exactEncoder = StreamEncoder(width: w, height: h, config: exact)
        exactDecoder = StreamDecoder(width: w, height: h, config: exact)
        small = PixelFrame(width: w, height: h)
        previous = PixelFrame(width: w, height: h)
        display = PixelFrame(width: width, height: height)
    }

    public func encode(_ frame: PixelFrame, hints: FrameHints, budget: Int, rate: Int, timestamp: Double, tick: Int) throws -> (bytes: [UInt8], stats: UpdateStats)? {
        downsample2(frame, into: small)
        let changed = memcmp(small.pixels, previous.pixels, small.count * 4) != 0
        if changed {
            quiet = 0
            guard tick % 4 == 0 else { return nil }
            previous.pixels.update(from: small.pixels, count: small.count)
            guard let update = try videoEncoder.encode(small, budget: budget, rate: rate, timestamp: timestamp) else { return nil }
            return ([0] + update.bytes, update.stats)
        }
        quiet += 1
        guard quiet == 24 else { return nil }
        guard let update = try exactEncoder.encode(small, budget: 1 << 28, rate: rate, timestamp: timestamp) else { return nil }
        return ([1] + update.bytes, update.stats)
    }

    public func apply(_ bytes: [UInt8]) throws {
        if bytes[0] == 0 {
            try videoDecoder.apply(Array(bytes.dropFirst()))
            upsample2(videoDecoder.frame, into: display)
        } else {
            try exactDecoder.apply(Array(bytes.dropFirst()))
            upsample2(exactDecoder.frame, into: display)
        }
    }
}

public struct LinkSpec: Codable {
    public var kbps: Int
    public var delayMs: Double
    public init(kbps: Int, delayMs: Double) { self.kbps = kbps; self.delayMs = delayMs }
}

public struct RunResult: Codable {
    public var workload = "", pipeline = ""
    public var kbps = 0
    public var delayMs = 0.0
    /// Bitrate that the run used on average, in kbit/s.
    public var usedKbps = 0.0
    /// Mean and 5th-percentile PSNR of the phone picture against the Mac picture at the same instant, capped at 60 dB.
    public var livePSNR = 0.0, livePSNRp5 = 0.0
    /// Mean share of pixels that are bit-exact at the same instant, and the share of display ticks that are exact everywhere.
    public var exactPixels = 0.0, exactTicks = 0.0
    /// The same two measures against the Mac frame that the phone picture was made from, so without the effect of delay.
    public var fidelityPSNR = 0.0, fidelityPSNRp5 = 0.0, fidelityExact = 0.0
    public var latencyP50 = 0.0, latencyP95 = 0.0
    /// Milliseconds from the last screen change until the phone picture is bit-exact, or reaches 45 dB. -1 means never.
    public var settleExactMs = -1.0, settle45Ms = -1.0
    public var updatesPerSecond = 0.0
    public var encodeP50 = 0.0, encodeP95 = 0.0, decodeP50 = 0.0, decodeP95 = 0.0
    public var startupSeconds = 0.0, startupUsableSeconds = 0.0, startupKB = 0.0
    public var exactKB = 0.0, videoKB = 0.0
    public var copyMP = 0.0, cacheMP = 0.0, freshMP = 0.0
    public var seriesKB = [Double](), seriesPSNR = [Double](), seriesExact = [Double](), seriesFidelity = [Double]()
}

/// Sum of squared channel errors and the number of differing pixels.
func compare(_ a: PixelFrame, _ b: PixelFrame) -> (sse: Double, differing: Int) {
    var sse: UInt64 = 0
    var differing = 0
    for index in 0..<a.count {
        let p = a.pixels[index], q = b.pixels[index]
        if p == q { continue }
        differing += 1
        let db = Int(p & 0xFF) - Int(q & 0xFF), dg = Int((p >> 8) & 0xFF) - Int((q >> 8) & 0xFF), dr = Int((p >> 16) & 0xFF) - Int((q >> 16) & 0xFF)
        sse += UInt64(db * db + dg * dg + dr * dr)
    }
    return (Double(sse), differing)
}

func percentile(_ values: [Double], _ fraction: Double) -> Double {
    guard !values.isEmpty else { return 0 }
    let sorted = values.sorted()
    return sorted[min(sorted.count - 1, Int(Double(sorted.count) * fraction))]
}

public struct Snapshot {
    public var frame: Int
    public var directory: String
    public init(frame: Int, directory: String) { self.frame = frame; self.directory = directory }
}

/// One character for each 64-pixel tile: "." is exact, a digit is the PSNR in steps of 5 dB (9 is 45 dB or more).
public func tileMap(_ display: PixelFrame, _ source: PixelFrame, tile: Int = 64) -> String {
    var lines = [String]()
    for top in stride(from: 0, to: source.height, by: tile) {
        var line = ""
        for left in stride(from: 0, to: source.width, by: tile) {
            var sse = 0.0
            var count = 0
            for y in top..<min(top + tile, source.height) {
                for x in left..<min(left + tile, source.width) {
                    let p = display.pixels[y * source.width + x], q = source.pixels[y * source.width + x]
                    count += 3
                    if p == q { continue }
                    for shift in [UInt32(0), 8, 16] { let d = Double(Int((p >> shift) & 0xFF) - Int((q >> shift) & 0xFF)); sse += d * d }
                }
            }
            line += sse == 0 ? "." : String(min(9, max(0, Int(10 * log10(255.0 * 255 * Double(count) / sse) / 5))))
        }
        lines.append(line)
    }
    return lines.joined(separator: "\n")
}

/// Runs one workload through one pipeline over a link of fixed rate and delay.
///
/// The link is a single queue: an update leaves when the bytes before it have left, at the link rate, and arrives
/// one delay later. The encoder gets one tick of link capacity as its budget and none while the queue is behind.
public func run(workload: Workload, spec: PipelineSpec, link: LinkSpec, snapshot: Snapshot? = nil, traced: Bool = false) throws -> RunResult {
    let desktop = StandardDesktop()
    var hints = workload.step(0, desktop)
    var source = desktop.scene.render()
    let pipeline = try spec.make(width: source.width, height: source.height)
    let rate = link.kbps * 1000 / 8
    let tick = 1.0 / 60
    var time = 0.0
    var linkFreeAt = 0.0
    var flight = [(arrival: Double, captured: Double, tick: Int, bytes: [UInt8])]()
    var history = [Int: PixelFrame]()
    var shownTick = -1
    var shownSource: PixelFrame?
    var encodeEstimate = 0.0
    var trace = [String]()
    var latencies = [Double](), encodeTimes = [Double](), decodeTimes = [Double]()
    var result = RunResult()
    result.workload = workload.name
    result.pipeline = spec.name
    result.kbps = link.kbps
    result.delayMs = link.delayMs
    var tickIndex = 0
    var applied = 0

    func deliver() throws {
        while let first = flight.first, first.arrival <= time {
            let started = CFAbsoluteTimeGetCurrent()
            try pipeline.apply(first.bytes)
            let seconds = CFAbsoluteTimeGetCurrent() - started
            decodeTimes.append(seconds * 1000)
            latencies.append((first.arrival + seconds - first.captured) * 1000)
            applied += 1
            shownTick = first.tick
            if let frame = history[first.tick] { shownSource = frame }
            flight.removeFirst()
        }
    }

    /// Returns the bytes put on the link, or nil when nothing was sent.
    func send() throws -> (Int, UpdateStats)? {
        // An update starts on the link when its encode ends. From then on it may fill one tick, minus what is still queued.
        let budget = (tick - max(0, linkFreeAt - (time + encodeEstimate))) * Double(rate)
        guard budget >= 300 else { return nil }
        let started = CFAbsoluteTimeGetCurrent()
        let update = try pipeline.encode(source, hints: hints, budget: Int(budget), rate: rate, timestamp: time, tick: tickIndex)
        let seconds = CFAbsoluteTimeGetCurrent() - started
        guard let update else { return nil }
        encodeEstimate = encodeEstimate == 0 ? seconds : 0.8 * encodeEstimate + 0.2 * seconds
        encodeTimes.append(seconds * 1000)
        let start = max(time + seconds, linkFreeAt)
        linkFreeAt = start + Double(update.bytes.count) / Double(rate)
        flight.append((linkFreeAt + link.delayMs / 1000, time, tickIndex, update.bytes))
        if traced {
            let s = update.stats
            trace.append(String(format: "tick %4d budget %6d bytes %6d exact %6d video %6d qp %2d changed %4d copy %7d cache %7d fresh %7d vtiles %4d placeholders %4d vectors %d enc %.1f ms",
                                tickIndex, Int(budget), update.bytes.count, s.exactBytes, s.videoBytes, s.videoQP, s.changedTiles, s.copyPixels, s.cachePixels, s.freshPixels,
                                s.videoTiles, s.placeholderTiles, s.vectors, seconds * 1000))
        }
        return (update.bytes.count, update.stats)
    }

    // Start-up: the first picture travels over the same link until nothing is left to send.
    var quiet = 0
    var startupBytes = 0
    var usable = -1.0
    while tickIndex < 60 * 40 {
        try deliver()
        if let (bytes, _) = try send() { startupBytes += bytes; quiet = 0 } else { quiet += 1 }
        if usable < 0, tickIndex % 6 == 0 {
            let (sse, _) = compare(pipeline.display, source)
            if sse == 0 || 10 * log10(255.0 * 255 * Double(source.count * 3) / sse) >= 30 { usable = time }
        }
        tickIndex += 1
        time += tick
        if quiet >= 8, flight.isEmpty { break }
    }
    result.startupSeconds = time
    result.startupUsableSeconds = usable < 0 ? time : usable
    result.startupKB = Double(startupBytes) / 1000
    latencies.removeAll()
    encodeTimes.removeAll()
    decodeTimes.removeAll()
    applied = 0

    var totalBytes = 0
    var psnrs = [Double](), fidelities = [Double]()
    var fidelityExact = 0.0
    if traced { trace.append("--- workload starts at tick \(tickIndex)") }
    for index in 0..<workload.frames {
        hints = workload.step(index, desktop)
        source = desktop.scene.render()
        history[tickIndex] = source.copy()
        history[tickIndex - 90] = nil
        try deliver()
        var sent = 0
        if let (bytes, stats) = try send() {
            sent = bytes
            totalBytes += bytes
            result.exactKB += Double(stats.exactBytes) / 1000
            result.videoKB += Double(stats.videoBytes) / 1000
            result.copyMP += Double(stats.copyPixels) / 1e6
            result.cacheMP += Double(stats.cachePixels) / 1e6
            result.freshMP += Double(stats.freshPixels) / 1e6
        }
        let (sse, differing) = compare(pipeline.display, source)
        let psnr = sse == 0 ? 60 : min(60, 10 * log10(255.0 * 255 * Double(source.count * 3) / sse))
        psnrs.append(psnr)
        result.seriesKB.append(Double(sent) / 1000)
        result.seriesPSNR.append((psnr * 10).rounded() / 10)
        result.seriesExact.append((1000 * (1 - Double(differing) / Double(source.count))).rounded() / 1000)
        // Before the first update of the workload arrives, the phone still shows the settled start picture.
        if shownSource == nil { shownSource = history[tickIndex] }
        let shown = shownSource!
        let (shownSSE, shownDiffering) = compare(pipeline.display, shown)
        let fidelity = shownSSE == 0 ? 60 : min(60, 10 * log10(255.0 * 255 * Double(source.count * 3) / shownSSE))
        fidelities.append(fidelity)
        fidelityExact += 1 - Double(shownDiffering) / Double(source.count)
        result.seriesFidelity.append((fidelity * 10).rounded() / 10)
        if index >= workload.lastChange {
            let elapsed = Double(index - workload.lastChange) * tick * 1000
            if result.settleExactMs < 0, differing == 0 { result.settleExactMs = elapsed }
            if result.settle45Ms < 0, psnr >= 45 { result.settle45Ms = elapsed }
        }
        if let snapshot, snapshot.frame == index, snapshot.directory == "map" {
            print("fidelity map, workload frame \(index), shown tick \(shownTick) at tick \(tickIndex):\n" + tileMap(pipeline.display, shown))
        } else if let snapshot, snapshot.frame == index {
            writePNG(source, to: "\(snapshot.directory)/\(workload.name)-\(index)-source.png")
            writePNG(pipeline.display, to: "\(snapshot.directory)/\(workload.name)-\(index)-\(spec.name)-\(link.kbps).png")
        }
        tickIndex += 1
        time += tick
    }
    let seconds = Double(workload.frames) * tick
    result.usedKbps = Double(totalBytes) * 8 / seconds / 1000
    result.livePSNR = psnrs.reduce(0, +) / Double(psnrs.count)
    result.livePSNRp5 = percentile(psnrs, 0.05)
    result.exactPixels = result.seriesExact.reduce(0, +) / Double(result.seriesExact.count)
    result.fidelityPSNR = fidelities.reduce(0, +) / Double(fidelities.count)
    result.fidelityPSNRp5 = percentile(fidelities, 0.05)
    result.fidelityExact = fidelityExact / Double(fidelities.count)
    if traced { print(trace.joined(separator: "\n")) }
    result.exactTicks = Double(result.seriesExact.filter { $0 == 1 }.count) / Double(result.seriesExact.count)
    result.latencyP50 = percentile(latencies, 0.5)
    result.latencyP95 = percentile(latencies, 0.95)
    result.updatesPerSecond = Double(applied) / (Double(max(workload.lastChange, 1)) * tick)
    result.encodeP50 = percentile(encodeTimes, 0.5)
    result.encodeP95 = percentile(encodeTimes, 0.95)
    result.decodeP50 = percentile(decodeTimes, 0.5)
    result.decodeP95 = percentile(decodeTimes, 0.95)
    return result
}
