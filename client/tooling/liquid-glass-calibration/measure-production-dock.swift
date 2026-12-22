import AppKit
import Foundation
import WebKit

final class LocalWorkspaceScheme: NSObject, WKURLSchemeHandler {
    let rootDir: URL
    init(rootDir: URL) { self.rootDir = rootDir }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else { return }
        let rel = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let fileURL = rootDir.appendingPathComponent(rel.isEmpty ? "index.html" : rel)
        guard let data = try? Data(contentsOf: fileURL) else {
            let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
            urlSchemeTask.didReceive(resp)
            urlSchemeTask.didFinish()
            return
        }
        let mime: String
        switch fileURL.pathExtension.lowercased() {
        case "html": mime = "text/html; charset=utf-8"
        case "js", "mjs": mime = "application/javascript; charset=utf-8"
        case "css": mime = "text/css; charset=utf-8"
        case "webp": mime = "image/webp"
        case "png": mime = "image/png"
        case "svg": mime = "image/svg+xml"
        case "woff2": mime = "font/woff2"
        default: mime = "application/octet-stream"
        }
        let resp = HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Type": mime, "Content-Length": "\(data.count)"]
        )!
        urlSchemeTask.didReceive(resp)
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}
}

final class MeasureDelegate: NSObject, NSApplicationDelegate, WKScriptMessageHandler {
    let workspaceDir: URL
    var window: NSWindow!
    var web: WKWebView!

    let allAppsJS = """
    [
      {id:'agent', name:'Agent', source:'builtin'},
      {id:'settings', name:'设置', source:'builtin'},
      {id:'app-center', name:'应用中心', source:'builtin'},
      {id:'notes', name:'笔记', source:'catalog'},
      {id:'docs', name:'文档', source:'catalog'},
      {id:'mail', name:'邮件', source:'catalog'},
      {id:'cal', name:'日历', source:'catalog'},
      {id:'files', name:'文件', source:'catalog'}
    ]
    """

    let cases: [(label: String, w: Int, h: Int, wideDock: [String], narrowDock: [String])] = [
        ("wide-1slot", 1280, 800, ["agent"], ["agent"]),
        ("wide-3slot", 1280, 800, ["agent", "settings", "app-center"], ["agent", "settings", "app-center"]),
        ("wide-8slot", 1280, 800, ["agent", "settings", "app-center", "notes", "docs", "mail", "cal", "files"], ["agent", "settings", "app-center", "notes"]),
        ("narrow-1slot", 430, 800, ["agent"], ["agent"]),
        ("narrow-3slot", 430, 800, ["agent", "settings", "app-center"], ["agent", "settings", "app-center"]),
        ("narrow-4slot", 430, 800, ["agent", "settings", "app-center", "notes"], ["agent", "settings", "app-center", "notes"]),
    ]
    var idx = 0
    var results: [[String: Any]] = []

    init(workspaceDir: URL) { self.workspaceDir = workspaceDir }

    func applicationDidFinishLaunching(_ notification: Notification) {
        window = NSWindow(
            contentRect: NSRect(x: 40, y: 40, width: 1280, height: 800),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        window.colorSpace = .sRGB
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(LocalWorkspaceScheme(rootDir: workspaceDir), forURLScheme: "skynet-host")
        config.userContentController.add(self, name: "measure")
        config.userContentController.addUserScript(WKUserScript(source: """
            window.__apps = \(allAppsJS);
            window.__snapshot = {
                revision: 1,
                user: {userId: 'cal', username: '标定验收', url: 'http://127.0.0.1:18787'},
                apps: window.__apps,
                capabilities: {splitView: true},
                preferences: {appearance: 'light', wallpaper: 'forest', reduceMotion: true},
                workspace: {
                    mode: 'desktop', panes: [], recent: ['agent'], ratio: 0.5,
                    layouts: {
                        wide: {desktop: ['notes'], dock: ['agent', 'settings', 'app-center']},
                        narrow: {desktop: ['notes'], dock: ['agent', 'settings', 'app-center']}
                    }
                }
            };
            window.webkit = {
                messageHandlers: {
                    workspace: { postMessage: async ({kind}) => kind === 'initial' ? window.__snapshot : null },
                    measure: window.webkit.messageHandlers.measure
                }
            };
        """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        web = WKWebView(frame: NSRect(x: 0, y: 0, width: 1280, height: 800), configuration: config)
        window.contentView = web
        window.orderFront(nil)
        web.load(URLRequest(url: URL(string: "skynet-host://workspace/index.html")!))
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { self.runNext() }
    }

    func runNext() {
        if idx >= cases.count {
            let json = try! JSONSerialization.data(withJSONObject: results, options: [.prettyPrinted, .sortedKeys])
            print(String(data: json, encoding: .utf8)!)
            fflush(stdout)
            exit(0)
        }
        let c = cases[idx]
        window.setContentSize(NSSize(width: c.w, height: c.h))
        web.frame = NSRect(x: 0, y: 0, width: c.w, height: c.h)
        let wideArr = try! String(data: JSONSerialization.data(withJSONObject: c.wideDock), encoding: .utf8)!
        let narrowArr = try! String(data: JSONSerialization.data(withJSONObject: c.narrowDock), encoding: .utf8)!
        let js = """
        (() => {
            window.__snapshot = {
                ...window.__snapshot,
                revision: window.__snapshot.revision + 1,
                workspace: {
                    ...window.__snapshot.workspace,
                    layouts: {
                        wide: {desktop: [], dock: \(wideArr)},
                        narrow: {desktop: [], dock: \(narrowArr)}
                    }
                }
            };
            window.dispatchEvent(new CustomEvent('workspace:snapshot', {detail: window.__snapshot}));
        })()
        """
        web.evaluateJavaScript(js) { _, _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                let probe = """
                (() => {
                    const dock = document.querySelector('[data-drop-area=dock]');
                    const root = document.querySelector('[data-layout-tier]');
                    if (!dock || !root) return null;
                    const dr = dock.getBoundingClientRect();
                    const rr = root.getBoundingClientRect();
                    const cs = getComputedStyle(dock);
                    const buttons = Array.from(dock.querySelectorAll('[data-launcher-button]'), b => {
                        const br = b.getBoundingClientRect();
                        return { x: +(br.left - dr.left).toFixed(2), y: +(br.top - dr.top).toFixed(2), w: +br.width.toFixed(2), h: +br.height.toFixed(2) };
                    });
                    return {
                        label: '\(c.label)',
                        tier: dock.dataset.layoutTier,
                        dockGlass: dock.dataset.dockGlass || 'none',
                        viewportW: +rr.width.toFixed(2),
                        viewportH: +rr.height.toFixed(2),
                        pillX: +(dr.left - rr.left).toFixed(2),
                        pillY: +(dr.top - rr.top).toFixed(2),
                        pillW: +dr.width.toFixed(2),
                        pillH: +dr.height.toFixed(2),
                        radius: parseFloat(cs.borderTopLeftRadius) || 0,
                        iconCount: buttons.length,
                        firstIcon: buttons[0] || null
                    };
                })()
                """
                self.web.evaluateJavaScript(probe) { val, _ in
                    if let dict = val as? [String: Any] { self.results.append(dict) }
                    self.idx += 1
                    self.runNext()
                }
            }
        }
    }

    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {}
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let ws = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
let del = MeasureDelegate(workspaceDir: ws)
app.delegate = del
app.run()
