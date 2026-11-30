import CoreVideo
import Foundation
import Network

/// The version of the messages below and of the update format. Host and viewer must have the same one.
public let liveProtocolVersion: UInt8 = 1

/// How messages travel between host and viewer. Both ends must use the same transport.
public enum LiveTransport: String, Sendable {
    /// DTLS datagrams with loss repair above them. The default: one lost packet does not hold back what follows.
    case datagram
    /// TLS over TCP.
    case tcp
}

/// The pre-shared key of a session: 32 random bytes. Whoever holds it can watch and, if the host allows input, control the Mac.
public enum SessionKey {
    /// A new key from the system's random number generator.
    public static func random() -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<32).map { _ in UInt8.random(in: 0...255, using: &generator) })
    }

    public static func hex(_ key: Data) -> String { key.map { String(format: "%02x", $0) }.joined() }

    /// The key from its 64 hexadecimal digits, or nil.
    public static func data(hex text: String) -> Data? {
        let digits = Array(text.utf8)
        guard digits.count == 64 else { return nil }
        var bytes = [UInt8]()
        for index in stride(from: 0, to: digits.count, by: 2) {
            guard let byte = UInt8(String(decoding: digits[index..<index + 2], as: UTF8.self), radix: 16) else { return nil }
            bytes.append(byte)
        }
        return Data(bytes)
    }
}

/// Messages between host and viewer. Each has one type byte and a payload. Numbers are little-endian.
public enum LiveMessage: UInt8 {
    /// Client to host: `u8` protocol version, then drawable width and height as two `u16`.
    case hello = 1
    /// Host to client: `u8` protocol version, then stream width, height, tile, minimum block, cache slots as `u16` each.
    case config = 2
    /// Host to client: `u32` sequence, `f64` capture time on the host clock, then one encoded update.
    case update = 3
    /// Client to host: `u32` sequence, `f64` capture time echoed, `f32` decode ms, `f32` receive-to-present ms, `u8` hardware decode.
    case ack = 4
    /// Client to host: one `InputEvent`.
    case input = 5
    /// Host to client: `u32` sequence, `u64` hash, then one bit per tile. The hash covers the tiles whose bit is set.
    case verify = 6
    /// Client to host: `u32` sequence, `u8` 1 when the client's exact tiles hash to the host's value.
    case verified = 7
    /// Host to client: `f64` host time. The host sends it while nothing else is on the way and measures the path delay from the reply.
    case ping = 8
    /// Client to host: the payload of the ping.
    case pong = 9
    /// Host to client: one `CursorState`. The host sends it when the pointer or its picture changed and no input is on the way.
    case cursor = 10
}

/// A reliable, ordered, authenticated message channel: TLS 1.2 with a pre-shared key over TCP.
/// Each message travels as a 4-byte length, the type byte and the payload.
///
/// On a path that loses packets each loss holds back everything behind it. `DatagramChannel` avoids that.
public final class LiveChannel {
    public let connection: NWConnection
    private let queue: DispatchQueue
    public var onMessage: ((LiveMessage, [UInt8]) -> Void)?
    public var onState: ((NWConnection.State) -> Void)?
    public private(set) var bytesSent = 0
    public private(set) var bytesReceived = 0

    public init(connection: NWConnection, queue: DispatchQueue) {
        self.connection = connection
        self.queue = queue
    }

    public static func parameters(key: Data) -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        return NWParameters(tls: security(key: key, datagram: false), tcp: tcp)
    }

    /// TLS 1.2 or DTLS 1.2 with the pre-shared key and AES-256-GCM. Both ends prove that they hold the key. No certificate is involved.
    static func security(key: Data, datagram: Bool) -> NWProtocolTLS.Options {
        let tls = NWProtocolTLS.Options()
        let secret = key.withUnsafeBytes { DispatchData(bytes: $0) }
        let identity = Data("pixelstream".utf8).withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_add_pre_shared_key(tls.securityProtocolOptions, secret as __DispatchData, identity as __DispatchData)
        sec_protocol_options_append_tls_ciphersuite(tls.securityProtocolOptions, tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_256_GCM_SHA384))!)
        let version: tls_protocol_version_t = datagram ? .DTLSv12 : .TLSv12
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, version)
        sec_protocol_options_set_max_tls_protocol_version(tls.securityProtocolOptions, version)
        return tls
    }

    public func start() {
        connection.stateUpdateHandler = { [weak self] state in
            self?.onState?(state)
            if case .ready = state { self?.receive() }
        }
        connection.start(queue: queue)
    }

    public func send(_ type: LiveMessage, _ payload: [UInt8]) {
        var frame = [UInt8]()
        frame.reserveCapacity(payload.count + 5)
        let length = UInt32(payload.count + 1)
        for shift in stride(from: 0, to: 32, by: 8) { frame.append(UInt8(truncatingIfNeeded: length >> UInt32(shift))) }
        frame.append(type.rawValue)
        frame.append(contentsOf: payload)
        bytesSent += frame.count
        connection.send(content: Data(frame), completion: .contentProcessed { _ in })
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] header, _, _, error in
            guard let self, let header, header.count == 4, error == nil else { return }
            let length = header.enumerated().reduce(0) { $0 | Int($1.element) << (8 * $1.offset) }
            guard length >= 1, length < 64 << 20 else { self.connection.cancel(); return }
            self.connection.receive(minimumIncompleteLength: length, maximumLength: length) { body, _, _, error in
                guard let body, body.count == length, error == nil else { return }
                self.bytesReceived += length + 4
                if let type = LiveMessage(rawValue: body[body.startIndex]) { self.onMessage?(type, Array(body.dropFirst())) }
                self.receive()
            }
        }
    }
}

/// Little-endian fields of the live messages.
public struct LiveWriter {
    public var bytes = [UInt8]()
    public init() {}
    public mutating func u8(_ value: UInt8) { bytes.append(value) }
    public mutating func u16(_ value: Int) { bytes.append(UInt8(truncatingIfNeeded: value)); bytes.append(UInt8(truncatingIfNeeded: value >> 8)) }
    public mutating func u32(_ value: UInt32) { for shift in stride(from: 0, to: 32, by: 8) { bytes.append(UInt8(truncatingIfNeeded: value >> UInt32(shift))) } }
    public mutating func u64(_ value: UInt64) { for shift in stride(from: 0, to: 64, by: 8) { bytes.append(UInt8(truncatingIfNeeded: value >> UInt64(shift))) } }
    public mutating func f64(_ value: Double) { u64(value.bitPattern) }
    public mutating func f32(_ value: Float) { u32(value.bitPattern) }
}

/// Reads the fields of a message. Past the end every field reads as zero.
public struct LiveReader {
    let bytes: [UInt8]
    public private(set) var offset = 0
    public init(_ bytes: [UInt8]) { self.bytes = bytes }
    public var rest: [UInt8] { Array(bytes[min(offset, bytes.count)...]) }
    public mutating func u8() -> UInt8 { defer { offset += 1 }; return offset < bytes.count ? bytes[offset] : 0 }
    public mutating func u16() -> Int { Int(u8()) | Int(u8()) << 8 }
    public mutating func u32() -> UInt32 { var v: UInt32 = 0; for shift in stride(from: 0, to: 32, by: 8) { v |= UInt32(u8()) << UInt32(shift) }; return v }
    public mutating func u64() -> UInt64 { var v: UInt64 = 0; for shift in stride(from: 0, to: 64, by: 8) { v |= UInt64(u8()) << UInt64(shift) }; return v }
    public mutating func f64() -> Double { Double(bitPattern: u64()) }
    public mutating func f32() -> Float { Float(bitPattern: u32()) }
}

/// Hash of the tiles whose bit is set, in tile order. Host and client compare it to prove that the phone's pixels are the Mac's pixels.
public func exactTilesHash(_ frame: PixelFrame, grid: TileGrid, bits: [UInt8]) -> UInt64 {
    var hash: UInt64 = 0x243F_6A88_85A3_08D3
    for tile in 0..<grid.count where bits[tile / 8] & (1 << UInt8(tile % 8)) != 0 {
        hash = mix64(hash ^ hashRect(frame, grid.rect(tile)))
    }
    return hash
}

/// Counters of a `LiveClient` since `connect`.
public struct LiveClientStats {
    public var updates = 0
    public var bytes = 0
    public var decodeMsTotal = 0.0
    public var decodeMsMax = 0.0
    public var videoFrames = 0
    public var hardwareDecode = false
    public var verifyPassed = 0
    public var verifyFailed = 0
    public var lastSequence: UInt32 = 0
    public var lastError = ""
}

/// The viewer's side of a session: connects, decodes every update on its own queue and tells the renderer what changed.
/// It also carries the viewer's input events to the host.
public final class LiveClient {
    public let queue = DispatchQueue(label: "pixelstream.client", qos: .userInteractive)
    public private(set) var decoder: StreamDecoder?
    public private(set) var stats = LiveClientStats()
    /// Called on the client queue when the host announced the stream size.
    public var onConfig: ((StreamDecoder) -> Void)?
    /// Called on the client queue after an update changed the picture. Call `presented` when it is on screen.
    public var onUpdate: ((StreamDecoder, _ sequence: UInt32) -> Void)?
    /// Called on the client queue with the link's state as text: "connected", "closed", or "failed: …" and "waiting: …" with the reason.
    public var onState: ((String) -> Void)?
    /// Called on the client queue with the host's pointer and its current picture. Set it on the client queue.
    /// A handler that arrives after the first state gets the newest one at once.
    public var onCursor: ((CursorState, CursorShape?) -> Void)? {
        didSet { if let cursor { onCursor?(cursor.state, cursor.shape) } }
    }
    private var cursor: (state: CursorState, shape: CursorShape?)?
    private var cursorShapes = [UInt64: CursorShape]()
    /// Keep decoded video in the decoder's own buffers for a GPU renderer. Set it before `connect`.
    public var gpuVideo = false
    /// The newest decoded video frame when `gpuVideo` is set.
    public private(set) var videoBuffer: CVPixelBuffer?

    private var channel: MessageChannel?
    private var videoDecoder: HEVCLayerDecoder?
    private var pending = [UInt32: (captured: Double, received: Double, decodeMs: Double)]()
    private let inputLock = NSLock()
    private var inputCount: UInt32 = 0
    /// Input events sent so far. A `CursorState` with the same count has seen them all.
    public var inputsSent: UInt32 {
        inputLock.lock()
        defer { inputLock.unlock() }
        return inputCount
    }

    public init() {}

    /// Connects to a host and asks for its stream. `onState` reports progress.
    /// - Parameters:
    ///   - key: The host's session key.
    ///   - drawableWidth: The viewer's screen in pixels, for the host's log.
    ///   - transport: The host must run the same transport.
    public func connect(host: String, port: UInt16, key: Data, drawableWidth: Int, drawableHeight: Int, transport: LiveTransport = .datagram) {
        let endpoint = NWEndpoint.Host(host), endpointPort = NWEndpoint.Port(rawValue: port)!
        let channel: MessageChannel = transport == .datagram
            ? DatagramChannel(connection: NWConnection(host: endpoint, port: endpointPort, using: DatagramChannel.parameters(key: key)), queue: queue)
            : LiveChannel(connection: NWConnection(host: endpoint, port: endpointPort, using: LiveChannel.parameters(key: key)), queue: queue)
        connect(over: channel, drawableWidth: drawableWidth, drawableHeight: drawableHeight)
    }

    /// Starts a session over a channel that the caller secures. The channel's methods and
    /// callbacks run on this client's `queue`.
    public func connect(over channel: MessageChannel, drawableWidth: Int, drawableHeight: Int) {
        inputLock.lock()
        inputCount = 0
        inputLock.unlock()
        queue.async { [self] in
            retireChannel()
            cursor = nil
            cursorShapes.removeAll()
            decoder = nil
            videoDecoder = nil
            videoBuffer = nil
            pending.removeAll()
            self.channel = channel
            channel.onState = { [weak self, weak channel] state in
                guard let self, let channel, self.channel === channel else { return }
                switch state {
                case .ready:
                    var hello = LiveWriter()
                    hello.u8(liveProtocolVersion)
                    hello.u16(drawableWidth)
                    hello.u16(drawableHeight)
                    channel.send(.hello, hello.bytes)
                    self.onState?("connected")
                case .failed(let error):
                    self.retireChannel()
                    self.onState?("failed: \(error)")
                case .waiting(let error): self.onState?("waiting: \(error)")
                case .cancelled:
                    self.retireChannel()
                    self.onState?("closed")
                default: break
                }
            }
            channel.onMessage = { [weak self, weak channel] type, payload in
                guard let self, let channel, self.channel === channel else { return }
                self.handle(type, payload)
            }
            channel.start()
        }
    }

    /// Closes the link. `connect` starts a new session.
    public func disconnect() {
        disconnect(discardDecodedFrames: false)
    }

    /// Closes the link. Discard decoded frames when a renderer retains the last picture.
    public func disconnect(discardDecodedFrames: Bool) {
        queue.async { [self] in
            if discardDecodedFrames {
                decoder = nil
                videoDecoder = nil
                videoBuffer = nil
                pending.removeAll()
            }
            guard channel != nil else { return }
            retireChannel()
            onState?("closed")
        }
    }

    private func retireChannel() {
        let previous = channel
        channel = nil
        previous?.cancel()
    }

    private func handle(_ type: LiveMessage, _ payload: [UInt8]) {
        var reader = LiveReader(payload)
        switch type {
        case .config:
            let version = reader.u8()
            guard version == liveProtocolVersion else {
                onState?("failed: the host speaks protocol version \(version), this viewer \(liveProtocolVersion)")
                channel?.cancel()
                return
            }
            var config = StreamConfig()
            let width = reader.u16(), height = reader.u16()
            config.tile = reader.u16()
            config.minBlock = reader.u16()
            config.cacheSlots = reader.u16()
            let video = HEVCLayerDecoder(requireHardware: false, native: gpuVideo)
            videoDecoder = video
            let decoder = StreamDecoder(width: width, height: height, config: config, video: video)
            if gpuVideo { decoder.videoSink = { [weak self] packet in self?.videoBuffer = try video.decodeBuffer(packet) } }
            self.decoder = decoder
            onConfig?(decoder)
        case .update:
            guard let decoder else { return }
            let sequence = reader.u32(), captured = reader.f64()
            let started = CFAbsoluteTimeGetCurrent()
            do {
                try decoder.apply(reader.rest)
            } catch {
                stats.lastError = "\(error)"
                onState?("decode failed: \(error)")
                channel?.cancel()
                return
            }
            let decodeMs = (CFAbsoluteTimeGetCurrent() - started) * 1000
            stats.updates += 1
            stats.bytes += payload.count
            stats.decodeMsTotal += decodeMs
            stats.decodeMsMax = max(stats.decodeMsMax, decodeMs)
            stats.lastSequence = sequence
            if decoder.videoApplied { stats.videoFrames += 1 }
            stats.hardwareDecode = videoDecoder?.usesHardware ?? false
            pending[sequence] = (captured, started, decodeMs)
            if let onUpdate { onUpdate(decoder, sequence) } else { presented(sequence) }
        case .verify:
            guard let decoder else { return }
            let sequence = reader.u32(), expected = reader.u64()
            let matches = exactTilesHash(decoder.frame, grid: decoder.grid, bits: reader.rest) == expected
            if matches { stats.verifyPassed += 1 } else { stats.verifyFailed += 1 }
            var reply = LiveWriter()
            reply.u32(sequence)
            reply.u8(matches ? 1 : 0)
            channel?.send(.verified, reply.bytes)
        case .ping:
            channel?.send(.pong, payload)
        case .cursor:
            guard let state = CursorState(encoded: payload) else { break }
            if let fresh = state.shape {
                // The same rule as on the host keeps both memories alike.
                if cursorShapes.count >= cursorShapeMemory { cursorShapes.removeAll() }
                cursorShapes[fresh.id] = fresh
            }
            let shape = cursorShapes[state.shapeID] ?? cursor?.shape
            cursor = (state, shape)
            onCursor?(state, shape)
        default:
            break
        }
    }

    /// The renderer calls this when the update is on its way to the screen. The host measures end-to-end delay from the reply.
    public func presented(_ sequence: UInt32) {
        queue.async { [self] in
            guard let entry = pending.removeValue(forKey: sequence) else { return }
            var ack = LiveWriter()
            ack.u32(sequence)
            ack.f64(entry.captured)
            ack.f32(Float(entry.decodeMs))
            ack.f32(Float((CFAbsoluteTimeGetCurrent() - entry.received) * 1000))
            ack.u8(stats.hardwareDecode ? 1 : 0)
            channel?.send(.ack, ack.bytes)
        }
    }

    /// Sends one input event to the host. Call it from any thread.
    public func send(_ event: InputEvent) {
        inputLock.lock()
        inputCount &+= 1
        inputLock.unlock()
        queue.async { [self] in channel?.send(.input, event.encoded) }
    }
}
