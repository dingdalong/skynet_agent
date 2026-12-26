import SkynetHostCore
import UIKit
import WebKit
import XCTest

@testable import SkynetHost

/// Hosted simulator integration tests. These use no UI automation or synthetic
/// mouse/keyboard events; actual Simulator acceptance is a separate step.
@MainActor
final class MobileHostTests: XCTestCase {
    override func setUp() {
        super.setUp()
        TestTimeouts.ensureInitialized()
    }
    override func tearDown() async throws {
        await restoreHostLayoutIfNeeded()
        try await super.tearDown()
    }
    private func restoreHostLayoutIfNeeded() async {
        guard let hostWindow = activeHostWindow() else { return }
        hostWindow.overrideUserInterfaceStyle = .unspecified
        if UIDevice.current.userInterfaceIdiom == .phone,
            let scene = hostWindow.windowScene,
            hostWindow.bounds.width > hostWindow.bounds.height
        {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { _ in }
            _ = try? await eventually("Did not restore portrait orientation") {
                hostWindow.bounds.height > hostWindow.bounds.width
            }
            await displayFrame()
        }
        if let shell = findView("workspace-shell") as? WKWebView, let hostView = shell.superview {
            if shell.frame != hostView.bounds {
                shell.frame = hostView.bounds
                shell.setNeedsLayout()
                shell.layoutIfNeeded()
                await displayFrame()
            }
        }
    }
    private func login(_ core: HostCore) async throws {
        let gateway = try XCTUnwrap(ProcessInfo.processInfo.environment["SKYNET_TEST_GATEWAY"])
        _ = try? await workspace(core, "logout")
        _ = try await workspace(
            core, "login",
            ["url": gateway, "username": "mobile-test", "password": "native-fixture-password"])
    }
    func testWebWorkspaceRestoresSplitWithoutRecreatingEitherApplication() async throws {
        let core = HostServices.core
        try await login(core)
        let shell = try await view("workspace-shell") as! WKWebView
        let original = shell.frame
        guard original.width >= 728 else { throw XCTSkip("需要宽工作区") }
        defer {
            shell.frame = original
            core.workspace("home")
        }
        _ = try await workspace(core, "open", ["appId": "agent"])
        _ = try await workspace(core, "split", ["appId": "agent", "edge": "left"])
        _ = try await workspace(core, "open", ["appId": "settings"])
        _ = try await workspace(core, "resize", ["ratio": 0.5])
        let agent = try await view("app-scene-agent")
        let settings = try await view("app-scene-settings")
        try await eventually("两个子应用未并排放置") {
            !agent.isHidden && !settings.isHidden && agent.frame.maxX < settings.frame.minX
                && abs(agent.frame.width - settings.frame.width) < 2
                && self.descendant(agent) { $0 as? WKWebView } != nil
                && self.descendant(settings) { $0 as? WKWebView } != nil
        }
        let retainedAgent = try XCTUnwrap(descendant(agent) { $0 as? WKWebView })
        let retainedSettings = try XCTUnwrap(descendant(settings) { $0 as? WKWebView })
        _ = try await shell.evaluateJavaScript(
            "document.querySelector('[role=separator]').dispatchEvent(new KeyboardEvent('keydown',{key:'ArrowRight',bubbles:true}))"
        )
        try await eventually("分隔线的键盘操作未调整原生面板") { agent.frame.width > original.width * 0.6 }
        let adjustedWidth = agent.frame.width
        shell.frame.size.width = 750
        let agentBar = "document.querySelector('[role=toolbar][aria-label=\"Agent工具栏\"]')"
        let more = "\(agentBar)?.querySelector('button[aria-label=\"更多\"]')"
        try await waitForWeb(shell, "\(more)?.getBoundingClientRect().width > 0")
        let managementTab =
            "Array.from(document.querySelectorAll('button')).find(item => item.getAttribute('aria-label') === '应用' || item.textContent.trim() === '应用')"
        try await waitForWeb(retainedSettings, "!!(\(managementTab))")
        _ = try await retainedSettings.evaluateJavaScript("\(managementTab).click()")
        try await waitForWeb(retainedSettings, "document.querySelector('h1')?.textContent === '应用'")
        shell.frame.size.width = 390
        try await eventually("窄窗口未显示最近使用的应用") {
            agent.isHidden && !settings.isHidden && abs(settings.frame.width - 390) < 2
        }
        shell.frame = original
        try await eventually("恢复窗口后未恢复之前的分屏比例") {
            !agent.isHidden && !settings.isHidden && abs(agent.frame.width - adjustedWidth) < 2
        }
        XCTAssertTrue(retainedAgent === descendant(agent) { $0 as? WKWebView })
        XCTAssertTrue(retainedSettings === descendant(settings) { $0 as? WKWebView })
    }

    private func activeHostWindow() -> UIWindow? {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
        return windows.first(where: { $0.isKeyWindow && !$0.isHidden })
            ?? windows.first(where: { !$0.isHidden && $0.alpha > 0 })
            ?? windows.first
    }

    private func waitForWeb(
        _ web: WKWebView,
        _ condition: String,
        timeout: TimeInterval = TestTimeouts.standard,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        try await waitUntil(
            timeout: timeout,
            description: "WebKit did not reach \(condition)",
            diagnostics: {
                (try? await web.evaluateJavaScript(
                    "JSON.stringify({readyState:document.readyState,text:document.body?.innerText?.slice(0,400)})"
                )) as? String ?? ""
            },
            file: file,
            line: line,
            condition: {
                (try? await web.evaluateJavaScript(condition)) as? Bool == true
            }
        )
    }

    private func waitForStableViewport(
        _ web: WKWebView, size: CGSize, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let targetWidth = Int(size.width)
        let targetHeight = Int(size.height)
        let condition = """
            innerWidth === \(targetWidth)
                && innerHeight === \(targetHeight)
                && document.documentElement.clientWidth === \(targetWidth)
                && document.documentElement.clientHeight === \(targetHeight)
            """
        var stableFrames = 0
        try await waitUntil(
            timeout: TestTimeouts.standard,
            pollInterval: .milliseconds(30),
            description: "WebKit viewport did not stabilize at \(targetWidth)x\(targetHeight)",
            diagnostics: {
                let diag =
                    (try? await web.evaluateJavaScript(
                        "`inner=${innerWidth}x${innerHeight} client=${document.documentElement.clientWidth}x${document.documentElement.clientHeight} scroll=${document.documentElement.scrollWidth} vv=${Math.round(visualViewport?.width ?? 0)}x${Math.round(visualViewport?.height ?? 0)}@${(visualViewport?.scale ?? 1).toFixed(2)}`"
                    )) as? String ?? "unknown"
                return "\(diag) zoom=\(web.scrollView.zoomScale)"
            },
            file: file,
            line: line,
            condition: {
                let ready = (try? await web.evaluateJavaScript(condition)) as? Bool == true
                if ready {
                    stableFrames += 1
                    if stableFrames >= 3 { return true }
                } else {
                    stableFrames = 0
                }
                await self.displayFrame()
                return false
            }
        )
    }

    func testRetainedApplicationStaysHiddenAfterReturningHome() async throws {
        let core = HostServices.core
        try await login(core)
        for delay: UInt64 in [350_000_000, 10_000_000, 0] {
            _ = try await workspace(core, "open", ["appId": "agent"])
            let scene = try await view("app-scene-agent")
            try await eventually("Agent scene did not become visible") {
                self.opacity(scene) > 0.01
            }
            try await Task.sleep(nanoseconds: delay)
            _ = try await workspace(core, "home")
            try await eventually("Agent is still visible on the desktop") { scene.isHidden }
            // 负向帧观测循环：连续 35 帧验证返回桌面后残留的 Agent 视图不会露底或重新合成显示。
            for _ in 0..<35 {
                await displayFrame()
                XCTAssertEqual(
                    opacity(scene), 0, accuracy: 0.001,
                    "Desktop and retained Agent must never compose together after home")
            }
        }
    }

    func testNativeAnimationOutputCannotRevealRetainedApplication() async throws {
        let core = HostServices.core
        try await login(core)
        _ = try await workspace(core, "open", ["appId": "agent"])
        let scene = try await view("app-scene-agent")
        try await eventually("Agent scene did not become visible") {
            self.opacity(scene) > 0.01
        }
        var retainedWeb: WKWebView?
        try await eventually("Agent WebView did not mount") {
            retainedWeb = self.descendant(scene) { $0 as? WKWebView }
            return retainedWeb != nil
        }
        let transition = try XCTUnwrap(retainedWeb)
        for mode in ["home", "overview"] {
            _ = try await workspace(core, mode)
            try await eventually("Retained scene did not hide") { self.opacity(scene) == 0 }
            // Replay an animation's late native output, independent of the
            // scheduler or OS version that originally produced the race.
            transition.layer.opacity = 1
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 1
            fade.toValue = 1
            fade.duration = 0.12
            transition.layer.add(fade, forKey: "test.late-frame")
            // 负向帧观测循环：连续 20 帧验证原生动画回放无法揭开已隐藏的后台应用视图。
            for _ in 0..<20 {
                await displayFrame()
                XCTAssertEqual(opacity(transition), 0, accuracy: 0.001)
                XCTAssertTrue(
                    hasHiddenAncestor(transition, through: scene),
                    "Retained content needs a native hidden ancestor, independent of animation opacity")
                XCTAssertNil(scene.hitTest(CGPoint(x: 20, y: 100), with: nil))
                XCTAssertTrue(scene.accessibilityElementsHidden)
                XCTAssertTrue(retainedWeb === descendant(scene) { $0 as? WKWebView })
            }
            _ = try await workspace(core, "open", ["appId": "agent"])
            try await eventually("Agent did not resume") { self.opacity(transition) > 0.01 }
            XCTAssertFalse(hasHiddenAncestor(transition, through: scene))
            XCTAssertTrue(retainedWeb === descendant(scene) { $0 as? WKWebView })
        }
        _ = try await workspace(core, "home")
    }

    private func descendant<T>(_ view: UIView, _ match: (UIView) -> T?) -> T? {
        if let result = match(view) { return result }
        for child in view.subviews {
            if let result = descendant(child, match) { return result }
        }
        return nil
    }

    private func workspace(_ core: HostCore, _ name: String, _ input: [String: Any] = [:])
        async throws -> [String: Any]
    {
        try await withCheckedThrowingContinuation { continuation in
            core.workspace(name, input: input) { continuation.resume(with: $0) }
        }
    }

    private func view(_ identifier: String) async throws -> UIView {
        var found: UIView?
        try await eventually("Missing native view: \(identifier)") {
            found = self.findView(identifier)
            return found != nil
        }
        return try XCTUnwrap(found)
    }

    private func findView(_ identifier: String) -> UIView? {
        for window in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .flatMap(\.windows)
        {
            if let match = descendant(window, { $0.accessibilityIdentifier == identifier ? $0 : nil }) {
                return match
            }
        }
        return nil
    }

    private func displayFrame() async {
        await withCheckedContinuation { continuation in
            let frame = DisplayFrame { continuation.resume() }
            frame.start()
        }
    }

    private func opacity(_ view: UIView) -> Float {
        var value: Float = 1
        var ancestor: UIView? = view
        while let current = ancestor {
            if current.isHidden { return 0 }
            value *= current.layer.presentation()?.opacity ?? current.layer.opacity
            ancestor = current.superview
        }
        return value
    }

    private func hasHiddenAncestor(_ view: UIView, through boundary: UIView) -> Bool {
        var ancestor: UIView? = view
        while let current = ancestor {
            if current.isHidden { return true }
            if current === boundary { return false }
            ancestor = current.superview
        }
        return false
    }

    private func eventually(
        _ message: String,
        timeout: TimeInterval = TestTimeouts.standard,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: @escaping () -> Bool
    ) async throws {
        try await waitUntil(
            timeout: timeout,
            pollInterval: .milliseconds(50),
            description: message,
            file: file,
            line: line
        ) {
            condition()
        }
    }

    func testPreferencesAndBuiltinStateSurviveDetachAndSystemSuspension() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let builtins = Bundle.main.resourceURL!.appendingPathComponent("builtins")
        let core = try HostCore(
            dataRoot: root, builtins: builtins, credentials: InMemoryCredentialStore())
        try await login(core)
        defer {
            core.shutdown()
            try? FileManager.default.removeItem(at: root)
        }
        let lease = core.attach(appId: "settings") { _ in }
        try await ready(core, lease)
        _ = try await request(
            core, lease, "command", ["name": "navigate", "payload": ["section": "apps"]])
        _ = try await request(core, lease, "preferences.set", ["appearance": "dark"])
        let saved = try await request(core, lease, "snapshot")
        XCTAssertEqual(object(saved["state"])["section"] as? String, "apps")
        let generation = saved["generation"] as! Int
        core.detach(lease)
        let reattached = core.attach(appId: "settings") { _ in }
        try await ready(core, reattached)
        let reloaded = try await request(core, reattached, "snapshot")
        XCTAssertEqual(reloaded["generation"] as? Int, generation)
        XCTAssertEqual(object(reloaded["preferences"])["appearance"] as? String, "dark")
        await withCheckedContinuation { continuation in core.setBackgrounded(true) { continuation.resume() } }
        await withCheckedContinuation { continuation in core.setBackgrounded(false) { continuation.resume() }
        }
        try await ready(core, reattached)
        let resumed = try await request(core, reattached, "snapshot")
        XCTAssertGreaterThan(resumed["generation"] as! Int, generation)
        XCTAssertEqual(object(resumed["state"])["section"] as? String, "apps")
        XCTAssertEqual(object(resumed["preferences"])["appearance"] as? String, "dark")
        core.detach(reattached)
    }

    func testLargeHistoryAfterReloginAndFollowup() async throws {
        let core = HostServices.core
        let environment = ProcessInfo.processInfo.environment
        let gateway = try XCTUnwrap(environment["SKYNET_TEST_GATEWAY"])
        let username = environment["SKYNET_TEST_HISTORY_USER"] ?? "fragment-history"
        let id = "wire-history-fixture"
        let shell = try await view("workspace-shell") as! WKWebView
        // Each login creates fresh physical sockets for both the shell and Agent.
        for attempt in 0..<2 {
            _ = try? await workspace(core, "logout")
            _ = try await workspace(
                core, "login",
                ["url": gateway, "username": username, "password": "native-fixture-password"])
            try await waitForWeb(shell, "document.querySelector('[data-drop-area=desktop]') !== null")
            _ = try await workspace(core, "open", ["appId": "agent"])
            let lease = core.attach(appId: "agent") { _ in }
            defer { core.detach(lease) }
            func messages() async throws -> [[String: Any]] {
                let snapshot = try await request(core, lease, "snapshot")
                let state = object(snapshot["state"])
                guard object(state["connection"])["status"] as? String == "online" else { return [] }
                let chat = object(object(state["sessions"])[id])
                return object(chat["session"])["messages"] as? [[String: Any]] ?? []
            }
            try await waitUntil(
                timeout: TestTimeouts.standard,
                description: "Agent 在线并载入会话 \(id)"
            ) {
                let snapshot = try await self.request(core, lease, "snapshot")
                let state = self.object(snapshot["state"])
                return self.object(state["connection"])["status"] as? String == "online"
                    && self.object(state["sessions"])[id] != nil
            }
            _ = try await request(core, lease, "command", ["name": "session.select", "payload": ["id": id]])
            var history: [[String: Any]] = []
            try await waitUntil(
                timeout: TestTimeouts.standard,
                description: "会话 \(id) 历史消息加载完成"
            ) {
                history = try await messages()
                return !history.isEmpty
            }
            let blocks = history.flatMap { $0["reasoning"] as? [[String: Any]] ?? [] }
            XCTAssertEqual(blocks.first?["text"].flatMap { $0 as? String }?.utf8.count, 180_000)
            let scene = try await view("app-scene-agent")
            var presentation: WKWebView?
            try await eventually("历史展示未挂载") {
                presentation = self.descendant(scene) { $0 as? WKWebView }
                return presentation != nil
            }
            try await waitForWeb(try XCTUnwrap(presentation), "document.body.innerText.includes('已记住代号青舟17')")
            if attempt == 1 {
                _ = try await request(
                    core, lease, "command",
                    [
                        "name": "chat.send",
                        "payload": ["target": id, "text": "验收续聊，请只回答前面约定的代号，无需工具。"],
                    ])
                try await waitUntil(
                    timeout: TestTimeouts.extended,
                    pollInterval: .milliseconds(150),
                    description: "原会话没有收到包含约定代号的完整回复"
                ) {
                    let updated = try await messages()
                    guard updated.count > history.count, let last = updated.last else { return false }
                    return last["role"] as? Int == 2
                        && last["status"] as? Int == 2
                        && (last["content"] as? String)?.contains("青舟17") == true
                }
                return
            }
        }
    }

    func testMobileAuthorityAndAgentBootstrap() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let builtins = Bundle.main.resourceURL!.appendingPathComponent("builtins")
        let core = try HostCore(
            dataRoot: root, builtins: builtins, credentials: InMemoryCredentialStore())
        try await login(core)
        defer {
            core.shutdown()
            try? FileManager.default.removeItem(at: root)
        }
        let lease = core.attach(appId: "agent") { _ in }
        try await ready(core, lease)
        var onlineSnapshot: [String: Any] = [:]
        try await waitUntil(
            timeout: TestTimeouts.standard,
            description: "Mobile Agent did not connect"
        ) {
            let snapshot = try await self.request(core, lease, "snapshot")
            let state = self.object(snapshot["state"])
            let connection = self.object(state["connection"])
            if connection["status"] as? String == "online" {
                onlineSnapshot = snapshot
                return true
            }
            return false
        }
        XCTAssertEqual(object(onlineSnapshot["capabilities"])["runtimeIsolation"] as? String, "in-process")
        core.detach(lease)
    }

    func testRealWebKitLoadsPackagedSettingsAndUsesMobileControls() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let core = try HostCore(
            dataRoot: root, builtins: Bundle.main.resourceURL!.appendingPathComponent("builtins"),
            credentials: InMemoryCredentialStore())
        try await login(core)
        let lease = core.attach(appId: "settings") { _ in }
        defer {
            core.detach(lease)
            core.shutdown()
            try? FileManager.default.removeItem(at: root)
        }
        try await ready(core, lease)
        let snapshot = try await request(core, lease, "snapshot")
        let entry = await withCheckedContinuation { continuation in
            core.package(appId: "settings") { continuation.resume(returning: $0) }
        }
        let configuration = WKWebViewConfiguration()
        let handler = ReadyHandler()
        configuration.userContentController.add(handler, name: "skynet")
        configuration.websiteDataStore = .nonPersistent()
        configuration.suppressesIncrementalRendering = true
        configuration.setURLSchemeHandler(AppAssets(entry: try XCTUnwrap(entry)), forURLScheme: "skynet-app")
        configuration.userContentController.addUserScript(
            try AppPresentation.bootstrap(snapshot: snapshot, presentationId: UUID().uuidString))
        let targetSize = CGSize(width: 393, height: 700)
        let web = WKWebView(frame: CGRect(origin: .zero, size: targetSize), configuration: configuration)
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.scrollView.isScrollEnabled = false
        let hostWindow = try XCTUnwrap(activeHostWindow(), "Missing visible host window for iOS WebKit test")
        hostWindow.addSubview(web)
        hostWindow.bringSubviewToFront(web)
        web.setNeedsLayout()
        web.layoutIfNeeded()
        await displayFrame()
        defer {
            web.stopLoading()
            web.removeFromSuperview()
            configuration.userContentController.removeScriptMessageHandler(forName: "skynet")
        }
        handler.web = web
        web.load(URLRequest(url: URL(string: "skynet-app://settings/ui/index.html")!))
        try await waitForWeb(web, "document.body?.innerText.includes('外观模式')")
        try await waitForStableViewport(web, size: targetSize)
        let overflow =
            try await web.evaluateJavaScript("document.documentElement.scrollWidth>393") as? Bool
        XCTAssertEqual(overflow, false)
        // Astryx keeps the visual segment pill compact and expands its coarse-pointer
        // touch hit area to >= 44px via `useTouchHitArea` on `::after`.
        var touchHeight: Double = 0
        var touchDetail = ""
        try await waitUntil(
            timeout: TestTimeouts.standard,
            description: "Mobile segmented control touch hit area >= 44px",
            diagnostics: {
                "\(touchDetail) readyCount=\(handler.readyCount) windowHidden=\(hostWindow.isHidden) key=\(hostWindow.isKeyWindow)"
            },
            condition: {
                let measured =
                    try await web.evaluateJavaScript(
                        """
                        (() => {
                            const button = document.querySelector('button[role=radio]');
                            if (!button) return { touchHeight: 0, detail: 'missing button[role=radio]' };
                            const rect = button.getBoundingClientRect();
                            const after = getComputedStyle(button, '::after');
                            const hitHeight = after.content !== 'none' ? parseFloat(after.height) || 0 : 0;
                            const topInset = button.style.getPropertyValue('--astryx-hit-inset-top') || 'unset';
                            const bottomInset = button.style.getPropertyValue('--astryx-hit-inset-bottom') || 'unset';
                            const anims = button.parentElement?.getAnimations?.({ subtree: true }).map(a => a.playState).join(',') ?? '';
                            return {
                                touchHeight: Math.max(rect.height, hitHeight),
                                detail: `rect=${Math.round(rect.width)}x${Math.round(rect.height)}@${Math.round(rect.top)}..${Math.round(rect.bottom)} afterContent=${after.content} afterHeight=${after.height} insets=${topInset}/${bottomInset} size=${button.dataset.size ?? ''} coarse=${matchMedia('(pointer:coarse)').matches} vis=${document.visibilityState} inner=${innerWidth}x${innerHeight} anims=[${anims}]`
                            };
                        })()
                        """) as? [String: Any]
                touchHeight = measured?["touchHeight"] as? Double ?? 0
                touchDetail = measured?["detail"] as? String ?? ""
                if touchHeight >= 44 { return true }
                await self.displayFrame()
                return false
            }
        )
        XCTAssertGreaterThanOrEqual(
            touchHeight, 44,
            "\(touchDetail) readyCount=\(handler.readyCount) windowHidden=\(hostWindow.isHidden) key=\(hostWindow.isKeyWindow)"
        )
    }

    func testAgentResponsiveViewportKeepsContentSeparateAndInputReachable() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let core = try HostCore(
            dataRoot: root, builtins: Bundle.main.resourceURL!.appendingPathComponent("builtins"),
            credentials: InMemoryCredentialStore())
        try await login(core)
        let lease = core.attach(appId: "agent") { _ in }
        defer {
            core.detach(lease)
            core.shutdown()
            try? FileManager.default.removeItem(at: root)
        }
        try await ready(core, lease)
        let snapshot = try await request(core, lease, "snapshot")
        let entry = await withCheckedContinuation { continuation in
            core.package(appId: "agent") { continuation.resume(returning: $0) }
        }
        let configuration = WKWebViewConfiguration()
        let handler = ReadyHandler()
        configuration.userContentController.add(handler, name: "skynet")
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(AppAssets(entry: try XCTUnwrap(entry)), forURLScheme: "skynet-app")
        configuration.userContentController.addUserScript(
            try AppPresentation.bootstrap(snapshot: snapshot, presentationId: UUID().uuidString))
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 393, height: 350), configuration: configuration)
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.scrollView.isScrollEnabled = false
        let hostWindow = try XCTUnwrap(activeHostWindow(), "Missing visible host window for iOS WebKit test")
        hostWindow.addSubview(web)
        hostWindow.bringSubviewToFront(web)
        handler.web = web
        defer {
            web.stopLoading()
            web.removeFromSuperview()
            configuration.userContentController.removeScriptMessageHandler(forName: "skynet")
        }
        web.load(URLRequest(url: URL(string: "skynet-app://agent/ui/index.html")!))
        try await waitForWeb(web, "!!document.querySelector('#agent-message')")
        for size in [
            CGSize(width: 320, height: 568),
            CGSize(width: 393, height: 350),
            CGSize(width: 700, height: 180),
            CGSize(width: 759, height: 420),
            CGSize(width: 760, height: 420),
            CGSize(width: 1024, height: 768),
        ] {
            web.frame.size = size
            web.setNeedsLayout()
            web.layoutIfNeeded()
            await displayFrame()
            try await waitForStableViewport(web, size: size)
            let result =
                try await web.evaluateJavaScript(
                    """
                    (() => {
                        const input = document.querySelector('#agent-message [contenteditable]');
                        const composer = input.closest('.astryx-chat-composer');
                        const pane = document.querySelector('.agent-chat');
                        const empty = Array.from(pane.querySelectorAll('h1,h2,h3,h4')).find(heading => heading.textContent.includes('想完成什么任务') || heading.textContent.includes('Agent'));
                        const event = new KeyboardEvent('keydown', {key:'Enter', bubbles:true, cancelable:true});
                        input.dispatchEvent(event);
                        pane.scrollTop = pane.scrollHeight;
                        const composerRect = composer.getBoundingClientRect();
                        const paneRect = pane.getBoundingClientRect();
                        const vv = window.visualViewport;
                        return {
                            coarse: matchMedia('(pointer:coarse)').matches,
                            enterPrevented: event.defaultPrevented,
                            separate: empty.getBoundingClientRect().bottom <= composerRect.top + 1,
                            scrollable: getComputedStyle(pane).overflowY === 'auto',
                            overflow: document.documentElement.scrollWidth > innerWidth,
                            inputReachable: composerRect.bottom <= innerHeight + 1,
                            detail: `inner=${innerWidth}x${innerHeight} client=${document.documentElement.clientWidth}x${document.documentElement.clientHeight} scroll=${document.documentElement.scrollWidth} vv=${Math.round(vv?.width ?? 0)}x${Math.round(vv?.height ?? 0)}@${(vv?.scale ?? 1).toFixed(2)} pane=${Math.round(paneRect.height)} composerBottom=${Math.round(composerRect.bottom)} composerHeight=${Math.round(composerRect.height)}`
                        };
                    })()
                    """) as? [String: Any]
            let detail = result?["detail"] as? String ?? ""
            let context = "viewport \(size.width)×\(size.height) \(detail)"
            XCTAssertEqual(result?["coarse"] as? Bool, true, context)
            XCTAssertEqual(result?["enterPrevented"] as? Bool, false, context)
            XCTAssertEqual(result?["separate"] as? Bool, true, context)
            XCTAssertEqual(result?["scrollable"] as? Bool, true, context)
            XCTAssertEqual(result?["overflow"] as? Bool, false, context)
            XCTAssertEqual(result?["inputReachable"] as? Bool, true, context)
        }
    }

    func testParallelDocumentLoadWaitsForInitializedStateBeforeRevealing() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let core = try HostCore(
            dataRoot: root, builtins: Bundle.main.resourceURL!.appendingPathComponent("builtins"),
            credentials: InMemoryCredentialStore())
        try await login(core)
        let lease = core.attach(appId: "settings") { _ in }
        defer {
            core.detach(lease)
            core.shutdown()
            try? FileManager.default.removeItem(at: root)
        }
        try await ready(core, lease)
        _ = try await request(
            core, lease, "command", ["name": "navigate", "payload": ["section": "apps"]])
        _ = try await request(core, lease, "preferences.set", ["appearance": "dark"])
        let initialized = try await request(core, lease, "snapshot")
        var starting = initialized
        starting["state"] = NSNull()
        starting["apps"] = (initialized["apps"] as? [[String: Any]] ?? []).map { app in
            var value = app
            if value["id"] as? String == "settings" { value["status"] = "starting" }
            return value
        }
        let entry = await withCheckedContinuation { continuation in
            core.package(appId: "settings") { continuation.resume(returning: $0) }
        }
        let configuration = WKWebViewConfiguration()
        let handler = ReadyHandler()
        handler.snapshot = starting
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.add(handler, name: "skynet")
        configuration.setURLSchemeHandler(AppAssets(entry: try XCTUnwrap(entry)), forURLScheme: "skynet-app")
        configuration.userContentController.addUserScript(
            try AppPresentation.bootstrap(snapshot: starting, presentationId: UUID().uuidString))
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 700), configuration: configuration)
        handler.web = web
        defer {
            web.stopLoading()
            configuration.userContentController.removeScriptMessageHandler(forName: "skynet")
        }
        web.load(URLRequest(url: URL(string: "skynet-app://settings/ui/index.html")!))
        try await waitForWeb(web, "document.body?.innerText.includes('外观模式')")
        XCTAssertEqual(handler.readyCount, 0, "Default UI must stay covered while the VM initializes")
        handler.snapshot = initialized
        let data = try JSONSerialization.data(
            withJSONObject: ["kind": "snapshot", "value": initialized])
        let json = try XCTUnwrap(String(data: data, encoding: .utf8))
        _ = try await web.evaluateJavaScript(
            "window.dispatchEvent(new CustomEvent('skynet:message',{detail:\(json)}))")
        try await waitUntil(
            timeout: TestTimeouts.standard,
            description: "Initialized state did not reveal the document"
        ) {
            handler.readyCount > 0
        }
        let section =
            try await web.evaluateJavaScript("document.querySelector('h1').textContent") as? String
        let dark =
            try await web.evaluateJavaScript("document.documentElement.dataset.theme==='dark'") as? Bool
        XCTAssertEqual(section, "应用")
        XCTAssertEqual(dark, true)
        XCTAssertEqual(handler.readyCount, 1)
    }

    func testKeychainAutoLoginPersistsWithOpaqueTokenOnSimulator() async throws {
        let gateway = try XCTUnwrap(ProcessInfo.processInfo.environment["SKYNET_TEST_GATEWAY"])
        let builtins = Bundle.main.resourceURL!.appendingPathComponent("builtins")
        let store = KeychainCredentialStore(service: "app.skynet.agent.tests.\(UUID().uuidString)")
        let firstRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let secondRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? store.clear()
            try? FileManager.default.removeItem(at: firstRoot)
            try? FileManager.default.removeItem(at: secondRoot)
        }

        let first = try HostCore(dataRoot: firstRoot, builtins: builtins, credentials: store)
        _ = try await workspace(
            first, "login",
            [
                "url": gateway, "username": "ios-auto", "password": "native-fixture-password",
                "rememberMe": true,
            ])
        let initial = try XCTUnwrap(try store.load())
        XCTAssertEqual(initial.username, "ios-auto")
        first.shutdown()

        let second = try HostCore(dataRoot: secondRoot, builtins: builtins, credentials: store)
        defer { second.shutdown() }
        var restoredUser: String?
        let token = second.observe { snapshot in
            if let user = snapshot["user"] as? [String: Any], let name = user["username"] as? String {
                Task { @MainActor in restoredUser = name }
            }
        }
        defer { second.unobserve(token) }
        second.restore()
        try await eventually("iOS 模拟器未能从 Keychain 自动登录") {
            restoredUser == "ios-auto"
        }
        let restored = try XCTUnwrap(try store.load())
        XCTAssertEqual(restored.username, "ios-auto")
        XCTAssertEqual(restored.token, initial.token)

        _ = try await workspace(second, "logout")
        XCTAssertNil(try store.load())
    }

    private func object(_ value: Any?) -> [String: Any] { value as? [String: Any] ?? [:] }
    private func request(_ core: HostCore, _ lease: UUID, _ kind: String, _ input: [String: Any] = [:])
        async throws -> [String: Any]
    {
        try await withCheckedThrowingContinuation { continuation in
            core.request(lease: lease, kind: kind, input: input) { continuation.resume(with: $0) }
        }
    }
    func testOverlayInputRoutingAndOverlapPrecedence() async throws {
        let parsed = OverlaySurface.parse([
            [
                "x": 10.0, "y": 20.0, "width": 80.0, "height": 28.0, "radius": 6.0,
                "input": "none",
            ],
            [
                "x": 40.0, "y": 20.0, "width": 160.0, "height": 44.0, "radius": 10.0,
                "input": "area",
            ],
            [
                "x": 200.0, "y": 60.0, "width": 140.0, "height": 120.0, "radius": 8.0,
                "input": "window",
            ],
            [
                "x": 12.0, "y": 140.0, "width": 90.0, "height": 36.0, "radius": 4.0,
                "input": "unrecognized-kind",
            ],
        ])
        XCTAssertEqual(parsed.count, 4)
        XCTAssertEqual(parsed[0].input, .none)
        XCTAssertEqual(parsed[1].input, .area)
        XCTAssertEqual(parsed[2].input, .window)
        XCTAssertEqual(parsed[3].input, .area, "Unknown overlay input must fall back to area")

        let tooltip = parsed[0]
        let toast = parsed[1]
        let menu = parsed[2]

        // Tooltip (`none`) passes clicks & scrolls through even inside its own rect.
        XCTAssertFalse(
            OverlaySurface.shouldRouteToShell(
                modal: false, overlays: [tooltip], at: CGPoint(x: 25, y: 30)))
        XCTAssertFalse(
            OverlaySurface.shouldRouteToShell(
                modal: false, overlays: [tooltip], at: CGPoint(x: 300, y: 300)))

        // Toast (`area`) routes clicks inside its rect to shell, leaving outside interactive.
        XCTAssertTrue(
            OverlaySurface.shouldRouteToShell(
                modal: false, overlays: [toast], at: CGPoint(x: 100, y: 40)))
        XCTAssertFalse(
            OverlaySurface.shouldRouteToShell(
                modal: false, overlays: [toast], at: CGPoint(x: 300, y: 300)))

        // Menu (`window`) and modal route the entire window to shell.
        XCTAssertTrue(
            OverlaySurface.shouldRouteToShell(
                modal: false, overlays: [menu], at: CGPoint(x: 5, y: 5)))
        XCTAssertTrue(
            OverlaySurface.shouldRouteToShell(
                modal: true, overlays: [tooltip], at: CGPoint(x: 5, y: 5)))

        // Overlap precedence: stricter input wins (`window` > `area` > `none`).
        XCTAssertTrue(
            OverlaySurface.shouldRouteToShell(
                modal: false, overlays: [tooltip, toast], at: CGPoint(x: 60, y: 30)),
            "Overlapping tooltip + toast must route inside toast rect")
        XCTAssertFalse(
            OverlaySurface.shouldRouteToShell(
                modal: false, overlays: [tooltip, toast], at: CGPoint(x: 20, y: 30)),
            "Tooltip-only part outside toast rect must still pass through")
        XCTAssertTrue(
            OverlaySurface.shouldRouteToShell(
                modal: false, overlays: [tooltip, menu], at: CGPoint(x: 20, y: 30)),
            "Overlapping tooltip + window menu must route to shell")
    }

    func testStage4AMobileHostAcceptanceScenarios() async throws {
        let core = HostServices.core
        let gateway = try XCTUnwrap(ProcessInfo.processInfo.environment["SKYNET_TEST_GATEWAY"])
        let shell = try await view("workspace-shell") as! WKWebView
        let hostWindow = try XCTUnwrap(activeHostWindow(), "Missing visible host window")
        let hostView = try XCTUnwrap(shell.superview, "Missing WorkspaceHost container")
        let snapDir = ProcessInfo.processInfo.environment["SKYNET_MOBILE_SNAP_DIR"]
        let deviceTag = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"

        func saveSnap(_ name: String) async {
            guard let snapDir, !snapDir.isEmpty else { return }
            try? await Task.sleep(nanoseconds: 280_000_000)
            await displayFrame()
            await displayFrame()
            let dir = URL(fileURLWithPath: snapDir)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let renderer = UIGraphicsImageRenderer(bounds: hostWindow.bounds)
            let image = renderer.image { _ in
                hostWindow.drawHierarchy(in: hostWindow.bounds, afterScreenUpdates: true)
            }
            if let data = image.pngData() {
                try? data.write(to: dir.appendingPathComponent("\(deviceTag)-\(name).png"))
            }
        }

        func measureButtonTouchHitArea(_ selector: String, minWidth: Double = 44, minHeight: Double = 44)
            async throws -> (width: Double, height: Double, detail: String)
        {
            var hitW: Double = 0
            var hitH: Double = 0
            var detail = ""
            try await waitUntil(
                timeout: TestTimeouts.standard,
                description: "Touch hit area >= \(Int(minWidth))x\(Int(minHeight)) for \(selector)",
                diagnostics: { detail },
                condition: {
                    let measured =
                        try await shell.evaluateJavaScript(
                            """
                            (() => {
                                const btn = document.querySelector(\(String(data: try JSONSerialization.data(withJSONObject: selector, options: .fragmentsAllowed), encoding: .utf8)!));
                                if (!btn) return { w: 0, h: 0, detail: 'missing element' };
                                const r = btn.getBoundingClientRect();
                                let w = r.width, h = r.height;
                                for (const node of [btn, ...btn.querySelectorAll('span')]) {
                                    const after = getComputedStyle(node, '::after');
                                    if (after && after.content !== 'none') {
                                        w = Math.max(w, parseFloat(after.width) || 0);
                                        h = Math.max(h, parseFloat(after.height) || 0);
                                    }
                                }
                                return {
                                    w,
                                    h,
                                    detail: `rect=${Math.round(r.width)}x${Math.round(r.height)} hit=${Math.round(w)}x${Math.round(h)} insets=${btn.style.getPropertyValue('--astryx-hit-inset-top')}/${btn.style.getPropertyValue('--astryx-hit-inset-left')}`
                                };
                            })()
                            """) as? [String: Any]
                    hitW = measured?["w"] as? Double ?? 0
                    hitH = measured?["h"] as? Double ?? 0
                    detail = measured?["detail"] as? String ?? ""
                    if hitW >= minWidth && hitH >= minHeight { return true }
                    await self.displayFrame()
                    return false
                }
            )
            return (hitW, hitH, detail)
        }

        // Clean slate: logout and clear any persisted retry state from earlier simulator runs.
        _ = try? await workspace(core, "logout")
        _ = try? await workspace(core, "auth.forget")
        try await waitForWeb(
            shell,
            "document.querySelector('[data-macos-login-card] button[type=\"submit\"]') !== null")

        // 1. Unauthenticated defaults, safe area, light/dark first frame, rotation & keyboard reachability.
        let unauthCheck =
            try await shell.evaluateJavaScript(
                """
                (() => {
                    const root = document.documentElement;
                    const card = document.querySelector('[data-macos-login-card]');
                    const drag = document.querySelector('[data-window-drag-region="true"]');
                    const cardRect = card?.getBoundingClientRect();
                    const dragRect = drag?.getBoundingClientRect();
                    const safeTop = parseFloat(getComputedStyle(root).getPropertyValue('--safe-area-top')) || 0;
                    return {
                        platform: root.dataset.platform,
                        glassIntensity: root.dataset.glassIntensity,
                        safeTop,
                        dragHeight: dragRect?.height ?? 0,
                        cardTop: cardRect?.top ?? 0,
                        overflow: root.scrollWidth > innerWidth + 1,
                        bgImage: getComputedStyle(document.querySelector('main')).backgroundImage,
                    };
                })()
                """) as? [String: Any]
        XCTAssertEqual(unauthCheck?["platform"] as? String, "ios")
        XCTAssertEqual(unauthCheck?["glassIntensity"] as? String, "35")
        XCTAssertEqual(unauthCheck?["overflow"] as? Bool, false)
        XCTAssertEqual(unauthCheck?["bgImage"] as? String, "none")
        let safeTop = unauthCheck?["safeTop"] as? Double ?? 0
        XCTAssertGreaterThanOrEqual(
            unauthCheck?["cardTop"] as? Double ?? 0, safeTop - 1,
            "Login card must stay below top safe area")
        XCTAssertEqual(hostWindow.overrideUserInterfaceStyle, .unspecified)
        await saveSnap("01-login-light-portrait")

        // Verify dark system appearance on Login without leaked account state.
        hostWindow.overrideUserInterfaceStyle = .dark
        try await waitForWeb(shell, "matchMedia('(prefers-color-scheme: dark)').matches === true")
        let darkLoginBg =
            try await shell.evaluateJavaScript(
                """
                (() => {
                    const bg = getComputedStyle(document.querySelector('main')).backgroundColor;
                    const nums = (bg.match(/[\\d.]+/g) || []).map(Number);
                    return nums.length >= 3 ? (nums[0] + nums[1] + nums[2]) / 3 : 255;
                })()
                """) as? Double ?? 255
        XCTAssertLessThan(
            darkLoginBg, 80, "Dark mode Login body must render dark surface (got \(darkLoginBg))")
        await saveSnap("02-login-dark-portrait")
        hostWindow.overrideUserInterfaceStyle = .unspecified
        try await waitForWeb(shell, "matchMedia('(prefers-color-scheme: dark)').matches === false")

        // Rotate to landscape and back to portrait on iPhone; on multitasking iPad test swapped landscape bounds.
        let scene = hostWindow.windowScene
        let portraitBounds = hostWindow.bounds
        let fullShellFrame = shell.frame
        if UIDevice.current.userInterfaceIdiom == .phone, let scene {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight)) { _ in }
            try await eventually("Did not rotate to landscape") {
                hostWindow.bounds.width > hostWindow.bounds.height
            }
            await displayFrame()
            await displayFrame()
            try await waitForStableViewport(shell, size: hostView.bounds.size)
        } else {
            let landscapeSize = CGSize(
                width: max(fullShellFrame.width, fullShellFrame.height),
                height: min(fullShellFrame.width, fullShellFrame.height))
            shell.frame = CGRect(origin: fullShellFrame.origin, size: landscapeSize)
            shell.setNeedsLayout()
            shell.layoutIfNeeded()
            await displayFrame()
            try await waitForStableViewport(shell, size: landscapeSize)
        }
        let landscapeCheck =
            try await shell.evaluateJavaScript(
                """
                (() => {
                    const root = document.documentElement;
                    const main = document.querySelector('main');
                    const scroller = Array.from(main.querySelectorAll('div')).find(
                        el => getComputedStyle(el).overflowY === 'auto'
                    );
                    if (scroller) scroller.scrollTop = scroller.scrollHeight;
                    const submit = document.querySelector('button[type="submit"]');
                    const submitRect = submit?.getBoundingClientRect();
                    const cardRect = document.querySelector('[data-macos-login-card]')?.getBoundingClientRect();
                    const safeLeft = parseFloat(getComputedStyle(root).getPropertyValue('--safe-area-left')) || 0;
                    const safeRight = parseFloat(getComputedStyle(root).getPropertyValue('--safe-area-right')) || 0;
                    return {
                        overflow: root.scrollWidth > innerWidth + 1,
                        cardInsideSafeX: Boolean(cardRect && cardRect.left >= safeLeft - 1 && cardRect.right <= innerWidth - safeRight + 1),
                        submitReachable: Boolean(submitRect && submitRect.bottom <= innerHeight + 1 && submitRect.top >= 0),
                        detail: `inner=${innerWidth}x${innerHeight} safeL=${safeLeft} safeR=${safeRight} submit=${Math.round(submitRect?.top ?? -1)}..${Math.round(submitRect?.bottom ?? -1)} scrollH=${scroller?.scrollHeight ?? 0} clientH=${scroller?.clientHeight ?? 0}`
                    };
                })()
                """) as? [String: Any]
        let lDetail = landscapeCheck?["detail"] as? String ?? ""
        XCTAssertEqual(
            landscapeCheck?["overflow"] as? Bool, false, "Landscape login overflow: \(lDetail)")
        XCTAssertEqual(
            landscapeCheck?["cardInsideSafeX"] as? Bool, true,
            "Landscape login card overlapped horizontal safe area: \(lDetail)")
        XCTAssertEqual(
            landscapeCheck?["submitReachable"] as? Bool, true,
            "Landscape login submit button unreachable after scroll: \(lDetail)")
        await saveSnap("03-login-landscape")

        if UIDevice.current.userInterfaceIdiom == .phone, let scene {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { _ in }
            try await eventually("Did not rotate back to portrait") {
                abs(hostWindow.bounds.width - portraitBounds.width) < 2
            }
            await displayFrame()
            await displayFrame()
            try await waitForStableViewport(shell, size: hostView.bounds.size)
        } else {
            shell.frame = fullShellFrame
            shell.setNeedsLayout()
            shell.layoutIfNeeded()
            await displayFrame()
            try await waitForStableViewport(shell, size: fullShellFrame.size)
        }

        // Simulate soft keyboard shrinking the WKWebView (just like keyboardLayoutGuide does).
        let kbHeight: CGFloat = UIDevice.current.userInterfaceIdiom == .pad ? 360 : 336
        let shrunkSize = CGSize(
            width: fullShellFrame.width, height: max(280, fullShellFrame.height - kbHeight))
        shell.frame = CGRect(origin: fullShellFrame.origin, size: shrunkSize)
        shell.setNeedsLayout()
        shell.layoutIfNeeded()
        await displayFrame()
        await displayFrame()
        try await waitForStableViewport(shell, size: shrunkSize)
        let kbCheck =
            try await shell.evaluateJavaScript(
                """
                (() => {
                    const main = document.querySelector('main');
                    const scroller = Array.from(main.querySelectorAll('div')).find(
                        el => getComputedStyle(el).overflowY === 'auto'
                    );
                    if (scroller) scroller.scrollTop = scroller.scrollHeight;
                    const submit = document.querySelector('button[type="submit"]');
                    const submitRect = submit?.getBoundingClientRect();
                    const mainRect = main.getBoundingClientRect();
                    return {
                        mainFitsViewport: mainRect.height <= innerHeight + 1,
                        canScroll: Boolean(scroller && scroller.scrollHeight > scroller.clientHeight),
                        submitReachable: Boolean(submitRect && submitRect.bottom <= innerHeight + 1 && submitRect.top >= 0),
                        detail: `inner=${innerWidth}x${innerHeight} mainH=${Math.round(mainRect.height)} scroller=${scroller?.clientHeight ?? 0}/${scroller?.scrollHeight ?? 0} submit=${Math.round(submitRect?.top ?? -1)}..${Math.round(submitRect?.bottom ?? -1)}`
                    };
                })()
                """) as? [String: Any]
        let kbDetail = kbCheck?["detail"] as? String ?? ""
        shell.frame = fullShellFrame
        shell.setNeedsLayout()
        shell.layoutIfNeeded()
        await displayFrame()
        try await waitForStableViewport(shell, size: fullShellFrame.size)
        XCTAssertEqual(
            kbCheck?["mainFitsViewport"] as? Bool, true,
            "Login main must shrink with soft keyboard viewport: \(kbDetail)")
        XCTAssertEqual(
            kbCheck?["submitReachable"] as? Bool, true,
            "Login submit button must be reachable after scrolling with soft keyboard open: \(kbDetail)")

        // 2. Login Account A -> customize dark + forest + glassIntensity=95 -> verify single/split/narrow toolbars & touch hit areas.
        _ = try await workspace(
            core, "login",
            ["url": gateway, "username": "mobile-stage4a-a", "password": "native-fixture-password"])
        try await waitForWeb(shell, "document.querySelector('[data-drop-area=desktop]') !== null")
        let settingsLease = core.attach(appId: "settings") { _ in }
        try await ready(core, settingsLease)
        _ = try await request(
            core, settingsLease, "preferences.set",
            ["appearance": "dark", "wallpaper": "forest", "glassIntensity": 95])
        core.detach(settingsLease)
        try await waitForWeb(
            shell,
            "document.documentElement.dataset.glassIntensity === '95' && document.documentElement.dataset.theme === 'dark'"
        )
        await saveSnap("04-desktop-account-a-dark")

        // Open Agent + Settings (and split on iPad).
        _ = try await workspace(core, "open", ["appId": "agent"])
        let agentScene = try await view("app-scene-agent")
        try await eventually("Agent did not appear") { !agentScene.isHidden }
        try await waitForWeb(shell, "document.querySelector('[data-pane-toolbar=\"agent\"]') !== null")

        let toolbarCheck =
            try await shell.evaluateJavaScript(
                """
                (() => {
                    const bar = document.querySelector('[data-pane-toolbar="agent"]');
                    const home = bar?.querySelector('button[aria-label="返回桌面"]');
                    const rect = home?.getBoundingClientRect();
                    const safeTop = parseFloat(getComputedStyle(document.documentElement).getPropertyValue('--safe-area-top')) || 0;
                    return {
                        coarse: matchMedia('(pointer:coarse)').matches,
                        nowrap: getComputedStyle(bar).flexWrap === 'nowrap',
                        belowSafeTop: Boolean(rect && rect.top >= safeTop - 1),
                        overflow: document.documentElement.scrollWidth > innerWidth + 1,
                    };
                })()
                """) as? [String: Any]
        XCTAssertEqual(toolbarCheck?["coarse"] as? Bool, true)
        XCTAssertEqual(toolbarCheck?["nowrap"] as? Bool, true)
        XCTAssertEqual(toolbarCheck?["belowSafeTop"] as? Bool, true)
        XCTAssertEqual(toolbarCheck?["overflow"] as? Bool, false)
        let homeTouch = try await measureButtonTouchHitArea(
            "[data-pane-toolbar=\"agent\"] button[aria-label=\"返回桌面\"]",
            minWidth: 36, minHeight: 44)
        XCTAssertGreaterThanOrEqual(homeTouch.height, 44, homeTouch.detail)
        await saveSnap("05-single-agent-dark")

        if fullShellFrame.width >= 720 {
            _ = try await workspace(core, "split", ["appId": "agent", "edge": "left"])
            try await waitForWeb(
                shell,
                "document.querySelector('[role=\"toolbar\"][aria-label=\"分屏选择工具栏\"] [data-toolbar-capsule=\"end\"] button') !== null"
            )
            await saveSnap("06-split-picker")
            _ = try await workspace(core, "open", ["appId": "settings"])
            let settingsScene = try await view("app-scene-settings")
            try await eventually("Split view did not show both panes") {
                !agentScene.isHidden && !settingsScene.isHidden
            }
            let splitVisual =
                try await shell.evaluateJavaScript(
                    """
                    (() => {
                        const activeDot = document.querySelector('[data-pane-toolbar="settings"] [role="img"][aria-label="当前活动面板"]');
                        const agentBar = document.querySelector('[data-pane-toolbar="agent"]');
                        const settingsBar = document.querySelector('[data-pane-toolbar="settings"]');
                        return {
                            hasActiveDot: Boolean(activeDot),
                            activeRight: settingsBar?.dataset.activePane === 'true',
                            inactiveLeft: agentBar?.dataset.activePane === 'false',
                            alignedY: Math.abs(agentBar.getBoundingClientRect().height - settingsBar.getBoundingClientRect().height) < 1,
                        };
                    })()
                    """) as? [String: Any]
            XCTAssertEqual(splitVisual?["hasActiveDot"] as? Bool, true)
            XCTAssertEqual(splitVisual?["activeRight"] as? Bool, true)
            XCTAssertEqual(splitVisual?["inactiveLeft"] as? Bool, true)
            XCTAssertEqual(splitVisual?["alignedY"] as? Bool, true)
            await saveSnap("07-split-dark")
        } else {
            _ = try await workspace(core, "open", ["appId": "settings"])
            let settingsScene = try await view("app-scene-settings")
            try await eventually("Settings did not appear on iPhone") { !settingsScene.isHidden }
        }

        // 3. Overview cards & list/grid, touch close-button full opacity, swipe-up cancel, close fill-in & return to app.
        if let workspaceHost = hostView as? WorkspaceHost {
            await withCheckedContinuation { cont in
                workspaceHost.captureVisiblePreviews { cont.resume() }
            }
        }
        _ = try await workspace(core, "overview")
        try await waitForWeb(
            shell,
            "document.querySelector('[data-overview-card=\"settings\"]') !== null && document.querySelector('[data-overview-card=\"agent\"]') !== null"
        )
        let overviewTouchCheck =
            try await shell.evaluateJavaScript(
                """
                (() => {
                    const closeBtn = document.querySelector('[data-overview-card="settings"] [data-overview-close]');
                    const opacity = closeBtn ? parseFloat(getComputedStyle(closeBtn).opacity) : 0;
                    return {
                        opacity,
                        overflow: document.documentElement.scrollWidth > innerWidth + 1,
                    };
                })()
                """) as? [String: Any]
        XCTAssertEqual(
            overviewTouchCheck?["opacity"] as? Double ?? 0, 1.0, accuracy: 0.01,
            "Touch overview close button must stay fully visible (opacity 1)")
        let closeTouch = try await measureButtonTouchHitArea(
            "[data-overview-card=\"settings\"] [data-overview-close]",
            minWidth: 30, minHeight: 44)
        XCTAssertGreaterThanOrEqual(closeTouch.height, 44, closeTouch.detail)
        XCTAssertEqual(overviewTouchCheck?["overflow"] as? Bool, false)
        await saveSnap("08-overview-cards")

        // Swipe up only -30px (below dismiss threshold) -> must cancel without closing settings.
        _ = try await shell.evaluateJavaScript(
            """
            (() => {
                const preview = document.querySelector('[data-overview-preview="settings"]');
                const r = preview.getBoundingClientRect();
                const cx = r.left + r.width / 2;
                const cy = r.top + r.height / 2;
                preview.dispatchEvent(new PointerEvent('pointerdown', {bubbles:true, pointerId:7, pointerType:'touch', isPrimary:true, button:0, buttons:1, clientX:cx, clientY:cy}));
                preview.dispatchEvent(new PointerEvent('pointermove', {bubbles:true, pointerId:7, pointerType:'touch', isPrimary:true, button:0, buttons:1, clientX:cx, clientY:cy - 30}));
                preview.dispatchEvent(new PointerEvent('pointerup', {bubbles:true, pointerId:7, pointerType:'touch', isPrimary:true, button:0, buttons:0, clientX:cx, clientY:cy - 30}));
            })()
            """)
        try await Task.sleep(nanoseconds: 250_000_000)
        let stillPresent =
            try await shell.evaluateJavaScript(
                "document.querySelector('[data-overview-card=\"settings\"]') !== null") as? Bool
        XCTAssertEqual(stillPresent, true, "Small upward swipe must cancel without closing card")

        // Toggle overview layout mode (iPad list with data-macos-group / iPhone grid), then back.
        let toggleSelector =
            fullShellFrame.width >= 720
            ? "button[aria-label=\"切换为紧凑列表\"]"
            : "button[aria-label=\"切换为双列网格\"]"
        _ = try await shell.evaluateJavaScript("document.querySelector('\(toggleSelector)')?.click()")
        if fullShellFrame.width >= 720 {
            try await waitForWeb(shell, "document.querySelector('[data-macos-group=\"true\"]') !== null")
            await saveSnap("09-overview-list")
            _ = try await shell.evaluateJavaScript(
                "document.querySelector('button[aria-label=\"切换为卡片预览\"]')?.click()")
        } else {
            try await waitForWeb(shell, "document.querySelector('button[aria-label=\"切换为横向卡片\"]') !== null")
            await saveSnap("09-overview-grid")
            _ = try await shell.evaluateJavaScript(
                "document.querySelector('button[aria-label=\"切换为横向卡片\"]')?.click()")
        }
        try await waitForWeb(
            shell, "document.querySelector('[data-overview-card=\"agent\"] [data-overview-close]') !== null")

        // Close Agent via close button -> remaining Settings card stays cleanly settled -> tap to return to Settings.
        _ = try await shell.evaluateJavaScript(
            "document.querySelector('[data-overview-card=\"agent\"] [data-overview-close]').click()")
        try await waitForWeb(
            shell,
            "document.querySelector('[data-overview-card=\"agent\"]') === null && document.querySelector('[data-overview-card=\"settings\"]') !== null"
        )
        _ = try await shell.evaluateJavaScript(
            "document.querySelector('[data-overview-card=\"settings\"] .astryx-card').click()")
        let settingsSceneAfterReturn = try await view("app-scene-settings")
        try await eventually("Tapping Overview card did not return to Settings") {
            !settingsSceneAfterReturn.isHidden
        }

        // 4. Logout Account A -> verify zero leakage on Login -> login Account B -> verify clean defaults & zero stale previews.
        _ = try await workspace(core, "logout")
        try await waitForWeb(shell, "document.querySelector('[data-macos-login-card]') !== null")
        let afterLogout =
            try await shell.evaluateJavaScript(
                """
                ({
                    glassIntensity: document.documentElement.dataset.glassIntensity,
                    theme: document.documentElement.dataset.theme ?? '',
                    bgImage: getComputedStyle(document.querySelector('main')).backgroundImage,
                })
                """) as? [String: Any]
        XCTAssertEqual(afterLogout?["glassIntensity"] as? String, "35")
        XCTAssertEqual(afterLogout?["bgImage"] as? String, "none")
        XCTAssertEqual(hostWindow.overrideUserInterfaceStyle, .unspecified)

        _ = try await workspace(
            core, "login",
            ["url": gateway, "username": "mobile-stage4a-b", "password": "native-fixture-password"])
        try await waitForWeb(shell, "document.querySelector('[data-drop-area=desktop]') !== null")
        let accountBDesktop =
            try await shell.evaluateJavaScript(
                """
                (() => {
                    const root = document.documentElement;
                    const wall = document.querySelector('#root > div > div')?.style.backgroundImage ?? '';
                    return {
                        glassIntensity: root.dataset.glassIntensity,
                        hasForestWallpaper: wall.includes('forest'),
                    };
                })()
                """) as? [String: Any]
        XCTAssertEqual(accountBDesktop?["glassIntensity"] as? String, "35")
        XCTAssertEqual(
            accountBDesktop?["hasForestWallpaper"] as? Bool, false,
            "Account B must not inherit Account A's forest wallpaper")
        _ = try await workspace(core, "overview")
        try await waitForWeb(shell, "document.body.innerText.includes('暂无后台应用')")
        await saveSnap("10-account-b-clean-overview")
        _ = try await workspace(core, "home")
    }

    func testStage4BSettingsMobileAcceptanceScenarios() async throws {
        let core = HostServices.core
        let gateway = try XCTUnwrap(ProcessInfo.processInfo.environment["SKYNET_TEST_GATEWAY"])
        let snapDir = ProcessInfo.processInfo.environment["SKYNET_MOBILE_SNAP_DIR"]
        let deviceTag = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        let hostWindow = try XCTUnwrap(activeHostWindow())
        let shell = try await view("workspace-shell") as! WKWebView
        let hostView = try XCTUnwrap(shell.superview)
        let isPad = UIDevice.current.userInterfaceIdiom == .pad

        func saveSnap(_ name: String) async {
            guard let snapDir, !snapDir.isEmpty else { return }
            try? FileManager.default.createDirectory(atPath: snapDir, withIntermediateDirectories: true)
            let renderer = UIGraphicsImageRenderer(bounds: hostWindow.bounds)
            let image = renderer.image { _ in
                hostWindow.drawHierarchy(in: hostWindow.bounds, afterScreenUpdates: true)
            }
            if let data = image.pngData() {
                try? data.write(to: URL(fileURLWithPath: "\(snapDir)/\(deviceTag)-\(name).png"))
            }
        }

        defer {
            if isPad {
                shell.frame = hostView.bounds
                shell.setNeedsLayout()
                shell.layoutIfNeeded()
            }
            if let scene = hostWindow.windowScene {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { _ in }
            }
            core.workspace("home")
        }

        // Log in as permissions-super so Settings shows all 4 sections (外观与显示 / 应用 / 用户管理 / 关于).
        _ = try? await workspace(core, "logout")
        _ = try await workspace(
            core, "login",
            ["url": gateway, "username": "permissions-super", "password": "native-fixture-password"])
        try await waitForWeb(shell, "document.querySelector('[data-drop-area=desktop]') !== null")

        _ = try await workspace(core, "open", ["appId": "settings"])
        let settingsScene = try await view("app-scene-settings")
        var settingsWeb: WKWebView?
        try await eventually("Settings WebView did not mount") {
            settingsWeb = self.descendant(settingsScene) { $0 as? WKWebView }
            return !settingsScene.isHidden && settingsWeb != nil
        }
        let web = try XCTUnwrap(settingsWeb)
        try await waitForWeb(web, "document.body.innerText.includes('外观与显示')")

        let fullShellFrame = shell.frame

        func saveSettledSnap(_ name: String, settleMs: UInt64 = 120) async {
            await displayFrame()
            await displayFrame()
            if settleMs > 0 {
                try? await Task.sleep(nanoseconds: settleMs * 1_000_000)
                await displayFrame()
            }
            await saveSnap(name)
        }

        defer {
            shell.frame = hostView.bounds
            shell.setNeedsLayout()
            shell.layoutIfNeeded()
            settingsScene.setNeedsLayout()
            settingsScene.layoutIfNeeded()
        }

        func navigateSettings(_ label: String) async throws {
            let hasVisibleSideNav =
                (try? await web.evaluateJavaScript(
                    "document.querySelector('nav[aria-label=\"设置导航\"]:not(dialog *)') !== null")) as? Bool
                == true
            if hasVisibleSideNav {
                _ = try await web.evaluateJavaScript(
                    """
                    Array.from(document.querySelectorAll('nav[aria-label="设置导航"] button'))
                        .find(b => !b.closest('dialog') && b.textContent.trim().startsWith('\(label)'))?.click()
                    """)
            } else {
                _ = try await shell.evaluateJavaScript(
                    "document.querySelector('[role=toolbar][aria-label=\"设置工具栏\"] button[aria-label=\"设置导航\"]')?.click()"
                )
                try await waitForWeb(web, "document.querySelector('dialog[open]') !== null")
                _ = try await web.evaluateJavaScript(
                    """
                    Array.from(document.querySelectorAll('dialog[open] nav[aria-label="设置导航"] button'))
                        .find(b => b.textContent.trim().startsWith('\(label)'))?.click()
                    """)
                try await waitForWeb(web, "document.querySelector('dialog[open]') === null")
            }
        }

        func waitForTouchBand(
            _ web: WKWebView, _ selectorExpr: String, minHeight: Double = 44
        ) async throws -> (width: Double, height: Double, detail: String) {
            var hitW = 0.0
            var hitH = 0.0
            var detail = ""
            try await waitUntil(
                timeout: TestTimeouts.standard,
                description: "Touch hit band >= \(Int(minHeight))pt",
                diagnostics: { detail },
                condition: {
                    let measured =
                        try await web.evaluateJavaScript(
                            """
                            (() => {
                                const btn = \(selectorExpr);
                                if (!btn) return { w: 0, h: 0, detail: 'missing' };
                                const r = btn.getBoundingClientRect();
                                let w = r.width, h = r.height;
                                for (const node of [btn, ...btn.querySelectorAll('span')]) {
                                    const after = getComputedStyle(node, '::after');
                                    if (after && after.content !== 'none') {
                                        w = Math.max(w, parseFloat(after.width) || 0);
                                        h = Math.max(h, parseFloat(after.height) || 0);
                                    }
                                }
                                return { w, h, detail: `rect=${Math.round(r.width)}x${Math.round(r.height)} hit=${Math.round(w)}x${Math.round(h)}` };
                            })()
                            """) as? [String: Any]
                    hitW = measured?["w"] as? Double ?? 0
                    hitH = measured?["h"] as? Double ?? 0
                    detail = measured?["detail"] as? String ?? ""
                    if hitH >= minHeight { return true }
                    await self.displayFrame()
                    return false
                }
            )
            return (hitW, hitH, detail)
        }

        // 1. Navigate to Apps list -> verify icons & grouped surfaces -> open "设置" AppDetail.
        try await navigateSettings("应用")
        try await waitForWeb(
            web,
            "document.querySelector('h1')?.textContent === '应用' && document.querySelector('[data-settings-app=\"settings\"] [data-settings-app-icon=\"artwork\"]') !== null"
        )
        await saveSettledSnap("4b-01-apps-list")

        _ = try await web.evaluateJavaScript(
            "document.querySelector('[data-settings-app=\"settings\"] button')?.click()")
        try await waitForWeb(
            web,
            "document.querySelector('[data-app-detail=\"true\"][data-app-detail-id=\"settings\"]') !== null && document.activeElement?.textContent?.trim() === '返回应用'"
        )

        // Verify single H1, 5 aligned grouped sections, anywhere wrapping for long titles, zero horizontal overflow, and >=44pt touch back button.
        let detailMetrics =
            try await web.evaluateJavaScript(
                """
                (() => {
                    const h1s = Array.from(document.querySelectorAll('h1'));
                    const h1 = h1s[0];
                    const groups = Array.from(document.querySelectorAll('[data-app-detail="true"] [data-macos-group="true"]'));
                    const lefts = groups.map(el => el.getBoundingClientRect().left);
                    const rights = groups.map(el => el.getBoundingClientRect().right);
                    const content = document.querySelector('[data-settings-content]');
                    return {
                        h1Count: h1s.length,
                        h1Text: h1?.textContent?.trim() ?? '',
                        overflowWrap: h1 ? getComputedStyle(h1).overflowWrap : '',
                        groupCount: groups.length,
                        leftSpread: lefts.length ? Math.max(...lefts) - Math.min(...lefts) : 999,
                        rightSpread: rights.length ? Math.max(...rights) - Math.min(...rights) : 999,
                        overflow: content ? content.scrollWidth > content.clientWidth + 1 : true,
                    };
                })()
                """) as? [String: Any]
        XCTAssertEqual(detailMetrics?["h1Count"] as? Int, 1)
        XCTAssertEqual(detailMetrics?["h1Text"] as? String, "设置")
        XCTAssertEqual(detailMetrics?["overflowWrap"] as? String, "anywhere")
        XCTAssertEqual(detailMetrics?["groupCount"] as? Int, 5)
        XCTAssertLessThanOrEqual(detailMetrics?["leftSpread"] as? Double ?? 999, 1.5)
        XCTAssertLessThanOrEqual(detailMetrics?["rightSpread"] as? Double ?? 999, 1.5)
        XCTAssertEqual(detailMetrics?["overflow"] as? Bool, false)

        let backBand = try await waitForTouchBand(
            web, "Array.from(document.querySelectorAll('button')).find(b => b.textContent.trim() === '返回应用')",
            minHeight: 42)
        XCTAssertGreaterThanOrEqual(
            backBand.height, 42,
            "Touch back button in AppDetail must expand touch hit band (>=42pt): \(backBand.detail)")
        await saveSettledSnap("4b-02-app-detail-portrait")

        // 2. Portrait <-> Landscape switch inside AppDetail (verify zero overflow & clean reflow).
        if !isPad, let scene = hostWindow.windowScene {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight)) { _ in }
            try await eventually("Did not rotate Settings to landscape") {
                hostWindow.bounds.width > hostWindow.bounds.height
            }
            await displayFrame()
            try await waitForWeb(web, "innerWidth > innerHeight")
            let landOverflow =
                try await web.evaluateJavaScript(
                    "(() => { const c = document.querySelector('[data-settings-content]'); return c ? c.scrollWidth > c.clientWidth + 1 : true; })()"
                )
                as? Bool
            XCTAssertEqual(landOverflow, false, "iPhone landscape AppDetail must not horizontally overflow")
            await saveSettledSnap("4b-03-app-detail-landscape")
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { _ in }
            try await eventually("Did not rotate Settings back to portrait") {
                hostWindow.bounds.height > hostWindow.bounds.width
            }
            await displayFrame()
            try await waitForWeb(web, "innerHeight > innerWidth")
        } else {
            // iPad: resize shell to 390pt narrow width (matching real Stage Manager / Slide Over) -> switches cleanly to Drawer mode & zero overflow!
            shell.frame = CGRect(
                origin: fullShellFrame.origin,
                size: CGSize(width: 390, height: fullShellFrame.height))
            shell.setNeedsLayout()
            shell.layoutIfNeeded()
            await displayFrame()
            try await waitForWeb(
                web,
                "innerWidth <= 400 && document.querySelector('nav[aria-label=\"设置导航\"]:not(dialog *)') === null"
            )
            let narrowOverflow =
                try await web.evaluateJavaScript(
                    "(() => { const c = document.querySelector('[data-settings-content]'); return c ? c.scrollWidth > c.clientWidth + 1 : true; })()"
                )
                as? Bool
            XCTAssertEqual(narrowOverflow, false, "iPad narrow AppDetail must not horizontally overflow")
            await saveSettledSnap("4b-03-app-detail-narrow-drawer")
        }

        // 3. Narrow Drawer return from AppDetail -> Apps list (focus MUST restore to exact row, never BODY).
        _ = try await shell.evaluateJavaScript(
            "document.querySelector('[role=toolbar][aria-label=\"设置工具栏\"] button[aria-label=\"设置导航\"]')?.click()"
        )
        try await waitForWeb(web, "document.querySelector('dialog[open]') !== null")
        await saveSettledSnap("4b-04-drawer-open", settleMs: 320)
        _ = try await web.evaluateJavaScript(
            """
            Array.from(document.querySelectorAll('dialog[open] nav[aria-label="设置导航"] button'))
                .find(b => b.textContent.trim().startsWith('应用'))?.click()
            """)
        try await waitForWeb(
            web,
            "document.querySelector('dialog[open]') === null && document.querySelector('h1')?.textContent === '应用' && document.activeElement?.closest('[data-settings-app]')?.dataset.settingsApp === 'settings'"
        )

        // Restore iPad full frame if narrowed above.
        if isPad {
            shell.frame = fullShellFrame
            shell.setNeedsLayout()
            shell.layoutIfNeeded()
            await displayFrame()
            try await waitForWeb(web, "innerWidth >= 720")
        }

        // Touch return via "返回应用" button directly.
        _ = try await web.evaluateJavaScript(
            "document.querySelector('[data-settings-app=\"agent\"] button')?.click()")
        try await waitForWeb(
            web,
            "document.querySelector('[data-app-detail=\"true\"][data-app-detail-id=\"agent\"]') !== null"
        )
        _ = try await web.evaluateJavaScript(
            "Array.from(document.querySelectorAll('button')).find(b => b.textContent.trim() === '返回应用')?.click()"
        )
        try await waitForWeb(
            web,
            "document.querySelector('h1')?.textContent === '应用' && document.activeElement?.closest('[data-settings-app]')?.dataset.settingsApp === 'agent'"
        )

        // 4. User Management -> Permissions Editor: dirty badge, warning banner, soft keyboard shrink & Save reachability.
        try await navigateSettings("用户管理")
        try await waitForWeb(
            web,
            "document.querySelector('h1')?.textContent === '用户管理' && document.querySelector('[data-edit-user=\"u-target\"]') !== null"
        )
        let usersLabelsOutside =
            try await web.evaluateJavaScript(
                """
                Array.from(document.querySelectorAll('[data-macos-section-label="true"]'))
                    .map(el => el.textContent.trim())
                    .some(t => t.includes('账号列表'))
                """) as? Bool
        XCTAssertEqual(usersLabelsOutside, true, "账号列表 section label must sit outside data-macos-group")
        await saveSettledSnap("4b-05-users-list")

        _ = try await web.evaluateJavaScript(
            "document.querySelector('[data-edit-user=\"u-target\"]')?.click()")
        try await waitForWeb(
            web,
            "document.querySelector('[data-permissions-editor=\"true\"][data-target-user=\"u-target\"]') !== null"
        )
        // Select super_admin -> dirty badge + high-impact warning banner must appear cleanly without color-only cues.
        _ = try await web.evaluateJavaScript(
            "document.querySelector('input[type=\"radio\"][value=\"super_admin\"]')?.click()")
        try await waitForWeb(
            web,
            "document.querySelector('[data-permissions-dirty-badge=\"true\"]')?.textContent?.trim() === '未保存修改' && document.querySelector('[data-permissions-role-consequence=\"true\"]')?.innerText.includes('注意权限影响') === true"
        )
        await saveSettledSnap("4b-06-permissions-dirty-warning", settleMs: 260)

        // Simulate soft keyboard shrinking Settings WKWebView (-336pt iPhone / -360pt iPad) -> scroll to Save button & verify unobstructed reachability!
        let kbInset: CGFloat = isPad ? 360 : 336
        let currentWebFrame = web.frame
        let shrunkSize = CGSize(
            width: currentWebFrame.width, height: max(280, currentWebFrame.height - kbInset))
        web.frame = CGRect(origin: currentWebFrame.origin, size: shrunkSize)
        web.setNeedsLayout()
        web.layoutIfNeeded()
        await displayFrame()
        await displayFrame()
        try await waitForStableViewport(web, size: shrunkSize)

        let saveReachable =
            try await web.evaluateJavaScript(
                """
                (() => {
                    const saveBtn = Array.from(document.querySelectorAll('[data-permissions-actions] button'))
                        .find(b => b.textContent.trim() === '保存');
                    if (!saveBtn) return { ok: false, reason: 'missing' };
                    saveBtn.scrollIntoView({ block: 'center', behavior: 'instant' });
                    const r = saveBtn.getBoundingClientRect();
                    const cx = r.left + r.width / 2;
                    const cy = r.top + r.height / 2;
                    const hit = document.elementFromPoint(cx, cy);
                    const content = document.querySelector('[data-settings-content]');
                    return {
                        ok: !saveBtn.disabled && r.top >= 0 && r.bottom <= innerHeight + 1 && !!hit && (hit === saveBtn || saveBtn.contains(hit)),
                        overflow: content ? content.scrollWidth > content.clientWidth + 1 : true,
                    };
                })()
                """) as? [String: Any]
        XCTAssertEqual(
            saveReachable?["ok"] as? Bool, true,
            "Save button must stay reachable and unobstructed under soft keyboard")
        XCTAssertEqual(saveReachable?["overflow"] as? Bool, false)
        let saveBand = try await waitForTouchBand(
            web,
            "Array.from(document.querySelectorAll('[data-permissions-actions] button')).find(b => b.textContent.trim() === '保存')"
        )
        XCTAssertGreaterThanOrEqual(
            saveBand.height, 44, "Touch Save button must be >=44pt tall: \(saveBand.detail)")
        await saveSettledSnap("4b-07-permissions-keyboard-save")

        // Restore height and explicitly cancel -> editor closes cleanly and exact u-target focus is restored.
        web.frame = currentWebFrame
        web.setNeedsLayout()
        web.layoutIfNeeded()
        await displayFrame()
        try await waitForStableViewport(web, size: currentWebFrame.size)
        _ = try await web.evaluateJavaScript(
            "Array.from(document.querySelectorAll('[data-permissions-actions] button')).find(b => b.textContent.trim() === '取消')?.click()"
        )
        try await waitForWeb(
            web,
            "document.querySelector('[data-permissions-editor]') === null && document.activeElement?.getAttribute('data-edit-user') === 'u-target'"
        )
    }

    func testStage4CAppCenterMobileAcceptanceScenarios() async throws {
        let core = HostServices.core
        let gateway = try XCTUnwrap(ProcessInfo.processInfo.environment["SKYNET_TEST_GATEWAY"])
        let snapDir = ProcessInfo.processInfo.environment["SKYNET_MOBILE_SNAP_DIR"]
        let deviceTag = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        let hostWindow = try XCTUnwrap(activeHostWindow())
        let shell = try await view("workspace-shell") as! WKWebView
        let hostView = try XCTUnwrap(shell.superview)
        let isPad = UIDevice.current.userInterfaceIdiom == .pad

        func saveSnap(_ name: String) async {
            guard let snapDir, !snapDir.isEmpty else { return }
            try? FileManager.default.createDirectory(atPath: snapDir, withIntermediateDirectories: true)
            let renderer = UIGraphicsImageRenderer(bounds: hostWindow.bounds)
            let image = renderer.image { _ in
                hostWindow.drawHierarchy(in: hostWindow.bounds, afterScreenUpdates: true)
            }
            if let data = image.pngData() {
                try? data.write(to: URL(fileURLWithPath: "\(snapDir)/\(deviceTag)-\(name).png"))
            }
        }

        defer {
            if isPad {
                shell.frame = hostView.bounds
                shell.setNeedsLayout()
                shell.layoutIfNeeded()
            }
            if let scene = hostWindow.windowScene {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { _ in }
            }
            core.workspace("home")
        }

        _ = try? await workspace(core, "logout")
        _ = try await workspace(
            core, "login",
            ["url": gateway, "username": "app-center-polish", "password": "native-fixture-password"])
        try await waitForWeb(shell, "document.querySelector('[data-drop-area=desktop]') !== null")

        _ = try await workspace(core, "open", ["appId": "app-center"])
        let appCenterScene = try await view("app-scene-app-center")
        var appCenterWeb: WKWebView?
        try await eventually("App Center WebView did not mount") {
            appCenterWeb = self.descendant(appCenterScene) { $0 as? WKWebView }
            return !appCenterScene.isHidden && appCenterWeb != nil
        }
        let web = try XCTUnwrap(appCenterWeb)
        try await waitForWeb(web, "document.querySelectorAll('[data-discover-app]').length === 24")

        let fullShellFrame = shell.frame

        func saveSettledSnap(_ name: String, settleMs: UInt64 = 120) async {
            await displayFrame()
            await displayFrame()
            if settleMs > 0 {
                try? await Task.sleep(nanoseconds: settleMs * 1_000_000)
                await displayFrame()
            }
            await saveSnap(name)
        }

        defer {
            shell.frame = hostView.bounds
            shell.setNeedsLayout()
            shell.layoutIfNeeded()
            appCenterScene.setNeedsLayout()
            appCenterScene.layoutIfNeeded()
        }

        func navigateAppCenter(_ label: String) async throws {
            let hasVisibleSideNav =
                (try? await web.evaluateJavaScript(
                    "document.querySelector('nav[aria-label=\"应用中心导航\"]:not(dialog *)') !== null"))
                as? Bool == true
            if hasVisibleSideNav {
                _ = try await web.evaluateJavaScript(
                    """
                    Array.from(document.querySelectorAll('nav[aria-label="应用中心导航"] button'))
                        .find(b => !b.closest('dialog') && b.textContent.trim().startsWith('\(label)'))?.click()
                    """)
            } else {
                _ = try await shell.evaluateJavaScript(
                    "document.querySelector('[role=toolbar][aria-label=\"应用中心工具栏\"] button[aria-label=\"应用中心导航\"]')?.click()"
                )
                try await waitForWeb(web, "document.querySelector('dialog[open]') !== null")
                _ = try await web.evaluateJavaScript(
                    """
                    Array.from(document.querySelectorAll('dialog[open] nav[aria-label="应用中心导航"] button'))
                        .find(b => b.textContent.trim().startsWith('\(label)'))?.click()
                    """)
                try await waitForWeb(web, "document.querySelector('dialog[open]') === null")
            }
        }

        func waitForTouchBand(
            _ web: WKWebView, _ selectorExpr: String, minHeight: Double = 44
        ) async throws -> (width: Double, height: Double, detail: String) {
            var hitW = 0.0
            var hitH = 0.0
            var detail = ""
            try await waitUntil(
                timeout: TestTimeouts.standard,
                description: "Touch hit band >= \(Int(minHeight))pt",
                diagnostics: { detail },
                condition: {
                    let measured =
                        try await web.evaluateJavaScript(
                            """
                            (() => {
                                const btn = \(selectorExpr);
                                if (!btn) return { w: 0, h: 0, detail: 'missing' };
                                const r = btn.getBoundingClientRect();
                                let w = r.width, h = r.height;
                                for (const node of [btn, ...btn.querySelectorAll('span')]) {
                                    const after = getComputedStyle(node, '::after');
                                    if (after && after.content !== 'none') {
                                        w = Math.max(w, parseFloat(after.width) || 0);
                                        h = Math.max(h, parseFloat(after.height) || 0);
                                    }
                                }
                                return { w, h, detail: `rect=${Math.round(r.width)}x${Math.round(r.height)} hit=${Math.round(w)}x${Math.round(h)}` };
                            })()
                            """) as? [String: Any]
                    hitW = measured?["w"] as? Double ?? 0
                    hitH = measured?["h"] as? Double ?? 0
                    detail = measured?["detail"] as? String ?? ""
                    if hitH >= minHeight { return true }
                    await self.displayFrame()
                    return false
                }
            )
            return (hitW, hitH, detail)
        }

        // 1. Explore grouped list -> scroll down & open app-20 detail.
        let exploreMetrics =
            try await web.evaluateJavaScript(
                """
                (() => {
                    const group = document.querySelector('[data-macos-group="true"] [data-discover-list="true"]');
                    const content = document.querySelector('[data-app-center-content="true"]');
                    return {
                        grouped: group !== null,
                        overflow: content ? content.scrollWidth > content.clientWidth + 1 : true,
                    };
                })()
                """) as? [String: Any]
        XCTAssertEqual(exploreMetrics?["grouped"] as? Bool, true)
        XCTAssertEqual(exploreMetrics?["overflow"] as? Bool, false)
        await saveSettledSnap("4c-01-explore")

        let scrolledExplore =
            try await web.evaluateJavaScript(
                """
                (() => {
                    const row = document.querySelector('[data-discover-app="app-20"]');
                    row?.scrollIntoView({ block: 'center', behavior: 'instant' });
                    const scroller = row?.closest('.astryx-layout-content') ?? document.scrollingElement;
                    return scroller ? scroller.scrollTop : 0;
                })()
                """) as? Double ?? 0
        XCTAssertGreaterThan(scrolledExplore, 120)
        _ = try await web.evaluateJavaScript(
            "document.querySelector('[data-discover-app=\"app-20\"] button:not([data-discover-action])')?.click()"
        )
        try await waitForWeb(
            web,
            "document.querySelector('[data-app-detail=\"true\"][data-app-detail-id=\"app-20\"]') !== null && document.activeElement?.textContent?.trim() === '返回探索'"
        )

        let detailMetrics =
            try await web.evaluateJavaScript(
                """
                (() => {
                    const h1s = Array.from(document.querySelectorAll('h1'));
                    const groups = Array.from(document.querySelectorAll('[data-app-detail="true"] [data-macos-group="true"]'));
                    const lefts = groups.map(el => el.getBoundingClientRect().left);
                    const rights = groups.map(el => el.getBoundingClientRect().right);
                    const content = document.querySelector('[data-app-center-content="true"]');
                    return {
                        h1Count: h1s.length,
                        hasOverview: document.querySelector('[data-app-overview-strip="true"]') !== null,
                        groupCount: groups.length,
                        leftSpread: lefts.length ? Math.max(...lefts) - Math.min(...lefts) : 999,
                        rightSpread: rights.length ? Math.max(...rights) - Math.min(...rights) : 999,
                        overflow: content ? content.scrollWidth > content.clientWidth + 1 : true,
                    };
                })()
                """) as? [String: Any]
        XCTAssertEqual(detailMetrics?["h1Count"] as? Int, 1)
        XCTAssertEqual(detailMetrics?["hasOverview"] as? Bool, true)
        XCTAssertGreaterThanOrEqual(detailMetrics?["groupCount"] as? Int ?? 0, 3)
        XCTAssertLessThanOrEqual(detailMetrics?["leftSpread"] as? Double ?? 999, 1.5)
        XCTAssertLessThanOrEqual(detailMetrics?["rightSpread"] as? Double ?? 999, 1.5)
        XCTAssertEqual(detailMetrics?["overflow"] as? Bool, false)

        let backBand = try await waitForTouchBand(
            web, "Array.from(document.querySelectorAll('button')).find(b => b.textContent.trim() === '返回探索')",
            minHeight: 42)
        XCTAssertGreaterThanOrEqual(backBand.height, 42, "Touch back button hit band: \(backBand.detail)")
        await saveSettledSnap("4c-02-app-detail")

        // 2. Portrait <-> Landscape (iPhone) or 390pt narrow Drawer (iPad) -> zero overflow + Drawer return preserves scroll & row focus!
        if !isPad, let scene = hostWindow.windowScene {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight)) { _ in }
            try await eventually("Did not rotate App Center to landscape") {
                hostWindow.bounds.width > hostWindow.bounds.height
            }
            await displayFrame()
            try await waitForWeb(web, "innerWidth > innerHeight")
            let landOverflow =
                try await web.evaluateJavaScript(
                    "(() => { const c = document.querySelector('[data-app-center-content=\"true\"]'); return c ? c.scrollWidth > c.clientWidth + 1 : true; })()"
                ) as? Bool
            XCTAssertEqual(landOverflow, false, "iPhone landscape AppPage must not overflow")
            await saveSettledSnap("4c-03-app-detail-landscape")
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { _ in }
            try await eventually("Did not rotate App Center back to portrait") {
                hostWindow.bounds.height > hostWindow.bounds.width
            }
            await displayFrame()
            try await waitForWeb(web, "innerHeight > innerWidth")
        } else {
            shell.frame = CGRect(
                origin: fullShellFrame.origin,
                size: CGSize(width: 390, height: fullShellFrame.height))
            shell.setNeedsLayout()
            shell.layoutIfNeeded()
            await displayFrame()
            try await waitForWeb(
                web,
                "innerWidth <= 400 && document.querySelector('nav[aria-label=\"应用中心导航\"]:not(dialog *)') === null"
            )
            let narrowOverflow =
                try await web.evaluateJavaScript(
                    "(() => { const c = document.querySelector('[data-app-center-content=\"true\"]'); return c ? c.scrollWidth > c.clientWidth + 1 : true; })()"
                ) as? Bool
            XCTAssertEqual(narrowOverflow, false, "iPad narrow AppPage must not overflow")
            await saveSettledSnap("4c-03-app-detail-narrow")
        }

        // Narrow Drawer return from AppPage -> Explore list restores scrollTop > 120 and exact app-20 focus.
        _ = try await shell.evaluateJavaScript(
            "document.querySelector('[role=toolbar][aria-label=\"应用中心工具栏\"] button[aria-label=\"应用中心导航\"]')?.click()"
        )
        try await waitForWeb(web, "document.querySelector('dialog[open]') !== null")
        await saveSettledSnap("4c-04-drawer-open", settleMs: 320)
        _ = try await web.evaluateJavaScript(
            """
            Array.from(document.querySelectorAll('dialog[open] nav[aria-label="应用中心导航"] button'))
                .find(b => b.textContent.trim().startsWith('探索'))?.click()
            """)
        try await waitForWeb(
            web,
            """
            (() => {
                const row = document.querySelector('[data-discover-app="app-20"]');
                const scroller = row?.closest('.astryx-layout-content') ?? document.scrollingElement;
                return document.querySelector('dialog[open]') === null
                    && document.querySelector('[data-app-detail]') === null
                    && (scroller?.scrollTop ?? 0) > 120
                    && document.activeElement?.closest('[data-discover-app]')?.dataset.discoverApp === 'app-20';
            })()
            """
        )

        if isPad {
            shell.frame = fullShellFrame
            shell.setNeedsLayout()
            shell.layoutIfNeeded()
            await displayFrame()
            try await waitForWeb(web, "innerWidth >= 720")
        }

        // 3. Installed page -> grouped list with 32px builtin artwork icons & zero overflow.
        try await navigateAppCenter("已安装")
        try await waitForWeb(
            web,
            "document.querySelector('[data-app-center-section=\"installed\"] [data-macos-group=\"true\"]') !== null && document.querySelector('[data-installed-app=\"agent\"] [data-app-icon-tile=\"artwork\"]') !== null"
        )
        await saveSettledSnap("4c-05-installed")

        // 4. Services -> Service Detail -> dirty badge + soft keyboard shrink -> Save button reachable + leave guard.
        try await navigateAppCenter("服务管理")
        try await waitForWeb(web, "document.querySelectorAll('article[data-service-id]').length === 24")
        _ = try await web.evaluateJavaScript(
            "document.querySelector('article[data-service-id=\"svc-01\"] button[data-service-inspect]')?.click()"
        )
        try await waitForWeb(
            web,
            "document.querySelector('[data-service-detail=\"svc-01\"]') !== null && document.activeElement?.textContent?.trim() === '返回服务管理'"
        )
        _ = try await web.evaluateJavaScript(
            """
            (() => {
                const label = Array.from(document.querySelectorAll('label')).find(l => l.textContent.includes('实例数'));
                const input = label?.htmlFor ? document.getElementById(label.htmlFor) : document.querySelector('[data-service-detail="svc-01"] input');
                if (!input) return false;
                Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set.call(input, '5');
                input.dispatchEvent(new Event('input', { bubbles: true }));
                return true;
            })()
            """
        )
        try await waitForWeb(
            web,
            "document.querySelector('[data-service-dirty-badge=\"true\"]')?.textContent?.trim() === '未保存修改'"
        )
        await saveSettledSnap("4c-06-service-detail-dirty")

        // Simulate soft keyboard shrink -> verify Save button stays unobstructed & >= 44pt touch band.
        let kbInset: CGFloat = isPad ? 360 : 336
        let currentWebFrame = web.frame
        let shrunkSize = CGSize(
            width: currentWebFrame.width, height: max(280, currentWebFrame.height - kbInset))
        web.frame = CGRect(origin: currentWebFrame.origin, size: shrunkSize)
        web.setNeedsLayout()
        web.layoutIfNeeded()
        await displayFrame()
        await displayFrame()
        try await waitForStableViewport(web, size: shrunkSize)

        let saveReachable =
            try await web.evaluateJavaScript(
                """
                (() => {
                    const saveBtn = Array.from(document.querySelectorAll('[data-service-settings-actions] button'))
                        .find(b => b.textContent.trim() === '保存并重启');
                    if (!saveBtn) return { ok: false, reason: 'missing' };
                    saveBtn.scrollIntoView({ block: 'center', behavior: 'instant' });
                    const r = saveBtn.getBoundingClientRect();
                    const hit = document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2);
                    const content = document.querySelector('[data-app-center-content="true"]');
                    return {
                        ok: !saveBtn.disabled && r.top >= 0 && r.bottom <= innerHeight + 1 && !!hit && (hit === saveBtn || saveBtn.contains(hit)),
                        overflow: content ? content.scrollWidth > content.clientWidth + 1 : true,
                    };
                })()
                """) as? [String: Any]
        XCTAssertEqual(
            saveReachable?["ok"] as? Bool, true,
            "Service Save button must remain reachable under soft keyboard")
        XCTAssertEqual(saveReachable?["overflow"] as? Bool, false)
        let saveBand = try await waitForTouchBand(
            web,
            "Array.from(document.querySelectorAll('[data-service-settings-actions] button')).find(b => b.textContent.trim() === '保存并重启')"
        )
        XCTAssertGreaterThanOrEqual(saveBand.height, 44, "Touch Save button hit band: \(saveBand.detail)")
        await saveSettledSnap("4c-07-service-keyboard-save")

        // Restore frame and verify leave guard -> discard -> exact svc-01 focus restoration.
        web.frame = currentWebFrame
        web.setNeedsLayout()
        web.layoutIfNeeded()
        await displayFrame()
        try await waitForStableViewport(web, size: currentWebFrame.size)
        _ = try await web.evaluateJavaScript(
            "Array.from(document.querySelectorAll('button')).find(b => b.textContent.trim() === '返回服务管理')?.click()"
        )
        try await waitForWeb(
            web,
            "document.querySelector('[role=alertdialog]')?.innerText.includes('放弃未保存的参数修改？') === true"
        )
        _ = try await web.evaluateJavaScript(
            "Array.from(document.querySelectorAll('[role=alertdialog] button')).find(b => b.textContent.trim() === '放弃修改')?.click()"
        )
        try await waitForWeb(
            web,
            "document.querySelector('[data-service-detail]') === null && document.activeElement?.closest('[data-service-id]')?.dataset.serviceId === 'svc-01'"
        )
    }

    func testStage4DAgentMobileAcceptanceScenarios() async throws {
        let core = HostServices.core
        let gateway = try XCTUnwrap(ProcessInfo.processInfo.environment["SKYNET_TEST_GATEWAY"])
        let snapDir = ProcessInfo.processInfo.environment["SKYNET_MOBILE_SNAP_DIR"]
        let deviceTag = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        let hostWindow = try XCTUnwrap(activeHostWindow())
        let shell = try await view("workspace-shell") as! WKWebView
        let isPad = UIDevice.current.userInterfaceIdiom == .pad

        func saveSettledSnap(_ name: String, settleMs: UInt64 = 150) async {
            guard let snapDir, !snapDir.isEmpty else { return }
            await displayFrame()
            await displayFrame()
            if settleMs > 0 {
                try? await Task.sleep(nanoseconds: settleMs * 1_000_000)
                await displayFrame()
            }
            try? FileManager.default.createDirectory(atPath: snapDir, withIntermediateDirectories: true)
            let renderer = UIGraphicsImageRenderer(bounds: hostWindow.bounds)
            let image = renderer.image { _ in
                hostWindow.drawHierarchy(in: hostWindow.bounds, afterScreenUpdates: true)
            }
            if let data = image.pngData() {
                try? data.write(to: URL(fileURLWithPath: "\(snapDir)/\(deviceTag)-\(name).png"))
            }
        }

        defer {
            if let scene = hostWindow.windowScene {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { _ in }
            }
            core.workspace("home")
        }

        _ = try? await workspace(core, "logout")
        _ = try await workspace(
            core, "login",
            ["url": gateway, "username": "agent-mobile-4d", "password": "native-fixture-password"])
        try await waitForWeb(shell, "document.querySelector('[data-drop-area=desktop]') !== null")

        _ = try await workspace(core, "open", ["appId": "agent"])
        let agentScene = try await view("app-scene-agent")
        var agentWeb: WKWebView?
        try await eventually("Agent WebView did not mount") {
            agentWeb = self.descendant(agentScene) { $0 as? WKWebView }
            return !agentScene.isHidden && agentWeb != nil
        }
        let web = try XCTUnwrap(agentWeb)
        try await waitForWeb(
            web,
            "document.querySelector('[data-agent-landing]') !== null && document.querySelector('#agent-message [contenteditable]') !== null"
        )
        await saveSettledSnap("4d-01-welcome")

        // 1. Select project via ProjectPicker if needed, verify Chinese IME & touch Enter multiline newline + focus retention!
        let hasProject =
            (try? await web.evaluateJavaScript(
                "document.querySelector('.composer-drawer[data-project-selected=\"true\"]') !== null"))
            as? Bool == true
        if !hasProject {
            _ = try await web.evaluateJavaScript(
                "document.querySelector('.composer-drawer button')?.click()")
            try await waitForWeb(
                web,
                "Array.from(document.querySelectorAll('[role=menuitem], dialog[open] button')).some(item => item.textContent.includes('原生验收项目') && item.getClientRects().length > 0)"
            )
            _ = try await web.evaluateJavaScript(
                "Array.from(document.querySelectorAll('[role=menuitem], dialog[open] button')).find(item => item.textContent.includes('原生验收项目') && item.getClientRects().length > 0)?.click()"
            )
            try await waitForWeb(
                web,
                "document.querySelector('.composer-drawer[data-project-selected=\"true\"]') !== null && document.querySelector('dialog[open]') === null"
            )
        }

        // Verify coarse-pointer Enter does NOT prematurely send (inserts newline), and Chinese IME composition Enter does NOT send.
        let imeAndTouchCheck =
            try await web.evaluateJavaScript(
                """
                (() => {
                    const input = document.querySelector('#agent-message [contenteditable]');
                    input.focus();
                    input.dispatchEvent(new CompositionEvent('compositionstart', { bubbles: true, data: '' }));
                    input.textContent = '第一行中文输入';
                    input.dispatchEvent(new Event('input', { bubbles: true }));
                    input.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', isComposing: true, bubbles: true, cancelable: true }));
                    input.dispatchEvent(new CompositionEvent('compositionend', { bubbles: true, data: '第一行中文输入' }));
                    input.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', isComposing: false, bubbles: true, cancelable: true }));
                    // On touch (pointer: coarse), Enter must keep draft unsent for multiline editing!
                    return {
                        coarse: matchMedia('(pointer: coarse)').matches,
                        focused: document.activeElement === input,
                        draft: input.textContent,
                        stillOnLanding: document.querySelector('[data-agent-landing]') !== null,
                    };
                })()
                """) as? [String: Any]
        XCTAssertEqual(imeAndTouchCheck?["coarse"] as? Bool, true)
        XCTAssertEqual(imeAndTouchCheck?["focused"] as? Bool, true)
        XCTAssertEqual(imeAndTouchCheck?["draft"] as? String, "第一行中文输入")
        XCTAssertEqual(imeAndTouchCheck?["stillOnLanding"] as? Bool, true)

        // Append multiline draft & send via Send button to enter active conversation!
        _ = try await web.evaluateJavaScript(
            """
            (() => {
                const input = document.querySelector('#agent-message [contenteditable]');
                input.textContent = '第一行中文输入\\n第二行多行验收';
                input.dispatchEvent(new Event('input', { bubbles: true }));
            })()
            """
        )
        try await waitForWeb(
            web, "!document.querySelector('button[aria-label=\"发送\"]')?.disabled")
        _ = try await web.evaluateJavaScript(
            "document.querySelector('button[aria-label=\"发送\"]')?.click()")
        try await waitForWeb(
            web,
            "document.querySelectorAll('[data-history-message]').length >= 1 && document.querySelector('[data-agent-project-bar=\"true\"]') !== null"
        )
        await saveSettledSnap("4d-02-conversation")

        // 2. Touch model menu, safe area & portrait <-> landscape switch with zero overflow!
        let portraitCheck =
            try await web.evaluateJavaScript(
                """
                (() => {
                    const composer = document.querySelector('.agent-composer');
                    const r = composer?.getBoundingClientRect();
                    const ph = document.querySelector('#agent-message > [aria-hidden="true"]');
                    const opts = document.querySelector('.composer-options');
                    const phR = ph?.getBoundingClientRect();
                    const optsR = opts?.getBoundingClientRect();
                    const bar = document.querySelector('[data-agent-project-bar="true"]');
                    const barR = bar?.getBoundingClientRect();
                    const filesBtn = document.querySelector('[data-agent-project-files-full="true"]');
                    const filesR = filesBtn?.getBoundingClientRect();
                    return {
                        overflow: document.documentElement.scrollWidth > innerWidth + 1,
                        composerVisible: Boolean(r && r.bottom <= innerHeight + 2 && r.height > 30),
                        projectBar: Boolean(bar),
                        filesBtnInside: Boolean(filesR && barR && filesR.right <= barR.right + 1 && filesBtn.scrollWidth <= filesBtn.clientWidth + 1),
                        placeholderNoOverlap: !phR || !optsR || phR.bottom <= optsR.top + 1,
                    };
                })()
                """) as? [String: Any]
        XCTAssertEqual(portraitCheck?["overflow"] as? Bool, false)
        XCTAssertEqual(portraitCheck?["composerVisible"] as? Bool, true)
        XCTAssertEqual(portraitCheck?["projectBar"] as? Bool, true)
        XCTAssertEqual(portraitCheck?["filesBtnInside"] as? Bool, true)
        XCTAssertEqual(
            portraitCheck?["placeholderNoOverlap"] as? Bool, true,
            "Composer placeholder must stay single-line and never collide with footerActions on narrow iOS screens"
        )

        // Open touch model popover (adaptive sheet/popover) -> verify clean open/close without overflow
        _ = try await web.evaluateJavaScript(
            "document.querySelector('button[aria-label=\"选择模型\"]')?.click()")
        try await waitForWeb(
            web,
            "document.querySelector('dialog[open]') !== null || document.querySelector('[data-agent-model-popover]') !== null"
        )
        let menuOverflow =
            try await web.evaluateJavaScript(
                "document.documentElement.scrollWidth > innerWidth + 1") as? Bool
        XCTAssertEqual(menuOverflow, false, "Touch model menu must not horizontally overflow")
        _ = try await web.evaluateJavaScript(
            "document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true })); document.querySelector('dialog[open] button[aria-label*=\"关闭\"]')?.click(); document.querySelector('#agent-message [contenteditable]')?.click()"
        )
        try await waitForWeb(web, "document.querySelector('dialog[open]') === null")

        // Type draft before rotation & auxiliary panel round-trips to verify draft + focus retention!
        _ = try await web.evaluateJavaScript(
            """
            (() => {
                const input = document.querySelector('#agent-message [contenteditable]');
                input.focus();
                input.textContent = '往返保留草稿';
                input.dispatchEvent(new Event('input', { bubbles: true }));
            })()
            """)

        if !isPad, let scene = hostWindow.windowScene {
            let portraitWidth = Int(round(min(hostWindow.bounds.width, hostWindow.bounds.height)))
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight)) { _ in }
            try await eventually("Did not rotate to landscape") {
                hostWindow.bounds.width > hostWindow.bounds.height
            }
            var stableLandscapeFrames = 0
            var lastLandscapeBounds = CGSize.zero
            try await waitUntil(
                timeout: TestTimeouts.standard,
                pollInterval: .milliseconds(30),
                description: "Agent WebKit did not settle in landscape",
                diagnostics: {
                    let webDiag =
                        (try? await web.evaluateJavaScript(
                            "`inner=${innerWidth}x${innerHeight} vv=${Math.round(visualViewport?.width ?? 0)}x${Math.round(visualViewport?.height ?? 0)} projectBar=${document.querySelector('[data-agent-project-bar=\"true\"]') !== null}`"
                        )) as? String ?? "unknown"
                    return
                        "host=\(Int(round(hostWindow.bounds.width)))x\(Int(round(hostWindow.bounds.height))) web=\(Int(round(web.bounds.width)))x\(Int(round(web.bounds.height))) \(webDiag)"
                },
                condition: {
                    let bounds = web.bounds.size
                    let targetWidth = Int(round(bounds.width))
                    let targetHeight = Int(round(bounds.height))
                    let boundsReady =
                        targetWidth > portraitWidth
                        && targetWidth > targetHeight
                        && targetHeight > 0
                        && abs(bounds.width - lastLandscapeBounds.width) < 1
                        && abs(bounds.height - lastLandscapeBounds.height) < 1
                    var ready = false
                    if boundsReady {
                        ready =
                            (try? await web.evaluateJavaScript(
                                """
                                Math.abs(innerWidth - \(targetWidth)) <= 1
                                    && Math.abs(innerHeight - \(targetHeight)) <= 1
                                    && (innerHeight > 240 || document.querySelector('[data-agent-project-bar="true"]') === null)
                                """
                            )) as? Bool == true
                    }
                    lastLandscapeBounds = bounds
                    if ready {
                        stableLandscapeFrames += 1
                        if stableLandscapeFrames >= 3 { return true }
                    } else {
                        stableLandscapeFrames = 0
                    }
                    await self.displayFrame()
                    return false
                }
            )
            let landCheck =
                try await web.evaluateJavaScript(
                    """
                    (() => {
                        const r = document.querySelector('.agent-composer')?.getBoundingClientRect();
                        const chat = document.querySelector('.agent-chat')?.getBoundingClientRect();
                        const bar = document.querySelector('[data-agent-project-bar="true"]')?.getBoundingClientRect();
                        const vv = window.visualViewport;
                        return {
                            overflow: document.documentElement.scrollWidth > innerWidth + 1,
                            composerVisible: Boolean(r && r.bottom <= innerHeight + 2),
                            draft: document.querySelector('#agent-message [contenteditable]')?.textContent ?? '',
                            detail: `inner=${innerWidth}x${innerHeight} scrollW=${document.documentElement.scrollWidth} vv=${Math.round(vv?.width ?? 0)}x${Math.round(vv?.height ?? 0)} chat=${Math.round(chat?.top ?? -1)}..${Math.round(chat?.bottom ?? -1)} bar=${Math.round(bar?.height ?? 0)} composer=${Math.round(r?.top ?? -1)}..${Math.round(r?.bottom ?? -1)} h=${Math.round(r?.height ?? 0)} focused=${document.activeElement?.matches('#agent-message [contenteditable]') === true}`,
                        };
                    })()
                    """) as? [String: Any]
            let landDetail = landCheck?["detail"] as? String ?? ""
            XCTAssertEqual(
                landCheck?["overflow"] as? Bool, false,
                "Landscape Agent must not horizontally overflow: \(landDetail)")
            XCTAssertEqual(
                landCheck?["composerVisible"] as? Bool, true,
                "Landscape Agent composer must fit within viewport above keyboard: \(landDetail)")
            XCTAssertEqual(
                landCheck?["draft"] as? String, "往返保留草稿",
                "Landscape rotation must retain composer draft: \(landDetail)")
            await saveSettledSnap("4d-03-landscape")
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { _ in }
            try await eventually("Did not rotate back to portrait") {
                hostWindow.bounds.height > hostWindow.bounds.width
            }
            await displayFrame()
            // `input.focus()` above may keep the iOS software keyboard open in portrait,
            // shrinking `WKWebView`'s `innerHeight` below `innerWidth` via `keyboardLayoutGuide`.
            try await waitForWeb(web, "innerWidth > 0 && innerWidth <= \(portraitWidth) + 2")
        }

        // 3. Narrow Drawer -> open AgentSettings -> verify two-row header, initial focus on 返回对话 & aligned data-macos-group!
        let hasWideNav =
            (try? await web.evaluateJavaScript(
                "document.querySelector('nav[aria-label=\"会话列表\"]:not(dialog *)') !== null"))
            as? Bool == true
        if !hasWideNav {
            _ = try await shell.evaluateJavaScript(
                "document.querySelector('[role=toolbar][aria-label=\"Agent工具栏\"] button[aria-label=\"会话列表\"]')?.click()"
            )
            try await waitForWeb(web, "document.querySelector('dialog[open]') !== null")
            await saveSettledSnap("4d-04-drawer", settleMs: 260)
            _ = try await web.evaluateJavaScript(
                "document.querySelector('dialog[open] button[aria-label=\"Agent 设置\"]')?.click()")
        } else {
            _ = try await web.evaluateJavaScript(
                "document.querySelector('button[aria-label=\"Agent 设置\"]')?.click()")
        }
        try await waitForWeb(
            web,
            "document.querySelector('dialog[open]') === null && document.querySelector('[data-agent-settings=\"true\"]') !== null && document.activeElement?.textContent?.trim() === '返回对话'"
        )
        let settingsMobile =
            try await web.evaluateJavaScript(
                """
                (() => {
                    const groups = Array.from(document.querySelectorAll('[data-agent-settings] [data-macos-group="true"]'));
                    const lefts = groups.map(g => g.getBoundingClientRect().left);
                    const rights = groups.map(g => g.getBoundingClientRect().right);
                    return {
                        groupCount: groups.length,
                        leftSpread: lefts.length ? Math.max(...lefts) - Math.min(...lefts) : 999,
                        rightSpread: rights.length ? Math.max(...rights) - Math.min(...rights) : 999,
                        overflow: document.documentElement.scrollWidth > innerWidth + 1,
                    };
                })()
                """) as? [String: Any]
        XCTAssertGreaterThanOrEqual(settingsMobile?["groupCount"] as? Int ?? 0, 1)
        XCTAssertLessThanOrEqual(settingsMobile?["leftSpread"] as? Double ?? 999, 1.5)
        XCTAssertLessThanOrEqual(settingsMobile?["rightSpread"] as? Double ?? 999, 1.5)
        XCTAssertEqual(settingsMobile?["overflow"] as? Bool, false)
        await saveSettledSnap("4d-05-agent-settings")

        // Close AgentSettings -> returns to conversation cleanly with draft preserved!
        _ = try await web.evaluateJavaScript(
            "Array.from(document.querySelectorAll('button')).find(b => b.textContent.trim() === '返回对话')?.click()"
        )
        try await waitForWeb(web, "document.querySelector('[data-agent-settings=\"true\"]') === null")
        let afterSettingsDraft =
            try await web.evaluateJavaScript(
                "document.querySelector('#agent-message [contenteditable]')?.textContent") as? String
        XCTAssertEqual(afterSettingsDraft, "往返保留草稿", "Draft must survive AgentSettings round-trip")

        // 4. Open ProjectFiles -> verify container-width columns, zero clipping & zero overflow on iPhone/iPad!
        _ = try await web.evaluateJavaScript(
            "document.querySelector('[data-agent-project-files-full=\"true\"], [data-agent-project-files-compact=\"true\"]')?.click()"
        )
        try await waitForWeb(web, "document.querySelector('[data-project-files-drawer=\"true\"]') !== null")
        let filesMobile =
            try await web.evaluateJavaScript(
                """
                (() => {
                    const drawer = document.querySelector('[data-project-files-drawer="true"]');
                    const dr = drawer?.getBoundingClientRect();
                    const hasGroup = document.querySelector('[data-agent-files-group="true"]') !== null;
                    const hasMtime = Array.from(document.querySelectorAll('th')).some(th => th.textContent.includes('修改时间'));
                    const thOps = Array.from(drawer?.querySelectorAll('th') || []).find(th => th.textContent.trim() === '操作');
                    const opsInside = !thOps || (dr && thOps.getBoundingClientRect().right <= dr.right + 1);
                    return {
                        hasGroup,
                        hasMtime,
                        drawerW: Math.round(dr?.width ?? 0),
                        opsInside,
                        overflow: document.documentElement.scrollWidth > innerWidth + 1,
                    };
                })()
                """) as? [String: Any]
        XCTAssertEqual(filesMobile?["hasGroup"] as? Bool, true)
        if (filesMobile?["drawerW"] as? Int ?? 999) < 500 {
            XCTAssertEqual(
                filesMobile?["hasMtime"] as? Bool, false,
                "Narrow ProjectFiles container (<500pt) must hide mtime column")
        }
        XCTAssertEqual(filesMobile?["opsInside"] as? Bool, true)
        XCTAssertEqual(filesMobile?["overflow"] as? Bool, false)
        await saveSettledSnap("4d-06-project-files")

        // Close ProjectFiles (wide panel uses "收起项目文件", narrow page uses "返回对话") -> draft stays intact!
        _ = try await web.evaluateJavaScript(
            """
            (() => {
                const closePanel = document.querySelector('button[aria-label="收起项目文件"]');
                if (closePanel) { closePanel.click(); return; }
                Array.from(document.querySelectorAll('button')).find(b => b.textContent.trim() === '返回对话')?.click();
            })()
            """
        )
        try await waitForWeb(web, "document.querySelector('[data-project-files-drawer=\"true\"]') === null")
        let afterFilesDraft =
            try await web.evaluateJavaScript(
                "document.querySelector('#agent-message [contenteditable]')?.textContent") as? String
        XCTAssertEqual(afterFilesDraft, "往返保留草稿", "Draft must survive ProjectFiles round-trip")

        // 5. iPad Split-Screen (Agent + Settings side-by-side): verify pane width adaptation, draft retention, ProjectFiles in split & zero overflow!
        if isPad {
            _ = try await workspace(core, "split", ["appId": "agent", "edge": "left"])
            _ = try await workspace(core, "open", ["appId": "settings"])
            let settingsScene = try await view("app-scene-settings")
            var splitSettingsWeb: WKWebView?
            try await eventually("iPad split view did not display both Agent and Settings") {
                splitSettingsWeb = self.descendant(settingsScene) { $0 as? WKWebView }
                return !agentScene.isHidden && !settingsScene.isHidden && splitSettingsWeb != nil
            }
            if let sWeb = splitSettingsWeb {
                try await waitForWeb(sWeb, "document.body.innerText.includes('外观与显示')")
            }
            try await waitForWeb(
                web,
                "innerWidth < 700 && document.querySelector('[data-agent-project-bar=\"true\"]') !== null"
            )
            let splitAgent =
                try await web.evaluateJavaScript(
                    """
                    (() => {
                        const bar = document.querySelector('[data-agent-project-bar="true"]')?.getBoundingClientRect();
                        const full = document.querySelector('[data-agent-project-files-full="true"]');
                        const compact = document.querySelector('[data-agent-project-files-compact="true"]');
                        const active = full && getComputedStyle(full).display !== 'none' ? full : compact;
                        const btnR = active?.getBoundingClientRect();
                        return {
                            paneW: innerWidth,
                            overflow: document.documentElement.scrollWidth > innerWidth + 1,
                            btnInside: Boolean(bar && btnR && btnR.right <= bar.right + 1),
                            draft: document.querySelector('#agent-message [contenteditable]')?.textContent ?? '',
                        };
                    })()
                    """) as? [String: Any]
            XCTAssertEqual(splitAgent?["overflow"] as? Bool, false)
            XCTAssertEqual(splitAgent?["btnInside"] as? Bool, true)
            XCTAssertEqual(splitAgent?["draft"] as? String, "往返保留草稿")
            await saveSettledSnap("4d-07-ipad-split-chat")

            // Open ProjectFiles inside iPad split pane -> container width drives columns cleanly without clipping!
            _ = try await web.evaluateJavaScript(
                "document.querySelector('[data-agent-project-files-full=\"true\"], [data-agent-project-files-compact=\"true\"]')?.click()"
            )
            try await waitForWeb(
                web, "document.querySelector('[data-project-files-drawer=\"true\"]') !== null")
            let splitFiles =
                try await web.evaluateJavaScript(
                    """
                    (() => {
                        const drawer = document.querySelector('[data-project-files-drawer="true"]');
                        const dr = drawer?.getBoundingClientRect();
                        const thOps = Array.from(drawer?.querySelectorAll('th') || []).find(th => th.textContent.trim() === '操作');
                        return {
                            drawerW: Math.round(dr?.width ?? 0),
                            opsInside: !thOps || (dr && thOps.getBoundingClientRect().right <= dr.right + 1),
                            overflow: document.documentElement.scrollWidth > innerWidth + 1,
                        };
                    })()
                    """) as? [String: Any]
            XCTAssertEqual(splitFiles?["opsInside"] as? Bool, true)
            XCTAssertEqual(splitFiles?["overflow"] as? Bool, false)
            await saveSettledSnap("4d-08-ipad-split-files")
        }
    }

    private func ready(_ core: HostCore, _ lease: UUID) async throws {
        try await waitUntil(
            timeout: TestTimeouts.standard,
            description: "Built-in runtime did not become ready"
        ) {
            let value = try await self.request(core, lease, "snapshot")
            return (value["revision"] as? Int ?? 0) >= 2
        }
    }
}

@MainActor
private final class DisplayFrame: NSObject {
    private var link: CADisplayLink?
    private var completion: (() -> Void)?
    init(_ completion: @escaping () -> Void) { self.completion = completion }
    func start() {
        link = CADisplayLink(target: self, selector: #selector(tick))
        link?.add(to: .main, forMode: .common)
    }
    @objc private func tick() {
        link?.invalidate()
        link = nil
        completion?()
        completion = nil
    }
}

@MainActor
private final class ReadyHandler: NSObject, WKScriptMessageHandler {
    weak var web: WKWebView?
    var snapshot: [String: Any]?
    private(set) var readyCount = 0
    func userContentController(
        _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
    ) {
        guard let body = message.body as? [String: Any], let kind = body["kind"] as? String,
            let requestId = body["requestId"] as? String,
            kind == "view.ready" || kind == "view.toolbar" || (kind == "snapshot" && snapshot != nil),
            let data = try? JSONSerialization.data(
                withJSONObject: ["requestId": requestId, "value": kind == "snapshot" ? snapshot! : [:]]),
            let json = String(data: data, encoding: .utf8)
        else { return }
        if kind == "view.ready" { readyCount += 1 }
        web?.evaluateJavaScript("window.dispatchEvent(new CustomEvent('skynet:message',{detail:\(json)}))")
    }
}
