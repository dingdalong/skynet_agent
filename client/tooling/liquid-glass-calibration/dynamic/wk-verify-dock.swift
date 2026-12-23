import AppKit
import Foundation
import WebKit

// Hosts verify-dock-motion.bundle.js inside a real macOS 27 WKWebView (Metal WebGL),
// captures Dock PNG snapshots on demand (for final-pixel verification), and writes JSON results.
final class VerifyDockHost: NSObject, NSApplicationDelegate, WKScriptMessageHandler {
    let url: URL
    let outJson: String
    let snapDir: String
    var window: NSWindow!
    var web: WKWebView!
    var activity: NSObjectProtocol?

    init(url: URL, outJson: String, snapDir: String) {
        self.url = url
        self.outJson = outJson
        self.snapDir = snapDir
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        try? FileManager.default.createDirectory(atPath: snapDir, withIntermediateDirectories: true)
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .latencyCritical],
            reason: "Stage 1B Formal Dock Verification"
        )
        window = NSWindow(
            contentRect: NSRect(x: 40, y: 40, width: 1280, height: 800),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.ignoresMouseEvents = true
        window.alphaValue = 1.0
        let cfg = WKWebViewConfiguration()
        cfg.userContentController.add(self, name: "log")
        web = WKWebView(frame: NSRect(x: 0, y: 0, width: 1280, height: 800), configuration: cfg)
        window.contentView = web
        window.level = .floating
        window.orderFrontRegardless()
        web.load(URLRequest(url: url))
    }

    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        let s = "\(message.body)"
        if s.hasPrefix("SNAP:") {
            let name = String(s.dropFirst(5))
            let cfg = WKSnapshotConfiguration()
            cfg.rect = CGRect(x: 0, y: 650, width: 1280, height: 150)
            cfg.snapshotWidth = 1280
            web.takeSnapshot(with: cfg) { img, _ in
                guard let img, let tiff = img.tiffRepresentation,
                      let rep = NSBitmapImageRep(data: tiff),
                      let png = rep.representation(using: .png, properties: [:]) else { return }
                try? png.write(to: URL(fileURLWithPath: "\(self.snapDir)/\(name).png"))
                print("[HOST] Saved snapshot \(name).png")
                fflush(stdout)
            }
            return
        }
        if s.hasPrefix("RESULT_JSON:") {
            try! String(s.dropFirst("RESULT_JSON:".count)).write(toFile: outJson, atomically: true, encoding: .utf8)
            print("[HOST] Saved \(outJson)")
            fflush(stdout)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { exit(0) }
            return
        }
        print(s); fflush(stdout)
        if s.hasPrefix("FATAL:") { exit(1) }
    }
}

guard CommandLine.arguments.count >= 4 else {
    fputs("Usage: wk-verify-dock <url> <out_json> <snap_dir>\n", stderr)
    exit(1)
}
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let host = VerifyDockHost(
    url: URL(string: CommandLine.arguments[1])!,
    outJson: CommandLine.arguments[2],
    snapDir: CommandLine.arguments[3]
)
app.delegate = host
app.run()
