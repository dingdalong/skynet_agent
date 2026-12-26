import SkynetHostCore
import UIKit
import WebKit

private final class WeakHandler: NSObject, WKScriptMessageHandler {
    weak var target: AppSurface?
    init(_ target: AppSurface) { self.target = target }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.receive(message)
    }
}

/// A presentation lease owns no business state, socket or task.
final class AppSurface: UIView, WKNavigationDelegate {
    @objc var active = true {
        didSet { if !active { web?.endEditing(true) } }
    }
    @objc var appId = "" { didSet { if oldValue != appId { loadApp() } } }
    @objc var backgroundHex = "#fafafa" {
        didSet {
            backgroundColor = UIColor(hex: backgroundHex)
            cover?.backgroundColor = backgroundColor
        }
    }
    @objc var reducedMotion = false {
        didSet {
            if reducedMotion {
                blurOverlay?.removeFromSuperview()
                blurOverlay = nil
            }
        }
    }
    @objc var reduceTransparency = UIAccessibility.isReduceTransparencyEnabled {
        didSet {
            guard oldValue != reduceTransparency else { return }
            syncReduceTransparency()
        }
    }
    private func syncReduceTransparency() {
        web?.callAsyncJavaScript(
            "document.documentElement.dataset.reduceTransparency = String(value);",
            arguments: ["value": reduceTransparency], in: nil, in: .page, completionHandler: nil)
    }
    @objc var revealDurationMs: Double = 220
    let toolbar = SurfaceToolbar()
    private(set) var web: WKWebView?
    private var cover: UIView?
    private var blurOverlay: UIView?
    var onFailure: ((String) -> Void)?
    var onPreview: ((String) -> Void)?
    var onRequestLogout: (() -> Void)?
    private var failed = false
    private var lease: UUID?
    private var session = UUID()
    private(set) var presentationId = UUID().uuidString
    private var lastSnapshot: [String: Any]?
    private var timeout: DispatchWorkItem?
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
        timeout?.cancel()
        if let lease { core.detach(lease) }
        lease = nil
        web?.configuration.userContentController.removeScriptMessageHandler(forName: "skynet")
        web?.stopLoading()
        web?.removeFromSuperview()
        web = nil
        cover?.removeFromSuperview()
        cover = nil
        failed = false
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
                self.lease = self.core.attach(appId: id) { [weak self] snapshot in
                    DispatchQueue.main.async {
                        guard let self, self.session == current else { return }
                        self.lastSnapshot = snapshot
                        guard snapshot["preferences"] != nil else {
                            self.showFailure("无法读取应用状态。")
                            return
                        }
                        if self.web != nil {
                            self.emit(["kind": "snapshot", "value": snapshot])
                        } else {
                            // Load WebKit alongside the business VM. The SDK
                            // reveals only after an initialized snapshot commits.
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
        let configuration = WKWebViewConfiguration()
        configuration.userContentController = controller
        configuration.websiteDataStore = .nonPersistent()
        let currentAppId = appId
        let allowIcons = entry.builtin && (currentAppId == "settings" || currentAppId == "app-center")
        let allowCatalog = entry.builtin && currentAppId == "app-center"
        let assets = AppAssets(
            entry: entry,
            httpProxy: { [weak core] path, completion in
                guard let core else {
                    completion(.failure(HostError("host", "宿主不可用")))
                    return
                }
                core.fetchAsset(appId: currentAppId, path: path, completion: completion)
            },
            iconResolver: allowIcons
                ? { [weak core] targetId, digest, completion in
                    guard let core else {
                        completion(.failure(HostError("host", "宿主不可用")))
                        return
                    }
                    core.fetchInstalledAppIcon(appId: targetId, digest: digest, completion: completion)
                } : nil,
            catalogAssetResolver: allowCatalog
                ? { [weak core] targetId, digest, assetPath, completion in
                    guard let core else {
                        completion(.failure(HostError("host", "宿主不可用")))
                        return
                    }
                    core.fetchCatalogAsset(
                        appId: targetId, digest: digest, path: assetPath, completion: completion)
                } : nil)
        configuration.setURLSchemeHandler(assets, forURLScheme: "skynet-app")
        configuration.suppressesIncrementalRendering = true
        let web = AppWebView(frame: bounds, configuration: configuration)
        web.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        web.navigationDelegate = self
        web.isOpaque = false
        web.backgroundColor = .clear
        web.scrollView.backgroundColor = .clear
        web.scrollView.contentInsetAdjustmentBehavior = .never
        // The native root already provides the keyboard's remaining viewport.
        // Only the app's inner scroll regions should move, not the document.
        web.scrollView.isScrollEnabled = false
        web.scrollView.showsVerticalScrollIndicator = false
        web.scrollView.showsHorizontalScrollIndicator = false
        web.scrollView.keyboardDismissMode = .interactive
        web.scrollView.bounces = false
        #if DEBUG
            if #available(iOS 16.4, *) { web.isInspectable = true }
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
            try AppPresentation.bootstrap(
                snapshot: lastSnapshot, presentationId: presentationId,
                reduceTransparency: reduceTransparency))
        cover?.removeFromSuperview()
        let cover = UIView(frame: bounds)
        cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        cover.backgroundColor = UIColor(hex: backgroundHex)
        addSubview(cover)
        self.cover = cover
        timeout?.cancel()
        let current = session
        let identity = presentationId
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.session == current, self.presentationId == identity, self.cover != nil else {
                return
            }
            self.showFailure("应用界面载入超时，可以重新载入。")
        }
        self.timeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: timeout)
    }
    func receive(_ message: WKScriptMessage) {
        guard message.webView === web, message.frameInfo.isMainFrame,
            message.frameInfo.securityOrigin.protocol == "skynet-app",
            message.frameInfo.securityOrigin.host == appId,
            let body = message.body as? [String: Any], let id = body["requestId"] as? String, id.count <= 128,
            let kind = body["kind"] as? String, let lease
        else { return }
        let current = session
        let reply: HostCore.Reply = { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.session == current else { return }
                switch result {
                case .success(let value): self.emit(["requestId": id, "value": value])
                case .failure(let error): self.emit(["requestId": id, "error": String(describing: error)])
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
        if kind == "apps.openTest" {
            reply(.failure(HostError("capability", "iOS 暂不支持打开独立测试版，请在 Web 或 macOS 客户端打开")))
            return
        }
        var downloadPresenter: ((URL, String, @escaping (Result<Bool, Error>) -> Void) -> Void)?
        if kind == "http.download" {
            downloadPresenter = { [weak self] fileURL, _, done in
                DispatchQueue.main.async {
                    guard let self, let presenter = self.window?.rootViewController else {
                        done(.failure(HostError("capability", "无法展示系统导出面板")))
                        return
                    }
                    var top = presenter
                    while let presented = top.presentedViewController { top = presented }
                    let activity = UIActivityViewController(
                        activityItems: [fileURL], applicationActivities: nil)
                    if let popover = activity.popoverPresentationController {
                        popover.sourceView = self
                        popover.sourceRect = CGRect(
                            x: self.bounds.midX, y: self.bounds.midY, width: 1, height: 1)
                        popover.permittedArrowDirections = []
                    }
                    activity.completionWithItemsHandler = { _, completed, _, error in
                        if let error {
                            done(.failure(error))
                        } else {
                            done(.success(completed))
                        }
                    }
                    top.present(activity, animated: true)
                }
            }
        }
        if kind == "view.ready" {
            guard body["presentationId"] as? String == presentationId else { return }
            timeout?.cancel()
            if !failed, cover != nil {
                trace("visible")
                syncReduceTransparency()
                cover?.removeFromSuperview()
                cover = nil
                UIAccessibility.post(notification: .layoutChanged, argument: web)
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
        } else {
            core.request(
                lease: lease, kind: kind, input: body["input"] as? [String: Any] ?? [:],
                downloadPresenter: downloadPresenter, completion: reply)
        }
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
        _ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        let url = action.request.url
        guard webView === web, action.targetFrame?.isMainFrame == true,
            url?.scheme == "skynet-app", url?.host == appId, url?.path == "/ui/index.html"
        else {
            decisionHandler(.cancel)
            return
        }
        do {
            try preparePresentation()
            decisionHandler(.allow)
        } catch {
            showFailure("无法准备应用界面。")
            decisionHandler(.cancel)
        }
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if webView === web { showFailure("应用界面已停止，可以重新载入。") }
    }
    func webView(
        _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error
    ) {
        navigationFailed(webView, error)
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        navigationFailed(webView, error)
    }
    private func navigationFailed(_ webView: WKWebView, _ error: Error) {
        guard webView === web, (error as NSError).code != NSURLErrorCancelled else { return }
        NSLog("AppSurface navigation app=%@ error=%@", appId, String(describing: error))
        showFailure("界面载入失败，可以重新载入。")
    }
    private func showFailure(_ message: String) {
        toolbar.clear()
        timeout?.cancel()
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
            guard let image, let jpeg = image.jpegData(compressionQuality: 0.82) else {
                completion(nil)
                return
            }
            completion("data:image/jpeg;base64,\(jpeg.base64EncodedString())")
        }
    }

    func playOpenTransition() {
        guard !failed, cover == nil, !reducedMotion, !UIAccessibility.isReduceMotionEnabled,
            revealDurationMs > 0, bounds.width > 1, bounds.height > 1
        else { return }
        let duration = min(revealDurationMs, 400) / 1000
        blurOverlay?.removeFromSuperview()
        let veil: UIView
        if UIAccessibility.isReduceTransparencyEnabled {
            let solid = UIView(frame: bounds)
            solid.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            solid.isUserInteractionEnabled = false
            solid.backgroundColor = backgroundColor
            solid.alpha = 1
            veil = solid
        } else {
            let blur = UIVisualEffectView(effect: UIBlurEffect(style: .systemMaterial))
            blur.frame = bounds
            blur.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            blur.isUserInteractionEnabled = false
            blur.alpha = 1
            let gradient = CAGradientLayer()
            gradient.frame = blur.bounds
            gradient.colors = [
                UIColor.black.withAlphaComponent(0.14).cgColor,
                UIColor.black.withAlphaComponent(0.04).cgColor,
                UIColor.black.withAlphaComponent(0.11).cgColor,
            ]
            gradient.locations = [0, 0.45, 1]
            blur.contentView.layer.addSublayer(gradient)
            veil = blur
        }
        addSubview(veil)
        blurOverlay = veil
        alpha = 0.55
        UIView.animate(
            withDuration: duration, delay: 0, options: [.curveEaseOut, .allowUserInteraction]
        ) {
            self.alpha = 1
            veil.alpha = 0
        } completion: { [weak self, weak veil] _ in
            veil?.removeFromSuperview()
            if self?.blurOverlay === veil { self?.blurOverlay = nil }
        }
    }

    func reloadView() { loadApp() }
    deinit {
        timeout?.cancel()
        if let lease { core.detach(lease) }
        web?.configuration.userContentController.removeScriptMessageHandler(forName: "skynet")
    }
}
