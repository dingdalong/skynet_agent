import AppKit
import SkynetHostCore
import WebKit

private final class LaunchVeilView: NSVisualEffectView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class SolidLaunchVeilView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class WeakHandler: NSObject, WKScriptMessageHandler {
    weak var target: AppSurface?
    init(_ target: AppSurface) { self.target = target }
    func userContentController(
        _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
    ) {
        target?.receive(message)
    }
}

/// Each view has its own data store and lease. Detaching a view releases neither
/// business processes nor connections. WebKit may share rendering processes.
final class AppSurface: NSView, WKNavigationDelegate {
    @objc var active: Bool = true {
        didSet {
            if !active, let web, let responder = window?.firstResponder as? NSView,
                responder === web || responder.isDescendant(of: web)
            {
                window?.makeFirstResponder(nil)
            }
        }
    }
    @objc var appId: String = "" { didSet { if oldValue != appId { loadApp() } } }
    @objc var backgroundHex: String = "#fafafa" {
        didSet {
            wantsLayer = true
            let color = NSColor(hex: backgroundHex).cgColor
            layer?.backgroundColor = color
            cover?.layer?.backgroundColor = color
        }
    }
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor(hex: backgroundHex).cgColor
    }
    required init?(coder: NSCoder) { nil }
    @objc var reducedMotion: Bool = false {
        didSet {
            if reducedMotion {
                web?.layer?.removeAnimation(forKey: "surface.ready")
                layer?.removeAnimation(forKey: "surface.open")
                blurOverlay?.removeFromSuperview()
                blurOverlay = nil
            }
        }
    }
    @objc var revealDurationMs: Double = 220
    let toolbar = SurfaceToolbar()
    private(set) var web: WKWebView?
    private var cover: NSView?
    private var blurOverlay: NSView?
    private var readinessTimeout: DispatchWorkItem?
    private var lease: UUID?
    private var session = UUID()
    private(set) var presentationId = UUID().uuidString
    private var lastSnapshot: [String: Any]?
    /// Digest of the package this view was created from; updates replace the package folder.
    private var packageDigest: String?
    var onFailure: ((String) -> Void)?
    var onPreview: ((String) -> Void)?
    var onRequestLogout: (() -> Void)?
    private var failed = false
    private let core = HostServices.core
    private var loadStarted = ProcessInfo.processInfo.systemUptime

    private func trace(_ phase: String) {
        NSLog(
            "AppSurface startup app=%@ phase=%@ elapsed=%.1fms", appId, phase,
            (ProcessInfo.processInfo.systemUptime - loadStarted) * 1000)
    }

    private func loadApp() {
        toolbar.clear()
        loadStarted = ProcessInfo.processInfo.systemUptime
        trace("requested")
        readinessTimeout?.cancel()
        if let lease { core.detach(lease) }
        lease = nil
        web?.configuration.userContentController.removeScriptMessageHandler(forName: "skynet")
        web?.stopLoading()
        web?.removeFromSuperview()
        cover?.removeFromSuperview()
        cover = nil
        failed = false
        web = nil
        lastSnapshot = nil
        session = UUID()
        let current = session
        let id = appId
        core.package(appId: id) { [weak self] entry in
            DispatchQueue.main.async {
                guard let self, self.session == current else { return }
                guard let entry else {
                    self.showFailure("应用资源不可用。")
                    return
                }
                self.packageDigest = entry.manifest.digest
                self.lease = self.core.attach(appId: id) { [weak self] value in
                    DispatchQueue.main.async {
                        guard let self, self.session == current else { return }
                        // An update removes the old package folder, so the view must load the new one.
                        let apps = value["apps"] as? [[String: Any]] ?? []
                        let installed = apps.first { $0["id"] as? String == id }
                        if let digest = installed?["digest"] as? String, digest != self.packageDigest {
                            self.loadApp()
                            return
                        }
                        self.lastSnapshot = value
                        guard value["preferences"] != nil else {
                            self.showFailure("无法读取应用状态。")
                            return
                        }
                        if self.web != nil {
                            self.emit(["kind": "snapshot", "value": value])
                        } else {
                            self.trace("snapshotReceived")
                            self.createWeb(entry)
                        }
                    }
                }
            }
        }
    }

    private func createWeb(_ entry: AppCatalog.Entry) {
        trace("createWeb")
        let controller = WKUserContentController()
        controller.add(WeakHandler(self), name: "skynet")
        let config = WKWebViewConfiguration()
        config.userContentController = controller
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(AppAssets(entry: entry), forURLScheme: "skynet-app")
        config.suppressesIncrementalRendering = true
        let web = AppWebView(frame: bounds, configuration: config)
        web.wantsLayer = true
        web.autoresizingMask = [.width, .height]
        web.navigationDelegate = self
        web.setValue(false, forKey: "drawsBackground")
        #if DEBUG
            web.isInspectable = true
        #endif
        addSubview(web)
        self.web = web
        trace("loadDocument")
        web.load(URLRequest(url: URL(string: "skynet-app://\(appId)/ui/index.html")!))
    }

    private func preparePresentation() throws {
        toolbar.clear()
        guard let web, let lastSnapshot else { return }
        presentationId = UUID().uuidString
        let controller = web.configuration.userContentController
        controller.removeAllUserScripts()
        controller.addUserScript(
            try AppPresentation.bootstrap(snapshot: lastSnapshot, presentationId: presentationId))
        if cover == nil {
            let cover = NSView(frame: bounds)
            cover.autoresizingMask = [.width, .height]
            cover.wantsLayer = true
            cover.layer?.backgroundColor = NSColor(hex: backgroundHex).cgColor
            addSubview(cover)
            self.cover = cover
        }
        readinessTimeout?.cancel()
        let current = session
        let document = presentationId
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.session == current, self.presentationId == document, self.cover != nil
            else { return }
            NSLog("AppSurface ready app=%@ error=First render timed out", self.appId)
            self.showFailure("应用界面载入超时，可以重新载入。")
        }
        readinessTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: timeout)
    }

    func receive(_ message: WKScriptMessage) {
        guard message.webView === web, message.frameInfo.isMainFrame,
            message.frameInfo.securityOrigin.protocol == "skynet-app",
            message.frameInfo.securityOrigin.host == appId,
            let body = message.body as? [String: Any],
            let requestId = body["requestId"] as? String, requestId.count <= 128,
            let kind = body["kind"] as? String,
            let lease
        else { return }
        let current = session
        let reply: HostCore.Reply = { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.session == current else { return }
                switch result {
                case .success(let value): self.emit(["requestId": requestId, "value": value])
                case .failure(let error):
                    self.emit(["requestId": requestId, "error": String(describing: error)])
                }
            }
        }
        if kind == "view.toolbar" {
            do {
                try toolbar.publish(body, appId: appId, document: presentationId)
                reply(.success([:]))
            } catch { reply(.failure(error)) }
            return
        }
        if kind == "view.logout" {
            guard appId == "settings" else {
                reply(.failure(HostError("permission", "该应用无权请求退出登录")))
                return
            }
            onRequestLogout?()
            reply(.success([:]))
            return
        }
        if kind == "view.ready" {
            guard body["presentationId"] as? String == presentationId else { return }
            readinessTimeout?.cancel()
            if cover != nil, !failed {
                trace("visible")
                cover?.removeFromSuperview()
                cover = nil
                // Web content becomes accessible asynchronously after the native layout has settled.
                NSAccessibility.post(element: window ?? self, notification: .layoutChanged)
                playOpenTransition()
                let capturedSession = session
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                    guard let self, self.session == capturedSession, !self.isHidden else { return }
                    self.capturePreview { dataUrl in
                        if let dataUrl { self.onPreview?(dataUrl) }
                    }
                }
            }
            reply(.success([:]))
            return
        }
        if kind == "apps.installLocal" {
            core.mayManageApps(lease: lease) { allowed in
                DispatchQueue.main.async {
                    guard allowed else {
                        reply(.failure(HostError("permission", "没有应用管理权限")))
                        return
                    }
                    let panel = NSOpenPanel()
                    panel.title = String(localized: "install.directory.title", table: "DirectoryPicker")
                    panel.prompt = String(localized: "install.directory.choose", table: "DirectoryPicker")
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    panel.treatsFilePackagesAsDirectories = true
                    panel.allowsMultipleSelection = false
                    panel.begin { response in
                        guard response == .OK, let url = panel.url else {
                            reply(.success(["cancelled": true]))
                            return
                        }
                        self.core.stageLocal(url, lease: lease) { result in
                            DispatchQueue.main.async {
                                switch result {
                                case .failure(let error): reply(.failure(error))
                                case .success(let staged):
                                    guard self.session == current else {
                                        self.core.cancelLocal(staged.token)
                                        return
                                    }
                                    let manifest = staged.manifest
                                    let alert = NSAlert()
                                    alert.messageText = "安装开发包「\(manifest.name)」？"
                                    alert.informativeText =
                                        "权限\n"
                                        + (manifest.permissions.isEmpty
                                            ? "无" : manifest.permissions.joined(separator: "\n"))
                                        + "\n\n网络来源\n"
                                        + (manifest.networkOrigins.isEmpty
                                            ? "无" : manifest.networkOrigins.joined(separator: "\n"))
                                    alert.addButton(withTitle: "安装")
                                    alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
                                    if alert.runModal() == .alertFirstButtonReturn {
                                        self.core.commitLocal(staged.token, completion: reply)
                                    } else {
                                        self.core.cancelLocal(staged.token)
                                        reply(.success(["cancelled": true]))
                                    }
                                }
                            }
                        }
                    }
                }
            }
            return
        }
        core.request(
            lease: lease, kind: kind, input: body["input"] as? [String: Any] ?? [:], completion: reply)
    }

    private func emit(_ value: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
            let json = String(data: data, encoding: .utf8)
        else { return }
        web?.evaluateJavaScript("window.dispatchEvent(new CustomEvent('skynet:message',{detail:\(json)}))") {
            _, error in
            if let error { NSLog("AppSurface emit app=%@ error=%@", self.appId, String(describing: error)) }
        }
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === web else { return }
        trace("navigationFinished")
        if let lastSnapshot { emit(["kind": "snapshot", "value": lastSnapshot]) }
    }
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        if webView === web { trace("navigationStarted") }
    }
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        if webView === web { trace("documentCommitted") }
    }
    func webView(
        _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        let url = navigationAction.request.url
        let allowed =
            webView === web && navigationAction.targetFrame?.isMainFrame == true
            && url?.scheme == "skynet-app"
            && url?.host == appId && url?.path == "/ui/index.html"
        guard allowed else {
            decisionHandler(.cancel)
            return
        }
        do {
            try preparePresentation()
            decisionHandler(.allow)
        } catch {
            NSLog("AppSurface bootstrap app=%@ error=%@", appId, String(describing: error))
            showFailure("无法准备应用界面。")
            decisionHandler(.cancel)
        }
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard webView === web else { return }
        showFailure("应用界面已停止，可以重新载入。")
    }
    func webView(
        _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error
    ) {
        navigationFailed(webView, error: error)
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        navigationFailed(webView, error: error)
    }
    private func navigationFailed(_ webView: WKWebView, error: Error) {
        guard webView === web else { return }
        let failure = error as NSError
        guard failure.domain != NSURLErrorDomain || failure.code != NSURLErrorCancelled else { return }
        NSLog("AppSurface navigation app=%@ error=%@", appId, String(describing: error))
        showFailure("界面载入失败：\(error.localizedDescription)")
    }
    private func showFailure(_ message: String) {
        toolbar.clear()
        readinessTimeout?.cancel()
        cover?.removeFromSuperview()
        cover = nil
        web?.isHidden = true
        failed = true
        onFailure?(message)
    }
    func capturePreview(completion: @escaping (String?) -> Void) {
        guard let web, !failed, cover == nil, web.bounds.width > 1, web.bounds.height > 1 else {
            completion(nil)
            return
        }
        let config = WKSnapshotConfiguration()
        config.snapshotWidth = NSNumber(value: min(960.0, Double(web.bounds.width)))
        config.afterScreenUpdates = false
        web.takeSnapshot(with: config) { image, _ in
            guard let image, let tiff = image.tiffRepresentation,
                let bitmap = NSBitmapImageRep(data: tiff),
                let jpeg = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.82])
            else {
                completion(nil)
                return
            }
            completion("data:image/jpeg;base64,\(jpeg.base64EncodedString())")
        }
    }

    func playOpenTransition() {
        guard !failed, cover == nil, !reducedMotion,
            !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            revealDurationMs > 0, bounds.width > 1, bounds.height > 1
        else { return }
        wantsLayer = true
        let duration = min(revealDurationMs, 400) / 1000
        let timing = CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)
        if let targetLayer = layer {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0.55
            fade.toValue = 1.0
            fade.duration = duration
            fade.timingFunction = timing
            targetLayer.add(fade, forKey: "surface.open")
        }
        blurOverlay?.removeFromSuperview()
        let veil: NSView
        if NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency {
            let solid = SolidLaunchVeilView(frame: bounds)
            solid.autoresizingMask = [.width, .height]
            solid.wantsLayer = true
            solid.layer?.backgroundColor = NSColor(hex: backgroundHex).cgColor
            solid.alphaValue = 1
            veil = solid
        } else {
            let blur = LaunchVeilView(frame: bounds)
            blur.autoresizingMask = [.width, .height]
            blur.material = .hudWindow
            blur.blendingMode = .withinWindow
            blur.state = .active
            blur.wantsLayer = true
            blur.alphaValue = 1

            let shade = NSView(frame: blur.bounds)
            shade.autoresizingMask = [.width, .height]
            let gradient = CAGradientLayer()
            gradient.frame = blur.bounds
            gradient.colors = [
                NSColor.black.withAlphaComponent(0.14).cgColor,
                NSColor.black.withAlphaComponent(0.04).cgColor,
                NSColor.black.withAlphaComponent(0.11).cgColor,
            ]
            gradient.locations = [0, 0.45, 1]
            shade.layer = gradient
            shade.wantsLayer = true
            blur.addSubview(shade)
            veil = blur
        }

        addSubview(veil)
        blurOverlay = veil
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            context.timingFunction = timing
            veil.animator().alphaValue = 0
        } completionHandler: { [weak self, weak veil] in
            veil?.removeFromSuperview()
            if self?.blurOverlay === veil { self?.blurOverlay = nil }
        }
    }

    func reloadView() { loadApp() }
    deinit {
        readinessTimeout?.cancel()
        if let lease { core.detach(lease) }
        web?.configuration.userContentController.removeScriptMessageHandler(forName: "skynet")
    }
}
