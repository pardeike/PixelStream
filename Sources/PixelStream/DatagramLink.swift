import Foundation
import Network

/// An ordered, reliable channel for complete messages in both directions.
///
/// A supplied channel belongs to one streaming session. The caller authenticates and encrypts
/// the connection before the channel reports `.ready`. The channel runs its methods and
/// callbacks on the owning host or client queue. It reports `.failed` or `.cancelled` when
/// either end closes. Cancelling retires only this channel.
public protocol MessageChannel: AnyObject {
    var onMessage: ((LiveMessage, [UInt8]) -> Void)? { get set }
    var onState: ((NWConnection.State) -> Void)? { get set }
    func start()
    func send(_ type: LiveMessage, _ payload: [UInt8])
    func cancel()
}

extension LiveChannel: MessageChannel {
    public func cancel() { connection.cancel() }
}

/// A bottleneck in front of the socket, for tests on a perfect network: rate limit with a bounded queue, random loss, delay and jitter.
public struct LinkEmulation: Sendable {
    public var kbps = 0
    public var queueMs = 150.0
    public var loss = 0.0
    public var delayMs = 0.0
    public var jitterMs = 0.0
    public init() {}
}

/// Counters of one `DatagramChannel` since its start.
public struct DatagramStats: Sendable {
    public var packetsSent = 0
    public var packetsResent = 0
    public var parityPackets = 0
    public var packetsDroppedByEmulation = 0
    public var recoveredByParity = 0
    public var queueDelayMs = 0.0
    public var rateKbps = 0.0
}

/// Ordered messages over DTLS datagrams, built for interactive latency.
///
/// - A message travels as fragments plus one XOR parity fragment, so one lost fragment costs no time.
/// - On a path that loses packets a message carries one parity fragment for every four, in interleaved groups.
/// - The receiver reports gaps and the highest packet number every 20 ms. A fragment counts as lost when three later packets
///   have arrived, as in QUIC, and the sender repeats exactly those fragments.
/// - The sender of the messages measures the path and sets the pace. The channel has no rate control of its own.
public final class DatagramChannel: MessageChannel {
    public var onMessage: ((LiveMessage, [UInt8]) -> Void)?
    public var onState: ((NWConnection.State) -> Void)?
    public private(set) var stats = DatagramStats()

    private let connection: NWConnection
    private let queue: DispatchQueue
    private let emulation: LinkEmulation?
    private let fragmentSize = 1100
    private let epoch = DispatchTime.now().uptimeNanoseconds

    // Sending.
    private var packetNumber: UInt64 = 0
    private var nextSequence: UInt32 = 0
    private struct Outgoing {
        var type: UInt8
        var fragments: [[UInt8]]
        var length: Int
        var sentAt: Double
        var resentAt: Double
        /// Parity groups. Fragment `i` belongs to group `i % groups`, so neighbours in a burst of losses sit in different groups.
        var groups: Int
        /// Packet number of each fragment's latest transmission. Zero until it has left the pacer.
        var numbers: [UInt64]
        /// The peer holds the whole message and waits for an earlier one.
        var arrived = false
    }
    private var unacked = [UInt32: Outgoing]()
    /// Messages that needed a repeat, for a sender that must tell loss recovery from a slow path.
    private var repeatedMessages = Set<UInt32>()
    /// The sequence of the newest message passed to `send`, and the first one the peer has not delivered yet.
    public private(set) var lastSentSequence: UInt32 = 0
    public private(set) var deliveredByPeer: UInt32 = 0
    private var emulatedFreeAt = 0.0
    /// Fragments that wait for the pacer, as (sequence, index, kind, repeat). Their packets are built when they leave, with a fresh timestamp.
    private var outbox = [(sequence: UInt32, index: Int, kind: UInt8, resent: Bool)]()
    private var tokens = 0.0
    private var lastRefill = 0.0
    private var pacer: DispatchSourceTimer?
    // Receiving.
    private var partial = [UInt32: (type: UInt8, count: Int, length: Int, fragments: [Int: [UInt8]], groups: Int, parities: [Int: [UInt8]])]()
    private var highestNumber: UInt64 = 0
    private var complete = [UInt32: (type: UInt8, bytes: [UInt8])]()
    private var nextDeliver: UInt32 = 0
    private var highestSeen: UInt32 = 0
    private var sawAny = false
    private var feedbackTimer: DispatchSourceTimer?
    private var lastActivity = 0.0
    // Rate control.
    private var rate = 250_000.0            // bytes per second
    private var lastLoss = -Double.infinity
    /// The path lost a packet in the last ten seconds.
    private var lossy: Bool { now - lastLoss < 10 }
    private var roundTrip = 0.1

    /// Bytes per second at which fragments leave. The sender of the messages measures the path and sets it.
    public var pace: Double {
        get { rate }
        set { rate = max(4_000, newValue) }
    }

    /// - Parameter connection: A connection or an accepted flow made with `parameters(key:)`.
    public init(connection: NWConnection, queue: DispatchQueue, emulation: LinkEmulation? = nil) {
        self.connection = connection
        self.queue = queue
        self.emulation = emulation
    }

    /// DTLS 1.2 with the pre-shared key. The handshake proves that both ends hold the key, and each connection gets fresh record keys.
    public static func parameters(key: Data) -> NWParameters {
        let parameters = NWParameters(dtls: LiveChannel.security(key: key, datagram: true), udp: NWProtocolUDP.Options())
        parameters.serviceClass = .interactiveVideo
        return parameters
    }

    private var now: Double { Double(DispatchTime.now().uptimeNanoseconds - epoch) / 1e9 }

    public func start() {
        connection.stateUpdateHandler = { [weak self] state in
            self?.onState?(state)
            if case .ready = state { self?.receive() }
        }
        connection.start(queue: queue)
    }

    public func cancel() {
        feedbackTimer?.cancel()
        feedbackTimer = nil
        pacer?.cancel()
        pacer = nil
        connection.cancel()
    }

    // MARK: Packets

    private func transmit(_ plain: [UInt8], resent: Bool = false) {
        // The packet number orders transmissions for loss detection. DTLS below protects the packet.
        packetNumber += 1
        var packet = Data(capacity: plain.count + 8)
        for index in 0..<8 { packet.append(UInt8(truncatingIfNeeded: packetNumber >> UInt64(8 * index))) }
        packet.append(contentsOf: plain)
        stats.packetsSent += 1
        if resent { stats.packetsResent += 1 }
        guard let emulation else {
            connection.send(content: packet, completion: .contentProcessed { _ in })
            return
        }
        let time = now
        var wait = emulation.delayMs / 1000 + Double.random(in: 0...1) * emulation.jitterMs / 1000
        if emulation.kbps > 0 {
            let start = max(time, emulatedFreeAt)
            if start - time > emulation.queueMs / 1000 { stats.packetsDroppedByEmulation += 1; return }
            emulatedFreeAt = start + Double(packet.count) / Double(emulation.kbps * 125)
            wait += emulatedFreeAt - time
        }
        if emulation.loss > 0, Double.random(in: 0..<1) < emulation.loss { stats.packetsDroppedByEmulation += 1; return }
        queue.asyncAfter(deadline: .now() + wait) { [connection] in connection.send(content: packet, completion: .contentProcessed { _ in }) }
    }

    private func receive() {
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self, error == nil else { return }
            if let data, data.count > 8 { self.accept(data) }
            self.receive()
        }
    }

    private func accept(_ packet: Data) {
        let plain = packet.dropFirst(8)
        var number: UInt64 = 0
        for (index, byte) in packet.prefix(8).enumerated() { number |= UInt64(byte) << UInt64(8 * index) }
        highestNumber = max(highestNumber, number)
        var reader = LiveReader(Array(plain))
        let kind = reader.u8()
        if kind == 2 { handleFeedback(&reader); return }
        // A probe and its echo travel outside the ordered messages, so no repeat and no busy receiver delays them.
        if kind == 3 { transmit([4] + reader.rest); return }
        if kind == 4 {
            let sent = Double(bitPattern: reader.u64())
            if let onRoundTrip { onRoundTrip(now - sent) }
            return
        }
        let sequence = reader.u32(), index = reader.u16(), count = reader.u16()
        let type = reader.u8(), length = Int(reader.u32())
        _ = reader.u32()
        lastActivity = now
        if !sawAny || sequence > highestSeen { highestSeen = sequence; sawAny = true }
        startFeedback()
        guard sequence >= nextDeliver, complete[sequence] == nil, count > 0 else { return }
        var entry = partial[sequence] ?? (type, count, length, [:], 0, [:])
        var group = index
        if kind == 1 {
            entry.groups = max(1, reader.u16())
            entry.parities[index] = reader.rest
        } else {
            entry.fragments[index] = reader.rest
            group = entry.groups > 0 ? index % entry.groups : -1
        }
        // One missing fragment of a group is the XOR of the group's parity and its other fragments.
        if group >= 0, let parity = entry.parities[group] {
            let members = stride(from: group, to: count, by: entry.groups)
            let lost = members.filter { entry.fragments[$0] == nil }
            if lost.count == 1 {
                var missing = parity
                for member in members { if let fragment = entry.fragments[member] { for i in 0..<min(fragment.count, missing.count) { missing[i] ^= fragment[i] } } }
                let size = lost[0] == count - 1 ? length - (count - 1) * fragmentSize : fragmentSize
                entry.fragments[lost[0]] = Array(missing.prefix(size))
                stats.recoveredByParity += 1
            }
        }
        if entry.fragments.count == count {
            var bytes = [UInt8]()
            bytes.reserveCapacity(length)
            for i in 0..<count { bytes.append(contentsOf: entry.fragments[i]!) }
            complete[sequence] = (type, bytes)
            partial[sequence] = nil
            while let ready = complete[nextDeliver] {
                complete[nextDeliver] = nil
                nextDeliver &+= 1
                if let type = LiveMessage(rawValue: ready.type) { onMessage?(type, ready.bytes) }
            }
        } else {
            partial[sequence] = entry
        }
    }

    // MARK: Messages

    /// True if a message in the range needed a repeat. Messages arrive in order, so one repeat delays everything behind it.
    public func neededRepeat(from first: UInt32, through last: UInt32) -> Bool {
        repeatedMessages.contains { $0 >= first && $0 <= last }
    }

    /// Sends one small packet that the peer echoes at once. `onRoundTrip` gets the time it took.
    public func probe() {
        var writer = LiveWriter()
        writer.u8(3)
        writer.u64(now.bitPattern)
        transmit(writer.bytes)
    }
    public var onRoundTrip: ((Double) -> Void)?

    /// Queues one message. It arrives whole and in order, or the connection is gone.
    public func send(_ type: LiveMessage, _ payload: [UInt8]) {
        let sequence = nextSequence
        nextSequence &+= 1
        var fragments = [[UInt8]]()
        var offset = 0
        repeat {
            let end = min(payload.count, offset + fragmentSize)
            fragments.append(Array(payload[offset..<end]))
            offset = end
        } while offset < payload.count
        let time = now
        // Parity on a path that loses packets: one fragment more for every four. Always for a short message, where it is cheap.
        let groups = lossy ? (fragments.count + 3) / 4 : (fragments.count <= 2 ? 1 : 0)
        unacked[sequence] = Outgoing(type: type.rawValue, fragments: fragments, length: payload.count, sentAt: time, resentAt: time,
                                     groups: groups, numbers: [UInt64](repeating: 0, count: fragments.count))
        lastSentSequence = sequence
        for index in 0..<fragments.count { outbox.append((sequence, index, 0, false)) }
        for group in 0..<groups { outbox.append((sequence, group, 1, false)); stats.parityPackets += 1 }
        drain()
        startFeedback()
    }

    /// Every fragment, first or repeated, leaves at the estimated rate. An unpaced burst would overflow the very queue the estimate protects.
    private func drain() {
        let time = now
        let burst = max(2_600, rate * 0.01)
        tokens = min(burst, tokens + (time - lastRefill) * rate)
        lastRefill = time
        var sent = 0
        while let first = outbox.first {
            guard unacked[first.sequence] != nil else { outbox.removeFirst(); continue }
            let plain = packet(first.sequence, index: first.index, kind: first.kind)
            guard tokens >= Double(plain.count) else { break }
            tokens -= Double(plain.count)
            outbox.removeFirst()
            transmit(plain, resent: first.resent)
            if first.kind == 0 { unacked[first.sequence]?.numbers[first.index] = packetNumber }
            sent += 1
        }
        if outbox.isEmpty {
            pacer?.cancel()
            pacer = nil
        } else if pacer == nil {
            let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
            timer.schedule(deadline: .now() + .milliseconds(2), repeating: .milliseconds(2), leeway: .microseconds(300))
            timer.setEventHandler { [weak self] in self?.drain() }
            timer.resume()
            pacer = timer
        }
    }

    /// Queues a repeat ahead of new data, unless the same fragment already waits.
    private func repeatFragment(_ sequence: UInt32, _ index: Int) {
        guard !outbox.contains(where: { $0.sequence == sequence && $0.index == index && $0.kind == 0 }) else { return }
        let position = outbox.firstIndex { !$0.resent } ?? outbox.count
        outbox.insert((sequence, index, 0, true), at: position)
    }

    private func packet(_ sequence: UInt32, index: Int, kind: UInt8) -> [UInt8] {
        guard let message = unacked[sequence] else { return [] }
        var writer = LiveWriter()
        writer.u8(kind)
        writer.u32(sequence)
        writer.u16(index)
        writer.u16(message.fragments.count)
        writer.u8(message.type)
        writer.u32(UInt32(message.length))
        writer.u32(UInt32(truncatingIfNeeded: Int64(now * 1000)))
        if kind == 1 {
            // For parity the index is the group.
            var parity = [UInt8](repeating: 0, count: fragmentSize)
            var longest = 0
            for member in stride(from: index, to: message.fragments.count, by: max(1, message.groups)) {
                let fragment = message.fragments[member]
                for i in 0..<fragment.count { parity[i] ^= fragment[i] }
                longest = max(longest, fragment.count)
            }
            writer.u16(message.groups)
            writer.bytes.append(contentsOf: parity.prefix(longest))
        } else {
            writer.bytes.append(contentsOf: message.fragments[index])
        }
        return writer.bytes
    }

    // MARK: Feedback

    private func startFeedback() {
        guard feedbackTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(20), repeating: .milliseconds(20), leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in self?.feedback() }
        timer.resume()
        feedbackTimer = timer
    }

    private func feedback() {
        let time = now
        // Nothing to report and nothing outstanding: the timer stops until traffic returns.
        if time - lastActivity > 1, unacked.isEmpty, partial.isEmpty {
            feedbackTimer?.cancel()
            feedbackTimer = nil
            return
        }
        if sawAny {
            var writer = LiveWriter()
            writer.u8(2)
            writer.u32(nextDeliver)
            writer.u32(highestSeen)
            writer.u64(highestNumber)
            var gaps = [(UInt32, [Int])]()
            var sequence = nextDeliver
            while sequence <= highestSeen, gaps.count < 12 {
                if complete[sequence] == nil {
                    if let entry = partial[sequence] {
                        gaps.append((sequence, (0..<entry.count).filter { entry.fragments[$0] == nil }.prefix(40).map { $0 }))
                    } else {
                        gaps.append((sequence, []))     // nothing arrived: the sender repeats the whole message
                    }
                }
                sequence &+= 1
            }
            writer.u8(UInt8(gaps.count))
            for (missing, indexes) in gaps {
                writer.u32(missing)
                writer.u8(UInt8(indexes.count))
                for index in indexes { writer.u16(index) }
            }
            transmit(writer.bytes)
        }
        // The newest message may have vanished whole. Without news of it after 60 ms, repeat it.
        for (sequence, message) in unacked where !message.arrived && time - message.resentAt > max(0.08, 2.5 * roundTrip) && !outbox.contains(where: { $0.sequence == sequence }) {
            unacked[sequence]?.resentAt = time
            for index in 0..<min(message.fragments.count, 2) { repeatFragment(sequence, index) }
        }
        drain()
    }

    private func handleFeedback(_ reader: inout LiveReader) {
        let delivered = reader.u32()
        let highestSequence = reader.u32()
        let highest = reader.u64()
        let time = now
        deliveredByPeer = max(deliveredByPeer, delivered)
        for (sequence, message) in unacked where sequence < delivered {
            if message.resentAt == message.sentAt { roundTrip = 0.8 * roundTrip + 0.2 * (time - message.sentAt) }
            unacked[sequence] = nil
        }
        repeatedMessages = repeatedMessages.filter { $0 &+ 2000 >= delivered }
        var repeated = 0
        var listed = Set<UInt32>()
        // Packets overtake each other within a few milliseconds. Three packets, or what leaves in 12 ms, may arrive out of order.
        let reordering = UInt64(max(3, rate * 0.012 / 1200))
        let gapCount = Int(reader.u8())
        for _ in 0..<gapCount {
            let sequence = reader.u32()
            let indexes = (0..<Int(reader.u8())).map { _ in reader.u16() }
            listed.insert(sequence)
            guard let message = unacked[sequence] else { continue }
            var any = false
            for index in indexes.isEmpty ? Array(0..<message.fragments.count) : indexes where index < message.fragments.count {
                // A fragment is lost when enough packets that left after it have arrived. One that has not left yet,
                // or left a moment ago, is only on its way. A repeat gets a new number, so it is not repeated twice.
                let number = message.numbers[index]
                guard number > 0, number + reordering <= highest else { continue }
                repeatFragment(sequence, index)
                repeated += 1
                any = true
            }
            if any {
                unacked[sequence]?.resentAt = time
                repeatedMessages.insert(sequence)
            }
        }
        // A message at or below the peer's newest one that is not in the list has arrived whole.
        if gapCount < 12 {
            for sequence in unacked.keys where sequence <= highestSequence && !listed.contains(sequence) { unacked[sequence]?.arrived = true }
        }
        if repeated > 0 { lastLoss = time; drain() }
        stats.rateKbps = rate * 8 / 1000
    }
}
