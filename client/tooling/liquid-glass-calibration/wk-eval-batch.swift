import AppKit
import WebKit

final class EvalHost: NSObject, NSApplicationDelegate, WKScriptMessageHandler {
    let url: URL
    let outDir: String
    var window: NSWindow!
    var web: WKWebView!

    init(url: URL, outDir: String) {
        self.url = url
        self.outDir = outDir
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        window = NSWindow(
            contentRect: NSRect(x: 40, y: 40, width: 320, height: 180),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let config = WKWebViewConfiguration()
        config.userContentController.add(self, name: "log")
        config.userContentController.add(self, name: "save")
        web = WKWebView(frame: NSRect(x: 0, y: 0, width: 320, height: 180), configuration: config)
        window.contentView = web
        window.orderBack(nil)
        web.load(URLRequest(url: url))
    }

    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        if message.name == "save" {
            guard let dict = message.body as? [String: String],
                  let name = dict["name"],
                  let b64 = dict["data"],
                  let bytes = Data(base64Encoded: b64) else {
                print("FATAL: invalid save payload")
                exit(1)
            }
            let outURL = URL(fileURLWithPath: outDir).appendingPathComponent(name)
            try! bytes.write(to: outURL)
            return
        }
        let s = "\(message.body)"
        print(s)
        fflush(stdout)
        if s == "DONE" { exit(0) }
        if s.hasPrefix("FATAL:") { exit(1) }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let host = EvalHost(
    url: URL(string: CommandLine.arguments[1])!,
    outDir: CommandLine.arguments[2]
)
app.delegate = host
app.run()
