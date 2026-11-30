# PixelStream

PixelStream streams a Mac's screen to an iPhone and carries touch, mouse and keyboard input back.
Small text arrives as exact pixels. A drag or a menu stays responsive on a link of a few megabits per second.

It is a Swift package with three libraries: the codec and transport, the Mac host and the iPhone viewer.
This is version 1.2.0. The numbers below are measured. Long sessions remain untested.

## Why video alone is the wrong tool

A desktop is mostly text and interface graphics.
They change in small, structured ways. A character appears. A page scrolls. A menu opens and closes again.

A video encoder treats all of that as film.
It blurs text at low bitrates.
With 4:2:0 chroma it cannot show coloured text sharp at any bitrate.
It also pays again for content the viewer already holds.

PixelStream sends synthetic content as exact pixels. It uses hardware HEVC 4:4:4 only for content that behaves like film.

## How it works

- The viewer holds one picture. Each update is the difference from that picture to the newest frame. The host never queues an old frame.
- The picture is a grid of 64-pixel tiles, split down to 16-pixel cells.
  A cell is unchanged, copied from another place, loaded from a cache, filled with one colour, cut in two at a scroll boundary, or sent as pixels.
- The host finds scrolls and window moves from the pixels. It hashes content-defined anchors and lets them vote on a displacement.
  Hints from the window system are optional.
- The host codes changed pixels as their difference from the best exact prediction and compresses them with LZFSE.
- Content that stayed on screen for a while enters a cache on the viewer when something replaces it.
  A closed menu or the other tab comes back for a few bytes.
- Photographs, film and noisy translucency go to the video layer. New content that exceeds the link's budget goes there too.
  Its exact pixels follow, nearest to the pointer first.
- The encoder pins the quantiser of each video frame. It sends one key frame per session and sharpens still content in small steps.
- The encoder predicts the size of each video frame from three costs: content that is new to the codec, motion inside the codec's search range,
  and the sharpening of every cell the codec holds. Each frame corrects the prediction.
- The host tracks per pixel what the viewer holds exactly. Only exact pixels move as pixels.
  The phone can therefore draw the video layer on the GPU and never read it back.
- The host measures the path from the acknowledgements of whole updates, the way BBR does for packets.
  The pace is the largest delivery rate of the last seconds. A ping on the empty path gives the delay.
  The host keeps no more in flight than the path holds plus 50 ms of queue. Beyond that it skips frames. It never queues them.
- Updates travel as DTLS datagrams. On a path that loses packets every four fragments get one parity fragment.
  The receiver reports gaps every 20 ms. A fragment counts as lost when later packets have arrived, as in QUIC, and only that fragment is repeated.

[Documentation/RESEARCH.md](Documentation/RESEARCH.md) holds the decisions, the facts measured on VideoToolbox and the open points.

## Use it

Use `PixelStream` on both sides, `PixelStreamHost` on the Mac and `PixelStreamViewer` on the iPhone.

```swift
.package(url: "https://github.com/pardeike/PixelStream.git", from: "1.2.0")
```

On the Mac:

```swift
import PixelStream
import PixelStreamHost

let key = SessionKey.random()
let display = try await DisplaySource(displayIndex: 0, reduction: 2, input: .replay)
let host = LiveHost(source: display, key: key)
host.onEvent = { print($0) }
try host.start()                    // UDP port 7447
print(SessionKey.hex(key))          // the viewer needs this key
```

`input: .replay` lets the viewer control the Mac. Leave it out and the viewer only watches.
The process needs the Screen Recording permission to capture and the Accessibility permission to replay input.

On the iPhone:

```swift
import PixelStream
import PixelStreamViewer
import SwiftUI

let client = LiveClient()
let renderer = StreamRenderer(client: client)       // before connect
client.connect(host: "192.0.2.10", port: 7447, key: key, drawableWidth: 2436, drawableHeight: 1125)

struct Screen: View {
    let renderer: StreamRenderer
    @State private var keyboard = false
    var body: some View {
        StreamView(renderer: renderer, mode: .trackpad, keyboard: $keyboard)
    }
}
```

The app needs `NSLocalNetworkUsageDescription` in its Info.plist. `ReceiverApp` is a complete example with a connection form and telemetry.

A host streams anything that implements `LiveSource`. `DisplaySource` captures a display with ScreenCaptureKit.

### Use a connection your app already owns

Use `LiveHost(source:channel:)` on the host and `LiveClient.connect(over:drawableWidth:drawableHeight:)` on the viewer.
Supply a fresh `MessageChannel` at each end for every stream. Use an authenticated, encrypted connection and deliver complete messages in order.
Run the host channel on `LiveHost.queue` and the viewer channel on `client.queue`.
When the stream stops, close its channel and keep any other traffic on your connection running.
Set `LiveHost.maximumFramesPerSecond` before starting the host to cap updates.
Use `StreamCanvas` when your app handles keyboard, mouse and touch. Its callback runs when the first frame appears.

## Input

All input travels as one set of events: the pointer's state, a scroll, a key, text. The phone decides what a touch means.

| On the phone | What it does |
|---|---|
| Direct mode | A tap clicks where the finger is. A finger that rests for 0.35 s drags from that point. One moving finger scrolls the content under it. Two fingers move and zoom the phone's view. |
| Trackpad mode | One finger moves the pointer and a tap clicks there. A resting finger drags. Two fingers scroll, a pinch zooms, and the view follows the pointer. |
| Physical mouse | It moves the same pointer in either mode, as soon as it is connected. |
| On-screen keyboard | It sends characters, whatever the Mac's layout is. A row above it adds Esc, Tab, the modifiers and the arrows. |
| Physical keyboard | It sends its keys, and the Mac's layout gives them their characters. |

A tap with two fingers is a secondary click in both touch modes.

The phone draws the pointer itself and moves it in the same call as the finger. The stream carries no pointer.
The Mac reports its own reading of the position. The phone takes it only when that reading has seen every event the phone sent.

While a key or a button is down, the phone says so three times a second. A Mac that hears nothing for 1.5 s releases everything.

`PointerModel` holds the gestures without UIKit, so the package tests run every gesture on the Mac.

## Security

A session has one key of 32 random bytes. Whoever holds it can watch the Mac, and control it if the host replays input.

- Host and viewer run DTLS 1.2, or TLS 1.2 over TCP, with that key as the pre-shared key and AES-256-GCM. Network.framework does both.
  The handshake proves that each side holds the key and gives every connection fresh record keys.
- The host accepts a connection as its viewer only when the first message arrives. A connection without the key never gets that far and does not disturb the viewer that is connected.
- The key gives no forward secrecy. Someone who records a session and gets the key later can read the recording. Use a new key for each session.
- Bringing the key to the phone is your part. The scripts here pass it as a launch argument over the cable.

## Results

The lab renders nine scripted desktop interactions at 2560×1600 and plays them through an emulated link.
Fidelity is the PSNR of the phone picture against the Mac frame it was made from, capped at 60 dB.

At a 3 Mbit/s link with 30 ms delay. Each cell is fidelity in dB, then the bitrate used in kbit/s.

| Interaction | Hybrid | Video 4:4:4 | Video 4:2:0 | Baseline |
|---|---|---|---|---|
| Typing | 50.2 dB, 125 | 48.0 dB, 1750 | 36.6 dB, 835 | 25.1 dB, 1532 |
| Scroll code | 41.4 dB, 2265 | 43.6 dB, 2002 | 35.3 dB, 1851 | 24.7 dB, 1472 |
| Scroll article | 43.2 dB, 2539 | 45.6 dB, 1706 | 37.1 dB, 1554 | 24.4 dB, 1524 |
| Drag window | 43.7 dB, 2476 | 46.9 dB, 1787 | 35.6 dB, 1778 | 22.6 dB, 2369 |
| Menus | 50.2 dB, 820 | 47.9 dB, 1281 | 36.5 dB, 690 | 21.7 dB, 1551 |
| Switch tabs | 48.2 dB, 1337 | 42.5 dB, 2662 | 34.9 dB, 2178 | 20.5 dB, 1928 |
| Film in a window | 48.7 dB, 2164 | 47.4 dB, 2751 | 37.7 dB, 1705 | 26.5 dB, 335 |
| Idle | 50.2 dB, 8 | 47.9 dB, 325 | 36.5 dB, 131 | 20.5 dB, 2022 |
| Window animation | 34.4 dB, 2599 | 35.6 dB, 2530 | 33.3 dB, 2532 | 21.4 dB, 1701 |
| Mean | 45.6 dB, 1593 | 45.1 dB, 1866 | 35.9 dB, 1473 | 23.1 dB, 1604 |

The hybrid holds 51 % of all pixels bit-exact on average. Video 4:4:4 holds 20 %, and only where nothing ever changed.
About 40 % of the test desktop is wallpaper, photographs and a translucent sidebar. That part stays video in every pipeline.
Video 4:4:4 and 4:2:0 use the same pinned-quantiser control as the hybrid's video layer.
Baseline is a conventional design: half resolution, 4:2:0, 15 frames per second and one exact picture 400 ms after the screen stops changing.

The hybrid leads where the screen holds text that changes a little: typing, menus, tab switches and an idle screen.
Video 4:4:4 keeps 2 to 3 dB more fidelity on scrolls and the window drag. There the hybrid shows new content from the video layer first
and makes it exact afterwards.

On an iPhone 11 Pro the viewer decodes the 4:4:4 video layer in hardware.
The phone's hash of its exact tiles matched the Mac's in every check.
Over cellular and a VPN the path lost 2 to 6 % of its packets and changed its rate within minutes.
Typing had about 100 ms median delay there. A scroll ran at 27 to 30 updates per second with 240 to 320 ms.
The same scroll over TCP delivered a third of the data, and its worst delay was 2.4 to 3.7 s against 0.9 to 1.3 s.
With a fixed send rate the path gave 3 to 15 s.

## Run the lab

```sh
Scripts/check.sh                                  # build and test, prints ok
swift run -c release pixelstream-lab bake --workloads all --rates 3000 --out results.json
python3 Scripts/report.py report.html results.json

# Live: stream a simulated workload or a real display to the receiver app
swift run -c release pixelstream-lab host --source sim:scroll-code
swift run -c release pixelstream-lab host --source display:0 --reduction 2 --input
Scripts/test-input.sh                             # installs the app on a wired iPhone and tests gestures and keys, prints ok
Scripts/live.sh display:0 -- --input              # opens the app on the iPhone with the key, and the phone controls the Mac
```

The host prints its key. Enter the Mac's address and that key in the receiver app.
`--kbps 3000 --delay 30 --loss 0.02 --jitter 10` puts an emulated bottleneck in front of the socket.
With `--fixed-rate` the host paces at exactly that rate, for comparison.
`--transport tcp` uses TLS over TCP. Switch off **Datagram transport** in the app to match.
Without `--input` the phone only watches. `--input-log` prints each input event that arrives.
`pixelstream-lab` without arguments lists the probes of the hardware encoder and of the input path.

The receiver app needs [XcodeGen](https://github.com/yonaskolb/XcodeGen).
Put your signing team and a bundle identifier prefix into `ReceiverApp/Local.xcconfig`, as `ReceiverApp/Config.xcconfig` describes.
Then run `Scripts/test-input.sh`, or `xcodegen generate` in `ReceiverApp` and build with Xcode.

The simulated desktop reads the Sonoma wallpaper from `/System/Library/Desktop Pictures`. Without that file the results differ.

### Tests on the phone

`Scripts/test-input.sh` needs nobody at the phone.
Its tests run inside the app's process and hand touches and keys to `InputSurface`, as the touch screen and the keyboard do.
The events travel the real way to the host, and the script checks the host's log.

A UI test would also cover the way from the touch screen to the view.
But a UI test needs a UI automation session, and for that iOS can ask for the phone's passcode. No script can enter it.
`Scripts/test-input.sh --ui` runs the same gestures as a UI test, for when somebody is at the phone.

## Layout

| Path | Content |
|---|---|
| `Sources/PixelStream` | Codec, transport, input events and the gesture model. macOS and iOS. |
| `Sources/PixelStreamHost` | Display capture, the host loop, input replay and the pointer's picture. macOS. |
| `Sources/PixelStreamViewer` | Metal renderer, input surface and its SwiftUI view. iOS. |
| `Sources/PixelStreamLab` | Simulated desktop, workloads and the bake-off. macOS, not a product. |
| `Sources/pixelstream-lab` | Command line tool for bake-off runs, probes and the live host. |
| `ReceiverApp` | The iPhone receiver app, its tests that run inside the app and the same gestures as a UI test. |
| `Scripts` | `check.sh`, `live.sh`, the input test, the result summary and the report generator. |

## Limits

- The workloads are simulated. The live host streams a real display, and one session ran over cellular. Nobody has measured long real use yet.
- The package tests run on the Mac. The receiver app is tested on one iPhone 11 Pro.
- Below about 300 kbit/s the video layer is too heavy at full resolution. One frame takes more than a second.
- A lost video frame is repeated. The encoder does not yet switch to an acknowledged reference picture instead.
- Scrolls and a window drag favour video-only streaming by 2 to 3 dB at 3 Mbit/s. Per-window capture would help the drag. It is not built.
- Scrolling has no inertia. A finger that lifts stops the scroll.
- A physical mouse is built on `GCMouse` and not yet tried with a real mouse on an iPhone.
- iOS handles some keyboard shortcuts itself before an app sees them. The on-screen keyboard has no dictation and no autocorrection here.
- One host serves one viewer. The stream has no sound.
- The wire format may change with a new version of the package. Host and viewer check that they have the same protocol version.

## Licence

MIT. See [LICENSE](LICENSE).
