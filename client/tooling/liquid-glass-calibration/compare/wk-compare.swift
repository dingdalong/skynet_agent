import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import WebKit

// Full-viewport explicit-sRGB macOS WKWebView host for Liquid Glass comparison & benchmarking.
// Synchronizes every viewport resize and every 2x sRGB snapshot write via explicit JS acks,
// ensuring zero race conditions before writing final JSON results and exiting.

let sRGBSpace = CGColorSpace(name: CGColorSpace.sRGB)!

func saveImageAsSRGBPNG(_ image: NSImage, to path: String) -> Bool {
    var rect = CGRect(origin: .zero, size: image.size)
    guard let cg = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) else {
        return false
    }
    let w = cg.width
    let h = cg.height
    guard let ctx = CGContext(
        data: nil,
        width: w,
        height: h,
        bitsPerComponent: 8,
        bytesPerRow: w * 4,
        space: sRGBSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        return false
    }
    ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
    guard let outCG = ctx.makeImage() else { return false }
    let url = URL(fileURLWithPath: path)
    let parent = url.deletingLastPathComponent()
    try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
    guard let dest = CGImageDestinationCreateWithURL(
        url as CFURL,
        UTType.png.identifier as CFString,
        1,
        nil
    ) else {
        return false
    }
    CGImageDestinationAddImage(dest, outCG, nil)
    return CGImageDestinationFinalize(dest)
}

final class WKCompareHost: NSObject, NSApplicationDelegate, WKScriptMessageHandler {
    let url: URL
    let outJsonPath: String
    let snapRoot: String
    var window: NSWindow!
    var web: WKWebView!
    var activity: NSObjectProtocol?
    var pendingSnaps = 0
    var finishedResult = false

    init(url: URL, outJsonPath: String, snapRoot: String) {
        self.url = url
        self.outJsonPath = outJsonPath
        self.snapRoot = snapRoot
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        try? FileManager.default.createDirectory(atPath: snapRoot, withIntermediateDirectories: true)
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .latencyCritical],
            reason: "Liquid Glass WKWebView Comparison & Benchmark"
        )
        window = NSWindow(
            contentRect: NSRect(x: 40, y: 40, width: 1280, height: 800),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.colorSpace = .sRGB
        window.ignoresMouseEvents = true
        window.alphaValue = 1.0

        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        cfg.userContentController.add(self, name: "compare")
        web = WKWebView(frame: NSRect(x: 0, y: 0, width: 1280, height: 800), configuration: cfg)
        window.contentView = web
        window.level = .floating
        window.orderFrontRegardless()
        web.load(URLRequest(url: url))
    }

    func ack(_ reqId: String, ok: Bool, detail: String = "") {
        let escaped = detail
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let js = "window.__wkHostAck && window.__wkHostAck(\"\(reqId)\", \(ok ? "true" : "false"), \"\(escaped)\");"
        web.evaluateJavaScript(js, completionHandler: nil)
    }

    func maybeExit() {
        if finishedResult && pendingSnaps == 0 {
            if let act = activity {
                ProcessInfo.processInfo.endActivity(act)
                activity = nil
            }
            exit(0)
        }
    }

    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let dict = message.body as? [String: Any],
              let type = dict["type"] as? String else {
            return
        }

        switch type {
        case "log":
            if let text = dict["text"] as? String {
                print(text)
                fflush(stdout)
            }

        case "resize":
            let reqId = dict["id"] as? String ?? ""
            let w = (dict["width"] as? NSNumber)?.doubleValue ?? 1280
            let h = (dict["height"] as? NSNumber)?.doubleValue ?? 800
            let size = NSSize(width: w, height: h)
            window.setContentSize(size)
            web.frame = NSRect(origin: .zero, size: size)
            web.needsLayout = true
            window.displayIfNeeded()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                self.ack(reqId, ok: true)
            }

        case "snapshot":
            let reqId = dict["id"] as? String ?? ""
            guard let relPath = dict["relPath"] as? String else {
                ack(reqId, ok: false, detail: "missing relPath")
                return
            }
            let w = (dict["width"] as? NSNumber)?.doubleValue ?? Double(web.bounds.width)
            let h = (dict["height"] as? NSNumber)?.doubleValue ?? Double(web.bounds.height)

            pendingSnaps += 1
            let cfg = WKSnapshotConfiguration()
            cfg.rect = CGRect(x: 0, y: 0, width: w, height: h)
            // WKSnapshotConfiguration.snapshotWidth is specified in points (multiplied by backingScaleFactor=2 on Retina -> 2560x1600 / 860x1600 px)
            cfg.snapshotWidth = NSNumber(value: w)
            let outPath = URL(fileURLWithPath: snapRoot).appendingPathComponent(relPath).path

            web.takeSnapshot(with: cfg) { img, err in
                defer {
                    self.pendingSnaps -= 1
                    self.maybeExit()
                }
                guard let img = img else {
                    self.ack(reqId, ok: false, detail: String(describing: err))
                    return
                }
                let ok = saveImageAsSRGBPNG(img, to: outPath)
                self.ack(reqId, ok: ok, detail: ok ? outPath : "save failed")
            }

        case "result":
            guard let jsonText = dict["json"] as? String else {
                fputs("[WK-COMPARE] FATAL: missing result json\n", stderr)
                exit(1)
            }
            do {
                try jsonText.write(toFile: outJsonPath, atomically: true, encoding: .utf8)
                print("[WK-COMPARE] Saved \(outJsonPath)")
                fflush(stdout)
                finishedResult = true
                maybeExit()
            } catch {
                fputs("[WK-COMPARE] FATAL: failed writing result: \(error)\n", stderr)
                exit(1)
            }

        case "fatal":
            let text = dict["text"] as? String ?? "unknown fatal error"
            fputs("[WK-COMPARE] FATAL: \(text)\n", stderr)
            exit(1)

        default:
            break
        }
    }
}

guard CommandLine.arguments.count >= 4 else {
    fputs("Usage: wk-compare <url> <out_json> <snap_dir>\n", stderr)
    exit(1)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let host = WKCompareHost(
    url: URL(string: CommandLine.arguments[1])!,
    outJsonPath: CommandLine.arguments[2],
    snapRoot: CommandLine.arguments[3]
)
app.delegate = host
app.run()
