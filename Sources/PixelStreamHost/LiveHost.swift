#if os(macOS)
import Foundation
import Network
import PixelStream

/// What a host streams: frames of one size, a pointer, and a place for the viewer's input. The host calls it on `LiveHost.queue`.
public protocol LiveSource: AnyObject {
    /// The stream's size in pixels.
    var width: Int { get }
    var height: Int { get }
    /// The newest frame, or nil when nothing changed since the last call.
    func next() -> (frame: PixelFrame, hints: FrameHints)?
    /// One input event of the viewer.
    func input(_ event: InputEvent)
    /// Where the pointer is in the stream, from 0 to 1.
    var pointer: (x: Float, y: Float) { get }
    /// Stream pixels per point of the display.
    var pointScale: Double { get }
    /// The pointer's current picture.
    func cursorShape() -> CursorShape?
    /// True while a replayed button or key is down.
    var holdsInput: Bool { get }
    /// Lets go of every button and key. The host calls it when the viewer left or fell silent.
    func releaseInput()
}

/// What a source does with the viewer's input.
public enum InputMode {
    /// Nothing reaches the Mac.
    case none
    /// The events drive the Mac.
    case replay
}

/// One line of telemetry per second: what the live link did and what the phone reported back.
public struct LiveSample: Codable {
    public var second = 0
    public var updates = 0
    public var kbps = 0.0
    public var latencyP50 = 0.0, latencyP95 = 0.0, latencyMax = 0.0
    public var encodeP50 = 0.0
    public var decodeMean = 0.0, presentMean = 0.0
    public var exactTiles = 0.0
    public var verifyPassed = 0, verifyFailed = 0
    public var hardwareDecode = false
    public var capturedFrames = 0
    /// Datagram transport only: the sender's rate estimate, the measured queueing delay and cumulative packet counts.
    public var rateKbps = 0.0, queueDelayMs = 0.0
    public var packets = 0, resent = 0, recoveredByParity = 0, dropped = 0
    /// The host's estimate of the path from acknowledgements: delivery rate, smallest delay and bytes not yet acknowledged.
    public var estimateKbps = 0.0, pathDelayMs = 0.0
    public var inFlightBytes = 0
    public var startingUp = false
    /// Input events from the viewer in this second.
    public var inputs = 0
}

/// Serves one viewer. The update rate follows the configured ceiling and the measured path.
///
/// The standalone listener admits a viewer after key authentication and a hello message.
/// A later viewer with the key can replace the active viewer.
public final class LiveHost {
    /// The queue of every host. Sources get their calls on it.
    public static let queue = DispatchQueue(label: "pixelstream.host", qos: .userInteractive)
    let queue = LiveHost.queue
    let source: LiveSource
    /// Reports every input event through `onEvent`. For tests of a viewer.
    public var logsInput = false
    var inputsApplied: UInt32 = 0
    var appliedAtLastTick: UInt32 = 0
    var lastInput = 0.0
    var inputs = 0
    var cursorSent: (x: Float, y: Float, applied: UInt32, shape: UInt64)?
    var shapesSent = Set<UInt64>()
    private enum Endpoint {
        case listener(port: UInt16, key: Data)
        case channel(MessageChannel)
    }
    private let endpoint: Endpoint
    private var suppliedChannelStarted = false
    /// Set it before starting a standalone listener. The viewer must use the same transport.
    public var transport = LiveTransport.datagram
    /// Maximum updates per second, from 1 to 60. Set before starting the host.
    public var maximumFramesPerSecond = 60
    private var updateInterval = 1.0 / 60
    /// A bottleneck in front of the socket, for measurements on a perfect network. Set it before `start`.
    /// TLS over TCP emulates the rate and the delay only.
    public var emulation: LinkEmulation?
    /// The emulated bottleneck in bytes per second. Zero sends straight to the socket.
    var linkRate: Int { (emulation?.kbps ?? 0) * 125 }
    var delay: Double { (emulation?.delayMs ?? 0) / 1000 }
    /// Paces at the emulated bottleneck's rate instead of the measured one: the result with perfect knowledge of the link.
    public var fixedRate = false
    var path = PathEstimator()
    var lastPing = 0.0
    /// Datagram transport: the channel's message sequences that an update had to wait for.
    var waitedFor = [UInt32: (first: UInt32, last: UInt32)]()
    var config: StreamConfig
    let chroma444: Bool
    var listener: NWListener?
    var channel: MessageChannel?
    /// Connections that have not sent a message yet. Their handshake may still run, or may never end.
    var candidates = [MessageChannel]()
    var encoder: StreamEncoder?
    var timer: DispatchSourceTimer?
    var last: (frame: PixelFrame, hints: FrameHints)?
    private var exactPictureSettled = false
    var linkFreeAt = 0.0
    var encodeEstimate = 0.0
    var inFlight = [UInt32: Int]()
    var sinceVerify = 0
    // Telemetry of the running second.
    var second = 0
    var secondStart = 0.0
    var sent = 0, sentBytes = 0
    var latencies = [Double](), encodes = [Double](), decodes = [Double](), presents = [Double]()
    var verifyPassed = 0, verifyFailed = 0
    var hardware = false
    /// Called on the host queue once a second while a viewer is connected.
    public var onSample: ((LiveSample) -> Void)?
    /// Called on the host queue with one line of text when something happens: a viewer connects, a failure, an input event.
    public var onEvent: ((String) -> Void)?

    /// - Parameters:
    ///   - key: The session key, as from `SessionKey.random()`. The viewer needs the same key.
    ///   - chroma444: Full colour resolution in the video layer. Viewers without a 4:4:4 hardware decoder decode it in software.
    public convenience init(source: LiveSource, port: UInt16 = 7447, key: Data,
                            config: StreamConfig = StreamConfig(), chroma444: Bool = true) {
        self.init(source: source, endpoint: .listener(port: port, key: key), config: config, chroma444: chroma444)
    }

    /// Serves one viewer on a channel that the caller secures. Create a fresh host and channel
    /// for each session. The channel's methods and callbacks run on `LiveHost.queue`.
    public convenience init(source: LiveSource, channel: MessageChannel,
                            config: StreamConfig = StreamConfig(), chroma444: Bool = true) {
        self.init(source: source, endpoint: .channel(channel), config: config, chroma444: chroma444)
    }

    private init(source: LiveSource, endpoint: Endpoint, config: StreamConfig, chroma444: Bool) {
        self.source = source
        self.endpoint = endpoint
        self.config = config
        self.chroma444 = chroma444
    }

    /// Starts the listener or supplied channel. The stream starts when a viewer says hello.
    public func start() throws {
        switch endpoint {
        case .listener(let port, let key):
            let parameters = transport == .tcp ? LiveChannel.parameters(key: key) : DatagramChannel.parameters(key: key)
            let listener = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: port)!)
            listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
            listener.stateUpdateHandler = { [weak self] state in
                if case .failed(let error) = state { self?.onEvent?("listener failed: \(error)") }
            }
            listener.start(queue: queue)
            self.listener = listener
        case .channel(let channel):
            queue.async { [self] in
                guard !suppliedChannelStarted else { return }
                suppliedChannelStarted = true
                accept(channel, peer: "supplied channel")
            }
        }
    }

    /// Stops listening, drops the viewer and releases its input.
    public func stop() {
        queue.async { [self] in
            listener?.cancel()
            listener = nil
            let waiting = candidates
            candidates.removeAll()
            waiting.forEach { $0.cancel() }
            dropClient()
        }
    }

    private func dropClient() {
        let client = channel
        channel = nil
        timer?.cancel()
        timer = nil
        encoder = nil
        source.releaseInput()
        client?.cancel()
    }

    private func accept(_ connection: NWConnection) {
        let candidate: MessageChannel = transport == .tcp ? LiveChannel(connection: connection, queue: queue)
            : DatagramChannel(connection: connection, queue: queue, emulation: emulation)
        accept(candidate, peer: String(describing: connection.endpoint))
    }

    private func accept(_ candidate: MessageChannel, peer: String) {
        // A candidate stays separate until its first authenticated hello arrives.
        if candidates.count >= 8 { candidates.removeFirst().cancel() }
        candidates.append(candidate)
        candidate.onMessage = { [weak self, weak candidate] type, payload in
            guard let self, let candidate else { return }
            if candidate !== self.channel {
                guard type == .hello, self.candidates.contains(where: { $0 === candidate }) else { return }
                self.dropClient()
                self.candidates.removeAll { $0 === candidate }
                self.channel = candidate
                self.onEvent?("client connected from \(peer)")
            }
            self.handle(type, payload)
        }
        candidate.onState = { [weak self, weak candidate] state in
            guard let self, let candidate else { return }
            switch state {
            case .failed(let error):
                self.channelEnded(candidate, reason: "connection failed: \(error)")
            case .cancelled:
                self.channelEnded(candidate, reason: "connection closed")
            default:
                break
            }
        }
        candidate.start()
    }

    private func channelEnded(_ candidate: MessageChannel, reason: String) {
        candidates.removeAll { $0 === candidate }
        guard candidate === channel else { return }
        dropClient()
        onEvent?(reason)
    }

    private func handle(_ type: LiveMessage, _ payload: [UInt8]) {
        guard type == .hello ? encoder == nil : encoder != nil else { return }
        var reader = LiveReader(payload)
        switch type {
        case .hello:
            let version = reader.u8()
            let drawableWidth = reader.u16(), drawableHeight = reader.u16()
            var message = LiveWriter()
            message.u8(liveProtocolVersion)
            guard version == liveProtocolVersion else {
                // The viewer reads this host's version from the answer and reports the mismatch to its user.
                onEvent?("the viewer speaks protocol version \(version), this host \(liveProtocolVersion)")
                channel?.send(.config, message.bytes)
                return
            }
            onEvent?("client drawable \(drawableWidth)x\(drawableHeight), stream \(source.width)x\(source.height)")
            message.u16(source.width); message.u16(source.height); message.u16(config.tile); message.u16(config.minBlock); message.u16(config.cacheSlots)
            channel?.send(.config, message.bytes)
            do {
                let video = config.videoLayer ? try HEVCLayerEncoder(width: source.width, height: source.height, chroma444: chroma444) : nil
                encoder = StreamEncoder(width: source.width, height: source.height, config: config, video: video)
            } catch {
                onEvent?("encoder failed: \(error)")
                return
            }
            linkFreeAt = 0
            inputsApplied = 0
            appliedAtLastTick = 0
            cursorSent = nil
            shapesSent.removeAll()
            source.releaseInput()
            waitedFor.removeAll()
            path = PathEstimator()
            inFlight.removeAll()
            last = nil
            exactPictureSettled = false
            secondStart = CFAbsoluteTimeGetCurrent()
            let rate = max(1, min(60, maximumFramesPerSecond))
            let interval = (1_000_000_000 + rate - 1) / rate
            updateInterval = Double(interval) / 1_000_000_000
            let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
            timer.schedule(deadline: .now(), repeating: .nanoseconds(interval), leeway: .microseconds(500))
            timer.setEventHandler { [weak self] in self?.tick() }
            timer.resume()
            self.timer = timer
        case .ack:
            let sequence = reader.u32(), captured = reader.f64()
            let decodeMs = Double(reader.f32()), presentMs = Double(reader.f32())
            hardware = reader.u8() == 1
            inFlight[sequence] = nil
            let waited = waitedFor.removeValue(forKey: sequence)
            let delayedByLoss = waited.map { (channel as? DatagramChannel)?.neededRepeat(from: $0.first, through: $0.last) ?? false } ?? false
            path.acknowledged(sequence, now: CFAbsoluteTimeGetCurrent(), delayedByLoss: delayedByLoss)
            latencies.append((CFAbsoluteTimeGetCurrent() - captured) * 1000)
            decodes.append(decodeMs)
            presents.append(presentMs)
        case .input:
            guard let event = InputEvent(encoded: payload) else { break }
            inputsApplied &+= 1
            inputs += 1
            lastInput = CFAbsoluteTimeGetCurrent()
            if logsInput { onEvent?("input \(event)") }
            source.input(event)
        case .pong:
            let now = CFAbsoluteTimeGetCurrent()
            path.measuredDelay(now - reader.f64(), now: now)
        case .verified:
            _ = reader.u32()
            if reader.u8() == 1 { verifyPassed += 1 } else { verifyFailed += 1 }
        default:
            break
        }
    }

    private func tick() {
        guard let channel, let encoder else { return }
        let now = CFAbsoluteTimeGetCurrent()
        if let fresh = source.next() {
            last = fresh
            exactPictureSettled = false
        }
        sendCursor(now)
        report(now)
        guard let last else { return }
        // The path delay comes from a small round trip while nothing else is on the way. The emulated link delays it like an update.
        if path.inFlightCount == 0, now - lastPing >= 1 {
            lastPing = now
            if let datagram = channel as? DatagramChannel {
                datagram.onRoundTrip = { [weak self] roundTrip in self?.path.measuredDelay(roundTrip, now: CFAbsoluteTimeGetCurrent()) }
                datagram.probe()
            } else {
                var ping = LiveWriter()
                ping.f64(now)
                queue.asyncAfter(deadline: .now() + (linkRate > 0 ? delay : 0)) { [weak self, weak channel] in
                    guard let self, let channel, self.channel === channel else { return }
                    channel.send(.ping, ping.bytes)
                }
            }
        }
        // The datagram transport emulates its own bottleneck. It sends its fragments four times faster than the updates come:
        // a large update must reach the bottleneck quickly, or the estimate would measure this pacer and not the path.
        let measured = !fixedRate
        path.fixedPacing = measured ? nil : Double(linkRate)
        let pacing = path.pacingRate(now: now)
        (channel as? DatagramChannel)?.pace = pacing * 4
        let planning = measured ? Int(path.rate) : Int(pacing)
        let emulated = transport == .tcp && linkRate > 0
        // One update fills the pace until the next update can start. On a slow path that is at least one packet.
        let period = max(updateInterval, encodeEstimate, min(0.25, 1200 / pacing))
        let slack = 0.25 * period
        let budget = path.budget(start: now + encodeEstimate, period: period, now: now)
        guard budget >= 300 else { return }
        // The receiver and the path set the pace: while they are behind, the host skips frames instead of queueing them.
        if measured {
            guard path.hasRoom(now: now) else { return }
        } else {
            guard inFlight.count <= 2 + Int(((transport == .tcp ? delay : 0) * 60).rounded(.up)) else { return }
        }
        if exactPictureSettled {
            path.nothingToSend(now: now, slack: slack)
            return
        }
        do {
            guard let update = try encoder.encode(last.frame, hints: last.hints, budget: Int(budget), rate: planning, timestamp: now) else {
                exactPictureSettled = encoder.hasSettledExactPicture
                path.nothingToSend(now: now, slack: slack)
                return
            }
            let seconds = CFAbsoluteTimeGetCurrent() - now
            encodeEstimate = encodeEstimate == 0 ? seconds : 0.8 * encodeEstimate + 0.2 * seconds
            encodes.append(seconds * 1000)
            let ready = now + seconds
            path.sent(update.sequence, bytes: update.bytes.count, now: ready, slack: slack)
            if update.bytes.count > 8 * Int(budget), update.bytes.count > 20_000 {
                let stats = update.stats
                onEvent?("large update \(update.bytes.count) bytes for budget \(Int(budget)): exact \(stats.exactBytes), video \(stats.videoBytes) at quantiser \(stats.videoQP) for target \(stats.videoTarget), expected text/natural/motion/sharpening \(stats.videoExpected), cells moving \(stats.videoMovingCells) new \(stats.videoNewCells)")
            }
            var wait = 0.0
            if emulated {
                linkFreeAt = max(ready, linkFreeAt) + Double(update.bytes.count) / Double(linkRate)
                wait = linkFreeAt + delay - ready
            }
            var message = LiveWriter()
            message.u32(update.sequence)
            message.f64(now)
            message.bytes.append(contentsOf: update.bytes)
            inFlight[update.sequence] = update.bytes.count
            sent += 1
            sentBytes += update.bytes.count
            sinceVerify += 1
            var verify: [UInt8]?
            if sinceVerify >= 30 {
                sinceVerify = 0
                let (bits, hash) = encoder.verification()
                var check = LiveWriter()
                check.u32(update.sequence)
                check.u64(hash)
                check.bytes.append(contentsOf: bits)
                verify = check.bytes
            }
            let payload = message.bytes
            if let datagram = channel as? DatagramChannel {
                let first = datagram.deliveredByPeer
                channel.send(.update, payload)
                waitedFor[update.sequence] = (first, datagram.lastSentSequence)
                if let verify { channel.send(.verify, verify) }
            } else {
                queue.asyncAfter(deadline: .now() + wait) { [weak self, weak channel] in
                    guard let self, let channel, self.channel === channel else { return }
                    channel.send(.update, payload)
                    if let verify { channel.send(.verify, verify) }
                }
            }
        } catch {
            onEvent?("encode failed: \(error)")
        }
    }

    /// Tells the viewer where the pointer is and what it looks like. The position goes out only while no input arrives:
    /// a viewer in motion knows its pointer better than the host. The count is the one of the tick before, because an event
    /// that the host has just posted has not moved the system's pointer yet.
    private func sendCursor(_ now: Double) {
        // A viewer that holds a key or a button says so every 0.3 s. Silence means that it is gone.
        if source.holdsInput, now - lastInput > 1.5 {
            source.releaseInput()
            onEvent?("input released: the viewer is silent")
        }
        let applied = appliedAtLastTick, quiet = inputsApplied == appliedAtLastTick
        appliedAtLastTick = inputsApplied
        let place = source.pointer, shape = source.cursorShape()
        let id = shape?.id ?? 0
        if let sent = cursorSent {
            guard quiet || id != sent.shape else { return }
            guard place.x != sent.x || place.y != sent.y || applied != sent.applied || id != sent.shape else { return }
        }
        var state = CursorState(x: place.x, y: place.y, appliedInputs: applied, scale: Float(source.pointScale), shapeID: id)
        if let shape, !shapesSent.contains(id) {
            if shapesSent.count >= cursorShapeMemory { shapesSent.removeAll() }
            shapesSent.insert(id)
            state.shape = shape
        }
        channel?.send(.cursor, state.encoded)
        cursorSent = (place.x, place.y, applied, id)
    }

    private func percentile(_ values: [Double], _ fraction: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        return sorted[min(sorted.count - 1, Int(Double(sorted.count) * fraction))]
    }

    private func report(_ now: Double) {
        guard now - secondStart >= 1 else { return }
        var sample = LiveSample()
        sample.second = second
        sample.updates = sent
        sample.kbps = Double(sentBytes) * 8 / 1000 / (now - secondStart)
        sample.latencyP50 = percentile(latencies, 0.5)
        sample.latencyP95 = percentile(latencies, 0.95)
        sample.latencyMax = latencies.max() ?? 0
        sample.encodeP50 = percentile(encodes, 0.5)
        sample.decodeMean = decodes.isEmpty ? 0 : decodes.reduce(0, +) / Double(decodes.count)
        sample.presentMean = presents.isEmpty ? 0 : presents.reduce(0, +) / Double(presents.count)
        if let encoder { sample.exactTiles = 1 - Double(encoder.inexactTiles) / Double(encoder.grid.count) }
        sample.verifyPassed = verifyPassed
        sample.verifyFailed = verifyFailed
        sample.hardwareDecode = hardware
        sample.capturedFrames = (source as? DisplaySource)?.capturedFrames ?? 0
        sample.estimateKbps = path.rate * 8 / 1000
        sample.pathDelayMs = path.minDelay * 1000
        sample.inFlightBytes = path.inFlightBytes
        sample.startingUp = path.startingUp
        sample.inputs = inputs
        inputs = 0
        if let datagram = channel as? DatagramChannel {
            sample.rateKbps = datagram.stats.rateKbps
            sample.queueDelayMs = datagram.stats.queueDelayMs
            sample.packets = datagram.stats.packetsSent
            sample.resent = datagram.stats.packetsResent
            sample.recoveredByParity = datagram.stats.recoveredByParity
            sample.dropped = datagram.stats.packetsDroppedByEmulation
        }
        onSample?(sample)
        second += 1
        secondStart = now
        sent = 0
        sentBytes = 0
        latencies.removeAll(keepingCapacity: true)
        encodes.removeAll(keepingCapacity: true)
        decodes.removeAll(keepingCapacity: true)
        presents.removeAll(keepingCapacity: true)
    }
}
#endif
