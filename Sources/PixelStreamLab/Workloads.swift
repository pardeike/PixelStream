import CoreGraphics
import CoreText
import Foundation
import PixelStream

/// The desktop that every workload starts from: an article window, a dark editor with a translucent sidebar and a menu bar.
public final class StandardDesktop {
    public let scene = DesktopScene()
    public let article: Window
    public let editor: Window
    public let codeA: Bitmap
    public let codeB: Bitmap
    public let articleContent: Bitmap
    public let sidebarOverlay: Bitmap
    public let menuBar: Layer
    public let menu: Layer
    public var caret: PixelRect?

    public init() {
        articleContent = Content.article(width: 1500, height: 6400, seed: 3, photo: scene.photo)
        codeA = Content.code(width: 1240, height: 5440, seed: 11)
        codeB = Content.code(width: 1240, height: 5440, seed: 29)
        article = Window(x: 120, y: 110, width: 1500, height: 1180, title: "Field Notes — Remote Screens", dark: false, content: articleContent)
        editor = Window(x: 900, y: 250, width: 1540, height: 1240, title: "StreamEncoder.swift — PixelStream", dark: true, sidebar: 300, content: codeA)
        sidebarOverlay = Content.sidebarOverlay(width: 300, height: 1240 - Window.titleBar - 20)
        menuBar = Layer(bitmap: Content.menuBar(width: scene.width, clock: "Sun 29 Nov 09:41"), x: 0, y: 0)
        menu = Layer(bitmap: Content.menu(items: ["New"], highlighted: nil), x: 0, y: 0, opaque: PixelRect(x: 0, y: 0, width: 0, height: 0))
        menu.visible = false
        scene.layers += [article.layer, editor.layer, menuBar, menu]
        refreshEditor()
    }

    public func refreshEditor() { editor.refresh(sidebarPicture: scene.blurred, sidebarOverlay: sidebarOverlay, caret: caret) }

    public func raiseArticle() {
        scene.layers.removeAll { $0 === article.layer }
        scene.layers.insert(article.layer, at: scene.layers.firstIndex { $0 === menuBar }!)
    }

    public func showMenu(items: [String], highlighted: Int?, x: Int) {
        menu.bitmap = Content.menu(items: items, highlighted: highlighted)
        menu.opaque = PixelRect(x: 0, y: 0, width: 0, height: 0)
        menu.x = x - 40
        menu.y = 50 - 40
        menu.visible = true
    }
}

/// A scripted interaction at 60 frames per second.
public struct Workload {
    public let name: String
    public let summary: String
    public let frames: Int
    /// The last frame that changes the screen. The frames after it measure how fast the picture settles.
    public let lastChange: Int
    let body: (Int, StandardDesktop) -> FrameHints

    public func step(_ index: Int, _ desktop: StandardDesktop) -> FrameHints { body(index, desktop) }
}

public enum Workloads {
    static func pointer(_ x: Int, _ y: Int, vectors: [MotionVector] = []) -> FrameHints {
        var hints = FrameHints()
        hints.pointerX = x
        hints.pointerY = y
        hints.vectors = vectors
        return hints
    }

    /// Wheel steps, a flick with deceleration and a fast reverse scroll.
    static func scrollSpeed(_ index: Int) -> Int {
        switch index {
        case 10..<70: return 4
        case 70..<190: let progress = Double(index - 70) / 120; return Int((96 * (1 - progress) * (1 - progress)).rounded())
        case 220..<270: return -33
        default: return 0
        }
    }

    public static let typing = Workload(name: "typing", summary: "Typing in the editor with a blinking caret", frames: 300, lastChange: 240) { index, desktop in
        let font = CTFontCreateWithName("Menlo-Regular" as CFString, 24, nil)
        let line = 14, startX = 154.0, advance = 14.45
        let text = Array("let update = try encoder.encode(frame, hints: hints, budget: budget) // exact")
        if index == 0 { desktop.codeA.fill(CGRect(x: 96, y: line * 34 + 8, width: desktop.codeA.width - 96, height: 34), rgb(0x1E1F22)) }
        let typed = min(index / 3, text.count)
        if index > 0, index % 3 == 0, typed <= text.count, index <= 240, typed >= 1 {
            desktop.codeA.text(String(text[typed - 1]), x: CGFloat(startX + advance * Double(typed - 1)), y: CGFloat(36 + line * 34), font: font, colour: rgb(0xDFDFE0))
        }
        let caretX = Int(startX + advance * Double(typed))
        desktop.caret = index > 240 || (index / 30) % 2 == 0 ? PixelRect(x: caretX, y: line * 34 + 10, width: 3, height: 30) : nil
        desktop.refreshEditor()
        let content = desktop.editor.contentRect
        return pointer(content.x + caretX, content.y + line * 34 + 24)
    }

    public static let scrollCode = Workload(name: "scroll-code", summary: "Scrolling source code: wheel steps, a flick, a fast reverse", frames: 330, lastChange: 270) { index, desktop in
        if index == 0 { desktop.editor.scroll = 0 }
        let speed = scrollSpeed(index)
        desktop.editor.scroll += speed
        desktop.refreshEditor()
        let content = desktop.editor.contentRect
        return pointer(content.x + content.width / 2, content.y + content.height / 2, vectors: speed == 0 ? [] : [MotionVector(dx: 0, dy: speed)])
    }

    public static let scrollWeb = Workload(name: "scroll-web", summary: "Scrolling an article with photographs", frames: 330, lastChange: 270) { index, desktop in
        if index == 0 { desktop.raiseArticle(); desktop.article.scroll = 0 }
        let speed = scrollSpeed(index)
        desktop.article.scroll += speed
        desktop.article.refresh()
        let content = desktop.article.contentRect
        return pointer(content.x + content.width / 2, content.y + content.height / 2, vectors: speed == 0 ? [] : [MotionVector(dx: 0, dy: speed)])
    }

    public static let drag = Workload(name: "drag", summary: "Dragging the editor window across the desktop", frames: 300, lastChange: 200) { index, desktop in
        func position(_ frame: Int) -> (Int, Int) {
            let clamped = min(max(frame, 20), 200)
            let progress = Double(clamped - 20) / 180
            let eased = (1 - cos(progress * .pi)) / 2
            let x = 900.0 - 620 * eased + 170 * sin(progress * 2 * .pi)
            let y = 250.0 - 110 * sin(progress * .pi) + 60 * eased
            return (Int(x.rounded()), Int(y.rounded()))
        }
        let (x, y) = position(index), (oldX, oldY) = position(index - 1)
        desktop.editor.layer.x = x - Window.margin
        desktop.editor.layer.y = y - Window.margin
        desktop.refreshEditor()
        let moved = x != oldX || y != oldY
        return pointer(x + 700, y + 38, vectors: moved ? [MotionVector(dx: oldX - x, dy: oldY - y)] : [])
    }

    public static let menus = Workload(name: "menus", summary: "Opening two menus and moving the highlight through their items", frames: 260, lastChange: 230) { index, desktop in
        let file = ["New File", "New Window", "Open…", "Open Recent", "-", "Close Tab", "Save", "Save As…", "Revert to Saved", "-", "Print…"]
        let edit = ["Undo Typing", "Redo", "-", "Cut", "Copy", "Paste", "Paste and Match Style", "Select All", "-", "Find", "Spelling and Grammar", "Emoji & Symbols"]
        var pointerY = 30
        switch index {
        case 20..<110:
            let highlighted = index < 30 ? nil : min((index - 30) / 8, file.count - 1)
            desktop.showMenu(items: file, highlighted: highlighted.flatMap { file[$0] == "-" ? nil : $0 }, x: 150)
            pointerY = 60 + (highlighted ?? 0) * 46
        case 140..<230:
            let highlighted = index < 150 ? nil : min((index - 150) / 7, edit.count - 1)
            desktop.showMenu(items: edit, highlighted: highlighted.flatMap { edit[$0] == "-" ? nil : $0 }, x: 232)
            pointerY = 60 + (highlighted ?? 0) * 46
        default:
            desktop.menu.visible = false
        }
        return pointer(index < 125 ? 190 : 270, pointerY)
    }

    public static let switching = Workload(name: "switch", summary: "Switching between two editor tabs five times", frames: 300, lastChange: 230) { index, desktop in
        if [30, 80, 130, 180, 230].contains(index) {
            desktop.editor.content = desktop.editor.content === desktop.codeA ? desktop.codeB : desktop.codeA
            desktop.refreshEditor()
        }
        let content = desktop.editor.contentRect
        return pointer(content.x + 200, content.y - 20)
    }

    public static let video = Workload(name: "video", summary: "A 1280×720 film playing at 30 fps inside the article window", frames: 300, lastChange: 299) { index, desktop in
        if index == 0 { desktop.raiseArticle() }
        if index % 2 == 0, let photo = desktop.scene.photo {
            let time = Double(index) / 60
            let zoom = 0.32 + 0.06 * sin(time * 0.9)
            let w = Double(photo.width) * zoom, h = w * 9 / 16
            let x = (Double(photo.width) - w) * (0.5 + 0.4 * sin(time * 0.55)), y = (Double(photo.height) - h) * (0.5 + 0.35 * cos(time * 0.4))
            if let crop = photo.cropping(to: CGRect(x: x, y: y, width: w, height: h)) {
                DesktopScene.draw(crop, in: desktop.articleContent, CGRect(x: 110, y: 160, width: 1280, height: 720))
                for line in 160..<880 { for i in 110..<1390 { desktop.articleContent.pixels[line * desktop.articleContent.width + i] |= 0xFF00_0000 } }
            }
            desktop.article.refresh()
        }
        let content = desktop.article.contentRect
        return pointer(content.x + 750, content.y + 520)
    }

    public static let idle = Workload(name: "idle", summary: "A blinking caret and one clock tick", frames: 180, lastChange: 150) { index, desktop in
        desktop.caret = index >= 150 || (index / 30) % 2 == 0 ? PixelRect(x: 300, y: 8 * 34 + 10, width: 3, height: 30) : nil
        desktop.refreshEditor()
        if index == 60 { desktop.menuBar.bitmap = Content.menuBar(width: desktop.scene.width, clock: "Sun 29 Nov 09:42") }
        return pointer(1400, 900)
    }

    public static let animation = Workload(name: "animation", summary: "The editor window shrinks and grows twice, like a minimise animation", frames: 240, lastChange: 200) { index, desktop in
        func scale(_ frame: Int) -> Double {
            switch frame {
            case 20..<50: return 1 - 0.7 * Double(frame - 20) / 30
            case 50..<80: return 0.3
            case 80..<110: return 0.3 + 0.7 * Double(frame - 80) / 30
            case 140..<170: return 1 - 0.7 * Double(frame - 140) / 30
            case 170..<200: return 0.3 + 0.7 * Double(frame - 170) / 30
            default: return 1
            }
        }
        let factor = scale(index)
        // The layers that belong to the desktop stay. Only the scaled stand-in of the last frame goes.
        let permanent = [desktop.scene.layers[0], desktop.article.layer, desktop.editor.layer, desktop.menuBar, desktop.menu]
        desktop.scene.layers.removeAll { layer in !permanent.contains { $0 === layer } }
        if factor == 1 {
            desktop.editor.layer.visible = true
        } else {
            desktop.editor.layer.visible = false
            let source = desktop.editor.layer.bitmap
            let width = Int(Double(source.width) * factor), height = Int(Double(source.height) * factor)
            let scaled = Bitmap(width: width, height: height)
            scaled.context.interpolationQuality = .medium
            DesktopScene.draw(source.context.makeImage()!, in: scaled, CGRect(x: 0, y: 0, width: width, height: height))
            let x = desktop.editor.layer.x + (source.width - width) / 2, y = desktop.editor.layer.y + Int(Double(source.height - height) * 0.9)
            desktop.scene.layers.insert(Layer(bitmap: scaled, x: x, y: y, opaque: PixelRect(x: 0, y: 0, width: 0, height: 0)),
                                        at: desktop.scene.layers.firstIndex { $0 === desktop.menuBar }!)
        }
        return pointer(1700, 1500)
    }

    public static let all = [typing, scrollCode, scrollWeb, drag, menus, switching, video, idle, animation]

    public static func named(_ name: String) -> Workload? { all.first { $0.name == name } }
}
