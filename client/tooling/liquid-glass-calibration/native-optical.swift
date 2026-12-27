import AppKit
import Foundation
import ImageIO

func loadCGImage(_ path: String) -> CGImage {
    let url = URL(fileURLWithPath: path)
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
          let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
        fatalError("Failed to load image at \(path)")
    }
    return cg
}

final class KeyableBorderlessWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

struct CustomPillSpec: Decodable {
    let x: Double
    let y: Double
    let w: Double
    let h: Double
    let radius: Double
    let iconMode: String?
}

struct CustomLayoutSpec: Decodable {
    let width: Double
    let height: Double
    let pills: [CustomPillSpec]
}

final class OpticalNativeDelegate: NSObject, NSApplicationDelegate {
    let dir: String
    let borderless: Bool
    var window: NSWindow!
    var root: NSView!
    var bg: NSView!
    var glassViews: [NSView] = []
    var imgCache: [String: CGImage] = [:]

    init(dir: String, borderless: Bool) {
        self.dir = dir
        self.borderless = borderless
    }

    func cachedImage(_ name: String) -> CGImage {
        if let hit = imgCache[name] { return hit }
        let cg = loadCGImage("\(dir)/\(name)")
        imgCache[name] = cg
        return cg
    }

    func makeIconView(_ filename: String, frame: NSRect) -> NSView {
        let v = NSView(frame: frame)
        v.wantsLayer = true
        v.layer?.contents = cachedImage(filename)
        v.layer?.contentsGravity = .resizeAspectFill
        v.layer?.cornerRadius = frame.width * 0.23
        v.layer?.cornerCurve = .continuous
        v.layer?.masksToBounds = true
        return v
    }

    func applyScene(
        chart: String,
        isDark: Bool,
        styleName: String,
        layout: String,
        sceneTag: String = "legacy"
    ) {
        var customSpec: CustomLayoutSpec? = nil
        if layout.hasPrefix("custom:") {
            let specPath = String(layout.dropFirst("custom:".count))
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: specPath)),
                  let decoded = try? JSONDecoder().decode(CustomLayoutSpec.self, from: data) else {
                fatalError("Failed to decode custom layout spec at \(specPath)")
            }
            customSpec = decoded
        }

        let isNarrow = (layout == "prod-narrow")
        let winSize: NSSize
        if let spec = customSpec {
            winSize = NSSize(width: spec.width, height: spec.height)
        } else {
            winSize = isNarrow ? NSSize(width: 430, height: 800) : NSSize(width: 1280, height: 800)
        }
        if window.contentLayoutRect.size != winSize {
            window.setContentSize(winSize)
            root.frame = NSRect(origin: .zero, size: winSize)
            bg.frame = root.bounds
        }
        window.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        bg.layer?.contents = cachedImage(chart)
        for v in glassViews { v.removeFromSuperview() }
        glassViews.removeAll()

        if #available(macOS 26.0, *) {
            let style: NSGlassEffectView.Style = (styleName == "regular") ? .regular : .clear
            func addGlass(_ x: CGFloat, _ yTop: CGFloat, _ w: CGFloat, _ h: CGFloat, radius: CGFloat = 28, iconMode: String = "none") {
                let yBottom = winSize.height - yTop - h
                let g = NSGlassEffectView(frame: NSRect(x: x, y: yBottom, width: w, height: h))
                g.cornerRadius = min(radius, min(w, h) * 0.5)
                g.style = style
                if #available(macOS 27.0, *) { g.effectIsInteractive = true }
                if iconMode != "none" {
                    let content = NSView(frame: NSRect(x: 0, y: 0, width: w, height: h))
                    content.wantsLayer = true
                    // Exact production insets from Launchers.tsx getBoundingClientRect():
                    // firstIcon = (16, 16, 60x60), stride = 72pt (wide) or 68pt (narrow)
                    let strideX = (iconMode == "narrow3") ? 68 : 72
                    for (idx, file) in ["agent.webp", "settings.webp", "app-center.webp"].enumerated() {
                        content.addSubview(makeIconView(file, frame: NSRect(x: 16 + idx * strideX, y: 16, width: 60, height: 60)))
                    }
                    let dotX = 16 + 30 - 2
                    let dot = NSView(frame: NSRect(x: dotX, y: 6, width: 4, height: 4))
                    dot.wantsLayer = true
                    dot.layer?.backgroundColor = NSColor(white: 1.0, alpha: 0.90).cgColor
                    dot.layer?.cornerRadius = 2
                    content.addSubview(dot)
                    g.contentView = content
                }
                root.addSubview(g)
                glassViews.append(g)
            }
            if let spec = customSpec {
                for pill in spec.pills {
                    addGlass(
                        CGFloat(pill.x),
                        CGFloat(pill.y),
                        CGFloat(pill.w),
                        CGFloat(pill.h),
                        radius: CGFloat(pill.radius),
                        iconMode: pill.iconMode ?? "none"
                    )
                }
            } else if layout == "grid" {
                addGlass(336, 150, 608, 92)
                addGlass(240, 360, 100, 92)
                addGlass(516, 360, 248, 92)
                addGlass(336, 580, 608, 92)
            } else if layout == "val" {
                addGlass(444, 150, 392, 92)
                addGlass(240, 360, 100, 92)
                addGlass(580, 360, 248, 92)
                addGlass(444, 580, 392, 92)
            } else if layout == "real" {
                addGlass(336, 418, 608, 92)
                addGlass(516, 568, 248, 92)
                addGlass(240, 688, 100, 92)
                addGlass(516, 688, 248, 92, iconMode: "wide3")
            } else if layout == "prod-wide" {
                // Exact production wide Dock widths from Launchers.tsx getBoundingClientRect(): 92 / 236 / 596 pt
                addGlass(342, 418, 596, 92)
                addGlass(522, 568, 236, 92)
                addGlass(244, 688, 92, 92)
                addGlass(522, 688, 236, 92, iconMode: "wide3")
            } else if layout == "prod-narrow" {
                // Exact production narrow Dock widths from Launchers.tsx getBoundingClientRect(): 92 / 228 / 296 pt
                addGlass(67, 418, 296, 92)
                addGlass(101, 568, 228, 92)
                addGlass(169, 688, 92, 92)
            }
        }

        // Re-assert app & key window activation on every scene change so macOS NSGlassEffectView
        // never silently degrades into its flat frosted inactive-window appearance.
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        root.needsDisplay = true
        window.displayIfNeeded()

        func emitReady(attempt: Int) {
            let active = NSApp.isActive
            let key = window.isKeyWindow
            if (!active || !key) && attempt < 16 {
                NSApp.activate(ignoringOtherApps: true)
                window.makeKeyAndOrderFront(nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(25)) {
                    emitReady(attempt: attempt + 1)
                }
                return
            }
            root.needsDisplay = true
            window.displayIfNeeded()
            print(
                "READY \(chart) \(isDark ? "dark" : "light") \(styleName) \(layout) tag=\(sceneTag) active=\(active ? 1 : 0) key=\(key ? 1 : 0) w=\(Int(winSize.width)) h=\(Int(winSize.height))"
            )
            fflush(stdout)
        }
        emitReady(attempt: 0)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let size = NSSize(width: 1280, height: 800)
        if borderless {
            window = KeyableBorderlessWindow(
                contentRect: NSRect(origin: NSPoint(x: 80, y: 80), size: size),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.isOpaque = true
            window.hasShadow = false
        } else {
            window = NSWindow(
                contentRect: NSRect(origin: NSPoint(x: 80, y: 80), size: size),
                styleMask: [.titled, .closable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.title = "Native Optical Calibration"
        }
        window.colorSpace = .sRGB

        root = NSView(frame: NSRect(origin: .zero, size: size))
        root.wantsLayer = true
        bg = NSView(frame: root.bounds)
        bg.wantsLayer = true
        bg.layer?.contentsGravity = .resizeAspectFill
        bg.autoresizingMask = [.width, .height]
        root.addSubview(bg)

        window.contentView = root
        if !borderless {
            applyScene(chart: "chart-luminance.png", isDark: false, styleName: "clear", layout: "grid")
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        let ws = NSWorkspace.shared
        let prefs: [String: Any] = [
            "reduceTransparency": ws.accessibilityDisplayShouldReduceTransparency,
            "increaseContrast": ws.accessibilityDisplayShouldIncreaseContrast,
            "reduceMotion": ws.accessibilityDisplayShouldReduceMotion,
            "differentiateWithoutColor": ws.accessibilityDisplayShouldDifferentiateWithoutColor,
            "appleInterfaceStyle": UserDefaults.standard.string(forKey: "AppleInterfaceStyle") ?? "Light",
            "backingScaleFactor": Double(window.backingScaleFactor),
        ]
        if let jsonData = try? JSONSerialization.data(withJSONObject: prefs, options: [.sortedKeys]),
           let jsonStr = String(data: jsonData, encoding: .utf8) {
            print("SYSTEM_PREFS \(jsonStr)")
        }
        print("WINDOW_ID \(window.windowNumber)")
        fflush(stdout)

        DispatchQueue.global(qos: .userInteractive).async {
            while let line = readLine() {
                let parts = line.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ").map(String.init)
                if parts.first == "QUIT" { exit(0) }
                guard parts.count >= 4 else { continue }
                let tag = parts.count >= 5 ? parts[4] : "legacy"
                DispatchQueue.main.async {
                    self.applyScene(
                        chart: parts[0],
                        isDark: parts[1] == "dark",
                        styleName: parts[2],
                        layout: parts[3],
                        sceneTag: tag
                    )
                }
            }
        }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let borderlessFlag = CommandLine.arguments.contains("--borderless")
let delegate = OpticalNativeDelegate(dir: CommandLine.arguments[1], borderless: borderlessFlag)
app.delegate = delegate
app.run()
