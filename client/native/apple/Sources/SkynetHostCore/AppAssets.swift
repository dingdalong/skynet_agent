import Foundation
import WebKit

public enum AppPresentation {
    /// Seed the UI before its module executes, so the first render uses committed state and theme.
    public static func bootstrap(
        snapshot: [String: Any], presentationId: String, reduceTransparency: Bool = false
    ) throws -> WKUserScript {
        let json = String(data: try jsonData(snapshot), encoding: .utf8)!
        let identity = String(data: try jsonData(presentationId), encoding: .utf8)!
        let reduceTransparencyLiteral = reduceTransparency ? "true" : "false"
        return WKUserScript(
            source: """
                (() => {
                    const handler = window.webkit.messageHandlers.skynet;
                    const post = handler.postMessage.bind(handler);
                    Object.defineProperty(window, "__skynetTransport", {
                        value: Object.freeze({postMessage: message => post(message)}),
                        writable: false, configurable: false
                    });
                })();
                window.__skynetInitialSnapshot = \(json);
                window.__skynetPresentationId = \(identity);
                (() => {
                    const preferences = window.__skynetInitialSnapshot.preferences;
                    const root = document.documentElement;
                    root.dataset.astryxTheme = "neutral";
                    if (preferences.appearance !== "system") root.dataset.theme = preferences.appearance;
                    root.dataset.reduceMotion = String(preferences.reduceMotion);
                    root.toggleAttribute("data-astryx-reduced-motion", Boolean(preferences.reduceMotion));
                    root.dataset.reduceTransparency = "\(reduceTransparencyLiteral)";
                    const rawIntensity = preferences.glassIntensity;
                    const intensity = typeof rawIntensity === "number" && Number.isFinite(rawIntensity)
                        ? Math.max(0, Math.min(100, Math.round(rawIntensity)))
                        : 35;
                    root.dataset.glassIntensity = String(intensity);
                })();
                """,
            injectionTime: .atDocumentStart, forMainFrameOnly: true)
    }
}

public final class AppAssets: NSObject, WKURLSchemeHandler {
    private static let safeRasterImageMimes: Set<String> = [
        "image/png", "image/jpeg", "image/webp", "image/gif",
    ]
    public typealias HttpProxy = (String, @escaping (Result<(Data, String), Error>) -> Void) -> Void

    private let root: URL
    private let host: String
    private let files: Set<String>
    private let httpProxy: HttpProxy?
    private var active = Set<ObjectIdentifier>()
    public init(entry: AppCatalog.Entry, httpProxy: HttpProxy? = nil) {
        root = entry.root
        host = entry.manifest.id
        files = Set(entry.manifest.files.keys)
        self.httpProxy = httpProxy
    }
    public init(bundledWorkspace: URL) {
        root = bundledWorkspace
        host = "workspace"
        let assets =
            (try? FileManager.default.contentsOfDirectory(
                atPath: bundledWorkspace.appendingPathComponent("assets").path)) ?? []
        files = Set(["index.html"] + assets.map { "assets/\($0)" })
        self.httpProxy = nil
    }
    public func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url, url.host == host else {
            urlSchemeTask.didFailWithError(HostError("path", "Asset path denied"))
            return
        }
        let encodedPath = url.path(percentEncoded: true)
        if encodedPath.hasPrefix("/_http/") {
            guard let httpProxy else {
                urlSchemeTask.didFailWithError(HostError("permission", "应用未启用 HTTP 资源代理"))
                return
            }
            let subpath = String(encodedPath.dropFirst("/_http".count))
            let rawPath = url.query(percentEncoded: true).map { "\(subpath)?\($0)" } ?? subpath
            let key = ObjectIdentifier(urlSchemeTask)
            active.insert(key)
            httpProxy(rawPath) { [weak self] result in
                DispatchQueue.main.async {
                    guard let self, self.active.remove(key) != nil else { return }
                    switch result {
                    case .success(let (data, rawMime)):
                        let baseMime =
                            rawMime.split(separator: ";", maxSplits: 1).first
                            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() } ?? ""
                        let safeMime =
                            Self.safeRasterImageMimes.contains(baseMime)
                            ? baseMime : "application/octet-stream"
                        let response = HTTPURLResponse(
                            url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                            headerFields: [
                                "Content-Type": safeMime,
                                "X-Content-Type-Options": "nosniff",
                                "Cache-Control": "private, no-store",
                            ])!
                        urlSchemeTask.didReceive(response)
                        urlSchemeTask.didReceive(data)
                        urlSchemeTask.didFinish()
                    case .failure(let error):
                        urlSchemeTask.didFailWithError(error)
                    }
                }
            }
            return
        }
        guard let decoded = encodedPath.removingPercentEncoding, decoded.hasPrefix("/"),
            AppCatalog.safePath(String(decoded.dropFirst())),
            files.contains(String(decoded.dropFirst()))
        else {
            urlSchemeTask.didFailWithError(HostError("path", "Asset path denied"))
            return
        }
        let key = ObjectIdentifier(urlSchemeTask)
        active.insert(key)
        let path = String(decoded.dropFirst())
        DispatchQueue.global(qos: .userInitiated).async {
            let result: Result<Data, Error> = Result {
                var data = try Data(contentsOf: self.root.appendingPathComponent(path))
                if path.hasSuffix(".html") {
                    let policy =
                        "default-src 'none'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:; font-src 'self'; connect-src 'none'; base-uri 'none'; form-action 'none'; frame-src 'none'; object-src 'none'"
                    data =
                        Data(
                            "<!doctype html><meta http-equiv=\"Content-Security-Policy\" content=\"\(policy)\">"
                                .utf8) + data
                }
                return data
            }
            DispatchQueue.main.async {
                guard self.active.remove(key) != nil else { return }
                do {
                    let data = try result.get()
                    let mime =
                        [
                            "html": "text/html", "js": "application/javascript", "css": "text/css",
                            "svg": "image/svg+xml", "png": "image/png", "webp": "image/webp",
                            "woff2": "font/woff2",
                        ][url.pathExtension] ?? "application/octet-stream"
                    let response = HTTPURLResponse(
                        url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                        headerFields: [
                            "Content-Type": mime, "Access-Control-Allow-Origin": "*",
                            "Cache-Control": "no-store",
                        ])!
                    urlSchemeTask.didReceive(response)
                    urlSchemeTask.didReceive(data)
                    urlSchemeTask.didFinish()
                } catch { urlSchemeTask.didFailWithError(error) }
            }
        }
    }
    public func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        active.remove(ObjectIdentifier(urlSchemeTask))
    }
}
