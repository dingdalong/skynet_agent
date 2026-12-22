import AppKit
import WebKit

final class CalibratorHost: NSObject, NSApplicationDelegate, WKScriptMessageHandler, WKNavigationDelegate {
    let url: URL
    let outJsonPath: String
    var window: NSWindow!
    var web: WKWebView!
    var activity: NSObjectProtocol?

    init(url: URL, outJsonPath: String) {
        self.url = url
        self.outJsonPath = outJsonPath
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .latencyCritical],
            reason: "Liquid Glass Optical Calibration"
        )
        window = NSWindow(
            contentRect: NSRect(x: 40, y: 40, width: 320, height: 160),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let config = WKWebViewConfiguration()
        config.userContentController.add(self, name: "log")
        web = WKWebView(frame: NSRect(x: 0, y: 0, width: 320, height: 160), configuration: config)
        web.navigationDelegate = self
        window.contentView = web
        window.level = .floating
        window.orderFrontRegardless()
        web.load(URLRequest(url: url))
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        print("FATAL: WKWebView WebContent process terminated")
        fflush(stdout)
        exit(2)
    }

    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        let s = "\(message.body)"
        if s.hasPrefix("RESULT_JSON:") {
            let json = String(s.dropFirst("RESULT_JSON:".count))
            try! json.write(toFile: outJsonPath, atomically: true, encoding: .utf8)
            print("[HOST] Saved calibration result to \(outJsonPath)")
            fflush(stdout)
            exit(0)
        }
        print(s)
        fflush(stdout)
        if s.hasPrefix("FATAL:") { exit(1) }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let host = CalibratorHost(
    url: URL(string: CommandLine.arguments[1])!,
    outJsonPath: CommandLine.arguments[2]
)
app.delegate = host
app.run()
