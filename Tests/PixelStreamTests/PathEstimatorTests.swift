import XCTest
@testable import PixelStream

/// A sender that follows the estimator, a bottleneck with a queue, and a delay with jitter.
private struct PathSimulation {
    var estimator = PathEstimator()
    var capacity: (Double) -> Double
    var demand: (Double) -> Double          // bytes per second the application wants to send
    var delay = 0.04
    var jitter = 0.0
    /// Messages at the bottleneck, first in first out, with the bytes that still wait and the time each one arrived.
    var queue = [(sequence: UInt32, left: Double, size: Double)]()
    /// Bytes that left the bottleneck.
    var delivered = 0.0
    var pending = [(time: Double, sequence: UInt32)]()
    var pings = [(time: Double, sent: Double)]()
    var lastArrival = 0.0
    var lastPing = -1.0
    var sequence: UInt32 = 0
    var backlog = 0.0
    var worstQueue = 0.0
    var seed: UInt64 = 7

    mutating func random() -> Double {
        seed = seed &* 6364136223846793005 &+ 1442695040888963407
        return Double(seed >> 33) / Double(1 << 31)
    }

    /// Runs from `start` to `end` in ticks of one 60th of a second. Returns the mean queueing time of the messages sent.
    mutating func run(from start: Double, to end: Double) -> Double {
        let tick = 1.0 / 60
        var now = start, queued = 0.0, count = 0.0
        worstQueue = 0
        while now < end {
            pending.sort { $0.time < $1.time }
            while let first = pending.first, first.time <= now {
                estimator.acknowledged(first.sequence, now: first.time)
                pending.removeFirst()
            }
            while let first = pings.first, first.time <= now {
                estimator.measuredDelay(first.time - first.sent, now: first.time)
                pings.removeFirst()
            }
            if estimator.inFlightCount == 0, now - lastPing >= 1 {
                lastPing = now
                pings.append((now + delay + jitter * random(), now))
            }
            // The bottleneck serves the queue at the capacity of this moment.
            var served = capacity(now) * tick
            while served > 0, !queue.isEmpty {
                let take = min(served, queue[0].left)
                queue[0].left -= take
                served -= take
                if queue[0].left <= 0 {
                    delivered += queue[0].size
                    // The transport delivers in order: a late message holds back the ones behind it.
                    lastArrival = max(lastArrival, now + tick + delay + jitter * random())
                    pending.append((lastArrival, queue[0].sequence))
                    queue.removeFirst()
                }
            }
            backlog += demand(now) * tick
            let period = max(tick, min(0.25, 1200 / estimator.pacingRate(now: now)))
            let budget = estimator.budget(start: now, period: period, now: now)
            if budget >= 300 {
                if !estimator.hasRoom(now: now) {
                    // The estimator notes by itself why it held the update back.
                } else if backlog < 200 {
                    estimator.nothingToSend(now: now, slack: 0.25 * period)
                } else {
                    let bytes = Int(min(backlog, budget))
                    backlog = min(backlog - Double(bytes), demand(now) * 0.2)
                    estimator.sent(sequence, bytes: bytes, now: now, slack: 0.25 * period)
                    // The wait at the bottleneck, at the capacity of this moment.
                    let wait = queue.reduce(0) { $0 + $1.left } / capacity(now)
                    queued += wait
                    count += 1
                    worstQueue = max(worstQueue, wait)
                    queue.append((sequence, Double(bytes), Double(bytes)))
                    sequence += 1
                }
            }
            now += tick
        }
        return count > 0 ? queued / count : 0
    }
}

final class PathEstimatorTests: XCTestCase {
    func testFindsTheBottleneckAndKeepsTheQueueShort() {
        var path = PathSimulation(capacity: { _ in 375_000 }, demand: { _ in 2_000_000 })
        _ = path.run(from: 0, to: 2)
        XCTAssertEqual(path.estimator.rate, 375_000, accuracy: 375_000 * 0.25)
        XCTAssertFalse(path.estimator.startingUp)
        let queue = path.run(from: 2, to: 8)
        XCTAssertEqual(path.estimator.rate, 375_000, accuracy: 375_000 * 0.25)
        XCTAssertLessThan(queue, 0.08)
        XCTAssertLessThan(path.worstQueue, 0.2)
    }

    func testFollowsADropAndARise() {
        var path = PathSimulation(capacity: { $0 < 4 ? 375_000 : ($0 < 10 ? 60_000 : 250_000) }, demand: { _ in 2_000_000 })
        _ = path.run(from: 0, to: 4)
        _ = path.run(from: 4, to: 7.5)
        let low = path.run(from: 7.5, to: 10)
        XCTAssertEqual(path.estimator.rate, 60_000, accuracy: 60_000 * 0.3)
        XCTAssertLessThan(low, 0.1)
        _ = path.run(from: 10, to: 14)
        XCTAssertEqual(path.estimator.rate, 250_000, accuracy: 250_000 * 0.3)
    }

    func testQuietPhasesAndJitterDoNotLowerTheRate() {
        // Typing: 6 kB/s on a 340 kB/s path whose delay jitters by up to 400 ms.
        var path = PathSimulation(capacity: { _ in 340_000 }, demand: { $0 < 3 ? 2_000_000 : 6_000 })
        path.jitter = 0.03
        _ = path.run(from: 0, to: 3)
        let found = path.estimator.rate
        XCTAssertEqual(found, 340_000, accuracy: 340_000 * 0.3)
        // The loaded path empties first. Jitter on a loaded path is a real slowdown and may lower the rate.
        _ = path.run(from: 3, to: 4)
        path.jitter = 0.4
        let sentBefore = path.sequence
        _ = path.run(from: 4, to: 20)
        XCTAssertGreaterThan(path.estimator.rate, found * 0.8)
        // The quiet stream keeps its pace: about 5 small updates per second fit the demand.
        XCTAssertGreaterThan(path.sequence - sentBefore, 60)
    }

    func testAStallDoesNotFillThePath() {
        // The path carries 300 kB/s, then almost nothing for three seconds, then 300 kB/s again.
        var path = PathSimulation(capacity: { $0 >= 4 && $0 < 7 ? 3_000 : 300_000 }, demand: { _ in 2_000_000 })
        _ = path.run(from: 0, to: 4)
        XCTAssertEqual(path.estimator.rate, 300_000, accuracy: 300_000 * 0.3)
        _ = path.run(from: 4, to: 7)
        // Without the stop on an overdue acknowledgement the sender would put a full in-flight limit behind the stall again and again.
        XCTAssertLessThan(path.estimator.inFlightBytes, 40_000)
        // The sender stopped, so few late messages lowered the rate. Each one halves it at most.
        XCTAssertLessThan(path.estimator.rate, 210_000)
        _ = path.run(from: 7, to: 12)
        XCTAssertEqual(path.estimator.rate, 300_000, accuracy: 300_000 * 0.3)
    }

    func testJitterUnderLoadDoesNotTrapTheRateLow() {
        // A cellular path: 150 kB/s, 40 ms at best, up to 200 ms more at random. The sender always has data.
        var path = PathSimulation(capacity: { _ in 150_000 }, demand: { _ in 2_000_000 })
        path.jitter = 0.2
        _ = path.run(from: 0, to: 6)
        let sentBefore = path.sequence
        var lowest = Double.infinity
        var time = 6.0, waits = 0.0
        while time < 30 {
            waits += path.run(from: time, to: time + 0.5)
            time += 0.5
            lowest = min(lowest, path.estimator.rate)
        }
        // The estimate may sit below the capacity, because jitter hides part of it. It must not fall to a fraction.
        XCTAssertGreaterThan(lowest, 150_000 * 0.4)
        XCTAssertGreaterThan(path.delivered, 150_000 * 30 * 0.7)
        XCTAssertGreaterThan(path.sequence, sentBefore)
        // The queue at the bottleneck stays near the size of the jitter.
        XCTAssertLessThan(waits / 48, 0.3)
    }

    func testSlowPathStillMoves() {
        var path = PathSimulation(capacity: { _ in 5_000 }, demand: { _ in 2_000_000 })
        path.delay = 0.3
        _ = path.run(from: 0, to: 12)
        XCTAssertEqual(path.estimator.rate, 5_000, accuracy: 5_000 * 0.4)
        XCTAssertGreaterThan(path.sequence, 20)
    }
}
