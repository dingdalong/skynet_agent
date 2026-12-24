import SkynetHostCore
import WebKit

#if os(macOS)
    import AppKit
    typealias PlatformView = NSView
    typealias PlatformColor = NSColor
#else
    import UIKit
    typealias PlatformView = UIView
    typealias PlatformColor = UIColor
#endif

extension PlatformColor {
    convenience init(hex: String) {
        let value = UInt64(hex.trimmingCharacters(in: CharacterSet(charactersIn: "#")), radix: 16) ?? 0
        self.init(
            red: Double((value >> 16) & 255) / 255, green: Double((value >> 8) & 255) / 255,
            blue: Double(value & 255) / 255, alpha: 1)
    }
}

private final class WorkspaceMessages: NSObject, WKScriptMessageHandlerWithReply {
    weak var host: WorkspaceHost?
    func userContentController(
        _ controller: WKUserContentController, didReceive message: WKScriptMessage,
        replyHandler: @escaping (Any?, String?) -> Void
    ) {
        guard let host else {
            replyHandler(nil, "工作区已关闭")
            return
        }
        host.receive(message, reply: replyHandler)
    }
}

final class SurfaceToolbar {
    private(set) var publication: [String: Any]?
    private var actions = Set<String>()
    var onChange: (() -> Void)?

    func clear() {
        guard publication != nil else { return }
        publication = nil
        actions.removeAll()
        onChange?()
    }

    func publish(_ body: [String: Any], appId: String, document: String) throws {
        guard ["settings", "agent", "app-center"].contains(appId),
            body["presentationId"] as? String == document,
            let input = body["input"] as? [String: Any], let items = input["items"] as? [[String: Any]],
            items.count <= 16
        else { throw HostError("toolbar", "工具栏声明无效") }
        let allowedIcons: Set<String> = ["sidebar", "newChat", "refresh", "settings", "connection", "search"]
        var ids = Set<String>()
        func validBadge(_ value: Any?) -> Bool {
            guard let value else { return true }
            if value is Bool { return false }
            if let text = value as? String { return !text.isEmpty && text.count <= 24 }
            if let num = value as? Int { return num >= 0 && num <= 9999 }
            return false
        }
        func validate(_ item: [String: Any], allowExtended: Bool) throws -> String {
            let allowedKeys: Set<String> =
                allowExtended
                ? ["id", "label", "icon", "placement", "badge", "selected", "spinning", "choices"]
                : ["id", "label", "selected"]
            guard let id = item["id"] as? String, !id.isEmpty, id.count <= 128,
                let label = item["label"] as? String, !label.isEmpty, label.count <= 128,
                item["selected"] == nil || item["selected"] is Bool,
                item["spinning"] == nil || item["spinning"] is Bool,
                item["icon"] == nil || (item["icon"] as? String).map({ allowedIcons.contains($0) }) == true,
                item["placement"] == nil
                    || ["start", "end"].contains(item["placement"] as? String ?? ""),
                validBadge(item["badge"]),
                Set(item.keys).isSubset(of: allowedKeys)
            else { throw HostError("toolbar", "工具栏选项无效") }
            return id
        }
        for item in items {
            let id = try validate(item, allowExtended: true)
            if let choices = item["choices"] {
                guard let choices = choices as? [[String: Any]], choices.count <= 16 else {
                    throw HostError("toolbar", "工具栏选项无效")
                }
                for choice in choices { ids.insert(try validate(choice, allowExtended: false)) }
            } else {
                ids.insert(id)
            }
        }
        actions = ids
        publication = ["presentationId": document, "items": items]
        onChange?()
    }

    func permits(_ action: String, document: String) -> Bool {
        publication?["presentationId"] as? String == document && actions.contains(action)
    }
}

enum OverlayInput: String {
    case window
    case area
    case none
}

struct OverlaySurface {
    let rect: CGRect
    let radius: CGFloat
    let input: OverlayInput

    static func parse(_ items: [[String: Any]]) -> [OverlaySurface] {
        items.compactMap { item in
            guard let x = item["x"] as? Double, let y = item["y"] as? Double,
                let width = item["width"] as? Double, let height = item["height"] as? Double,
                width > 0, height > 0
            else { return nil }
            let radius = CGFloat(item["radius"] as? Double ?? 0)
            let rawInput = item["input"] as? String ?? ""
            let input = OverlayInput(rawValue: rawInput) ?? .area
            return OverlaySurface(
                rect: CGRect(x: x, y: y, width: width, height: height),
                radius: max(0, radius),
                input: input)
        }
    }

    static func shouldRouteToShell(
        modal: Bool, overlays: [OverlaySurface], at localPoint: CGPoint
    ) -> Bool {
        modal
            || overlays.contains { overlay in
                switch overlay.input {
                case .window:
                    return true
                case .area:
                    return overlay.rect.contains(localPoint)
                case .none:
                    return false
                }
            }
    }
}

private final class ModalDimView: PlatformView {
    #if os(macOS)
        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
        }
        required init?(coder: NSCoder) { nil }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    #else
        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
        }
        required init?(coder: NSCoder) { nil }
    #endif
}

final class WorkspaceHost: PlatformView, WKNavigationDelegate {
    private let page = URL(string: "skynet-host://workspace/index.html")!
    private let web: WKWebView
    private let core = HostServices.core
    private var observation: UUID?
    private var snapshot: [String: Any]?
    private var surfaces: [String: AppSurface] = [:]
    private var dimmers: [String: ModalDimView] = [:]
    private var errors: [String: String] = [:]
    private var previews: [String: String] = [:]
    private var overlays: [OverlaySurface] = []
    private var modal = false
    private var darkAppearance = false
    private var accessibilityObserver: NSObjectProtocol?
    private var foregroundObserver: NSObjectProtocol?
    #if os(iOS)
        private var safeAreaInsetsCache: UIEdgeInsets = .zero
    #endif
    #if os(macOS)
        private var titlebars: [CGRect] = []
        private var buttons: [CGRect] = []
        private var controlsFrame: CGRect?
        private var mouseMonitor: Any?
        override var isFlipped: Bool { true }
        override func layout() {
            super.layout()
            updateWindowControls()
        }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let mouseMonitor {
                NSEvent.removeMonitor(mouseMonitor)
                self.mouseMonitor = nil
            }
            guard window != nil else { return }
            mouseMonitor = NSEvent.addLocalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown]
            ) { [weak self] event in
                guard let self, event.window === self.window else { return event }
                let local = self.convert(event.locationInWindow, from: nil)
                self.activateSurfaceIfNeeded(at: local)
                return event
            }
        }
        private func updateWindowControls(force: Bool = false) {
            guard let window else { return }
            let frame = [.closeButton, .miniaturizeButton, .zoomButton].compactMap {
                (type: NSWindow.ButtonType) -> CGRect? in
                guard !window.styleMask.contains(.fullScreen), let button = window.standardWindowButton(type),
                    !button.isHiddenOrHasHiddenAncestor
                else { return nil }
                return convert(button.bounds, from: button)
            }.reduce(CGRect.null) { $0.union($1) }
            guard force || frame != controlsFrame else { return }
            controlsFrame = frame
            send(
                "workspace:windowControls",
                ["end": frame.isNull ? 0 : frame.maxX, "height": frame.isNull ? 0 : frame.maxY])
        }
        override func hitTest(_ point: NSPoint) -> NSView? {
            let local = convert(point, from: superview)
            guard bounds.contains(local) else { return nil }
            if shouldRouteToShell(at: local) {
                return web.hitTest(convert(local, to: web.superview))
            }
            if titlebars.contains(where: { $0.contains(local) })
                && !buttons.contains(where: { $0.contains(local) })
            {
                return self
            }
            return super.hitTest(point)
        }
        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 {
                switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
                case "Minimize": window?.miniaturize(nil)
                case "None": break
                default: window?.performZoom(nil)
                }
            } else {
                window?.performDrag(with: event)
            }
        }
    #else
        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            if shouldRouteToShell(at: point) {
                return web.hitTest(convert(point, to: web), with: event)
            }
            if event?.type == .touches {
                activateSurfaceIfNeeded(at: point)
            }
            return super.hitTest(point, with: event)
        }
    #endif

    override init(frame: CGRect) {
        let messages = WorkspaceMessages()
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(
            AppAssets(
                bundledWorkspace: Bundle.main.resourceURL!.appendingPathComponent("workspace"),
                iconResolver: { [weak core] targetId, digest, completion in
                    guard let core else {
                        completion(.failure(HostError("host", "宿主不可用")))
                        return
                    }
                    core.fetchInstalledAppIcon(appId: targetId, digest: digest, completion: completion)
                }
            ),
            forURLScheme: "skynet-host")
        config.userContentController.addScriptMessageHandler(messages, contentWorld: .page, name: "workspace")
        web = AppWebView(frame: .zero, configuration: config)
        super.init(frame: frame)
        messages.host = self
        web.navigationDelegate = self
        web.frame = bounds
        #if os(macOS)
            web.autoresizingMask = [.width, .height]
        #else
            web.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            web.isOpaque = false
            web.backgroundColor = .clear
            web.scrollView.backgroundColor = .clear
            web.scrollView.contentInsetAdjustmentBehavior = .never
            web.scrollView.isScrollEnabled = false
            web.scrollView.showsVerticalScrollIndicator = false
            web.scrollView.showsHorizontalScrollIndicator = false
            web.scrollView.bounces = false
            web.accessibilityIdentifier = "workspace-shell"
        #endif
        addSubview(web)
        observation = core.observe { [weak self] value in
            DispatchQueue.main.async {
                guard let self else { return }
                let leftAccount = self.snapshot?["user"] is [String: Any] && value["user"] is NSNull
                self.snapshot = value
                if leftAccount { self.layoutSurfaces([:], body: [:]) }
                self.send("workspace:snapshot", value)
            }
        }
        #if os(macOS)
            accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.sendAccessibility()
            }
            foregroundObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.sendAccessibility()
            }
        #else
            accessibilityObserver = NotificationCenter.default.addObserver(
                forName: UIAccessibility.reduceTransparencyStatusDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.sendAccessibility()
            }
            foregroundObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.willEnterForegroundNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.sendAccessibility()
            }
        #endif
        reload()
    }
    required init?(coder: NSCoder) { nil }
    func reload() {
        for (id, surface) in surfaces { visibility(id, surface, false) }
        let controller = web.configuration.userContentController
        controller.removeAllUserScripts()
        let reduceLiteral = currentReduceTransparency ? "true" : "false"
        controller.addUserScript(
            WKUserScript(
                source: "document.documentElement.dataset.reduceTransparency = \"\(reduceLiteral)\";",
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true))
        web.load(URLRequest(url: page))
    }
    func toggleCommandPalette() {
        #if os(macOS)
            window?.makeFirstResponder(web)
        #endif
        send("workspace:commandPalette", [:])
    }
    func captureVisiblePreviews(completion: (() -> Void)? = nil) {
        let visible = surfaces.filter { !$0.value.isHidden }
        guard !visible.isEmpty else {
            completion?()
            return
        }
        var remaining = visible.count
        var finished = false
        let finish = {
            guard !finished else { return }
            finished = true
            completion?()
        }
        if completion != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.24, execute: finish)
        }
        for (id, surface) in visible {
            surface.capturePreview { [weak self] dataUrl in
                if let self, let dataUrl, self.surfaces[id] != nil {
                    self.previews[id] = dataUrl
                    self.send("workspace:previews", self.previews)
                }
                remaining -= 1
                if remaining <= 0 { finish() }
            }
        }
    }
    #if os(iOS)
        func updateSafeAreaInsets(_ insets: UIEdgeInsets) {
            safeAreaInsetsCache = insets
            sendSafeArea()
        }
        private func sendSafeArea() {
            send(
                "workspace:safeArea",
                [
                    "top": Double(safeAreaInsetsCache.top),
                    "bottom": Double(safeAreaInsetsCache.bottom),
                    "left": Double(safeAreaInsetsCache.left),
                    "right": Double(safeAreaInsetsCache.right),
                ])
        }
    #endif
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { reload() }
    func webView(
        _ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        decisionHandler(
            action.targetFrame?.isMainFrame == true && action.request.url == page ? .allow : .cancel)
    }
    fileprivate func receive(_ message: WKScriptMessage, reply: @escaping (Any?, String?) -> Void) {
        guard message.webView === web, message.frameInfo.isMainFrame,
            message.frameInfo.securityOrigin.protocol == "skynet-host",
            message.frameInfo.securityOrigin.host == "workspace", web.url == page,
            let body = message.body as? [String: Any]
        else {
            reply(nil, "无效工作区请求")
            return
        }
        switch body["kind"] as? String {
        case "initial":
            reply(snapshot, nil)
            send("workspace:errors", errors)
            send("workspace:previews", previews)
            sendToolbars()
            sendAccessibility()
            #if os(macOS)
                updateWindowControls(force: true)
            #else
                sendSafeArea()
            #endif
        case "toolbarAction":
            guard let id = body["appId"] as? String, let surface = surfaces[id], !surface.isHidden,
                let action = body["action"] as? String, let document = body["presentationId"] as? String,
                surface.toolbar.permits(action, document: document)
            else {
                reply(nil, "面板操作已失效")
                return
            }
            surface.activateToolbar(action, document: document, reply: reply)
        case "command":
            guard let name = body["name"] as? String else {
                reply(nil, "缺少命令")
                return
            }
            let input = body["input"] as? [String: Any] ?? [:]
            let dispatch = { [weak self] in
                guard let self else {
                    reply(nil, "工作区已关闭")
                    return
                }
                self.core.workspace(name, input: input) { result in
                    DispatchQueue.main.async {
                        switch result {
                        case .success(let next): reply(next, nil)
                        case .failure(let error): reply(nil, String(describing: error))
                        }
                    }
                }
            }
            if name == "overview" || name == "home" {
                captureVisiblePreviews(completion: dispatch)
            } else {
                dispatch()
            }
        case "layout":
            if let frames = body["frames"] as? [String: [String: Double]],
                let revision = body["revision"] as? Int, revision == snapshot?["revision"] as? Int
            {
                layoutSurfaces(frames, body: body)
            }
            reply(nil, nil)
        case "retry":
            if let id = body["id"] as? String, let surface = surfaces[id],
                errors.removeValue(forKey: id) != nil
            {
                surface.reloadView()
                send("workspace:errors", errors)
            }
            reply(nil, nil)
        default: reply(nil, "未知工作区请求")
        }
    }
    private func layoutSurfaces(_ frames: [String: [String: Double]], body: [String: Any]) {
        guard let workspace = snapshot?["workspace"] as? [String: Any],
            let recent = workspace["recent"] as? [String]
        else { return }
        let preferences = snapshot?["preferences"] as? [String: Any]
        func rectangles(_ key: String) -> [CGRect] {
            (body[key] as? [[String: Double]] ?? []).compactMap {
                guard let x = $0["x"], let y = $0["y"], let width = $0["width"], let height = $0["height"]
                else { return nil }
                return CGRect(x: x, y: y, width: width, height: height)
            }
        }
        let wasModal = modal
        overlays = OverlaySurface.parse(body["overlays"] as? [[String: Any]] ?? [])
        modal = body["modal"] as? Bool == true
        darkAppearance = body["lightStatus"] as? Bool == true
        #if os(macOS)
            if modal && !wasModal { window?.makeFirstResponder(web) }
            titlebars = rectangles("titlebars")
            buttons = rectangles("buttons")
        #endif
        let panes = (workspace["panes"] as? [Any])?.compactMap { $0 as? String } ?? []
        for id in surfaces.keys.filter({ !recent.contains($0) }) {
            surfaces.removeValue(forKey: id)?.removeFromSuperview()
            dimmers.removeValue(forKey: id)?.removeFromSuperview()
            if previews.removeValue(forKey: id) != nil { send("workspace:previews", previews) }
            sendToolbars()
            if errors.removeValue(forKey: id) != nil { send("workspace:errors", errors) }
        }
        for id in recent {
            let frame = frames[id]
            let allowed = workspace["mode"] as? String == "apps" && panes.contains(id)
            guard allowed, let frame, let left = frame["x"], let top = frame["y"],
                let width = frame["width"], let height = frame["height"], width > 0, height > 0
            else {
                if let surface = surfaces[id] { visibility(id, surface, false) }
                continue
            }
            let surface = surfaces[id] ?? AppSurface(frame: .zero)
            surface.frame = CGRect(x: left, y: top, width: width, height: height).intersection(bounds)
            surface.backgroundHex = body["background"] as? String ?? "#fafafa"
            surface.reducedMotion = preferences?["reduceMotion"] as? Bool == true
            surface.reduceTransparency = currentReduceTransparency
            if surfaces[id] == nil {
                surfaces[id] = surface
                surface.isHidden = true
                surface.toolbar.onChange = { [weak self] in self?.sendToolbars() }
                surface.onPreview = { [weak self] dataUrl in
                    guard let self, self.surfaces[id] != nil else { return }
                    self.previews[id] = dataUrl
                    self.send("workspace:previews", self.previews)
                }
                surface.onRequestLogout = { [weak self] in
                    self?.send("workspace:requestLogout", [:])
                }
                #if os(iOS)
                    surface.accessibilityIdentifier = "app-scene-\(id)"
                #endif
                surface.onFailure = { [weak self] message in
                    guard let self, let live = self.surfaces[id] else { return }
                    self.errors[id] = message
                    self.visibility(id, live, false)
                    self.send("workspace:errors", self.errors)
                }
                addSubview(surface)
                surface.appId = id
            }
            applyOverlayMask(on: surface)
            let visible = errors[id] == nil
            visibility(id, surface, visible)
            updateDimmer(for: id, surface: surface, visible: visible && modal)
        }
        #if os(iOS)
            if let colors = body["chrome"] as? [String], let light = body["lightStatus"] as? Bool {
                HostServices.delegate?.updateChrome(colors, lightContent: light)
            }
        #endif
    }
    private func shouldRouteToShell(at localPoint: CGPoint) -> Bool {
        OverlaySurface.shouldRouteToShell(modal: modal, overlays: overlays, at: localPoint)
    }
    private func activateSurfaceIfNeeded(at localPoint: CGPoint) {
        guard !shouldRouteToShell(at: localPoint),
            let workspace = snapshot?["workspace"] as? [String: Any],
            workspace["mode"] as? String == "apps",
            let panes = (workspace["panes"] as? [Any])?.compactMap({ $0 as? String }),
            panes.count == 2
        else { return }
        let active = (workspace["recent"] as? [String])?.first(where: { panes.contains($0) })
        for id in panes {
            guard id != active, let surface = surfaces[id], !surface.isHidden,
                surface.frame.contains(localPoint)
            else { continue }
            core.workspace("restore", input: ["appId": id])
            return
        }
    }
    private func applyOverlayMask(on view: PlatformView) {
        #if os(macOS)
            view.wantsLayer = true
            guard let layer = view.layer else { return }
        #else
            let layer = view.layer
        #endif
        layer.masksToBounds = true
        let holes = overlays.compactMap { overlay -> (CGRect, CGFloat)? in
            let hole = view.convert(overlay.rect, from: self)
            guard hole.intersects(view.bounds), hole.width > 0, hole.height > 0 else { return nil }
            return (hole, overlay.radius)
        }
        guard !holes.isEmpty else {
            layer.mask = nil
            return
        }
        let path = CGMutablePath()
        path.addRect(view.bounds)
        for (hole, radius) in holes {
            let clamped = min(radius, min(hole.width, hole.height) / 2)
            if clamped > 0 {
                path.addPath(
                    CGPath(
                        roundedRect: hole, cornerWidth: clamped, cornerHeight: clamped,
                        transform: nil))
            } else {
                path.addRect(hole)
            }
        }
        let mask = CAShapeLayer()
        mask.frame = view.bounds
        mask.fillRule = .evenOdd
        mask.path = path
        layer.mask = mask
    }
    private func updateDimmer(for id: String, surface: AppSurface, visible: Bool) {
        guard visible else {
            dimmers[id]?.isHidden = true
            return
        }
        let dimmer =
            dimmers[id]
            ?? {
                let view = ModalDimView(frame: .zero)
                dimmers[id] = view
                return view
            }()
        if dimmer.superview == nil {
            #if os(macOS)
                addSubview(dimmer, positioned: .above, relativeTo: surface)
            #else
                insertSubview(dimmer, aboveSubview: surface)
            #endif
        }
        dimmer.frame = surface.frame
        dimmer.isHidden = false
        #if os(macOS)
            dimmer.wantsLayer = true
            dimmer.layer?.backgroundColor =
                PlatformColor(white: 0, alpha: darkAppearance ? 0.8 : 0.5).cgColor
        #else
            dimmer.layer.backgroundColor =
                PlatformColor(white: 0, alpha: darkAppearance ? 0.8 : 0.5).cgColor
        #endif
        applyOverlayMask(on: dimmer)
    }
    private func sendToolbars() {
        send("workspace:toolbars", surfaces.compactMapValues { $0.toolbar.publication })
    }
    private var currentReduceTransparency: Bool {
        #if os(macOS)
            NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        #else
            UIAccessibility.isReduceTransparencyEnabled
        #endif
    }
    private func sendAccessibility() {
        let reduceTransparency = currentReduceTransparency
        send("workspace:accessibility", ["reduceTransparency": reduceTransparency])
        for surface in surfaces.values {
            surface.reduceTransparency = reduceTransparency
        }
    }
    private func visibility(_ id: String, _ surface: AppSurface, _ visible: Bool) {
        let wasHidden = surface.isHidden
        if !visible && !wasHidden {
            surface.capturePreview { [weak self] dataUrl in
                guard let self, let dataUrl, self.surfaces[id] != nil else { return }
                self.previews[id] = dataUrl
                self.send("workspace:previews", self.previews)
            }
        }
        if surface.active != visible { surface.active = visible }
        surface.isHidden = !visible
        if visible && wasHidden {
            surface.playOpenTransition()
        }
        if !visible { dimmers[id]?.isHidden = true }
        #if os(iOS)
            surface.accessibilityElementsHidden = !visible
        #endif
    }
    private func send(_ name: String, _ value: [String: Any]) {
        web.callAsyncJavaScript(
            "window.dispatchEvent(new CustomEvent(name, {detail: value}));",
            arguments: ["name": name, "value": value], in: nil, in: .page, completionHandler: nil)
    }
    deinit {
        #if os(macOS)
            if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
            if let accessibilityObserver {
                NSWorkspace.shared.notificationCenter.removeObserver(accessibilityObserver)
            }
            if let foregroundObserver {
                NotificationCenter.default.removeObserver(foregroundObserver)
            }
        #else
            if let accessibilityObserver {
                NotificationCenter.default.removeObserver(accessibilityObserver)
            }
            if let foregroundObserver {
                NotificationCenter.default.removeObserver(foregroundObserver)
            }
        #endif
        if let observation { core.unobserve(observation) }
    }
}

extension AppSurface {
    func activateToolbar(_ action: String, document: String, reply: @escaping (Any?, String?) -> Void) {
        guard let web, presentationId == document else {
            reply(nil, "面板已重新载入")
            return
        }
        web.callAsyncJavaScript(
            """
            if (window.__skynetPresentationId !== documentId) throw Error('面板已重新载入');
            window.dispatchEvent(new CustomEvent('skynet:toolbar', {detail: {id, presentationId: documentId}}));
            """, arguments: ["id": action, "documentId": document], in: nil, in: .page
        ) { result in
            switch result {
            case .success: reply(nil, nil)
            case .failure(let error): reply(nil, error.localizedDescription)
            }
        }
    }
}
