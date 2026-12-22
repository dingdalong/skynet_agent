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
        // Each login creates fresh physical sockets for both the shell and Agent.
        for attempt in 0..<2 {
            _ = try? await workspace(core, "logout")
            _ = try await workspace(
                core, "login",
                ["url": gateway, "username": username, "password": "native-fixture-password"])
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
