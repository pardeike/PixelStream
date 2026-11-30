import Network
import XCTest
@testable import PixelStream
@testable import PixelStreamHost
@testable import PixelStreamLab

/// A host and viewers on this Mac, over the standalone transports and a supplied channel.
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

    func testSuppliedChannelStreamsAndReleasesInputOnClose() throws {
        let source = SingleFrameSource()
        var config = StreamConfig()
        config.videoLayer = false
        let client = LiveClient()
        let hostChannel = PairedChannel(queue: LiveHost.queue)
        let clientChannel = PairedChannel(queue: client.queue)
        hostChannel.peer = clientChannel
        clientChannel.peer = hostChannel
        let host = LiveHost(source: source, channel: hostChannel, config: config)
        let displayed = expectation(description: "The client decodes and acknowledges the supplied channel's picture")
        let held = expectation(description: "The host receives the key-down")
        let released = expectation(description: "Closing the supplied channel releases the key")
        source.onHold = { held.fulfill() }
        source.onRelease = { released.fulfill() }
        client.onUpdate = { [weak client] decoder, sequence in
            XCTAssertEqual(decoder.frame.pixels.pointee, SingleFrameSource.color)
            client?.presented(sequence)
        }
        clientChannel.onSend = { type in
            if type == .ack { displayed.fulfill() }
        }
        try host.start()
        defer { host.stop() }
        client.connect(over: clientChannel, drawableWidth: 128, drawableHeight: 128)
        defer { client.disconnect() }
        wait(for: [displayed], timeout: 5)
        client.send(.key(usage: KeyMap.shift, down: true))
        wait(for: [held], timeout: 2)
        client.disconnect()
        wait(for: [released], timeout: 1)
        XCTAssertFalse(LiveHost.queue.sync { source.holdsInput })
    }

    func testSettledExactPictureStopsEncodingUntilSourceChanges() throws {
        let source = SingleFrameSource()
        let client = LiveClient()
        let hostChannel = PairedChannel(queue: LiveHost.queue)
        let clientChannel = PairedChannel(queue: client.queue)
        hostChannel.peer = clientChannel
        clientChannel.peer = hostChannel
        var config = StreamConfig()
        config.videoLayer = false
        let host = LiveHost(source: source, channel: hostChannel, config: config)
        host.maximumFramesPerSecond = 30
        let updated = expectation(description: "The next captured picture is delivered")
        let nextColor: UInt32 = 0xFF56_3412
        var settledFrameCount: UInt64?
        host.onSample = { [weak host] sample in
            if sample.second == 0 {
                settledFrameCount = host?.encoder?.frameCounter
            } else if sample.second == 1 {
                XCTAssertNotNil(settledFrameCount)
                XCTAssertEqual(host?.encoder?.frameCounter, settledFrameCount)
                XCTAssertEqual(sample.updates, 0)
                source.offer(color: nextColor)
            }
        }
        client.onUpdate = { [weak client] decoder, sequence in
            if decoder.frame.pixels.pointee == nextColor { updated.fulfill() }
            client?.presented(sequence)
        }
        try host.start()
        defer { host.stop() }
        client.connect(over: clientChannel, drawableWidth: 128, drawableHeight: 128)
        defer { client.disconnect() }
        wait(for: [updated], timeout: 5)
    }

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

private final class SingleFrameSource: LiveSource {
    static let color: UInt32 = 0xFF12_3456
    let width = 128
    let height = 128
    let pointScale = 1.0
    let pointer: (x: Float, y: Float) = (0.5, 0.5)
    private let frame = PixelFrame(width: 128, height: 128, fill: SingleFrameSource.color)
    private var hasFrame = true
    private(set) var holdsInput = false
    var onHold: (() -> Void)?
    var onRelease: (() -> Void)?

    func offer(color: UInt32) {
        frame.fill(PixelRect(x: 0, y: 0, width: width, height: height), color)
        hasFrame = true
    }

    func next() -> (frame: PixelFrame, hints: FrameHints)? {
        guard hasFrame else { return nil }
        hasFrame = false
        return (frame, FrameHints())
    }
    func cursorShape() -> CursorShape? { nil }
    func input(_ event: InputEvent) {
        guard case .key(_, true) = event else { return }
        holdsInput = true
        onHold?()
    }
    func releaseInput() {
        guard holdsInput else { return }
        holdsInput = false
        onRelease?()
    }
}

private final class PairedChannel: MessageChannel {
    let queue: DispatchQueue
    weak var peer: PairedChannel?
    var onMessage: ((LiveMessage, [UInt8]) -> Void)?
    var onState: ((NWConnection.State) -> Void)?
    var onSend: ((LiveMessage) -> Void)?
    private var closed = false

    init(queue: DispatchQueue) { self.queue = queue }
    func start() { onState?(.ready) }
    func send(_ type: LiveMessage, _ payload: [UInt8]) {
        guard !closed, let peer else { return }
        onSend?(type)
        peer.queue.async {
            if !peer.closed { peer.onMessage?(type, payload) }
        }
    }
    func cancel() {
        close()
        if let peer { peer.queue.async { peer.close() } }
    }
    private func close() {
        guard !closed else { return }
        closed = true
        onState?(.cancelled)
    }
}
