# Research notes

The decisions behind PixelStream, the facts they rest on and what is still open.
The goal was sharp small text and responsive dragging and menus on a modest link, from a Mac to an iPhone.
The [README](../README.md) explains the mechanisms and the commands.

## Decisions

- **Hybrid, not video-only.** Synthetic content travels as exact pixels. Hardware HEVC 4:4:4 carries natural content and overload.
  Reason: exact coding of dense text costs less than a blurry video key frame, and a scroll costs a few kilobytes as a copy.
- **State synchronisation.** Each update is the difference from the viewer's picture to the newest frame. The host never queues old frames.
- **Exactness is tracked per pixel.** A 16-pixel cell is still or live from the video layer. Only exact pixels move or enter the cache.
  The phone then draws video on the GPU and never reads it back.
- **The codec owns the quantiser.** Each video frame has a pinned quantiser. Apple's rate control decides nothing.
  Reason: the facts under [VideoToolbox](#videotoolbox).
- **A video frame's size is predicted from three costs:** content that is new to the codec, motion inside its search range,
  and the sharpening of every cell that the codec holds. Each frame corrects the prediction. Bytes that earlier frames left unused pay for a finer step.
- **Leftover cells stay while the link pays for them.** A cell that left the video layer keeps its content in the encoder's picture.
  That content predicts the next motion. A link that cannot pay for its sharpening blanks it.
- **Overload goes to the video layer as a region.** New content beyond 1.5 budgets, and moving content the viewer holds only coarsely, becomes live video.
  Exact pixels follow, nearest to the pointer first.
- **The host measures the path.** `PathEstimator` follows BBR above whole messages: the largest delivery rate of a recent window,
  the path delay from a probe on the empty path, and an in-flight limit of that delay, 50 ms of queue and a typical burst of acknowledgements.
  A late acknowledgement on a loaded path halves the rate, unless the transport repeated a lost part. A quiet stream never lowers it.
  Reason: with a fixed budget the stream over cellular had 3 to 15 s delay.
- **Datagrams by default.** One parity fragment for every four on a lossy path, loss detection by packet number as in QUIC,
  and the pace from `PathEstimator`. TLS over TCP stays as an option.
  Reason: the cellular path lost 2 to 6 % of its packets. Over TCP each loss holds back everything behind it.
  QUIC datagrams are the standard alternative. They are untested here.
- **The system's DTLS and TLS protect the link, with a pre-shared key.** An earlier build sealed each datagram itself and used the packet number as nonce.
  A second connection under the same key repeated the numbers, and a recorded session could be sent again as input.
  A handshake gives every connection fresh keys, and the system's implementation is the reviewed one.
- **A connection is the viewer only after its first message.** Opening a connection needs no key. Sending a message does.
- **One input protocol. The mode lives on the phone.** Pointer state, scroll, key and text events serve touch, a trackpad surface and a physical mouse.
  `PointerModel` has no UIKit, so every gesture is tested on the Mac.
- **The phone draws the pointer.** The stream carries none. The host's position counts only once it has seen every event the phone sent.
- **A silent phone releases everything.** A phone with a key or button down reports every 0.3 s. After 1.5 s of silence the host lets go.
- **Tests on the phone run inside the app.** A unit-test bundle with the app as its host drives `InputSurface` directly.
  Reason: a UI test needs iOS Automation Mode, and for that the phone can ask for its passcode. Unattended runs then stop.
- **Not built: per-window capture with composition on the phone.** It needs many capture streams and handles shadows and translucency badly.
- **Not adopted: software AV1.** SVT-AV1 beat hardware HEVC by about 3 dB luma on scrolling text at 3 Mbit/s.
  It is 4:2:0 only here, costs Mac CPU, and iPhones before the 15 Pro have no hardware decoder.

## Measured facts

Mac: M4 Max, macOS 27.2.1. Phone: iPhone 11 Pro, iOS 27.2.1.

### VideoToolbox

- The hardware HEVC encoder accepts `HEVC_Main444_AutoLevel`. The SDK headers do not list it. The input buffer must be 4:4:4.
  With BGRA input the encoder emits 4:2:0 without an error.
- The iPhone 11 Pro decodes HEVC 4:4:4 in hardware. Decode takes 7 to 8 ms at 2560×1440 with native output.
- 4:2:0 cannot show coloured text sharp. Best-quality 4:2:0 reached 31.8 dB on dense coloured code, 4:4:4 reached 49.3 dB.
- The low-latency rate control sends a key frame and then skips still frames. It never sharpens them.
- `MinAllowedFrameQP` and `MaxAllowedFrameQP` set to one value pin the quantiser. The rate control then drops frames unless `AverageBitRate` is high.
  The lab uses 200 Mbit/s. Above about 240 Mbit/s the hardware decoder stalls on the tenth frame.
- Pinned frames and rate-controlled frames do not mix in one session. The rate control starves after a large pinned frame.
- No AV1 hardware encoder exists.
- A frame at a finer quantiser sharpens every area of the picture, also areas that the viewer no longer shows.
  A 640×640 text area left at quantiser 34 cost 88 KB in the next frame at 16. Blanked first, that frame cost 14 KB and the blank 0.5 KB.
- A coarse frame does not degrade an area that is already sharp.
- One sharpening step costs about 2.7 bytes per 16-pixel cell at quantiser 28. The cost doubles every eight steps down.
- The motion search reaches 64 pixels vertically and 128 horizontally. Text that moved 64 pixels cost 26 KB, text that moved 96 pixels 702 KB.

`pixelstream-lab probe-video`, `probe-still` and `probe-range` repeat these measurements.

### Other

- quic-go v0.61 has Cubic only and no public hook for another controller. Its datagram send queue holds 32 entries.
- `NSCursor.currentSystem` gives a command-line process the pointer's picture in 0.4 ms. A picture costs about 2.3 KB once.
- Network.framework runs DTLS 1.2 with a pre-shared key on both a listener and a connection, with `TLS_PSK_WITH_AES_256_GCM_SHA384`.
- A UI test on an iPhone with a passcode needs iOS Automation Mode. The phone can ask for the passcode before a session starts.
  Unanswered, the run fails after 60 s with "Timed out while enabling automation mode". Apple names no way to enter the passcode by script.
  A test bundle hosted in the app needs no Automation Mode. It ran on the phone while three UI test runners timed out.
- The phone over cellular and a VPN to the Mac's network: 6.3 % of 300 pings with 1100 bytes were lost and 2.0 % of 100 small ones. Round trips 34 to 969 ms.

## Results

Bake-off on nine simulated interactions at 2560×1600, 60 frames per second, 30 ms link delay. The viewer decodes on the Mac.
Fidelity is the PSNR against the Mac frame that the phone picture was made from, capped at 60 dB.
Each cell: mean fidelity dB / exact pixels % / used kbit/s / update delay p95 ms.

| Link kbit/s | Hybrid | Video 4:4:4 | Video 4:2:0 | Baseline |
|---|---|---|---|---|
| 1500 | 41.0 / 47 / 875 / 98 | 40.6 / 17 / 911 / 118 | 34.9 / 17 / 938 / 112 | 21.7 / 2 / 1413 / 937 |
| 3000 | 45.6 / 51 / 1593 / 95 | 45.1 / 20 / 1866 / 120 | 35.9 / 19 / 1473 / 92 | 23.1 / 6 / 1604 / 1177 |
| 6000 | 47.7 / 53 / 2529 / 86 | 46.6 / 21 / 2617 / 97 | 36.4 / 19 / 1941 / 83 | 24.8 / 11 / 1873 / 381 |
| 12000 | 48.8 / 54 / 4213 / 77 | 47.4 / 21 / 3299 / 83 | 36.7 / 19 / 2613 / 73 | 25.7 / 16 / 2353 / 218 |

Baseline is a conventional design: half resolution, 4:2:0, 15 frames per second and one exact picture 400 ms after the screen stops changing.
At 3 Mbit/s the hybrid leads on typing (50.2 dB at 125 kbit/s against 48.0 dB at 1750), idle, menus and tab switches.
Video 4:4:4 leads by 2 to 3 dB on scrolls and the drag. The README holds the table per interaction.

Hybrid with one mechanism removed, six workloads at 3 Mbit/s (fidelity dB / used kbit/s): complete 46.1 / 1600, no host hints 46.2 / 1599,
no video placeholder 39.2 / 1557, no copy 41.5 / 1766, no cache 44.9 / 1823, no video layer 40.4 / 1325.
Without the cache a tab switch costs 2507 instead of 1338 kbit/s.

Live on the iPhone 11 Pro, receiver app in Release, GPU composition. Delay runs from encode start to the phone's acknowledgement after display hand-off.
The Wi-Fi rows used TCP and a fixed budget. Typing on Wi-Fi had 25 ms median delay. The cellular rows are runs of 42 s with the measured path.

| Run | Updates/s | kbit/s | Delay p50 / p95 ms | Worst s | Exact checks |
|---|---|---|---|---|---|
| Scroll code, Wi-Fi, 3 Mbit/s and 30 ms | 24 | 1377 | 160 / 298 | | 16 of 16 |
| Real 5K display at half size, Wi-Fi | 14 | 140 | 65 / 215 | | 12 of 12 |
| Typing, cellular, datagrams, 3 runs | 17 | 100 to 320 | 87 to 110 / 224 to 265 | 0.5 to 1.4 | 48 of 48 |
| Typing, cellular, TCP, 2 runs | 17 | 200 | 93 to 169 / 243 to 337 | 1.3 to 2.0 | 32 of 32 |
| Scroll code, cellular, datagrams, 3 runs | 27 to 30 | 2200 to 3400 | 241 to 323 / 350 to 508 | 0.9 to 1.3 | 95 of 95 |
| Scroll code, cellular, TCP, 3 runs | 18 to 23 | 550 to 1000 | 247 to 309 / 388 to 496 | 2.4 to 3.7 | 69 of 69 |

An exact check compares the phone's hash of its exact tiles with the Mac's.
The cellular path changes within minutes. Only runs taken back to back compare.
The cellular datagram rows come from the build that sealed its own packets. The DTLS build is not measured over cellular yet.
On this Mac through an emulated 3 Mbit/s link with 2 % loss, a scroll had 234 ms median delay with DTLS and 220 ms before, at 31 and 30 updates per second.

Input on the iPhone: eight tests inside the app (`Scripts/test-input.sh`) sent taps, double taps, held drags, scrolls, a two-finger tap, a pinch,
trackpad moves and keys of both keyboards to a simulated desktop. Every event arrived as expected.
The same gestures as a UI test, from the touch screen, passed on an earlier build.
`probe-input` replayed clicks, a scroll, keys, text and key repeat through macOS into its own window.
Emulated 3 Mbit/s link: the estimate stayed between 2.5 and 3.2 Mbit/s. With 6 % loss, typing had 45 ms median and 71 ms p95 delay.
The encoder's analysis is single-threaded: about 8 ms for an exact update and 25 ms with a video frame.

## Open points

- A lost video frame is repeated. Reference selection on acknowledged frames is untested for the HEVC low-latency encoder.
- Under steady load the datagram scroll keeps about 0.15 s of data in flight. A smaller limit cuts delay and costs throughput. Untuned.
- The viewer decodes on the queue that also answers probes and reports gaps. A decode queue of its own would make both prompt.
- The video-only comparison uses this lab's quantiser model. Apple's rate control reacts to wall-clock pacing and cannot run offline.
- A sharpening step above two refinement windows waits. At 1.5 Mbit/s that costs both pipelines about 1.4 dB against the earlier size model.
  A still screen could afford longer frames. Untuned.
- A sharp copy of all text in the encoder's picture would make the hybrid's overload stand-ins cheap and sharp. Untested.
- A move beyond the encoder's search range costs like new content. Two frames with half the move each may cost a fraction. Untested.
- Below about 300 kbit/s one video frame of the 2560×1600 picture takes more than a second. The video layer has no smaller resolution.
- A physical mouse needs a mouse on the phone and is untried. Scrolling has no inertia.
- Rare: Caps Lock state is not carried over, and a pointer on another display shows at the nearest edge.
- One cellular session is measured. Energy use on the phone is unmeasured.
- Display capture reduced by a non-integer factor breaks exact copies. The host captures native pixels or an integer reduction.
- A pre-shared key gives no forward secrecy. A key exchange with ephemeral keys would.
