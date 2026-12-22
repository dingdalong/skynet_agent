import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers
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

func saveNSImagePNG(_ image: NSImage, to path: String) {
    var rect = CGRect(origin: .zero, size: image.size)
    guard let cg = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) else {
        fatalError("Failed to extract CGImage")
    }
    let url = URL(fileURLWithPath: path)
    let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, cg, nil)
    CGImageDestinationFinalize(dest)
}

final class ProdCaptureDelegate: NSObject, NSApplicationDelegate {
    let workspaceDir: URL
    let outDir: String
    var window: NSWindow!
    var web: WKWebView!

    struct Shot {
        let name: String
        let wp: String
        let appearance: String
        let w: Int
        let h: Int
    }

    let shots: [Shot] = [
        Shot(name: "prodapp-wide-forest-light", wp: "forest", appearance: "light", w: 1280, h: 800),
        Shot(name: "prodapp-wide-forest-dark",  wp: "forest", appearance: "dark",  w: 1280, h: 800),
        Shot(name: "prodapp-wide-coast-light",  wp: "coast",  appearance: "light", w: 1280, h: 800),
        Shot(name: "prodapp-wide-coast-dark",   wp: "coast",  appearance: "dark",  w: 1280, h: 800),
        Shot(name: "prodapp-wide-dusk-light",   wp: "dusk",   appearance: "light", w: 1280, h: 800),
        Shot(name: "prodapp-wide-dusk-dark",    wp: "dusk",   appearance: "dark",  w: 1280, h: 800),
        Shot(name: "prodapp-narrow-forest-dark", wp: "forest", appearance: "dark",  w: 430,  h: 800),
        Shot(name: "prodapp-narrow-dusk-light",  wp: "dusk",   appearance: "light", w: 430,  h: 800),
    ]
    var idx = 0

    init(workspaceDir: URL, outDir: String) {
        self.workspaceDir = workspaceDir
        self.outDir = outDir
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        window = NSWindow(
            contentRect: NSRect(x: 40, y: 40, width: 1280, height: 800),
            styleMask: [.borderless],
            backing: .buffered, defer: false
        )
        window.colorSpace = .sRGB
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(LocalWorkspaceScheme(rootDir: workspaceDir), forURLScheme: "skynet-host")
        config.userContentController.addUserScript(WKUserScript(source: """
            window.__snapshot = {
                revision: 1,
                user: {userId: 'verify', username: '实机验收', url: 'http://127.0.0.1:18787'},
                apps: [
                    {id:'agent', name:'Agent', source:'builtin'},
                    {id:'settings', name:'设置', source:'builtin'},
                    {id:'app-center', name:'应用中心', source:'builtin'}
                ],
                capabilities: {splitView: true},
                preferences: {appearance: 'light', wallpaper: 'forest', reduceMotion: true},
                workspace: {
                    mode: 'desktop', panes: [], recent: ['agent'], ratio: 0.5,
                    layouts: {
                        wide: {desktop: [], dock: ['agent', 'settings', 'app-center']},
                        narrow: {desktop: [], dock: ['agent', 'settings', 'app-center']}
                    }
                }
            };
            window.webkit = {
                messageHandlers: {
                    workspace: { postMessage: async ({kind}) => kind === 'initial' ? window.__snapshot : null }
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
        if idx >= shots.count {
            print("[PRODAPP] Captured all \(shots.count) real production component screenshots")
            fflush(stdout)
            exit(0)
        }
        let s = shots[idx]
        window.setContentSize(NSSize(width: s.w, height: s.h))
        web.frame = NSRect(x: 0, y: 0, width: s.w, height: s.h)
        web.needsLayout = true
        let js = """
        (() => {
            window.__snapshot = {
                ...window.__snapshot,
                revision: window.__snapshot.revision + 1,
                preferences: {appearance: '\(s.appearance)', wallpaper: '\(s.wp)', reduceMotion: true}
            };
            window.dispatchEvent(new CustomEvent('workspace:snapshot', {detail: window.__snapshot}));
        })()
        """
        web.evaluateJavaScript(js) { _, _ in
            self.waitReady(shot: s, attempt: 0)
        }
    }

    func waitReady(shot: Shot, attempt: Int) {
        let check = """
        (() => {
            const dock = document.querySelector('[data-drop-area=dock]');
            const canvas = dock?.querySelector('[data-dock-liquid-glass]');
            const imgs = Array.from(dock?.querySelectorAll('img') || []);
            return dock?.dataset.dockGlass === 'webgl'
                && dock?.dataset.dockAppearance === '\(shot.appearance)'
                && canvas && canvas.width > 0
                && imgs.length === 3 && imgs.every(i => i.complete && i.naturalWidth > 0);
        })()
        """
        web.evaluateJavaScript(check) { val, _ in
            if (val as? Bool) == true || attempt >= 25 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    let cfg = WKSnapshotConfiguration()
                    cfg.rect = self.web.bounds
                    cfg.snapshotWidth = NSNumber(value: shot.w * 2)
                    self.web.takeSnapshot(with: cfg) { img, err in
                        if let img = img {
                            let path = "\(self.outDir)/\(shot.name).png"
                            saveNSImagePNG(img, to: path)
                            print("[PRODAPP] Saved \(shot.name).png (\(Int(img.size.width))x\(Int(img.size.height)))")
                            fflush(stdout)
                        } else {
                            print("[PRODAPP] Error capturing \(shot.name): \(String(describing: err))")
                        }
                        self.idx += 1
                        self.runNext()
                    }
                }
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                    self.waitReady(shot: shot, attempt: attempt + 1)
                }
            }
        }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let del = ProdCaptureDelegate(
    workspaceDir: URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL,
    outDir: CommandLine.arguments[2]
)
app.delegate = del
app.run()
