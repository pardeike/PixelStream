import XCTest
@testable import PixelStream
@testable import PixelStreamHost
@testable import PixelStreamLab

/// A host and viewers on this Mac, over the real transports.
final class LiveLinkTests: XCTestCase {
    func testSessionKeyRoundTrip() {
        let key = SessionKey.random()
        XCTAssertEqual(key.count, 32)
        XCTAssertNotEqual(key, SessionKey.random())
        XCTAssertEqual(SessionKey.data(hex: SessionKey.hex(key)), key)
        XCTAssertNil(SessionKey.data(hex: "abcd"))
        XCTAssertNil(SessionKey.data(hex: String(repeating: "zz", count: 32)))
    }

    func testOnlyAKeyHolderBecomesTheClientOverDatagrams() throws { try onlyAKeyHolderBecomesTheClient(.datagram) }
    func testOnlyAKeyHolderBecomesTheClientOverTCP() throws { try onlyAKeyHolderBecomesTheClient(.tcp) }

    /// A viewer with the key gets the stream. A viewer with another key gets nothing and does not displace the first one.
    private func onlyAKeyHolderBecomesTheClient(_ transport: LiveTransport) throws {
        let key = SessionKey.random()
        let port = UInt16.random(in: 20_000..<60_000)
        // Exact pixels only: the test needs no video encoder.
        var config = StreamConfig()
        config.videoLayer = false
        let host = LiveHost(source: SimulatedSource(workload: Workloads.typing), port: port, key: key, config: config)
        host.transport = transport
        var connections = 0
        host.onEvent = { if $0.hasPrefix("client connected") { connections += 1 } }
        try host.start()
        defer { host.stop() }

        func viewer(_ key: Data, configured: XCTestExpectation) -> LiveClient {
            let client = LiveClient()
            client.onConfig = { _ in configured.fulfill() }
            client.connect(host: "127.0.0.1", port: port, key: key, drawableWidth: 1000, drawableHeight: 500, transport: transport)
            return client
        }

        let welcome = expectation(description: "the key holder gets the stream")
        let holder = viewer(key, configured: welcome)
        wait(for: [welcome], timeout: 10)

        let refusal = expectation(description: "a stranger gets the stream")
        refusal.isInverted = true
        let stranger = viewer(SessionKey.random(), configured: refusal)
        let before = holder.queue.sync { holder.stats.updates }
        wait(for: [refusal], timeout: 2)
        let after = holder.queue.sync { holder.stats.updates }

        XCTAssertGreaterThan(after, before, "The key holder's stream stopped.")
        XCTAssertEqual(LiveHost.queue.sync { connections }, 1)
        XCTAssertEqual(holder.queue.sync { holder.stats.verifyFailed }, 0)
        stranger.disconnect()
        holder.disconnect()
    }
}
