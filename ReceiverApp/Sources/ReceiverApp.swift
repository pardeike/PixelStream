import PixelStream
import PixelStreamViewer
import SwiftUI

@main
struct ReceiverApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

/// One stream, its telemetry and the connection form.
final class ReceiverModel: ObservableObject {
    @Published var status = "Not connected"
    @Published var telemetry = ""
    @Published var streaming = false
    let client = LiveClient()
    let renderer: StreamRenderer
    private var timer: Timer?
    private var lastUpdates = 0
    private var lastBytes = 0

    init() {
        renderer = StreamRenderer(client: client)
        client.onState = { [weak self] text in
            DispatchQueue.main.async {
                guard let self else { return }
                self.status = text
                let nowStreaming = text == "connected"
                if nowStreaming != self.streaming { self.streaming = nowStreaming }
                if !nowStreaming, text != "connected" { self.stopTelemetry() }
            }
        }
    }

    func connect(host: String, port: String, key: String, datagram: Bool) {
        guard let bytes = SessionKey.data(hex: key.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            status = "The key needs 64 hexadecimal digits"
            return
        }
        let bounds = UIScreen.main.nativeBounds
        status = "Connecting…"
        client.connect(host: host, port: UInt16(port) ?? 7447, key: bytes, drawableWidth: Int(max(bounds.width, bounds.height)),
                       drawableHeight: Int(min(bounds.width, bounds.height)), transport: datagram ? .datagram : .tcp)
        UIApplication.shared.isIdleTimerDisabled = true
        // The numbers change only while a stream runs, so the timer lives only that long.
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.sample() }
    }

    func disconnect() {
        client.disconnect()
        stopTelemetry()
        if streaming { streaming = false }
        status = "Not connected"
    }

    private func stopTelemetry() {
        timer?.invalidate()
        timer = nil
        UIApplication.shared.isIdleTimerDisabled = false
    }

    private func sample() {
        let stats = client.stats
        let updates = stats.updates - lastUpdates, bytes = stats.bytes - lastBytes
        lastUpdates = stats.updates
        lastBytes = stats.bytes
        let decode = stats.updates > 0 ? stats.decodeMsTotal / Double(stats.updates) : 0
        let text = String(format: "%d upd/s  %.0f kbit/s  decode %.1f ms (max %.0f)  %@  exact checks %d ok %d failed",
                          updates, Double(bytes) * 8 / 1000, decode, stats.decodeMsMax, stats.hardwareDecode ? "hardware video" : "software video",
                          stats.verifyPassed, stats.verifyFailed)
        if text != telemetry { telemetry = text }
    }
}

struct ContentView: View {
    @StateObject private var model = ReceiverModel()
    @AppStorage("host") private var host = ""
    @AppStorage("port") private var port = "7447"
    @AppStorage("key") private var key = ""
    @AppStorage("udp") private var datagram = true
    /// Direct: a finger acts where it touches. Trackpad: the screen moves a pointer.
    @AppStorage("pointerMode") private var pointerMode = PointerModel.Mode.trackpad.rawValue
    @State private var keyboard = ProcessInfo.processInfo.arguments.contains("-keyboard")
    @State private var showsTelemetry = true

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()
            if model.streaming {
                StreamView(renderer: model.renderer, mode: mode, keyboard: $keyboard).ignoresSafeArea()
                VStack(alignment: .trailing, spacing: 6) {
                    if showsTelemetry {
                        Text(model.telemetry)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .background(.black.opacity(0.6), in: Capsule())
                            .onTapGesture(count: 2) { model.disconnect() }
                            .accessibilityIdentifier("telemetry")
                    }
                    controls
                }
                .padding(.top, 6).padding(.horizontal, 8)
                .frame(maxWidth: .infinity, alignment: .trailing)
            } else {
                form
            }
        }
        .statusBarHidden()
        .onAppear {
            // A launch with a key connects at once, so that the Mac can start a measurement without a tap.
            if !key.isEmpty, ProcessInfo.processInfo.arguments.contains("-autoconnect") { model.connect(host: host, port: port, key: key, datagram: datagram) }
        }
    }

    private var mode: PointerModel.Mode { PointerModel.Mode(rawValue: pointerMode) ?? .trackpad }

    /// The two choices a person makes. A physical mouse and a physical keyboard need none: they work when connected.
    private var controls: some View {
        HStack(spacing: 8) {
            Button {
                pointerMode = (mode == .direct ? PointerModel.Mode.trackpad : .direct).rawValue
            } label: {
                Label(mode == .direct ? "Direct" : "Trackpad", systemImage: mode == .direct ? "hand.tap" : "rectangle.and.hand.point.up.left")
                    .font(.footnote.weight(.medium))
                    .padding(.horizontal, 14).padding(.vertical, 9)
            }
            .accessibilityIdentifier("mode")
            Button {
                keyboard.toggle()
            } label: {
                Image(systemName: keyboard ? "keyboard.chevron.compact.down" : "keyboard")
                    .font(.footnote.weight(.medium))
                    .padding(.horizontal, 14).padding(.vertical, 9)
            }
            .accessibilityLabel(keyboard ? "Hide keyboard" : "Show keyboard")
            .accessibilityIdentifier("keyboard")
        }
        .foregroundStyle(.white)
        .background(.black.opacity(0.6), in: Capsule())
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("PixelStream").font(.title2.bold())
            Text(model.status).font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("status")
            TextField("Mac address", text: $host).textFieldStyle(.roundedBorder).keyboardType(.numbersAndPunctuation).autocorrectionDisabled()
            TextField("Port", text: $port).textFieldStyle(.roundedBorder).keyboardType(.numberPad)
            TextField("Key", text: $key).textFieldStyle(.roundedBorder).autocorrectionDisabled().textInputAutocapitalization(.never)
            Toggle("Datagram transport", isOn: $datagram)
            Button("Connect") { model.connect(host: host, port: port, key: key, datagram: datagram) }
                .buttonStyle(.borderedProminent)
                .disabled(key.isEmpty || host.isEmpty)
        }
        .padding(24)
        .frame(maxWidth: 520)
        .background(Color(.systemBackground), in: RoundedRectangle(cornerRadius: 18))
        .padding(.top, 60)
    }
}
