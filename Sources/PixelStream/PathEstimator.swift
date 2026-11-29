import Foundation

/// Estimates what a path delivers from message acknowledgements alone, and paces the sender by it.
/// It works above any transport that acknowledges whole messages in order.
///
/// The model follows BBR. The rate is the largest delivery rate seen in a recent window. The delay is the smallest
/// round trip of a small message on the empty path, which the transport measures and reports. The sender paces at the
/// rate and caps the bytes in flight at what the path holds plus a short queue. A delivery rate measured while the sender
/// had less to send than allowed is only a lower bound: it may raise the rate but never lowers it.
public struct PathEstimator {
    /// Queue the sender accepts at the bottleneck, in seconds of delivery.
    public var queueTarget = 0.05
    /// Lowest rate the estimate falls to, in bytes per second.
    public var floorRate = 4_000.0
    /// Paces at this rate and measures only. For runs with perfect knowledge of the link.
    public var fixedPacing: Double?

    /// Bottleneck estimate in bytes per second.
    public private(set) var rate: Double
    /// Smallest path delay reported in the last 30 seconds, in seconds. A guess until the first report.
    public private(set) var minDelay = 0.1
    public private(set) var inFlightBytes = 0
    public private(set) var inFlightCount = 0
    /// True until the rate stops growing. The sender doubles its pace per measurement to find the bottleneck.
    public private(set) var startingUp = true
    /// When the pace is used up to. A message that starts later leaves pace unused.
    public private(set) var paceFreeAt = 0.0

    private struct Sent {
        var bytes: Int
        var sentAt: Double
        var paceEnd: Double
        /// When the acknowledgement is overdue: twice the time that the path needs at the estimated rate for everything ahead, and a margin.
        var overdueAt: Double
        /// The path held at least half of its limit when the message left. Only then does a late acknowledgement say something
        /// about the rate. On a nearly empty path it is jitter.
        var loaded: Bool
    }
    private struct Arrival {
        var time: Double
        var bytes: Int
        var sentAt: Double
        var paceEnd: Double
    }

    private var flight = [UInt32: Sent]()
    private var order = [UInt32]()
    private var arrivals = [Arrival]()
    /// The sender has used its whole pace, or waited for the path, since this time.
    private var busySince = Double.infinity
    private var samples = [(time: Double, rate: Double)]()
    private var delays = [(time: Double, delay: Double)]()
    private var delayMeasuredAt = -Double.infinity
    private var draining = false
    /// The byte limit held an update back since the last message. Only that makes the delivery rate a measure of the path:
    /// a wait for a late acknowledgement or for the receiver says nothing about capacity.
    private var pathWasFull = false
    // A cellular or Wi-Fi path holds acknowledgements back and releases them in bursts. The bytes of such a burst beyond what the
    // rate explains were in flight without being a queue. BBR adds the largest burst to its window. Here the limit grows by a
    // typical burst of the last seconds, in seconds of delivery: the largest one would double the time an update waits.
    private var burstStart = 0.0
    private var burstBytes = 0.0
    private var burstPeak = 0.0
    private var bursts = [(time: Double, seconds: Double)]()
    private var burstAllowance: Double {
        guard !bursts.isEmpty else { return 0 }
        let sorted = bursts.map(\.seconds).sorted()
        return sorted[min(sorted.count - 1, sorted.count * 3 / 4)]
    }
    private var waitsInStartUp = 0
    private var waitCounted = 0.0
    // The search for the bottleneck.
    private var growthBase = 0.0
    private var growthChecked = 0.0
    private var checksWithoutGrowth = 0
    // The probing cycle after start-up: one phase above the rate, one below to drain, four level.
    private static let cycle = [1.25, 0.75, 1, 1, 1, 1]
    private var phase = 0
    private var phaseStart = 0.0

    public init(startRate: Double = 30_000) {
        rate = startRate
    }

    /// Shortest span that gives a delivery rate. Shorter spans measure jitter.
    private var span: Double { max(2 * minDelay, 0.1) }

    /// Bytes per second to pace at now.
    public mutating func pacingRate(now: Double) -> Double {
        if let fixedPacing { return fixedPacing }
        if startingUp { return rate * 2 }
        // A phase lasts long enough for a whole measurement to see it.
        if now - phaseStart >= span + minDelay {
            phase = (phase + 1) % Self.cycle.count
            phaseStart = now
        }
        return rate * Self.cycle[phase]
    }

    /// Bytes the path may hold: its own length at the fastest pace plus the accepted queue.
    public var inFlightLimit: Int {
        max(2400, Int(rate * ((startingUp ? 2 : 1.25) * minDelay + queueTarget + burstAllowance)))
    }

    /// False while the path is full or an acknowledgement is overdue. The sender then skips the update.
    public mutating func hasRoom(now: Double) -> Bool {
        if inFlightCount == 0 {
            draining = false
            return true
        }
        // Under steady load the path is never empty. Once in ten seconds the sender lets it run empty
        // so that the transport can measure the delay again.
        if !draining, now - delayMeasuredAt > 10 {
            draining = true
            delayMeasuredAt = now
        }
        // An overdue acknowledgement says that the path delivers far less than the estimate. Nothing more goes out until it arrives.
        let overdue = order.first.flatMap { flight[$0] }.map { now > $0.overdueAt } ?? false
        if inFlightBytes >= inFlightLimit { pathWasFull = true }
        let room = !draining && !overdue && inFlightBytes < inFlightLimit
        // A path that fills at twice the rate has shown its limit: the search for the bottleneck ends.
        if !room, !draining, startingUp, now - waitCounted >= span {
            waitCounted = now
            waitsInStartUp += 1
            if waitsInStartUp >= 2 { leaveStartUp(now) }
        }
        return room
    }

    private mutating func leaveStartUp(_ now: Double) {
        startingUp = false
        phase = 1
        phaseStart = now
    }

    /// Bytes an update may use if it starts at `start` and the next one follows after `period`.
    public mutating func budget(start: Double, period: Double, now: Double) -> Double {
        (period - max(0, paceFreeAt - start)) * pacingRate(now: now)
    }

    /// The sender had nothing to send. Pace left unused for longer than `slack` ends the busy period.
    public mutating func nothingToSend(now: Double, slack: Double) {
        if now - paceFreeAt > slack { busySince = .infinity }
    }

    /// A message enters the path. Pace left unused for longer than `slack` before it ends the busy period, unless the path was full.
    public mutating func sent(_ sequence: UInt32, bytes: Int, now: Double, slack: Double) {
        if busySince == .infinity || (now - paceFreeAt > slack && !pathWasFull) { busySince = now }
        pathWasFull = false
        let pace = pacingRate(now: now)
        paceFreeAt = max(now, paceFreeAt) + Double(bytes) / pace
        inFlightBytes += bytes
        inFlightCount += 1
        flight[sequence] = Sent(bytes: bytes, sentAt: now, paceEnd: paceFreeAt,
                                overdueAt: now + 2 * (minDelay + Double(inFlightBytes) / rate + burstAllowance) + 0.15,
                                loaded: 2 * inFlightBytes >= inFlightLimit)
        order.append(sequence)
    }

    /// The round trip of a small message that left while nothing else was in flight.
    public mutating func measuredDelay(_ delay: Double, now: Double) {
        delays.append((now, delay))
        delayMeasuredAt = now
        delays.removeAll { now - $0.time > 30 }
        if let smallest = delays.map(\.delay).min() { minDelay = max(0.001, smallest) }
    }

    /// `delayedByLoss` is true if the transport repeated a lost part of this message or of one ahead of it.
    /// The message is then late because of the repeat, and its lateness says nothing about the rate.
    public mutating func acknowledged(_ sequence: UInt32, now: Double, delayedByLoss: Bool = false) {
        guard let message = flight.removeValue(forKey: sequence) else { return }
        order.removeAll { $0 == sequence }
        inFlightBytes -= message.bytes
        inFlightCount -= 1

        let elapsed = now - message.sentAt

        // Bytes acknowledged faster than the rate explains, since the acknowledgements last fell behind it.
        if burstBytes <= rate * (now - burstStart) {
            if burstPeak > 0 { bursts.append((now, burstPeak)) }
            burstBytes = 0
            burstPeak = 0
            burstStart = now
        }
        burstBytes += Double(message.bytes)
        burstPeak = max(burstPeak, min((burstBytes - rate * (now - burstStart)) / rate, 0.25))
        bursts.removeAll { now - $0.time > 5 }
        arrivals.append(Arrival(time: now, bytes: message.bytes, sentAt: message.sentAt, paceEnd: message.paceEnd))
        arrivals.removeAll { now - $0.time > 4 }

        // One message alone: the path carried it in the elapsed time at least.
        var bound = Double(message.bytes) / elapsed
        var measured: Double?
        // Delivery rate from the latest acknowledgement that lies one span back. The same bytes over their share of the pace
        // guard against acknowledgements that arrive bunched.
        if let from = arrivals.lastIndex(where: { now - $0.time >= span }) {
            let bytes = Double(arrivals[(from + 1)...].reduce(0) { $0 + $1.bytes })
            let delivery = bytes / (now - arrivals[from].time)
            let paced = bytes / max(message.paceEnd - arrivals[from].paceEnd, 0.001)
            let sample = min(delivery, paced)
            if busySince <= arrivals[from].sentAt { measured = sample } else { bound = max(bound, sample) }
        }
        if now > message.overdueAt, message.loaded, !delayedByLoss {
            // The path changed. What it delivered since this message left is the new estimate, and the search for the bottleneck starts again.
            // The path was loaded but not always full, so this delivery is a lower bound. One late message halves the rate at most.
            samples.removeAll()
            let since = arrivals.filter { $0.time >= message.sentAt }.reduce(0) { $0 + $1.bytes }
            samples.append((now, max(measured ?? 0, Double(since) / elapsed, rate / 2)))
            startingUp = true
            growthBase = 0
            checksWithoutGrowth = 0
            waitsInStartUp = 0
        } else {
            if let measured { samples.append((now, measured)) }
            if bound > rate { samples.append((now, bound)) }
        }
        let window = max(2, 12 * (span + minDelay))
        samples.removeAll { now - $0.time > window }
        let before = rate
        if let best = samples.map(\.rate).max() { rate = max(floorRate, best) }
        // A probe that found more capacity probes again at once.
        if !startingUp, rate > before * 1.05 {
            phase = 0
            phaseStart = now
        }

        if startingUp, measured != nil, now - growthChecked >= span {
            growthChecked = now
            if rate >= growthBase * 1.25 {
                growthBase = rate
                checksWithoutGrowth = 0
            } else {
                checksWithoutGrowth += 1
                if checksWithoutGrowth >= 3 { leaveStartUp(now) }
            }
        }
    }
}
