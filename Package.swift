// swift-tools-version: 6.0
import PackageDescription

let swift5: [SwiftSetting] = [.swiftLanguageMode(.v5)]

let package = Package(
    name: "PixelStream",
    platforms: [.macOS(.v14), .iOS("17.4")],
    products: [
        .library(name: "PixelStream", targets: ["PixelStream"]),
        .library(name: "PixelStreamHost", targets: ["PixelStreamHost"]),
        .library(name: "PixelStreamViewer", targets: ["PixelStreamViewer"]),
        .executable(name: "pixelstream-lab", targets: ["pixelstream-lab"]),
    ],
    targets: [
        // Codec, transport, input events and the gesture model. macOS and iOS.
        .target(name: "PixelStream", swiftSettings: swift5),
        // The Mac side: display capture, the host loop and input replay. Empty on other platforms.
        .target(name: "PixelStreamHost", dependencies: ["PixelStream"], swiftSettings: swift5),
        // The iPhone side: the Metal renderer and the input surface. Empty on other platforms.
        .target(name: "PixelStreamViewer", dependencies: ["PixelStream"], swiftSettings: swift5),
        // Measurement: simulated desktop workloads, the emulated link and the bake-off. macOS only.
        .target(name: "PixelStreamLab", dependencies: ["PixelStream", "PixelStreamHost"], swiftSettings: swift5),
        .executableTarget(name: "pixelstream-lab", dependencies: ["PixelStream", "PixelStreamHost", "PixelStreamLab"], swiftSettings: swift5),
        .testTarget(name: "PixelStreamTests", dependencies: ["PixelStream", "PixelStreamHost", "PixelStreamLab", "PixelStreamViewer"], swiftSettings: swift5),
    ]
)
