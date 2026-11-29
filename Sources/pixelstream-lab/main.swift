import AppKit
import Foundation
import PixelStream
import PixelStreamHost
import PixelStreamLab

func option(_ name: String) -> String? {
    guard let index = CommandLine.arguments.firstIndex(of: "--" + name), index + 1 < CommandLine.arguments.count else { return nil }
    return CommandLine.arguments[index + 1]
}

func fail<T>(_ message: String) -> T {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(2)
}

let command = CommandLine.arguments.dropFirst().first ?? "help"
switch command {
case "bake":
    let workloads = (option("workloads") ?? "all") == "all" ? Workloads.all : option("workloads")!.split(separator: ",").map { Workloads.named(String($0)) ?? fail("unknown workload \($0)") }
    let pipelines = (option("pipelines") ?? "hybrid,video444,video420,baseline").split(separator: ",").map { PipelineSpec.named(String($0)) ?? fail("unknown pipeline \($0)") }
    let rates = (option("rates") ?? "3000").split(separator: ",").map { Int($0) ?? fail("bad rate \($0)") }
    let delay = Double(option("delay") ?? "30") ?? 30
    let snapshot = option("snap").flatMap { Int($0) }.map { Snapshot(frame: $0, directory: option("png") ?? FileManager.default.temporaryDirectory.path) }
    var results = [RunResult]()
    setvbuf(stdout, nil, _IOLBF, 0)
    print("workload      pipeline         kbps  used | live dB  p5 exact% | fidelity dB p5 exact% | lat50 lat95 | settle  s45 |  enc  dec upd/s | start usable")
    for workload in workloads {
        for rate in rates {
            for spec in pipelines {
                do {
                    let r = try run(workload: workload, spec: spec, link: LinkSpec(kbps: rate, delayMs: delay), snapshot: snapshot, traced: option("trace") != nil)
                    results.append(r)
                    // Results are written after every run, so that a late failure keeps the runs before it.
                    if let out = option("out") { try? JSONEncoder().encode(results).write(to: URL(fileURLWithPath: out)) }
                    func pad(_ s: String, _ n: Int) -> String { s.padding(toLength: n, withPad: " ", startingAt: 0) }
                    print(pad(r.workload, 13), pad(r.pipeline, 15), String(format: "%5d %5.0f |  %5.1f %4.1f  %5.1f |    %5.1f %4.1f  %5.1f | %5.0f %5.0f | %6.0f %4.0f | %4.1f %4.1f %5.1f | %5.2f %6.2f",
                          r.kbps, r.usedKbps, r.livePSNR, r.livePSNRp5, r.exactPixels * 100, r.fidelityPSNR, r.fidelityPSNRp5, r.fidelityExact * 100,
                          r.latencyP50, r.latencyP95, r.settleExactMs, r.settle45Ms, r.encodeP50, r.decodeP50, r.updatesPerSecond, r.startupSeconds, r.startupUsableSeconds))
                    fflush(stdout)
                } catch {
                    print(workload.name, spec.name, rate, "FAILED:", error)
                }
            }
        }
    }
    if let out = option("out") {
        let encoder = JSONEncoder()
        try encoder.encode(results).write(to: URL(fileURLWithPath: out))
    }
case "frame":
    // Writes one simulated desktop frame as a PNG, to check the workloads by eye.
    let workload = Workloads.named(option("workload") ?? "typing") ?? fail("unknown workload")
    let index = Int(option("index") ?? "0") ?? 0
    let desktop = StandardDesktop()
    for step in 0...index { _ = workload.step(step, desktop) }
    writePNG(desktop.scene.render(), to: option("out") ?? fail("--out PATH"))
case "dump":
    // Writes raw BGRA frames of a workload, as input for other encoders.
    let workload = Workloads.named(option("workload") ?? "scroll-code") ?? fail("unknown workload")
    let from = Int(option("from") ?? "0") ?? 0, count = Int(option("count") ?? "60") ?? 60
    let desktop = StandardDesktop()
    let path: String = option("out") ?? fail("--out PATH")
    FileManager.default.createFile(atPath: path, contents: nil)
    let file = FileHandle(forWritingAtPath: path)!
    for index in 0..<(from + count) {
        _ = workload.step(index, desktop)
        if index >= from {
            let frame = desktop.scene.render()
            file.write(Data(bytes: frame.pixels, count: frame.count * 4))
        }
    }
    print("wrote \(count) frames \(desktop.scene.width)x\(desktop.scene.height) bgra")
case "probe-video":
    // Encodes the same desktop frame at a list of quantisers and reports size, time and decoded quality.
    let desktop = StandardDesktop()
    let workload = Workloads.named(option("workload") ?? "scroll-code")!
    let chroma444 = (option("chroma") ?? "444") == "444"
    let qps = (option("qps") ?? "38,38,38,30,22,16,12,12,40,40").split(separator: ",").map { Int($0)! }
    setvbuf(stdout, nil, _IONBF, 0)
    _ = workload.step(0, desktop)
    var source = desktop.scene.render()
    let encoder = try HEVCLayerEncoder(width: source.width, height: source.height, chroma444: chroma444)
    let decoder = HEVCLayerDecoder(requireHardware: option("software") == nil)
    let out = PixelFrame(width: source.width, height: source.height)
    for (index, qp) in qps.enumerated() {
        if let moving = option("moving") { _ = workload.step(index + Int(moving)!, desktop); source = desktop.scene.render() }
        let packet = try encoder.encode(source, qp: qp, timestamp: Double(index) / 60)
        var line = String(format: "frame %2d qp %2d bytes %8d enc %6.1f ms sets %d", index, qp, packet.count, encoder.lastEncodeSeconds * 1000, packet.first ?? 9)
        if !packet.isEmpty {
            // NAL unit types of the frame, after the optional parameter-set block.
            var offset = 1
            if packet[0] & 1 == 1 {
                let count = Int(packet[1])
                offset = 2
                for _ in 0..<count {
                    let length = Int(packet[offset]) + Int(packet[offset + 1]) * 256
                    offset += 2 + length
                }
            }
            var types = [Int]()
            while offset + 4 < packet.count {
                let length = Int(packet[offset]) << 24 | Int(packet[offset + 1]) << 16 | Int(packet[offset + 2]) << 8 | Int(packet[offset + 3])
                types.append(Int(packet[offset + 4] >> 1) & 0x3F)
                offset += 4 + length
            }
            line += " nal \(types) head " + packet.suffix(from: packet.count > 240 ? packet.count - 205 : 5).prefix(14).map { String(format: "%02x", $0) }.joined()
            do {
                try decoder.decode(packet[...], into: out)
                var sse = 0.0
                for i in 0..<source.count {
                    let p = source.pixels[i], q = out.pixels[i]
                    for shift in [0, 8, 16] { let d = Double(Int((p >> UInt32(shift)) & 0xFF) - Int((q >> UInt32(shift)) & 0xFF)); sse += d * d }
                }
                line += String(format: " dec %5.1f ms psnr %5.1f hw %@", decoder.lastDecodeSeconds * 1000, 10 * log10(255.0 * 255 * Double(source.count * 3) / max(sse, 1)), decoder.usesHardware ? "yes" : "no")
            } catch { line += " DECODE FAILED \(error)" }
        }
        print(line)
    }
case "probe-still":
    // Does a coarse frame with motion in one region change the sharpness of the still rest? Reports size and the quality of both parts.
    let desktop = StandardDesktop()
    let workload = Workloads.named("scroll-code")!
    setvbuf(stdout, nil, _IONBF, 0)
    _ = workload.step(0, desktop)
    let source = desktop.scene.render()
    let encoder = try HEVCLayerEncoder(width: source.width, height: source.height, chroma444: true)
    let decoder = HEVCLayerDecoder(requireHardware: true)
    let out = PixelFrame(width: source.width, height: source.height)
    // The region that moves: a block of the picture that takes new content in every frame marked with "m".
    let region = PixelRect(x: 1280, y: 320, width: 640, height: 640)
    let steps = (option("steps") ?? "40,30,22,16,16,34m,34m,34m,34,16,16").split(separator: ",").map(String.init)
    var seed: UInt64 = 1
    func psnr(_ inside: Bool) -> Double {
        var sse = 0.0, count = 0.0
        for y in stride(from: 0, to: source.height, by: 2) {
            for x in stride(from: 0, to: source.width, by: 2) where (x >= region.x && x < region.maxX && y >= region.y && y < region.maxY) == inside {
                let p = source.pixels[y * source.width + x], q = out.pixels[y * source.width + x]
                for shift in [0, 8, 16] { let d = Double(Int((p >> UInt32(shift)) & 0xFF) - Int((q >> UInt32(shift)) & 0xFF)); sse += d * d }
                count += 3
            }
        }
        return 10 * log10(255.0 * 255 * count / max(sse, 1))
    }
    for (index, step) in steps.enumerated() {
        let moves = step.hasSuffix("m"), blanks = step.hasSuffix("b")
        let qp = Int(step.replacingOccurrences(of: "m", with: "").replacingOccurrences(of: "b", with: ""))!
        if blanks { for y in region.y..<region.maxY { for x in region.x..<region.maxX { source.pixels[y * source.width + x] = 0xFF808080 } } }
        if moves {
            // New text-like content: short dark runs on a light ground.
            for y in region.y..<region.maxY {
                var x = region.x
                while x < region.maxX {
                    seed = seed &* 6364136223846793005 &+ 1442695040888963407
                    let run = Int(seed >> 60) + 1
                    let ink: UInt32 = (y / 8) % 2 == 0 && (seed >> 33) & 1 == 0 ? 0xFF202020 : 0xFFF4F4F4
                    for i in x..<min(x + run, region.maxX) { source.pixels[y * source.width + i] = ink }
                    x += run
                }
            }
        }
        let packet = try encoder.encode(source, qp: qp, timestamp: Double(index) / 30)
        var line = String(format: "frame %2d qp %2d %@ bytes %7d", index, qp, moves ? "moving" : (blanks ? "blank " : "still "), packet.count)
        if !packet.isEmpty {
            try decoder.decode(packet[...], into: out)
            line += String(format: "  still part %5.2f dB  moving part %5.2f dB", psnr(false), psnr(true))
        }
        print(line)
    }
case "probe-range":
    // How far does the hardware encoder's motion search reach? A page of text moves by a growing distance per frame.
    setvbuf(stdout, nil, _IONBF, 0)
    let width = 2560, height = 1600
    let page = PixelFrame(width: width, height: height * 3)
    var seed: UInt64 = 3
    for y in 0..<page.height {
        var x = 0
        while x < width {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let run = Int(seed >> 60) + 1
            let ink: UInt32 = (y / 9) % 2 == 0 && (seed >> 33) & 1 == 0 ? 0xFF202020 : 0xFFF4F4F4
            for i in x..<min(x + run, width) { page.pixels[y * width + i] = ink }
            x += run
        }
    }
    let horizontal = CommandLine.arguments.contains("--horizontal")
    let encoder = try HEVCLayerEncoder(width: width, height: height, chroma444: true)
    let view = PixelFrame(width: width, height: height)
    var offset = 0
    func show() throws -> Int {
        if horizontal {
            for y in 0..<height { for x in 0..<width { view.pixels[y * width + x] = page.pixels[y * width + (x + offset) % width] } }
        } else {
            view.blit(from: page, sourceX: 0, sourceY: offset, x: 0, y: 0, width: width, height: height)
        }
        return try encoder.encode(view, qp: 30, timestamp: Double(offset) / 1000 + Double.random(in: 0..<0.0001)).count
    }
    print("first frame \(try show()) bytes, again \(try show()) bytes, again \(try show()) bytes")
    for distance in [1, 4, 16, 32, 48, 64, 96, 128, 192, 256, 384, 512, 768] {
        offset += distance
        let moved = try show()
        let settled = try show()
        print(String(format: "moved %4d px: %7d bytes, then still: %6d bytes", distance, moved, settled))
    }
case "probe-input":
    // Replays input events through the system into a window of this process and prints what arrived there.
    // Keys go out only while that window has the keyboard, so nothing is typed into another app.
    final class Recorder: NSView {
        var lines = [String]()
        var repeats = 0
        override var acceptsFirstResponder: Bool { true }
        override func mouseDown(with event: NSEvent) { lines.append("mouse down, click count \(event.clickCount), shift \(event.modifierFlags.contains(.shift))") }
        override func mouseUp(with event: NSEvent) { lines.append("mouse up") }
        override func mouseDragged(with event: NSEvent) { lines.append("mouse dragged by \(event.deltaX), \(event.deltaY)") }
        override func rightMouseDown(with event: NSEvent) { lines.append("secondary mouse down") }
        override func scrollWheel(with event: NSEvent) { lines.append("scroll by \(event.scrollingDeltaX), \(event.scrollingDeltaY) points, precise \(event.hasPreciseScrollingDeltas)") }
        override func keyDown(with event: NSEvent) {
            if event.isARepeat { repeats += 1 } else { lines.append("key \(event.keyCode) gives \(event.characters?.debugDescription ?? "nothing"), command \(event.modifierFlags.contains(.command))") }
        }
    }
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let previous = NSWorkspace.shared.frontmostApplication
    let screen = CGDisplayBounds(CGMainDisplayID())
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 260), styleMask: [.titled], backing: .buffered, defer: false)
    window.title = "PixelStream input probe"
    let recorder = Recorder(frame: window.contentLayoutRect)
    window.contentView = recorder
    window.center()
    window.makeKeyAndOrderFront(nil)
    window.makeFirstResponder(recorder)
    app.activate(ignoringOtherApps: true)
    let injector = InputInjector(bounds: screen, scale: 2, queue: .main)
    var repeatsPosted = 0
    let system = injector.post
    injector.post = { event in
        if event.getIntegerValueField(.keyboardEventAutorepeat) == 1 { repeatsPosted += 1 }
        system(event)
    }
    // The middle of the window's content, in the display's coordinates from the top left.
    let x = Float(window.frame.midX / screen.width), y = Float((screen.height - window.frame.minY - 100) / screen.height)
    func at(_ seconds: Double, _ body: @escaping () -> Void) { DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: body) }
    func click(_ buttons: PointerButtons, _ count: UInt8) {
        injector.apply(.pointer(x: x, y: y, buttons: buttons, clicks: count))
        injector.apply(.pointer(x: x, y: y, buttons: [], clicks: count))
    }
    at(0.5) { click(.left, 1) }
    at(0.7) { click(.left, 2) }
    at(0.9) { click(.right, 1) }
    at(1.1) {
        injector.apply(.pointer(x: x, y: y, buttons: .left, clicks: 1))
        injector.apply(.pointer(x: x + 0.004, y: y, buttons: .left, clicks: 1))
        injector.apply(.pointer(x: x, y: y, buttons: [], clicks: 1))
    }
    at(1.3) { injector.apply(.scroll(x: x, y: y, dx: 0, dy: 40)) }
    var keysSent = false
    at(1.6) {
        guard window.isKeyWindow, app.isActive else { return }
        keysSent = true
        for event in [InputEvent.key(usage: KeyMap.shift, down: true), .key(usage: 0x04, down: true), .key(usage: 0x04, down: false), .key(usage: KeyMap.shift, down: false),
                      .text("é"), .key(usage: KeyMap.command, down: true), .key(usage: 0x0D, down: true), .key(usage: 0x0D, down: false), .key(usage: KeyMap.command, down: false),
                      .key(usage: 0x1B, down: true)] { injector.apply(event) }
        // The held key repeats after the system's delay, then five more times.
        at(NSEvent.keyRepeatDelay + 5.5 * NSEvent.keyRepeatInterval) { injector.releaseAll() }
    }
    at(2.2 + NSEvent.keyRepeatDelay + 5.5 * NSEvent.keyRepeatInterval) {
        recorder.lines.forEach { print($0) }
        print(keysSent ? String(format: "held key: %d repeats posted, %d arrived, in %.0f ms after a delay of %.0f ms, interval %.0f ms", repeatsPosted, recorder.repeats, 5.5 * NSEvent.keyRepeatInterval * 1000,
                                NSEvent.keyRepeatDelay * 1000, NSEvent.keyRepeatInterval * 1000)
              : "keys not sent: the probe window did not get the keyboard")
        window.close()
        previous?.activate()
        exit(0)
    }
    app.run()
case "probe-cursor":
    // Prints the pointer pictures that a host sends: the system's current one and the arrow of the simulated sources.
    for (name, shape) in [("system", CursorReader().shape()), ("arrow", CursorReader.arrow)] {
        guard let shape else { print(name, "none"); continue }
        print("\(name): \(shape.width)x\(shape.height) pixels, hot spot \(shape.hotX),\(shape.hotY), \(shape.density) pixels per point, \(CursorState(x: 0, y: 0, appliedInputs: 0, scale: 1, shapeID: shape.id, shape: shape).encoded.count) bytes on the wire")
        print(CursorReader.text(shape))
    }
case "host":
    // Serves one viewer: a simulated workload or a real display, optionally through an emulated link.
    setvbuf(stdout, nil, _IOLBF, 0)
    let sourceName = option("source") ?? "sim:scroll-code"
    let port = UInt16(option("port") ?? "7447") ?? 7447
    let key = option("key").map { SessionKey.data(hex: $0) ?? fail("--key needs 64 hexadecimal digits") } ?? SessionKey.random()
    let kbps = Int(option("kbps") ?? "0") ?? 0
    let delay = Double(option("delay") ?? "0") ?? 0
    let fixedRate = CommandLine.arguments.contains("--fixed-rate")
    if fixedRate && kbps == 0 { let _: Never = fail("--fixed-rate needs --kbps") }
    var config = (PipelineSpec.named(option("pipeline") ?? "hybrid") ?? fail("unknown pipeline")).config
    if option("tile") != nil { config.tile = Int(option("tile")!)! }
    let telemetry = option("telemetry").map { path -> FileHandle in
        FileManager.default.createFile(atPath: path, contents: nil)
        return FileHandle(forWritingAtPath: path)!
    }
    var host: LiveHost?
    Task {
        do {
            let source: LiveSource
            if sourceName.hasPrefix("display:") {
                source = try await DisplaySource(displayIndex: Int(sourceName.dropFirst(8)) ?? 0, reduction: Int(option("reduction") ?? "1") ?? 1,
                                                 input: CommandLine.arguments.contains("--input") ? .replay : .none, queue: LiveHost.queue)
            } else {
                source = SimulatedSource(workload: Workloads.named(String(sourceName.dropFirst(4))) ?? fail("unknown workload"))
            }
            let created = LiveHost(source: source, port: port, key: key, config: config, chroma444: option("chroma") != "420")
            created.fixedRate = fixedRate
            created.logsInput = CommandLine.arguments.contains("--input-log")
            created.transport = option("transport") == "tcp" ? .tcp : .datagram
            var emulation = LinkEmulation()
            emulation.kbps = kbps
            emulation.loss = Double(option("loss") ?? "0") ?? 0
            emulation.delayMs = delay
            emulation.jitterMs = Double(option("jitter") ?? "0") ?? 0
            if emulation.kbps > 0 || emulation.loss > 0 || emulation.delayMs > 0 || emulation.jitterMs > 0 { created.emulation = emulation }
            created.onEvent = { print("event:", $0) }
            created.onSample = { sample in
                if sample.updates > 0 || sample.second % 10 == 0 {
                    var line = String(format: "t=%3d upd %2d %6.0f kbit/s latency %4.0f/%4.0f/%4.0f ms enc %4.1f dec %4.1f present %4.1f exact %5.1f%% verify %d/%d hw %@",
                                      sample.second, sample.updates, sample.kbps, sample.latencyP50, sample.latencyP95, sample.latencyMax, sample.encodeP50,
                                      sample.decodeMean, sample.presentMean, sample.exactTiles * 100, sample.verifyPassed, sample.verifyFailed, sample.hardwareDecode ? "yes" : "no")
                    if !fixedRate {
                        line += String(format: " | path %5.0f kbit/s %3.0f ms in flight %d%@", sample.estimateKbps, sample.pathDelayMs, sample.inFlightBytes, sample.startingUp ? " start-up" : "")
                    }
                    if sample.inputs > 0 { line += " | input \(sample.inputs)" }
                    if sample.packets > 0 {
                        line += String(format: " | packets %d resent %d parity-saved %d dropped %d", sample.packets, sample.resent, sample.recoveredByParity, sample.dropped)
                    }
                    print(line)
                }
                if let telemetry, let line = try? JSONEncoder().encode(sample) { telemetry.write(line); telemetry.write(Data("\n".utf8)) }
            }
            try created.start()
            host = created
            let link = kbps > 0 ? "emulated link \(kbps) kbit/s \(Int(delay)) ms" : "no emulated link"
            print("host ready: source \(sourceName) \(source.width)x\(source.height) port \(port) \(link)\(fixedRate ? ", fixed rate" : "") key \(SessionKey.hex(key))")
        } catch {
            print("host failed:", error)
            exit(1)
        }
    }
    if let seconds = option("seconds").flatMap({ Double($0) }) { DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { _ = host; exit(0) } }
    dispatchMain()
case "client":
    // A viewer without a screen, to test the link on this Mac.
    setvbuf(stdout, nil, _IOLBF, 0)
    let key = SessionKey.data(hex: option("key") ?? fail("--key HEX")) ?? fail("--key needs 64 hexadecimal digits")
    let client = LiveClient()
    client.onState = { print("client:", $0) }
    client.onConfig = { print("client: stream \($0.frame.width)x\($0.frame.height)") }
    var cursors = 0
    client.queue.async {
        client.onCursor = { state, shape in
            cursors += 1
            if cursors <= 6 {
                print(String(format: "client: pointer at %.4f %.4f after %d of %d inputs, picture %@", state.x, state.y, state.appliedInputs, client.inputsSent,
                             shape.map { "\($0.width)x\($0.height)" } ?? "none"))
            }
        }
    }
    client.connect(host: option("host") ?? "127.0.0.1", port: UInt16(option("port") ?? "7447") ?? 7447, key: key, drawableWidth: 2436, drawableHeight: 1125,
                   transport: option("transport") == "tcp" ? .tcp : .datagram)
    let seconds = Double(option("seconds") ?? "10") ?? 10
    if let move = option("move")?.split(separator: ",").compactMap({ Float($0) }), move.count == 2 {
        // One pointer move without a click, to check the host's input path.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { client.send(.pointer(x: move[0], y: move[1], buttons: [], clicks: 1)) }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
        let stats = client.stats
        print(String(format: "client: %d updates, %d bytes, decode mean %.2f ms max %.1f ms, video frames %d, hardware %@, verify %d ok %d failed %@",
                     stats.updates, stats.bytes, stats.decodeMsTotal / Double(max(stats.updates, 1)), stats.decodeMsMax, stats.videoFrames,
                     stats.hardwareDecode ? "yes" : "no", stats.verifyPassed, stats.verifyFailed, stats.lastError))
        exit(stats.verifyFailed == 0 && stats.updates > 0 ? 0 : 1)
    }
    dispatchMain()
default:
    print("""
    pixelstream-lab bake [--workloads all|a,b] [--pipelines a,b] [--rates kbps,…] [--delay ms] [--out results.json] [--snap FRAME --png DIR]
    pixelstream-lab frame --workload NAME --index N --out file.png      one frame of the simulated desktop
    pixelstream-lab dump --workload NAME [--from N] [--count N] --out file.bgra     raw frames for other encoders
    pixelstream-lab host [--source sim:WORKLOAD|display:N] [--reduction N] [--input] [--input-log] [--port N] [--key HEX] [--transport tcp]
                         [--kbps N] [--delay ms] [--loss 0.02] [--jitter ms] [--fixed-rate] [--chroma 420] [--pipeline NAME]
                         [--telemetry FILE] [--seconds N]
    pixelstream-lab client --key HEX [--host ADDRESS] [--port N] [--transport tcp] [--seconds N] [--move X,Y]     a viewer without a screen
    pixelstream-lab probe-video | probe-still | probe-range    measurements on the hardware encoder
    pixelstream-lab probe-cursor                              the pointer pictures that a host sends
    pixelstream-lab probe-input                               replays clicks, a scroll and keys into its own window and prints what arrived
    workloads: \(Workloads.all.map(\.name).joined(separator: ", "))
    pipelines: \(PipelineSpec.allNames.joined(separator: ", "))
    """)
}
