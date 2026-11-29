import CoreGraphics
import CoreText
import Foundation
import ImageIO
import PixelStream

/// A premultiplied BGRA bitmap with a Core Graphics context. Row 0 is the top row and y grows downward.
public final class Bitmap {
    public let width: Int
    public let height: Int
    public let pixels: UnsafeMutablePointer<UInt32>
    public let context: CGContext

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
        pixels = .allocate(capacity: width * height)
        pixels.initialize(repeating: 0, count: width * height)
        context = CGContext(data: pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
    }

    deinit { pixels.deallocate() }

    public func fill(_ rect: CGRect, _ colour: CGColor) { context.setFillColor(colour); context.fill(rect) }

    /// Draws one line of text with its baseline at `y` and returns its advance.
    @discardableResult
    public func text(_ string: String, x: CGFloat, y: CGFloat, font: CTFont, colour: CGColor) -> CGFloat {
        let attributes = [kCTFontAttributeName: font, kCTForegroundColorAttributeName: colour] as CFDictionary
        let line = CTLineCreateWithAttributedString(CFAttributedStringCreate(nil, string as CFString, attributes)!)
        context.textPosition = CGPoint(x: x, y: y)
        CTLineDraw(line, context)
        return CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
    }

    public static func measure(_ string: String, font: CTFont) -> CGFloat {
        let attributes = [kCTFontAttributeName: font] as CFDictionary
        return CGFloat(CTLineGetTypographicBounds(CTLineCreateWithAttributedString(CFAttributedStringCreate(nil, string as CFString, attributes)!), nil, nil, nil))
    }

    public func copyRows(from source: Bitmap, sourceX: Int = 0, sourceY: Int, x: Int, y: Int, width w: Int, height h: Int) {
        for line in 0..<h where sourceY + line >= 0 && sourceY + line < source.height {
            (pixels + (y + line) * width + x).update(from: source.pixels + (sourceY + line) * source.width + sourceX, count: w)
        }
    }
}

func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

struct Random {
    var state: UInt64
    init(_ seed: UInt64) { state = seed &* 0x9E37_79B9_7F4A_7C15 | 1 }
    mutating func next() -> Int { state = state &* 6364136223846793005 &+ 1442695040888963407; return Int(state >> 33) }
    mutating func pick<T>(_ items: [T]) -> T { items[next() % items.count] }
}

/// One element of the simulated desktop. `opaque` is the part of the bitmap without transparency, in bitmap coordinates.
public final class Layer {
    public var bitmap: Bitmap
    public var x: Int
    public var y: Int
    public var visible = true
    public var opaque: PixelRect
    public init(bitmap: Bitmap, x: Int, y: Int, opaque: PixelRect? = nil) {
        self.bitmap = bitmap
        self.x = x
        self.y = y
        self.opaque = opaque ?? PixelRect(x: 0, y: 0, width: bitmap.width, height: bitmap.height)
    }
}

/// A window with a title bar, a shadow and a content area that shows part of a taller content bitmap.
public final class Window {
    public static let margin = 48
    public static let titleBar = 76
    public let layer: Layer
    public let width: Int
    public let height: Int
    public var content: Bitmap
    public var scroll = 0
    public let sidebar: Int
    var chrome: Bitmap

    public var contentX: Int { Window.margin + sidebar }
    public var contentY: Int { Window.margin + Window.titleBar }
    public var contentWidth: Int { width - sidebar }
    public var contentHeight: Int { height - Window.titleBar }
    /// The content area on screen.
    public var contentRect: PixelRect { PixelRect(x: layer.x + contentX, y: layer.y + contentY, width: contentWidth, height: contentHeight) }

    public init(x: Int, y: Int, width: Int, height: Int, title: String, dark: Bool, sidebar: Int = 0, content: Bitmap) {
        self.width = width
        self.height = height
        self.sidebar = sidebar
        self.content = content
        let margin = Window.margin
        chrome = Bitmap(width: width + 2 * margin, height: height + 2 * margin)
        let frame = CGRect(x: margin, y: margin, width: width, height: height)
        let path = CGPath(roundedRect: frame, cornerWidth: 20, cornerHeight: 20, transform: nil)
        chrome.context.saveGState()
        chrome.context.setShadow(offset: CGSize(width: 0, height: -14), blur: 34, color: rgb(0x000000, 0.45))
        chrome.context.addPath(path)
        chrome.context.setFillColor(dark ? rgb(0x2B2D30) : rgb(0xECECEC))
        chrome.context.fillPath()
        chrome.context.restoreGState()
        for (index, colour) in [UInt32(0xFF5F57), 0xFEBC2E, 0x28C840].enumerated() {
            chrome.context.setFillColor(rgb(colour))
            chrome.context.fillEllipse(in: CGRect(x: margin + 26 + index * 40, y: margin + 26, width: 24, height: 24))
        }
        let font = CTFontCreateUIFontForLanguage(.system, 26, nil)!
        let measured = Bitmap.measure(title, font: font)
        chrome.text(title, x: CGFloat(margin) + (CGFloat(width) - measured) / 2, y: CGFloat(margin) + 48, font: font, colour: dark ? rgb(0xD0D0D0) : rgb(0x404040))
        let bitmap = Bitmap(width: chrome.width, height: chrome.height)
        // The rounded corners keep 20 pixels of transparency, so the opaque part starts below them.
        layer = Layer(bitmap: bitmap, x: x - margin, y: y - margin, opaque: PixelRect(x: margin, y: margin + 20, width: width, height: height - 40))
        refresh()
    }

    /// Redraws the window bitmap from its chrome, its content at the scroll position and an optional sidebar picture.
    public func refresh(sidebarPicture: Bitmap? = nil, sidebarOverlay: Bitmap? = nil, caret: PixelRect? = nil, caretColour: UInt32 = 0xFFFF_FFFF) {
        let bitmap = layer.bitmap
        bitmap.pixels.update(from: chrome.pixels, count: chrome.width * chrome.height)
        bitmap.copyRows(from: content, sourceY: scroll, x: contentX, y: contentY, width: min(contentWidth, content.width), height: contentHeight - 20)
        if let sidebarPicture, sidebar > 0 {
            // Vibrancy: the blurred desktop behind the window, darkened, with the sidebar text on top.
            let screenX = layer.x + Window.margin, screenY = layer.y + contentY
            for line in 0..<(contentHeight - 20) {
                let sy = min(max(screenY + line, 0), sidebarPicture.height - 1)
                let target = bitmap.pixels + (contentY + line) * bitmap.width + Window.margin
                for i in 0..<sidebar {
                    let sx = min(max(screenX + i, 0), sidebarPicture.width - 1)
                    let p = sidebarPicture.pixels[sy * sidebarPicture.width + sx]
                    // macOS materials carry a fine noise texture. It is fixed to the window, not to the desktop.
                    let noise = UInt32(truncatingIfNeeded: (UInt64(line * 8191 + i) &* 0x9E37_79B9_7F4A_7C15) >> 62)
                    let r = ((p >> 16) & 0xFF) * 5 / 8 + 13 + noise, g = ((p >> 8) & 0xFF) * 5 / 8 + 13 + noise, b = (p & 0xFF) * 5 / 8 + 15 + noise
                    target[i] = 0xFF00_0000 | r << 16 | g << 8 | b
                }
            }
            if let sidebarOverlay { blend(sidebarOverlay, into: bitmap, x: Window.margin, y: contentY) }
        }
        if let caret {
            for line in caret.y..<caret.maxY where line - scroll >= 0 && line - scroll < contentHeight - 20 {
                (bitmap.pixels + (contentY + line - scroll) * bitmap.width + contentX + caret.x).update(repeating: caretColour, count: caret.width)
            }
        }
    }
}

/// Premultiplied source-over.
func blend(_ source: Bitmap, into target: Bitmap, x: Int, y: Int) {
    for line in 0..<source.height where y + line >= 0 && y + line < target.height {
        let s = source.pixels + line * source.width
        let t = target.pixels + (y + line) * target.width
        for i in 0..<source.width where x + i >= 0 && x + i < target.width {
            let p = s[i]
            let alpha = p >> 24
            if alpha == 0 { continue }
            if alpha == 255 { t[x + i] = p; continue }
            t[x + i] = over(p, t[x + i])
        }
    }
}

@inline(__always) func over(_ source: UInt32, _ target: UInt32) -> UInt32 {
    let inverse = 255 - (source >> 24)
    let rb = (source & 0x00FF_00FF) + ((((target & 0x00FF_00FF) * inverse) + 0x0080_0080) >> 8 & 0x00FF_00FF)
    let g = (source & 0x0000_FF00) + ((((target & 0x0000_FF00) * inverse) + 0x0000_8000) >> 8 & 0x0000_FF00)
    return 0xFF00_0000 | (rb & 0x00FF_00FF) | (g & 0x0000_FF00)
}

/// The simulated desktop: a photographic wallpaper, a menu bar and overlapping windows, composed like a window server.
public final class DesktopScene {
    public let width: Int
    public let height: Int
    public var layers = [Layer]()
    public let wallpaper: Bitmap
    public let blurred: Bitmap
    public let photo: CGImage?
    public let frame: PixelFrame

    public init(width: Int = 2560, height: Int = 1600) {
        self.width = width
        self.height = height
        frame = PixelFrame(width: width, height: height)
        wallpaper = Bitmap(width: width, height: height)
        blurred = Bitmap(width: width, height: height)
        let url = URL(fileURLWithPath: "/System/Library/Desktop Pictures/Sonoma.heic")
        photo = CGImageSourceCreateWithURL(url as CFURL, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
        if let photo {
            let scale = max(CGFloat(width) / CGFloat(photo.width), CGFloat(height) / CGFloat(photo.height))
            let w = CGFloat(photo.width) * scale, h = CGFloat(photo.height) * scale
            DesktopScene.draw(photo, in: wallpaper, CGRect(x: (CGFloat(width) - w) / 2, y: (CGFloat(height) - h) / 2, width: w, height: h))
        } else {
            // Without the system picture the scene still has smooth, many-coloured content behind the windows.
            let gradient = CGGradient(colorsSpace: nil, colors: [rgb(0x1B3A6B), rgb(0xE08A4F), rgb(0x3F7D4E)] as CFArray, locations: [0, 0.55, 1])!
            wallpaper.context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: width, y: height), options: [])
        }
        let small = Bitmap(width: width / 32, height: height / 32)
        small.context.interpolationQuality = .high
        small.context.draw(wallpaper.context.makeImage()!, in: CGRect(x: 0, y: 0, width: small.width, height: small.height))
        blurred.context.interpolationQuality = .high
        blurred.context.draw(small.context.makeImage()!, in: CGRect(x: 0, y: 0, width: width, height: height))
        for index in 0..<(width * height) { wallpaper.pixels[index] |= 0xFF00_0000; blurred.pixels[index] |= 0xFF00_0000 }
        layers.append(Layer(bitmap: wallpaper, x: 0, y: 0))
    }

    /// Draws an image the right way up into a bitmap whose context is flipped.
    static func draw(_ image: CGImage, in bitmap: Bitmap, _ rect: CGRect) {
        bitmap.context.saveGState()
        bitmap.context.translateBy(x: rect.minX, y: rect.maxY)
        bitmap.context.scaleBy(x: 1, y: -1)
        bitmap.context.draw(image, in: CGRect(x: 0, y: 0, width: rect.width, height: rect.height))
        bitmap.context.restoreGState()
    }

    /// Composes all visible layers into `frame`, bottom to top.
    @discardableResult
    public func render() -> PixelFrame {
        for layer in layers where layer.visible {
            let bitmap = layer.bitmap
            let y0 = max(0, layer.y), y1 = min(height, layer.y + bitmap.height)
            let x0 = max(0, layer.x), x1 = min(width, layer.x + bitmap.width)
            guard y0 < y1, x0 < x1 else { continue }
            let opaqueX0 = max(x0, layer.x + layer.opaque.x), opaqueX1 = min(x1, layer.x + layer.opaque.maxX)
            for line in y0..<y1 {
                let source = bitmap.pixels + (line - layer.y) * bitmap.width - layer.x
                let target = frame.pixels + line * width
                let row = line - layer.y
                if row >= layer.opaque.y, row < layer.opaque.maxY, opaqueX0 < opaqueX1 {
                    for i in x0..<opaqueX0 { let p = source[i]; if p >> 24 != 0 { target[i] = over(p, target[i]) } }
                    (target + opaqueX0).update(from: source + opaqueX0, count: opaqueX1 - opaqueX0)
                    for i in opaqueX1..<x1 { let p = source[i]; if p >> 24 != 0 { target[i] = over(p, target[i]) } }
                } else {
                    for i in x0..<x1 { let p = source[i]; if p >> 24 != 0 { target[i] = p >> 24 == 255 ? p : over(p, target[i]) } }
                }
            }
        }
        return frame
    }
}

// MARK: - Content

public enum Content {
    static let keywords = ["func", "let", "var", "guard", "return", "if", "else", "for", "in", "throw", "try", "struct", "final", "class", "private", "public", "switch", "case"]
    static let names = ["session", "encoder", "frame", "budget", "tile", "packet", "viewport", "decoder", "payload", "sequence", "cursor", "region", "update", "window",
                        "transport", "capture", "pixelBuffer", "timestamp", "generation", "acknowledged", "pending", "refresh", "latency", "bitrate"]
    static let calls = ["makeSession(width:", "encode(frame:", "append(contentsOf:", "withUnsafeBytes", "decodeBatch(from:", "schedule(after:", "invalidate()", "commit(tiles:",
                        "measure(elapsed:", "present(on:"]
    static let strings = ["\"readable small text\"", "\"viewport \\(width)x\\(height)\"", "\"retry after \\(delay) ms\"", "\"exact\"", "\"no key frame\""]
    static let words = ["remote", "screen", "latency", "the", "of", "and", "a", "to", "is", "in", "that", "pixels", "text", "window", "when", "network", "frame", "update",
                        "quality", "stays", "readable", "small", "changes", "arrive", "fast", "enough", "drag", "menu", "click", "moves", "content", "exact", "video",
                        "motion", "with", "for", "every", "budget", "under", "modest", "connection", "phone", "desktop", "sharp", "responsive", "without", "waiting"]

    /// Syntax-coloured source code at 12 pt on a 2x display, as in a dark editor.
    public static func code(width: Int, height: Int, seed: UInt64) -> Bitmap {
        let bitmap = Bitmap(width: width, height: height)
        bitmap.fill(CGRect(x: 0, y: 0, width: width, height: height), rgb(0x1E1F22))
        let font = CTFontCreateWithName("Menlo-Regular" as CFString, 24, nil)
        let colours: [CGColor] = [rgb(0xFC5FA3), rgb(0x67B7A4), rgb(0xD0BF69), rgb(0xFC6A5D), rgb(0xA167E6), rgb(0xDFDFE0), rgb(0x6C7986)]
        var random = Random(seed)
        var indent = 0
        var line = 0
        var y = 36
        while y < height {
            line += 1
            bitmap.text(String(format: "%4d", line), x: 14, y: CGFloat(y), font: font, colour: rgb(0x5A5F66))
            var x = CGFloat(96 + indent * 58)
            if random.next() % 9 == 0 {
                bitmap.text("// " + (0..<(4 + random.next() % 8)).map { _ in random.pick(words) }.joined(separator: " "), x: x, y: CGFloat(y), font: font, colour: colours[6])
            } else if random.next() % 7 != 0 {
                for _ in 0..<(3 + random.next() % 6) {
                    let kind = random.next() % 10
                    let token: String, colour: CGColor
                    switch kind {
                    case 0, 1: token = random.pick(keywords); colour = colours[0]
                    case 2, 3: token = random.pick(calls); colour = colours[1]
                    case 4: token = random.pick(strings); colour = colours[3]
                    case 5: token = String(random.next() % 4096); colour = colours[2]
                    case 6: token = random.pick(["=", "==", "->", "{", "}", "+=", "??", "&&"]); colour = colours[5]
                    default: token = random.pick(names); colour = kind == 7 ? colours[4] : colours[5]
                    }
                    if x + Bitmap.measure(token, font: font) > CGFloat(width - 30) { break }
                    x += bitmap.text(token, x: x, y: CGFloat(y), font: font, colour: colour) + 14.45
                }
                let change = random.next() % 6
                if change == 0, indent < 5 { indent += 1 } else if change == 1, indent > 0 { indent -= 1 }
            }
            y += 34
        }
        return bitmap
    }

    /// An article: black proportional text on white with headings and photographs.
    public static func article(width: Int, height: Int, seed: UInt64, photo: CGImage?) -> Bitmap {
        let bitmap = Bitmap(width: width, height: height)
        bitmap.fill(CGRect(x: 0, y: 0, width: width, height: height), rgb(0xFFFFFF))
        let body = CTFontCreateWithName("HelveticaNeue" as CFString, 30, nil)
        let heading = CTFontCreateWithName("HelveticaNeue-Bold" as CFString, 52, nil)
        var random = Random(seed)
        let left = CGFloat(90), right = CGFloat(width - 90)
        var y = 110
        var block = 0
        while y < height - 60 {
            block += 1
            if block % 4 == 1 {
                let title = (0..<(3 + random.next() % 4)).map { _ in random.pick(words).capitalized }.joined(separator: " ")
                bitmap.text(title, x: left, y: CGFloat(y), font: heading, colour: rgb(0x111111))
                y += 76
            } else if block % 4 == 3, let photo {
                let w = Int(right - left), h = w * 9 / 20
                if y + h > height { break }
                let side = min(photo.width, photo.height) / 3
                let crop = photo.cropping(to: CGRect(x: random.next() % (photo.width - side * 2), y: random.next() % (photo.height - side), width: side * 2, height: side * 9 / 10))
                if let crop { DesktopScene.draw(crop, in: bitmap, CGRect(x: left, y: CGFloat(y - 20), width: CGFloat(w), height: CGFloat(h))) }
                y += h + 50
            } else {
                for _ in 0..<(3 + random.next() % 5) {
                    var x = left
                    while true {
                        let word = random.pick(words)
                        let advance = Bitmap.measure(word + " ", font: body)
                        if x + advance > right { break }
                        bitmap.text(word, x: x, y: CGFloat(y), font: body, colour: rgb(0x1D1D1F))
                        x += advance
                    }
                    y += 44
                    if y >= height - 60 { break }
                }
                y += 30
            }
        }
        for index in 0..<(width * height) { bitmap.pixels[index] |= 0xFF00_0000 }
        return bitmap
    }

    public static func menuBar(width: Int, clock: String) -> Bitmap {
        let bitmap = Bitmap(width: width, height: 50)
        bitmap.fill(CGRect(x: 0, y: 0, width: width, height: 50), rgb(0xE9E7E4))
        let font = CTFontCreateUIFontForLanguage(.system, 27, nil)!
        let bold = CTFontCreateUIFontForLanguage(.emphasizedSystem, 27, nil)!
        var x = CGFloat(70)
        x += bitmap.text("Editor", x: x, y: 35, font: bold, colour: rgb(0x111111)) + 38
        for title in ["File", "Edit", "View", "Find", "Navigate", "Window", "Help"] { x += bitmap.text(title, x: x, y: 35, font: font, colour: rgb(0x111111)) + 38 }
        bitmap.text(clock, x: CGFloat(width) - 30 - Bitmap.measure(clock, font: font), y: 35, font: font, colour: rgb(0x111111))
        return bitmap
    }

    public static func menu(items: [String], highlighted: Int?) -> Bitmap {
        let margin = 40, width = 520, row = 46
        let height = items.count * row + 20
        let bitmap = Bitmap(width: width + 2 * margin, height: height + 2 * margin)
        let path = CGPath(roundedRect: CGRect(x: margin, y: margin, width: width, height: height), cornerWidth: 14, cornerHeight: 14, transform: nil)
        bitmap.context.saveGState()
        bitmap.context.setShadow(offset: CGSize(width: 0, height: -10), blur: 28, color: rgb(0x000000, 0.4))
        bitmap.context.addPath(path)
        bitmap.context.setFillColor(rgb(0xF4F4F4))
        bitmap.context.fillPath()
        bitmap.context.restoreGState()
        let font = CTFontCreateUIFontForLanguage(.system, 27, nil)!
        for (index, item) in items.enumerated() {
            let top = margin + 10 + index * row
            if item == "-" { bitmap.fill(CGRect(x: margin + 20, y: top + row / 2, width: width - 40, height: 2), rgb(0xD0D0D0)); continue }
            if index == highlighted {
                bitmap.context.addPath(CGPath(roundedRect: CGRect(x: margin + 10, y: top, width: width - 20, height: row), cornerWidth: 8, cornerHeight: 8, transform: nil))
                bitmap.context.setFillColor(rgb(0x2F7BF6))
                bitmap.context.fillPath()
            }
            bitmap.text(item, x: CGFloat(margin + 34), y: CGFloat(top + 33), font: font, colour: index == highlighted ? rgb(0xFFFFFF) : rgb(0x1D1D1F))
        }
        return bitmap
    }

    public static func sidebarOverlay(width: Int, height: Int) -> Bitmap {
        let bitmap = Bitmap(width: width, height: height)
        let font = CTFontCreateUIFontForLanguage(.system, 26, nil)!
        var random = Random(99)
        for row in 0..<(height / 44 - 1) {
            let name = random.pick(names).capitalized + random.pick(["Controller", "View", "Model", "Tests", "Codec", "Pipeline"]) + ".swift"
            bitmap.text(name, x: 28, y: CGFloat(48 + row * 44), font: font, colour: rgb(0xF0F0F0, 0.92))
        }
        return bitmap
    }
}

public func writePNG(_ frame: PixelFrame, to path: String) {
    let data = Data(bytes: frame.pixels, count: frame.count * 4) as CFData
    guard let provider = CGDataProvider(data: data),
          let image = CGImage(width: frame.width, height: frame.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: frame.width * 4,
                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                              provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
          let destination = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, "public.png" as CFString, 1, nil) else { return }
    CGImageDestinationAddImage(destination, image, nil)
    CGImageDestinationFinalize(destination)
}
