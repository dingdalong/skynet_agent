import AppKit
import CryptoKit
import WebKit
import XCTest

@testable import SkynetHostCore

/// Runs the packaged Astryx UI in the real WebKit engine. Pointer/keyboard
/// acceptance is separate; this catches scheme, CSP and bridge failures.
@MainActor
final class WebViewTests: XCTestCase {
    private func waitForWeb(
        _ web: WKWebView,
        _ expr: String,
        timeout: TimeInterval = TestTimeouts.standard,
        description: String? = nil,
        diagnostics: (() async -> String)? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        try await waitUntil(
            timeout: timeout,
            description: description ?? expr,
            diagnostics: {
                if let diagnostics { return await diagnostics() }
                let text =
                    (try? await web.evaluateJavaScript(
                        "JSON.stringify({text:document.body?.innerText?.slice(0,400),readyState:document.readyState})"
                    )) as? String ?? ""
                return text
            },
            file: file,
            line: line,
            condition: {
                (try? await web.evaluateJavaScript(expr)) as? Bool == true
            }
        )
    }

    private func login(_ core: HostCore, url: String, username: String) async throws -> [String: Any] {
        try await withCheckedThrowingContinuation { continuation in
            core.workspace(
                "login",
                input: ["url": url, "username": username, "password": "native-fixture-password"]
            ) {
                continuation.resume(with: $0)
            }
        }
    }
    private static var appKitLaunched = false

    private func hostInVisibleWindow(_ web: WKWebView) -> NSWindow {
        let app = NSApplication.shared
        if !Self.appKitLaunched {
            Self.appKitLaunched = true
            app.setActivationPolicy(.accessory)
            app.finishLaunching()
        }
        let rect = NSRect(x: 40, y: 40, width: web.frame.width, height: web.frame.height)
        let window = NSWindow(
            contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.level = .floating
        window.contentView = web
        window.orderFrontRegardless()
        let deadline = Date().addingTimeInterval(0.15)
        while Date() < deadline {
            if let event = app.nextEvent(
                matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default,
                dequeue: true)
            {
                app.sendEvent(event)
            }
        }
        return window
    }

    func testWorkspaceAppIconGeometry() async throws {
        _ = NSApplication.shared
        let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let workspace = tests.appendingPathComponent("../../../../dist/workspace").standardizedFileURL
        for width in [390, 1024] {
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            config.setURLSchemeHandler(AppAssets(bundledWorkspace: workspace), forURLScheme: "skynet-host")
            config.userContentController.addUserScript(
                WKUserScript(
                    source: """
                        const apps = [{id:'agent', name:'Agent', source:'builtin'}, {id:'settings', name:'设置', source:'builtin'}];
                        const extras = \(width) > 600 ? [{id:'notes', name:'笔记', source:'catalog'}] : [];
                        const snapshot = {
                            revision:1, user:{userId:'test', username:'测试', url:'http://localhost'}, apps:[...apps, ...extras], capabilities:{splitView:true},
                            preferences:{appearance:'light', wallpaper:'coast', reduceMotion:true},
                            workspace:{mode:'desktop', panes:[], recent:apps.map(app=>app.id), ratio:0.5,
                                layouts:{
                                    wide:{desktop:['settings'], dock:['agent', ...extras.map(app=>app.id)]},
                                    narrow:{desktop:['agent'], dock:['settings']}
                                }}
                        };
                        window.webkit = {messageHandlers:{workspace:{postMessage:async ({kind}) =>
                            kind === 'initial' ? snapshot : null}}};
                        """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
            let web = WKWebView(frame: CGRect(x: 0, y: 0, width: width, height: 780), configuration: config)
            let window = hostInVisibleWindow(web)
            defer {
                window.orderOut(nil)
                web.stopLoading()
            }
            web.load(URLRequest(url: URL(string: "skynet-host://workspace/index.html")!))
            for (area, size) in [("desktop", 60.0), ("dock", 60.0), ("overview", 24.0)] {
                let selector: String
                if area == "overview" {
                    _ = try await web.evaluateJavaScript(
                        """
                        window.dispatchEvent(new CustomEvent('workspace:snapshot', {detail:{
                            ...snapshot, revision:2, workspace:{...snapshot.workspace, mode:'overview'}
                        }}))
                        """)
                    selector = "[data-overview-card] [data-overview-header] [data-app-artwork]"
                } else {
                    selector = "[data-drop-area='\(area)'] [data-launcher-button] [data-app-artwork]"
                }
                let condition = """
                    (() => {
                        const tiles = Array.from(document.querySelectorAll("\(selector)"));
                        if (!tiles.length) return false;
                        return tiles.every(tile => {
                            if (tile.dataset.appArtwork === 'tile') {
                                const img = tile.querySelector('img');
                                return Boolean(img && img.complete && img.naturalWidth > 0);
                            }
                            return Boolean(tile.querySelector('svg'));
                        });
                    })()
                    """
                try await waitForWeb(
                    web, condition, description: "Workspace icons loaded for \(area) at \(width)")
                let result = try await web.callAsyncJavaScript(
                    """
                    return Array.from(document.querySelectorAll(selector), tileEl => {
                        const tile = tileEl.getBoundingClientRect();
                        const isTile = tileEl.dataset.appArtwork === 'tile';
                        const content = (isTile ? tileEl.querySelector('img') : tileEl.querySelector('svg')).getBoundingClientRect();
                        const buttonEl = tileEl.closest('button');
                        const button = buttonEl ? buttonEl.getBoundingClientRect() : tile;
                        return [isTile ? 1 : 0, tile.width, tile.height, content.width, content.height,
                            content.x - tile.x + (content.width - tile.width) / 2,
                            content.y - tile.y + (content.height - tile.height) / 2,
                            tile.x - button.x, tile.y - button.y, button.width, button.height];
                    });
                    """, arguments: ["selector": selector], in: nil, contentWorld: .page)
                let measurements = try XCTUnwrap(result as? [[Double]])
                let expectedCount = area == "overview" || (area == "dock" && width > 600) ? 2 : 1
                XCTAssertEqual(measurements.count, expectedCount, "\(area) at \(width)")
                for actual in measurements {
                    let isTile = actual[0] > 0.5
                    let innerSize = isTile ? size : size * 0.56
                    var expected = [size, size, innerSize, innerSize, 0, 0]
                    if area != "overview" { expected += [0, 0, size, size] }
                    for (value, target) in zip(actual.dropFirst(), expected) {
                        XCTAssertEqual(value, target, accuracy: 0.25, "\(area) at \(width): \(actual)")
                    }
                }
                if area == "overview" {
                    let previewDataUrl =
                        "data:image/svg+xml;base64,"
                        + Data(
                            "<svg xmlns='http://www.w3.org/2000/svg' width='320' height='200'><rect width='320' height='200' fill='#2b6cb0'/></svg>"
                                .utf8
                        ).base64EncodedString()
                    _ = try await web.evaluateJavaScript(
                        """
                        window.dispatchEvent(new CustomEvent('workspace:previews', {detail:{
                            agent:'\(previewDataUrl)', settings:'\(previewDataUrl)'
                        }}))
                        """)
                    try await waitForWeb(
                        web,
                        "document.querySelectorAll('[data-overview-preview] img').length === 2",
                        description: "Overview preview images loaded at \(width)"
                    )
                    let rawPreviewBoxes =
                        try await web.evaluateJavaScript(
                            """
                            Array.from(document.querySelectorAll('[data-overview-preview]'), box => {
                                const r = box.getBoundingClientRect();
                                const img = box.querySelector('img')?.getBoundingClientRect();
                                return [r.width, r.height, img ? img.width : 0, img ? img.height : 0];
                            })
                            """) as? [[Double]]
                    let previewBoxes = try XCTUnwrap(rawPreviewBoxes)
                    XCTAssertEqual(previewBoxes.count, 2, "Overview preview cards at \(width)")
                    let expectedRatio = width < 600 ? (9.0 / 14.0) : (16.0 / 10.0)
                    for box in previewBoxes {
                        XCTAssertGreaterThan(box[0], 240, "Overview preview width at \(width): \(box)")
                        XCTAssertGreaterThan(box[1], 240, "Overview preview height at \(width): \(box)")
                        XCTAssertEqual(
                            box[0] / box[1], expectedRatio, accuracy: 0.05,
                            "Overview preview aspect ratio at \(width): \(box)")
                        XCTAssertEqual(
                            box[2], box[0], accuracy: 1.0, "Preview image fills width at \(width): \(box)")
                        XCTAssertEqual(
                            box[3], box[1], accuracy: 1.0, "Preview image fills height at \(width): \(box)")
                    }
                }
                if area == "dock" {
                    let tierInfo =
                        try await web.evaluateJavaScript(
                            """
                            (() => {
                                const dock = document.querySelector('[data-drop-area=dock]');
                                const desktopIds = Array.from(
                                    document.querySelectorAll('[data-drop-area=desktop] [data-launcher]'),
                                    el => el.dataset.launcher
                                );
                                const dockIds = Array.from(
                                    dock.querySelectorAll('[data-launcher]'),
                                    el => el.dataset.launcher
                                );
                                return {
                                    tier: dock.dataset.layoutTier,
                                    limit: Number(dock.dataset.dockLimit),
                                    desktopIds,
                                    dockIds,
                                };
                            })()
                            """) as? [String: Any]
                    let expectedTier = width < 720 ? "narrow" : "wide"
                    XCTAssertEqual(tierInfo?["tier"] as? String, expectedTier, "Tier at \(width)")
                    XCTAssertEqual(
                        tierInfo?["limit"] as? Int,
                        width < 720 ? Workspace.narrowDockLimit : Workspace.wideDockLimit,
                        "Dock limit at \(width)")
                    XCTAssertEqual(
                        tierInfo?["desktopIds"] as? [String], width < 720 ? ["agent"] : ["settings"],
                        "Desktop order for tier \(expectedTier)")
                    XCTAssertEqual(
                        tierInfo?["dockIds"] as? [String], width < 720 ? ["settings"] : ["agent", "notes"],
                        "Dock order for tier \(expectedTier)")
                    let iconInsets =
                        try await web.evaluateJavaScript(
                            """
                            (() => {
                                const dock = document.querySelector('[data-drop-area=dock]');
                                const bounds = dock.getBoundingClientRect();
                                const buttons = dock.querySelectorAll('[data-launcher-button]');
                                const first = buttons[0].getBoundingClientRect();
                                const last = buttons[buttons.length - 1].getBoundingClientRect();
                                return [first.top - bounds.top, bounds.bottom - last.bottom,
                                    first.left - bounds.left, bounds.right - last.right];
                            })()
                            """) as? [Double]
                    let insets = try XCTUnwrap(iconInsets)
                    for inset in insets.dropFirst() {
                        XCTAssertEqual(
                            inset, insets[0], accuracy: 0.1, "Dock icon insets at \(width): \(insets)")
                    }
                    let surface = "getComputedStyle(document.querySelector('[data-drop-area=dock]'))"
                    let light = try await web.evaluateJavaScript("\(surface).backgroundColor") as? String
                    let glassReady = """
                        (() => {
                            const dock = document.querySelector('[data-drop-area=dock]');
                            const canvas = dock?.querySelector('[data-dock-liquid-glass]');
                            return dock?.dataset.dockGlass === 'webgl'
                                && dock?.dataset.dockAppearance === 'light'
                                && canvas instanceof HTMLCanvasElement
                                && canvas.width > 0
                                && canvas.height > 0;
                        })()
                        """
                    for _ in 0..<100 {
                        if (try? await web.evaluateJavaScript(glassReady)) as? Bool == true { break }
                        try await Task.sleep(for: .milliseconds(50))
                    }
                    let isGlassReady = try await web.evaluateJavaScript(glassReady) as? Bool
                    XCTAssertEqual(
                        isGlassReady, true,
                        "Dock Liquid Glass WebGL surface renders in light mode at \(width)")
                    _ = try await web.evaluateJavaScript(
                        """
                        snapshot.preferences = {...snapshot.preferences, appearance:'dark'};
                        window.dispatchEvent(new CustomEvent('workspace:snapshot', {detail:{...snapshot}}))
                        """)
                    let lightColor = try XCTUnwrap(light)
                    let isDark = "document.documentElement.dataset.theme === 'dark'"
                    let changed = """
                        (() => {
                            const dock = document.querySelector('[data-drop-area=dock]');
                            const canvas = dock?.querySelector('[data-dock-liquid-glass]');
                            if (!dock || !(\(isDark))) return false;
                            return dock.dataset.dockGlass === 'webgl'
                                && dock.dataset.dockAppearance === 'dark'
                                && canvas instanceof HTMLCanvasElement
                                && canvas.width > 0
                                && canvas.height > 0
                                || getComputedStyle(dock).backgroundColor !== '\(lightColor)';
                        })()
                        """
                    try await waitForWeb(
                        web, changed, description: "Dock surface adapts to dark workspace appearance")
                    let adapted = try await web.evaluateJavaScript(changed) as? Bool
                    XCTAssertEqual(adapted, true, "Dock surface follows the workspace appearance")
                    if width >= 900 {
                        // 1. Reduced transparency hides glass layer and restores solid surface.
                        _ = try await web.evaluateJavaScript(
                            "document.documentElement.dataset.reduceTransparency = 'true'")
                        let reducedFallback = """
                            (() => {
                                const dock = document.querySelector('[data-drop-area=dock]');
                                const canvas = dock?.querySelector('[data-dock-liquid-glass]');
                                if (!dock || !canvas) return false;
                                const cs = getComputedStyle(dock);
                                const bf = cs.webkitBackdropFilter || cs.backdropFilter || 'none';
                                return !dock.dataset.dockGlass
                                    && getComputedStyle(canvas).display === 'none'
                                    && cs.backgroundColor !== 'rgba(0, 0, 0, 0)'
                                    && bf === 'none';
                            })()
                            """
                        for _ in 0..<40 {
                            if (try? await web.evaluateJavaScript(reducedFallback)) as? Bool == true { break }
                            try await Task.sleep(for: .milliseconds(50))
                        }
                        let reducedOk = try await web.evaluateJavaScript(reducedFallback) as? Bool
                        XCTAssertEqual(
                            reducedOk, true,
                            "Reduced transparency hides Dock Liquid Glass canvas and restores solid surface")
                        _ = try await web.evaluateJavaScript(
                            "delete document.documentElement.dataset.reduceTransparency")
                        let restoredWebGL = """
                            (() => {
                                const dock = document.querySelector('[data-drop-area=dock]');
                                const canvas = dock?.querySelector('[data-dock-liquid-glass]');
                                return dock?.dataset.dockGlass === 'webgl'
                                    && canvas && getComputedStyle(canvas).display === 'block';
                            })()
                            """
                        for _ in 0..<40 {
                            if (try? await web.evaluateJavaScript(restoredWebGL)) as? Bool == true { break }
                            try await Task.sleep(for: .milliseconds(50))
                        }
                        let restoredAfterReduce = try await web.evaluateJavaScript(restoredWebGL) as? Bool
                        XCTAssertEqual(
                            restoredAfterReduce, true,
                            "Dock Liquid Glass restores cleanly when reduced transparency turns off")

                        // 2. WebGL context loss falls back to frosted CSS and recovers on context restore.
                        let lostFallback =
                            try await web.evaluateJavaScript(
                                """
                                (() => {
                                    const dock = document.querySelector('[data-drop-area=dock]');
                                    const canvas = dock?.querySelector('[data-dock-liquid-glass]');
                                    if (!dock || !canvas) return false;
                                    const evt = new Event('webglcontextlost', { cancelable: true });
                                    canvas.dispatchEvent(evt);
                                    const cs = getComputedStyle(dock);
                                    return evt.defaultPrevented
                                        && !dock.dataset.dockGlass
                                        && getComputedStyle(canvas).display === 'none'
                                        && cs.backgroundColor !== 'rgba(0, 0, 0, 0)';
                                })()
                                """) as? Bool
                        XCTAssertEqual(
                            lostFallback, true,
                            "WebGL context loss clears glass marker and falls back to frosted CSS")
                        _ = try await web.evaluateJavaScript(
                            "document.querySelector('[data-dock-liquid-glass]')?.dispatchEvent(new Event('webglcontextrestored'))"
                        )
                        for _ in 0..<40 {
                            if (try? await web.evaluateJavaScript(restoredWebGL)) as? Bool == true { break }
                            try await Task.sleep(for: .milliseconds(50))
                        }
                        let recoveredAfterLost = try await web.evaluateJavaScript(restoredWebGL) as? Bool
                        XCTAssertEqual(
                            recoveredAfterLost, true,
                            "Dock Liquid Glass recovers cleanly on webglcontextrestored")

                        // 3. WebGL unavailable (getContext('webgl') === null) degrades cleanly to frosted CSS without errors.
                        let unavailableFallback =
                            try await web.evaluateJavaScript(
                                """
                                (() => {
                                    const orig = HTMLCanvasElement.prototype.getContext;
                                    HTMLCanvasElement.prototype.getContext = function(type, ...args) {
                                        if (type === 'webgl') return null;
                                        return orig.call(this, type, ...args);
                                    };
                                    // Force Launchers unmount/remount by switching workspace mode apps -> desktop
                                    window.dispatchEvent(new CustomEvent('workspace:snapshot', {detail:{
                                        ...snapshot,
                                        workspace:{...snapshot.workspace, mode:'apps', panes:['agent'], recent:['agent']}
                                    }}));
                                    window.__restoreGetContext = () => { HTMLCanvasElement.prototype.getContext = orig; };
                                    return true;
                                })()
                                """) as? Bool
                        XCTAssertEqual(unavailableFallback, true)
                        for _ in 0..<40 {
                            if (try? await web.evaluateJavaScript(
                                "document.querySelector('[data-drop-area=dock]') === null")) as? Bool == true
                            {
                                break
                            }
                            try await Task.sleep(for: .milliseconds(50))
                        }
                        _ = try await web.evaluateJavaScript(
                            """
                            window.dispatchEvent(new CustomEvent('workspace:snapshot', {detail:{
                                ...snapshot,
                                preferences: {...snapshot.preferences, appearance:'dark'},
                                workspace:{...snapshot.workspace, mode:'desktop', panes:[], recent:[]}
                            }}))
                            """)
                        let noWebGLOk = """
                            (() => {
                                const dock = document.querySelector('[data-drop-area=dock]');
                                const canvas = dock?.querySelector('[data-dock-liquid-glass]');
                                if (!dock || !canvas) return false;
                                const cs = getComputedStyle(dock);
                                return !dock.dataset.dockGlass
                                    && getComputedStyle(canvas).display === 'none'
                                    && cs.backgroundColor !== 'rgba(0, 0, 0, 0)';
                            })()
                            """
                        for _ in 0..<40 {
                            if (try? await web.evaluateJavaScript(noWebGLOk)) as? Bool == true { break }
                            try await Task.sleep(for: .milliseconds(50))
                        }
                        let degradedCleanly = try await web.evaluateJavaScript(noWebGLOk) as? Bool
                        _ = try await web.evaluateJavaScript("window.__restoreGetContext?.()")
                        XCTAssertEqual(
                            degradedCleanly, true,
                            "Dock falls back cleanly to frosted CSS when WebGL is unavailable")
                    }
                    let dockText =
                        try await web.evaluateJavaScript(
                            "document.querySelector('[data-drop-area=dock]')?.innerText.trim() ?? ''"
                        ) as? String
                    XCTAssertEqual(dockText, "", "Dock never renders visible app names at \(width)")
                    let aligned =
                        try await web.evaluateJavaScript(
                            """
                            Array.from(document.querySelectorAll('[data-launcher-button]')).every(button => {
                                const artwork = button.querySelector('[data-app-artwork]');
                                const tile = getComputedStyle(artwork);
                                const hasVisual = artwork.dataset.appArtwork === 'tile'
                                    ? Boolean(artwork.querySelector('img')?.naturalWidth)
                                    : Boolean(artwork.querySelector('svg'));
                                return tile.borderRadius === getComputedStyle(button).borderRadius && hasVisual;
                            })
                            """) as? Bool
                    XCTAssertEqual(
                        aligned, true, "The artwork tile and its hover surface share one contour")
                    if width < 600 {
                        let rawSingleSize =
                            try await web.evaluateJavaScript(
                                "(() => { const r = document.querySelector('[data-drop-area=dock]').getBoundingClientRect(); return [r.width, r.height]; })()"
                            ) as? [Double]
                        let singleSize = try XCTUnwrap(rawSingleSize)
                        _ = try await web.evaluateJavaScript(
                            """
                            window.dispatchEvent(new CustomEvent('workspace:snapshot', {detail:{
                                ...snapshot,
                                workspace:{...snapshot.workspace, layouts:{
                                    wide:{desktop:apps.map(app=>app.id), dock:[]},
                                    narrow:{desktop:apps.map(app=>app.id), dock:[]}
                                }}
                            }}))
                            """)
                        try await waitForWeb(
                            web,
                            "document.querySelectorAll('[data-drop-area=dock] [data-launcher-button]').length === 0",
                            description: "Empty dock cleared launcher buttons"
                        )
                        let rawEmptySize =
                            try await web.evaluateJavaScript(
                                "(() => { const r = document.querySelector('[data-drop-area=dock]').getBoundingClientRect(); return [r.width, r.height]; })()"
                            ) as? [Double]
                        let emptySize = try XCTUnwrap(rawEmptySize)
                        XCTAssertEqual(
                            emptySize[0], singleSize[0], accuracy: 0.1,
                            "Empty Dock keeps at least one app width")
                        XCTAssertEqual(
                            emptySize[1], singleSize[1], accuracy: 0.1,
                            "Empty Dock keeps single-app height")
                    }
                }
            }
        }
    }

    func testLauncherAndOverviewMotionInRealWebKit() async throws {
        _ = NSApplication.shared
        let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let workspace = tests.appendingPathComponent("../../../../dist/workspace").standardizedFileURL
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(AppAssets(bundledWorkspace: workspace), forURLScheme: "skynet-host")
        config.userContentController.addUserScript(
            WKUserScript(
                source: """
                    const apps = [
                        {id:'agent', name:'Agent', version:'1.1.0', builtin:true, permissions:[], status:'running', pid:1, actions:{}},
                        {id:'settings', name:'设置', version:'1.0.0', builtin:true, permissions:[], status:'running', pid:2, actions:{}},
                        {id:'app-center', name:'应用中心', version:'1.0.0', builtin:true, permissions:[], status:'running', pid:3, actions:{}}
                    ];
                    window.__snapshot = {
                        revision: 1,
                        user: {userId:'u1', username:'测试', url:'http://localhost'},
                        apps,
                        capabilities: {splitView: true},
                        preferences: {appearance: 'light', wallpaper: 'coast', reduceMotion: false},
                        workspace: {
                            mode: 'desktop',
                            panes: [],
                            recent: ['agent', 'settings', 'app-center'],
                            ratio: 0.5,
                            layouts: {
                                wide: {desktop: ['agent', 'settings', 'app-center'], dock: []},
                                narrow: {desktop: ['app-center', 'settings'], dock: ['agent']}
                            }
                        }
                    };
                    window.webkit = {messageHandlers: {workspace: {postMessage: async ({kind}) =>
                        kind === 'initial' ? window.__snapshot : null}}};
                    """,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true))
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 1280, height: 760), configuration: config)
        defer { web.stopLoading() }
        web.load(URLRequest(url: URL(string: "skynet-host://workspace/index.html")!))

        func until(
            _ expr: String, message: String, file: StaticString = #filePath, line: UInt = #line
        ) async throws {
            try await waitForWeb(web, expr, description: message, file: file, line: line)
        }

        try await until(
            "document.querySelectorAll('[data-drop-area=desktop] [data-launcher]').length === 3",
            message: "Desktop rendered 3 launchers")

        // 1. Same-tier reorder must keep FLIP animations alive across ResizeObserver microtasks.
        let reorderResult =
            try await web.evaluateJavaScript(
                """
                (() => {
                    const beforeLeft = document.querySelector('[data-launcher=agent]').getBoundingClientRect().left;
                    window.__snapshot = {
                        ...window.__snapshot,
                        revision: window.__snapshot.revision + 1,
                        workspace: {
                            ...window.__snapshot.workspace,
                            layouts: {
                                ...window.__snapshot.workspace.layouts,
                                wide: {desktop: ['app-center', 'agent', 'settings'], dock: []}
                            }
                        }
                    };
                    window.dispatchEvent(new CustomEvent('workspace:snapshot', {detail: window.__snapshot}));
                    return beforeLeft;
                })()
                """) as? Double
        let beforeLeft = try XCTUnwrap(reorderResult)
        try await until(
            "Math.abs(document.querySelector('[data-launcher=agent]').getBoundingClientRect().left - \(beforeLeft)) > 40",
            message: "Agent slot shifted after reorder")
        let launcherMotion =
            try await web.evaluateJavaScript(
                """
                (() => {
                    const el = document.querySelector('[data-launcher=agent]').firstElementChild;
                    const osReduced = matchMedia('(prefers-reduced-motion: reduce)').matches;
                    const animCount = el.getAnimations().length;
                    const translate = getComputedStyle(el).translate;
                    return [osReduced ? 1 : 0, animCount, translate === 'none' ? 0 : 1];
                })()
                """) as? [Int]
        let motion = try XCTUnwrap(launcherMotion)
        if motion[0] == 0 {
            XCTAssertTrue(
                motion[1] > 0 || motion[2] == 1,
                "Same-tier launcher reorder must retain active FLIP motion: \(motion)")
        }

        // 2. Desktop Overview cards keep identical width & height when count drops 3 -> 2 -> 1,
        //    and animate an inner [data-overview-motion] wrapper so the static outer slot never shifts.
        _ = try await web.evaluateJavaScript(
            """
            window.__snapshot = {
                ...window.__snapshot,
                revision: window.__snapshot.revision + 1,
                workspace: {...window.__snapshot.workspace, mode: 'overview', recent: ['agent', 'settings', 'app-center']}
            };
            window.dispatchEvent(new CustomEvent('workspace:snapshot', {detail: window.__snapshot}));
            """)
        try await until(
            "document.querySelectorAll('[data-overview-card]').length === 3",
            message: "Overview rendered 3 cards")
        let rawSize3 =
            try await web.evaluateJavaScript(
                """
                (() => {
                    const slot = document.querySelector('[data-overview-card=settings]');
                    const r = slot.getBoundingClientRect();
                    const hasMotion = slot.querySelector('[data-overview-motion]') !== null ? 1 : 0;
                    const slotUntransformed = getComputedStyle(slot).translate === 'none' ? 1 : 0;
                    return [r.width, r.height, hasMotion, slotUntransformed];
                })()
                """) as? [Double]
        let size3 = try XCTUnwrap(rawSize3)
        XCTAssertEqual(size3[2], 1, "OverviewCard renders dedicated [data-overview-motion] wrapper")
        XCTAssertEqual(size3[3], 1, "Static outer [data-overview-card] slot is never transformed")

        for expectedCount in [2, 1] {
            let nextRecent =
                expectedCount == 2 ? "['settings', 'app-center']" : "['settings']"
            _ = try await web.evaluateJavaScript(
                """
                window.__snapshot = {
                    ...window.__snapshot,
                    revision: window.__snapshot.revision + 1,
                    workspace: {...window.__snapshot.workspace, recent: \(nextRecent)}
                };
                window.dispatchEvent(new CustomEvent('workspace:snapshot', {detail: window.__snapshot}));
                """)
            try await until(
                "document.querySelectorAll('[data-overview-card]').length === \(expectedCount)",
                message: "Overview shrank to \(expectedCount) cards")
            let rawSize =
                try await web.evaluateJavaScript(
                    """
                    (() => {
                        const slot = document.querySelector('[data-overview-card=settings]');
                        const motionEl = slot.querySelector('[data-overview-motion]');
                        const r = slot.getBoundingClientRect();
                        const slotUntransformed = getComputedStyle(slot).translate === 'none' ? 1 : 0;
                        const osReduced = matchMedia('(prefers-reduced-motion: reduce)').matches ? 1 : 0;
                        const animActive = (motionEl.getAnimations().length > 0 || getComputedStyle(motionEl).translate !== 'none') ? 1 : 0;
                        return [r.width, r.height, slotUntransformed, osReduced, animActive];
                    })()
                    """) as? [Double]
            let size = try XCTUnwrap(rawSize)
            XCTAssertEqual(
                size[0], size3[0], accuracy: 1.0,
                "Overview card width stays constant when shrinking to \(expectedCount) cards")
            XCTAssertEqual(
                size[1], size3[1], accuracy: 1.0,
                "Overview card height stays constant when shrinking to \(expectedCount) cards")
            XCTAssertEqual(
                size[2], 1,
                "Outer [data-overview-card] stays untransformed while shrinking to \(expectedCount) cards")
            if size[3] == 0 {
                XCTAssertEqual(
                    size[4], 1,
                    "Inner [data-overview-motion] FLIP glides cleanly when shrinking to \(expectedCount) cards"
                )
            }
        }
    }

    func testWorkspaceShellFlowsAndOverlayBridge() async throws {
        _ = NSApplication.shared
        let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let workspace = tests.appendingPathComponent("../../../../dist/workspace").standardizedFileURL
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(AppAssets(bundledWorkspace: workspace), forURLScheme: "skynet-host")
        config.userContentController.addUserScript(
            WKUserScript(
                source: """
                    const apps = [
                        {id:'agent', name:'Agent', version:'1.1.0', builtin:true, permissions:[], status:'running', pid:1, actions:{}},
                        {id:'settings', name:'设置', version:'1.0.0', builtin:true, permissions:[], status:'running', pid:2, actions:{}},
                        {id:'app-center', name:'应用中心', version:'1.0.0', builtin:true, permissions:[], status:'stopped', pid:0, actions:{}}
                    ];
                    window.__commands = [];
                    window.__layouts = [];
                    window.__registrationStatus = 'setup_required';
                    window.__fill = (selector, value) => {
                        const field = document.querySelector(selector);
                        Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set.call(field, value);
                        field.dispatchEvent(new Event('input', {bubbles: true}));
                    };
                    window.__snapshot = {
                        revision: 1,
                        user: null,
                        apps,
                        capabilities: {platform:'macos', splitView:true, installApplications:true, runtimeIsolation:'process'},
                        preferences: {appearance:'light', wallpaper:'coast', reduceMotion:true},
                        workspace: {mode:'desktop', panes:[], recent:['agent', 'settings'], ratio:0.5, layouts:{wide:{desktop:['settings', 'app-center'], dock:['agent']}, narrow:{desktop:['settings', 'app-center'], dock:['agent']}}}
                    };
                    const emit = () => {
                        window.__snapshot = {...window.__snapshot, revision: window.__snapshot.revision + 1};
                        window.dispatchEvent(new CustomEvent('workspace:snapshot', {detail: window.__snapshot}));
                        return window.__snapshot;
                    };
                    window.webkit = {messageHandlers:{workspace:{postMessage:async (message) => {
                        if (message.kind === 'initial') return window.__snapshot;
                        if (message.kind === 'layout') {
                            window.__layouts.push(message);
                            return null;
                        }
                        if (message.kind === 'command') {
                            if (message.name === 'registration.status') return {status: window.__registrationStatus};
                            window.__commands.push({name: message.name, input: message.input || {}});
                            const ws = {...window.__snapshot.workspace};
                            if (message.name === 'login') {
                                window.__snapshot = {
                                    ...window.__snapshot,
                                    user: {userId:'u1', username: message.input.username, url: message.input.url},
                                    preferences: {...window.__snapshot.preferences, glassIntensity: 90},
                                };
                            } else if (message.name === 'logout') {
                                window.__snapshot = {...window.__snapshot, user: null};
                            } else if (message.name === 'home') {
                                ws.mode = 'desktop';
                                window.__snapshot = {...window.__snapshot, workspace: ws};
                            } else if (message.name === 'overview') {
                                ws.mode = 'overview';
                                window.__snapshot = {...window.__snapshot, workspace: ws};
                            } else if (message.name === 'open') {
                                const id = message.input.appId;
                                const empty = ws.panes.indexOf(null);
                                if (ws.mode === 'apps' && ws.panes.length === 2 && empty >= 0 && !ws.panes.includes(id)) {
                                    ws.panes = ws.panes.map((p, i) => i === empty ? id : p);
                                } else {
                                    ws.panes = [id];
                                }
                                ws.recent = [id, ...ws.recent.filter(item => item !== id)];
                                ws.mode = 'apps';
                                window.__snapshot = {...window.__snapshot, workspace: ws};
                            } else if (message.name === 'restore') {
                                const id = message.input.appId;
                                if (!ws.panes.includes(id)) ws.panes = [id];
                                ws.recent = [id, ...ws.recent.filter(item => item !== id)];
                                ws.mode = 'apps';
                                window.__snapshot = {...window.__snapshot, workspace: ws};
                            } else if (message.name === 'split') {
                                const id = message.input.appId;
                                const dest = message.input.edge === 'left' ? 0 : 1;
                                ws.panes = dest === 0 ? [id, null] : [null, id];
                                ws.ratio = 0.5;
                                ws.mode = 'apps';
                                window.__snapshot = {...window.__snapshot, workspace: ws};
                            } else if (message.name === 'collapse') {
                                const keep = ws.panes[message.input.edge === 'left' ? 1 : 0];
                                ws.panes = keep ? [keep] : [];
                                ws.mode = keep ? 'apps' : 'desktop';
                                ws.ratio = 0.5;
                                window.__snapshot = {...window.__snapshot, workspace: ws};
                            } else if (message.name === 'close') {
                                const id = message.input.appId;
                                ws.recent = ws.recent.filter(item => item !== id);
                                ws.panes = ws.panes.map(p => p === id ? null : p);
                                if (ws.panes.every(p => !p)) ws.panes = [];
                                window.__snapshot = {...window.__snapshot, workspace: ws};
                            }
                            return emit();
                        }
                        return null;
                    }}}};
                    """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 1024, height: 760), configuration: config)
        let window = hostInVisibleWindow(web)
        defer {
            window.orderOut(nil)
            web.stopLoading()
        }
        web.load(URLRequest(url: URL(string: "skynet-host://workspace/index.html")!))

        func until(
            _ expr: String, message: String = "", file: StaticString = #filePath, line: UInt = #line
        ) async throws {
            try await waitForWeb(
                web,
                expr,
                description: message.isEmpty ? expr : message,
                diagnostics: {
                    (try? await web.evaluateJavaScript(
                        "JSON.stringify({text:document.body?.innerText?.slice(0,500),toasts:Array.from(document.querySelectorAll('[data-toast-id]')).map(n=>n.textContent),cmds:window.__commands,lastLayout:window.__layouts.at(-1)})"
                    )) as? String ?? ""
                },
                file: file,
                line: line
            )
        }

        // 1. First-run registration and the initialized Gateway login.
        try await until(
            """
            document.documentElement.dataset.reduceMotion === 'true'
                && document.documentElement.hasAttribute('data-astryx-reduced-motion')
                && document.documentElement.dataset.glassIntensity === '35'
                && document.querySelectorAll('meta[name="theme-color"]').length === 1
            """,
            message:
                "Reduced motion mark, default unauthenticated glassIntensity=35, and theme-color synced on mount"
        )
        try await until(
            """
            (() => {
                const last = window.__layouts.at(-1);
                return Boolean(
                    last &&
                    last.titlebars?.some(r => r.y <= 1 && r.height >= 37 && r.width >= 1000) &&
                    (last.buttons?.length ?? 0) === 0
                );
            })()
            """,
            message: "Login screen exposes a draggable macOS top region with zero blocking buttons")
        try await until(
            """
            (() => {
                const key = document.querySelector('#gateway-bootstrap-key');
                const hint = document.querySelector('#gateway-bootstrap-key-hint');
                return document.querySelector('h1, [aria-level="1"]')?.textContent.trim() === '注册账号'
                    && document.querySelector('button[type=submit]')?.textContent.trim() === '注册账号'
                    && document.body.innerText.includes('超级管理员 key')
                    && key?.getAttribute('aria-describedby')?.split(' ').includes(hint?.id)
                    && hint.getBoundingClientRect().top >= key.getBoundingClientRect().bottom
                    && hint.textContent.includes('Gateway 启动日志');
            })()
            """, message: "Fresh Gateway displays registration and a helper below the administrator key")
        _ = try await web.evaluateJavaScript(
            """
            document.querySelector('button[aria-label="获取超级管理员 key 方法"]')?.click();
            """)
        try await until(
            """
            (() => {
                const content = document.querySelector('[data-info-popover-content="true"]');
                return Boolean(
                    content?.textContent?.includes("kubectl -n skynet-agent-core logs deploy/gateway") &&
                    content?.querySelector('button[aria-label="复制查看命令"]')
                );
            })()
            """, message: "Bootstrap key info popover displays the lookup command and copy button")
        _ = try await web.evaluateJavaScript(
            """
            document.querySelector('button[aria-label="获取超级管理员 key 方法"]')?.click();
            """)
        _ = try await web.evaluateJavaScript(
            """
            window.__fill('#gateway-username', 'bootstrap-admin');
            window.__fill('#gateway-password', 'abcde');
            """)
        _ = try await web.evaluateJavaScript("document.querySelector('button[type=submit]').click()")
        try await until(
            """
            document.activeElement.id === 'gateway-password' &&
                document.body.innerText.includes('密码长度须为 6–256 字节') && window.__commands.length === 0
            """,
            message: "A five-byte password is rejected before registration")
        _ = try await web.evaluateJavaScript(
            """
            window.__fill('#gateway-password', 'abcdef');
            """)
        _ = try await web.evaluateJavaScript("document.querySelector('button[type=submit]').click()")
        try await until(
            "document.activeElement.id === 'gateway-bootstrap-key' && window.__commands.length === 0",
            message: "A six-byte password passes validation and missing key receives focus")
        _ = try await web.evaluateJavaScript(
            """
            window.__fill('#gateway-username', '');
            window.__fill('#gateway-password', '');
            window.__registrationStatus = 'closed';
            window.__fill('#gateway-url', '127.0.0.1:18788');
            """)
        try await until(
            "document.querySelector('button[type=submit]')?.textContent.trim() === '登录'",
            message: "Switching to an initialized Gateway shows login")
        let cardCentered =
            try await web.evaluateJavaScript(
                """
                (() => {
                    const card = document.querySelector('.astryx-card').getBoundingClientRect();
                    const center = card.left + card.width / 2;
                    return card.width <= 401 && Math.abs(center - innerWidth / 2) < 2;
                })()
                """) as? Bool
        XCTAssertEqual(cardCentered, true, "Login card should be centered and max 400px wide")
        _ = try await web.evaluateJavaScript("document.querySelector('button[type=submit]').click()")
        try await until(
            "document.body.innerText.includes('请输入用户名') && window.__commands.length === 0",
            message: "Empty username rejected client-side")
        _ = try await web.evaluateJavaScript(
            """
            (() => {
                const set = (el, val) => {
                    Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set.call(el, val);
                    el.dispatchEvent(new Event('input', {bubbles: true}));
                };
                set(document.querySelector('#gateway-url'), 'ws://127.0.0.1:18787/agent');
                set(document.querySelector('#gateway-username'), 'tester');
                document.querySelector('button[type=submit]').click();
            })()
            """)
        try await until(
            "document.body.innerText.includes('https://') && window.__commands.length === 0",
            message: "Legacy ws:// URL rejected client-side")
        _ = try await web.evaluateJavaScript("window.__fill('#gateway-url', '127.0.0.1:18787')")
        try await until("document.querySelector('button[type=submit]')?.textContent.trim() === '登录'")
        let toggleInsideInput =
            try await web.evaluateJavaScript(
                """
                (() => {
                    const input = document.querySelector('#gateway-password');
                    const wrapper = input?.parentElement?.getBoundingClientRect();
                    const toggle = document.querySelector('button[aria-label="显示密码"]')?.getBoundingClientRect();
                    return Boolean(wrapper && toggle && toggle.left >= wrapper.left && toggle.right <= wrapper.right + 1
                        && toggle.top >= wrapper.top - 1 && toggle.bottom <= wrapper.bottom + 1);
                })()
                """) as? Bool
        XCTAssertEqual(
            toggleInsideInput, true, "Password visibility toggle sits inside the password input box")
        _ = try await web.evaluateJavaScript("window.__fill('#gateway-password', 'native-fixture-password')")
        _ = try await web.evaluateJavaScript("document.querySelector('button[type=submit]').click()")
        try await until(
            "document.querySelector('[data-drop-area=desktop]') !== null && document.documentElement.dataset.glassIntensity === '90'",
            message: "Desktop rendered after login with account glassIntensity=90")
        func toolbarRect(_ selector: String = "[role=toolbar]") async throws -> [Double] {
            let values =
                try await web.evaluateJavaScript(
                    """
                    (() => {
                        const r = document.querySelector(\(String(data: try jsonData(selector), encoding: .utf8)!))?.getBoundingClientRect();
                        return r ? [r.top, r.left, r.right, r.height] : null;
                    })()
                    """) as? [Double]
            return try XCTUnwrap(values, "Missing toolbar rect for \(selector)")
        }
        let desktopToolbar = try await toolbarRect("[role=toolbar][aria-label=\"桌面\"]")

        // 2. Account menu & logout confirmation dialog (cancel preserves session)
        _ = try await web.evaluateJavaScript(
            "Array.from(document.querySelectorAll('[role=toolbar] button')).find(b => b.textContent.includes('tester')).click()"
        )
        try await until(
            "document.querySelector('[role=menu]') !== null && document.body.innerText.includes('127.0.0.1:18787') && window.__layouts.at(-1)?.modal === false && window.__layouts.at(-1)?.overlays?.some(o => o.input === 'window' && !('capture' in o))",
            message: "Account menu opened with server host and reports input:'window' overlay")
        _ = try await web.evaluateJavaScript(
            "Array.from(document.querySelectorAll('[role=menuitem]')).find(i => i.textContent.includes('退出登录')).click()"
        )
        try await until(
            "document.querySelector('dialog[open]') !== null && document.body.innerText.includes('确认退出登录')",
            message: "Logout confirmation AlertDialog opened")
        try await until(
            "window.__layouts.at(-1)?.modal === true && (window.__layouts.at(-1)?.overlays?.length ?? 0) >= 1 && window.__layouts.at(-1).overlays[0].radius > 0 && window.__layouts.at(-1).overlays[0].input === 'window' && !('capture' in window.__layouts.at(-1).overlays[0])",
            message: "Modal dialog reports overlays + modal=true")
        _ = try await web.evaluateJavaScript(
            "Array.from(document.querySelectorAll('dialog[open] button')).find(b => b.textContent.trim() === '取消').click()"
        )
        try await until(
            "document.querySelector('dialog[open]') === null && window.__layouts.at(-1)?.modal === false && !window.__commands.some(c => c.name === 'logout')",
            message: "Canceling logout closes dialog without logging out")

        // 3. CommandPalette open via native event, search, execute, and overlays/modal bridge
        _ = try await web.evaluateJavaScript(
            "window.dispatchEvent(new CustomEvent('workspace:commandPalette'))")
        try await until(
            "document.querySelector('dialog[open] input') !== null && window.__layouts.at(-1)?.modal === true",
            message: "CommandPalette opened with modal=true")
        _ = try await web.evaluateJavaScript(
            """
            (() => {
                const input = document.querySelector('dialog[open] input');
                Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set.call(input, '后台');
                input.dispatchEvent(new Event('input', {bubbles: true}));
            })()
            """)
        try await until(
            "Array.from(document.querySelectorAll('[role=option]')).some(o => o.textContent.includes('后台应用'))",
            message: "CommandPalette filtered options")
        _ = try await web.evaluateJavaScript(
            "Array.from(document.querySelectorAll('[role=option]')).find(o => o.textContent.includes('后台应用')).click()"
        )
        try await until(
            "document.querySelector('dialog[open]') === null && document.querySelector('[role=toolbar][aria-label=\"后台应用\"]') !== null",
            message: "CommandPalette navigated to overview")
        let overviewToolbar = try await toolbarRect("[role=toolbar][aria-label=\"后台应用\"]")
        for idx in 0..<4 {
            XCTAssertEqual(
                desktopToolbar[idx], overviewToolbar[idx], accuracy: 0.5,
                "Desktop and Overview toolbars must share identical geometry (index \(idx))")
        }

        // 4. Overview compact list one-click split, active pane switching, empty split cancel
        _ = try await web.evaluateJavaScript(
            "document.querySelector('button[aria-label=\"切换为紧凑列表\"]').click()"
        )
        try await until(
            "document.querySelector('button[aria-label=\"分屏打开设置\"]') !== null",
            message: "Overview compact list exposes one-click split")
        _ = try await web.evaluateJavaScript(
            "document.querySelector('button[aria-label=\"分屏打开设置\"]').click()"
        )
        try await until(
            "document.querySelector('[data-pane-id=agent]') !== null && document.querySelector('[data-pane-id=settings]') !== null && document.querySelector('[data-pane-id=settings]').dataset.paneActive === 'true'",
            message: "Overview one-click split opened both apps with settings active")
        _ = try await web.evaluateJavaScript(
            "document.querySelector('[data-pane-id=agent]').dispatchEvent(new PointerEvent('pointerdown', {bubbles:true}))"
        )
        try await until(
            "document.querySelector('[data-pane-id=agent]').dataset.paneActive === 'true' && document.querySelector('[data-pane-id=settings]').dataset.paneActive === 'false'",
            message: "Clicking inactive split pane switched active indicator via restore")

        // Hidden OverflowList measurement clones inside PanelToolbar must never leak into
        // layout.buttons (eliminates the ~38px non-draggable strip).
        try await until(
            """
            (() => {
                const last = window.__layouts.at(-1);
                const hiddenClones = Array.from(
                    document.querySelectorAll('[role=toolbar]:not([aria-label="Dock"]) :is([inert], [aria-hidden="true"]) :is(button, a, input, [role="button"])')
                ).map(el => el.getBoundingClientRect()).filter(r => r.width > 0 && r.height > 0);
                const visibleBtns = Array.from(
                    document.querySelectorAll('[role=toolbar]:not([aria-label="Dock"]) :is(button, a, input, [role="button"])')
                ).filter(el => !el.closest('[inert], [aria-hidden="true"]') && getComputedStyle(el).visibility !== 'hidden' && getComputedStyle(el).display !== 'none');
                if (!last || hiddenClones.length === 0 || visibleBtns.length === 0) return false;
                if (last.buttons.length !== visibleBtns.length) return false;
                return hiddenClones.every(clone =>
                    !last.buttons.some(btn =>
                        Math.abs(btn.x - clone.x) < 1 && Math.abs(btn.y - clone.y) < 1 && Math.abs(btn.width - clone.width) < 1
                    )
                );
            })()
            """,
            message:
                "Hidden OverflowList measurement buttons are excluded from reported layout.buttons in WKWebView"
        )

        // Hovering a toolbar icon reports a pass-through (`input: "none"`) tooltip overlay so native child WKWebViews never occlude it or lose clicks underneath.
        _ = try await web.evaluateJavaScript(
            """
            (() => {
                const home = document.querySelector('[data-pane-toolbar="agent"] button[aria-label="返回桌面"]');
                home.dispatchEvent(new PointerEvent('pointerenter', {bubbles: true, pointerType: 'mouse'}));
                home.dispatchEvent(new MouseEvent('mouseenter', {bubbles: true}));
            })()
            """)
        try await until(
            """
            (() => {
                const tip = document.querySelector('[role="tooltip"]:popover-open');
                const last = window.__layouts.at(-1);
                return Boolean(
                    tip &&
                    getComputedStyle(tip).pointerEvents === 'none' &&
                    last?.modal === false &&
                    last?.overlays?.some(o => o.input === 'none' && !('capture' in o) && o.width > 10 && o.height > 10)
                );
            })()
            """,
            message:
                "Toolbar tooltip reports an input:'none' overlay with pointer-events:none for native WebView cutout"
        )
        _ = try await web.evaluateJavaScript(
            """
            (() => {
                const home = document.querySelector('[data-pane-toolbar="agent"] button[aria-label="返回桌面"]');
                home.dispatchEvent(new PointerEvent('pointerleave', {bubbles: true, pointerType: 'mouse'}));
                home.dispatchEvent(new MouseEvent('mouseleave', {bubbles: true}));
            })()
            """)

        // Empty split pane cancel
        _ = try await web.evaluateJavaScript(
            """
            window.__snapshot = {
                ...window.__snapshot,
                revision: window.__snapshot.revision + 1,
                workspace: {...window.__snapshot.workspace, mode:'apps', panes:['agent', null]}
            };
            window.dispatchEvent(new CustomEvent('workspace:snapshot', {detail: window.__snapshot}));
            """)
        try await until(
            "Array.from(document.querySelectorAll('button')).some(b => b.textContent.trim() === '取消分屏') && document.querySelector('[role=toolbar][aria-label=\"分屏选择工具栏\"] [data-toolbar-capsule=\"end\"] button') !== null",
            message: "Empty split toolbar rendered cancel button inside end capsule")
        let splitAppToolbar = try await toolbarRect("[role=toolbar][aria-label=\"Agent工具栏\"]")
        let splitEmptyToolbar = try await toolbarRect("[role=toolbar][aria-label=\"分屏选择工具栏\"]")
        XCTAssertEqual(
            splitAppToolbar[0], splitEmptyToolbar[0], accuracy: 0.5,
            "Split app toolbar and empty split picker toolbar must align vertically")
        XCTAssertEqual(
            splitAppToolbar[3], splitEmptyToolbar[3], accuracy: 0.5,
            "Split app toolbar and empty split picker toolbar must share identical height")
        _ = try await web.evaluateJavaScript(
            "Array.from(document.querySelectorAll('button')).find(b => b.textContent.trim() === '取消分屏').click()"
        )
        try await until(
            "window.__commands.some(c => c.name === 'collapse' && c.input.edge === 'right') && document.querySelector('[data-pane-id=empty]') === null",
            message: "Cancel split collapsed empty slot")
        let appToolbar = try await toolbarRect("[role=toolbar][aria-label=\"Agent工具栏\"]")
        for idx in 0..<4 {
            XCTAssertEqual(
                desktopToolbar[idx], appToolbar[idx], accuracy: 0.5,
                "Desktop and App toolbars must share identical geometry (index \(idx))")
        }

        // Overview card acts as a single draggable whole (only Close button inside); swiping up from preview dismisses it.
        _ = try await web.evaluateJavaScript(
            """
            window.__commands = [];
            window.__snapshot = {
                ...window.__snapshot,
                revision: window.__snapshot.revision + 1,
                workspace: {...window.__snapshot.workspace, mode:'overview', recent:['agent', 'settings']}
            };
            window.dispatchEvent(new CustomEvent('workspace:snapshot', {detail: window.__snapshot}));
            """)
        _ = try await web.evaluateJavaScript(
            "document.querySelector('button[aria-label=\"切换为卡片预览\"]')?.click()"
        )
        try await until(
            "document.querySelector('[data-overview-preview=agent]') !== null",
            message: "Overview preview card ready for whole-card swipe")
        let onlyCloseButtons =
            try await web.evaluateJavaScript(
                """
                (() => {
                    const card = document.querySelector('[data-overview-card=agent]');
                    const visibleButtons = Array.from(card.querySelectorAll('button')).filter(b => {
                        const r = b.getBoundingClientRect();
                        return r.width > 4 && r.height > 4;
                    });
                    return visibleButtons.length === 1 && visibleButtons[0].hasAttribute('data-overview-close');
                })()
                """) as? Bool
        XCTAssertEqual(onlyCloseButtons, true, "Overview card exposes only the close button inside")
        _ = try await web.evaluateJavaScript(
            """
            (() => {
                const preview = document.querySelector('[data-overview-preview=agent]');
                const r = preview.getBoundingClientRect();
                const cx = r.left + r.width / 2;
                const cy = r.top + r.height / 2;
                preview.dispatchEvent(new PointerEvent('pointerdown', {bubbles: true, pointerId: 1, pointerType: 'mouse', isPrimary: true, button: 0, buttons: 1, clientX: cx, clientY: cy}));
                preview.dispatchEvent(new PointerEvent('pointermove', {bubbles: true, pointerId: 1, pointerType: 'mouse', isPrimary: true, button: 0, buttons: 1, clientX: cx, clientY: cy - 110}));
                preview.dispatchEvent(new PointerEvent('pointerup', {bubbles: true, pointerId: 1, pointerType: 'mouse', isPrimary: true, button: 0, buttons: 0, clientX: cx, clientY: cy - 110}));
            })()
            """)
        try await until(
            "window.__commands.some(c => c.name === 'close' && c.input.appId === 'agent')",
            message: "Swiping up on the Overview card preview area closes the app")

        // 5. Overview close-all via labeled menu with impact description + empty state + Toast
        _ = try await web.evaluateJavaScript(
            """
            window.__snapshot = {
                ...window.__snapshot,
                revision: window.__snapshot.revision + 1,
                workspace: {...window.__snapshot.workspace, mode:'overview', recent:['agent', 'settings']}
            };
            window.dispatchEvent(new CustomEvent('workspace:snapshot', {detail: window.__snapshot}));
            """)
        try await until(
            "document.querySelector('button[aria-label=\"更多操作\"]') !== null",
            message: "Overview actions menu visible")
        _ = try await web.evaluateJavaScript(
            "document.querySelector('button[aria-label=\"更多操作\"]').click()"
        )
        try await until(
            "Array.from(document.querySelectorAll('[role=menuitem]')).some(i => i.textContent.includes('关闭全部后台应用') && i.textContent.includes('2 个运行中的应用'))",
            message: "Close-all menu item explains impact before firing")
        _ = try await web.evaluateJavaScript(
            "Array.from(document.querySelectorAll('[role=menuitem]')).find(i => i.textContent.includes('关闭全部后台应用')).click()"
        )
        try await until(
            "document.body.innerText.includes('暂无后台应用') && Array.from(document.querySelectorAll('[data-toast-id]')).some(n => n.textContent.includes('已关闭全部后台应用') && n.closest('[popover]')?.matches(':popover-open') === true)",
            message: "Close-all showed empty state and toast")

        // Clicking empty Overview backdrop outside cards returns to desktop (with enter transition class)
        _ = try await web.evaluateJavaScript(
            """
            window.__snapshot = {
                ...window.__snapshot,
                revision: window.__snapshot.revision + 1,
                workspace: {...window.__snapshot.workspace, mode:'overview', recent:['agent']}
            };
            window.dispatchEvent(new CustomEvent('workspace:snapshot', {detail: window.__snapshot}));
            """)
        try await until(
            "document.querySelector('[data-overview-backdrop].skynet-pane-enter') !== null",
            message: "Overview backdrop ready with enter transition")
        _ = try await web.evaluateJavaScript("document.querySelector('[data-overview-backdrop]').click()")
        try await until(
            "document.querySelector('[data-drop-area=desktop]') !== null && document.querySelector('.skynet-pane-enter') !== null",
            message: "Clicking non-card Overview backdrop returns to desktop with transition")

        // Keyboard launcher move equivalent: Alt+ArrowUp moves Dock app to desktop.
        _ = try await web.evaluateJavaScript(
            """
            (() => {
                window.__commands = [];
                const btn = document.querySelector('[data-drop-area=dock] [data-launcher=agent] [data-launcher-button]');
                btn?.focus();
                btn?.dispatchEvent(new KeyboardEvent('keydown', {key: 'ArrowUp', altKey: true, bubbles: true, cancelable: true}));
            })()
            """)
        try await until(
            "window.__commands.some(c => c.name === 'undock' && c.input.appId === 'agent')",
            message: "Keyboard Alt+ArrowUp moves Dock app to desktop")

        // 6. Narrow viewport (390px) has no horizontal overflow across desktop, overview, and login
        web.frame = CGRect(x: 0, y: 0, width: 390, height: 760)
        for mode in ["desktop", "overview"] {
            _ = try await web.evaluateJavaScript(
                """
                window.__snapshot = {
                    ...window.__snapshot,
                    revision: window.__snapshot.revision + 1,
                    workspace: {...window.__snapshot.workspace, mode:'\(mode)', recent:['agent']}
                };
                window.dispatchEvent(new CustomEvent('workspace:snapshot', {detail: window.__snapshot}));
                """)
            try await until(
                "innerWidth === 390 && document.documentElement.scrollWidth <= 390",
                message: "No horizontal overflow at 390px in \(mode)")
        }
        // Confirm logout flow returns to login with no overflow at 390px
        _ = try await web.evaluateJavaScript(
            """
            window.__snapshot = {
                ...window.__snapshot,
                revision: window.__snapshot.revision + 1,
                workspace: {...window.__snapshot.workspace, mode:'desktop'}
            };
            window.dispatchEvent(new CustomEvent('workspace:snapshot', {detail: window.__snapshot}));
            """)
        try await until(
            "document.querySelector('[data-drop-area=desktop]') !== null", message: "Desktop ready at 390px")
        _ = try await web.evaluateJavaScript(
            "Array.from(document.querySelectorAll('[role=toolbar] button')).find(b => b.textContent.includes('tester')).click()"
        )
        try await until("document.querySelector('[role=menu]') !== null", message: "Account menu at 390px")
        _ = try await web.evaluateJavaScript(
            "Array.from(document.querySelectorAll('[role=menuitem]')).find(i => i.textContent.includes('退出登录')).click()"
        )
        try await until("document.querySelector('dialog[open]') !== null", message: "Logout dialog at 390px")
        _ = try await web.evaluateJavaScript(
            "Array.from(document.querySelectorAll('dialog[open] button')).find(b => b.textContent.trim() === '退出登录').click()"
        )
        try await until(
            """
            document.querySelector('#gateway-url') !== null
                && document.documentElement.dataset.glassIntensity === '35'
                && document.body.innerText.includes('保持登录状态')
                && document.querySelector('[aria-label="保持登录状态说明"]') !== null
                && document.documentElement.scrollWidth <= 390
            """,
            message:
                "Confirmed logout returned to login, reset glassIntensity to 35, and had no overflow at 390px"
        )
    }

    func testPackagedAgentChatDraftReloadAndNarrowLayout() async throws {
        _ = NSApplication.shared
        let native = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let client = native.deletingLastPathComponent()
        let data = FileManager.default.temporaryDirectory.appendingPathComponent(
            "skynet-agent-web-\(UUID().uuidString)")
        let builtins = data.appendingPathComponent("builtins")
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: client.appendingPathComponent("dist/builtins"), to: builtins)
        let environment = ProcessInfo.processInfo.environment
        let url = try XCTUnwrap(environment["SKYNET_TEST_SOCKET"])
        let gateway = try XCTUnwrap(environment["SKYNET_TEST_GATEWAY"])
        let runtime = try Data(
            contentsOf: URL(fileURLWithPath: XCTUnwrap(environment["SKYNET_TEST_AGENT_RUNTIME"])))
        let agent = builtins.appendingPathComponent("agent.skapp")
        try runtime.write(to: agent.appendingPathComponent("runtime.js"))
        let manifestURL = agent.appendingPathComponent("manifest.json")
        var manifest = try dictionary(JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)))
        manifest["networkOrigins"] = [url]
        var files = dictionary(manifest["files"])
        files["runtime.js"] = SHA256.hash(data: runtime).map { String(format: "%02x", $0) }.joined()
        manifest["files"] = files
        try jsonData(manifest).write(to: manifestURL)
        let core = try HostCore(
            dataRoot: data.appendingPathComponent("data"), builtins: builtins,
            launcher: native.appendingPathComponent(".build/c-core/process_launcher"),
            executable: testRuntimeExecutable(native: native),
            credentials: InMemoryCredentialStore())
        _ = try await login(core, url: gateway, username: "webkit-agent")
        let harness = WebHarness(core: core, entry: try XCTUnwrap(core.appCatalog.entries["agent"]))
        defer {
            harness.close()
            core.shutdown()
            try? FileManager.default.removeItem(at: data)
        }
        try await harness.untilToolbar("sidebar", labelContaining: "会话列表")
        try await harness.untilToolbar("new", labelContaining: "新建会话")
        try await harness.until("document.querySelector('button[aria-label=\"服务器连接：已连接\"]') !== null")
        try await harness.until("document.body.innerText.includes('想完成什么任务？')")
        try await harness.until("document.body.innerText.includes('请先选择项目')")
        // New session landing groups heading, composer, and starter examples tightly together.
        try await harness.until(
            """
            (() => {
                const landing = document.querySelector('[data-agent-landing="true"]');
                const composer = document.querySelector('#agent-message')?.closest('.astryx-chat-composer') ?? document.querySelector('#agent-message');
                const examples = document.querySelector('[data-welcome-examples="true"]');
                if (!landing || !composer || !examples) return false;
                const cRect = composer.getBoundingClientRect();
                const eRect = examples.getBoundingClientRect();
                const gap = eRect.top - cRect.bottom;
                return gap >= -4 && gap <= 64;
            })()
            """
        )
        // Clicking a starter template before choosing a project fills the draft without warning alarms,
        // keeps Send disabled, and hides Project Files until a project is confirmed.
        try await harness.click("排查问题")
        try await harness.until(
            """
            (() => {
                const text = document.querySelector('#agent-message [contenteditable]')?.textContent ?? '';
                const sendBtn = document.querySelector('button[aria-label="发送"]');
                const hasProjectFiles = Array.from(document.querySelectorAll('button')).some(b => b.textContent.trim() === '项目文件');
                const hasWarning = document.body.innerText.includes('请先在上方选择或新建云端项目');
                const hasDuplicateModelBadge = document.body.innerText.includes('模型 · ');
                return text.includes('定位根因')
                    && (sendBtn?.disabled === true || sendBtn?.getAttribute('aria-disabled') === 'true')
                    && !hasProjectFiles
                    && !hasWarning
                    && !hasDuplicateModelBadge;
            })()
            """
        )
        try await harness.click("选择项目")
        try await harness.until(
            "Array.from(document.querySelectorAll('[role=menuitem]')).some(e=>e.textContent.includes('新建项目'))"
        )
        _ = try await harness.web.evaluateJavaScript(
            "Array.from(document.querySelectorAll('[role=menuitem]')).find(e=>e.textContent.includes('新建项目')).click()"
        )
        try await harness.until("document.querySelector('dialog[open] input') !== null")
        _ = try await harness.web.evaluateJavaScript(
            """
            (()=>{const input = document.querySelector('dialog[open] input');
            Object.getOwnPropertyDescriptor(HTMLInputElement.prototype,'value').set.call(input,'交互验收');
            input.dispatchEvent(new Event('input',{bubbles:true}));})()
            """)
        try await harness.click("创建项目")
        // Creating/selecting a project keeps the draft, displays the project name once (with Project Files in composer drawer), and enables Send.
        try await harness.until(
            """
            (() => {
                const draftText = document.querySelector('#agent-message [contenteditable]')?.textContent ?? '';
                const hasProjectFiles = Array.from(document.querySelectorAll('button')).some(b => b.textContent.trim() === '项目文件');
                const projectTopBarCount = document.querySelectorAll('header button').length;
                return !document.querySelector('dialog[open]')
                    && document.body.innerText.includes('交互验收')
                    && draftText.includes('定位根因')
                    && hasProjectFiles
                    && projectTopBarCount === 0;
            })()
            """
        )
        try await harness.click("梳理结构")
        try await harness.until(
            "document.querySelector('#agent-message [contenteditable]')?.textContent?.includes('梳理当前工作目录') === true"
        )
        _ = try await harness.web.evaluateJavaScript(
            """
            (()=>{ const e=document.querySelector('#agent-message [contenteditable]');
            e.textContent='WebKit chat';
            e.dispatchEvent(new Event('input',{bubbles:true})); })()
            """)
        try await harness.until(
            "document.querySelector('#agent-message [contenteditable]')?.textContent === 'WebKit chat'"
        )
        // Clicking a starter prompt with user-written draft asks instead of silently overwriting.
        try await harness.click("排查问题")
        try await harness.until(
            """
            (() => {
                const dlg = document.querySelector('dialog[open][data-draft-prompt-dialog="true"]');
                const draft = document.querySelector('#agent-message [contenteditable]')?.textContent ?? '';
                return dlg !== null && dlg.innerText.includes('已有未发送的草稿') && draft === 'WebKit chat';
            })()
            """
        )
        try await harness.click("保留原文")
        try await harness.until(
            "document.querySelector('dialog[open]') === null && document.querySelector('#agent-message [contenteditable]')?.textContent === 'WebKit chat'"
        )
        try await harness.click("排查问题")
        try await harness.until(
            "document.querySelector('dialog[open][data-draft-prompt-dialog=\"true\"]') !== null")
        try await harness.click("追加到末尾")
        try await harness.until(
            """
            (() => {
                const draft = document.querySelector('#agent-message [contenteditable]')?.textContent ?? '';
                return document.querySelector('dialog[open]') === null
                    && draft.includes('WebKit chat')
                    && draft.includes('定位根因');
            })()
            """
        )
        try await harness.click("梳理结构")
        try await harness.until(
            "document.querySelector('dialog[open][data-draft-prompt-dialog=\"true\"]') !== null")
        try await harness.click("替换草稿")
        try await harness.until(
            "document.querySelector('dialog[open]') === null && document.querySelector('#agent-message [contenteditable]')?.textContent?.includes('梳理当前工作目录') === true"
        )
        _ = try await harness.web.evaluateJavaScript(
            """
            (()=>{ const e=document.querySelector('#agent-message [contenteditable]');
            e.textContent='WebKit chat';
            e.dispatchEvent(new Event('input',{bubbles:true})); })()
            """)
        try await harness.until("!document.querySelector('button[aria-label=\"发送\"]').disabled")
        try await harness.click("发送")
        let thoughtButton =
            "label => Array.from(document.querySelectorAll('button[aria-expanded]')).find(button => button.textContent.trim() === label)"
        func advanceFixture() async throws {
            var request = URLRequest(
                url: try XCTUnwrap(URL(string: gateway)).appendingPathComponent("fixture/advance")
            )
            request.httpMethod = "POST"
            let (_, response) = try await URLSession.shared.data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        }
        try await harness.until(
            """
            (() => {
                const thought = (\(thoughtButton))('思考');
                return thought?.getAttribute('aria-expanded') === 'false' &&
                    thought.querySelector('[role="progressbar"][aria-label="思考进行中"]') !== null &&
                    document.body.innerText.includes('检查权限') &&
                    document.body.innerText.includes('pwd');
            })()
            """
        )
        try await advanceFixture()
        try await harness.until(
            "document.body.innerText.includes('执行中') && document.body.innerText.includes('pwd')")
        try await advanceFixture()
        try await harness.until("document.body.textContent.includes('binary✓')")
        try await harness.until("!document.body.textContent.includes('正在生成')")
        try await harness.until(
            """
            (() => {
                const message = document.querySelector('[data-history-message="assistant"]');
                const selector = '.astryx-chat-tool-calls, .astryx-markdown';
                const parts = [...message.querySelectorAll(selector + ', button[aria-expanded]')]
                    .filter(part => !part.closest('.astryx-collapsible-content'))
                    .filter(part => part.matches(selector) || part.textContent.trim() === '思考');
                return parts.length === 6 && parts[0].textContent.trim() === '思考' &&
                    parts[1].textContent.includes('printf denied') &&
                    !parts[1].textContent.includes('pwd') &&
                    parts[2].textContent.includes('pwd') &&
                    parts[3].textContent.trim() === '思考' &&
                    parts[4].textContent.includes('printf verify') &&
                    parts[5].textContent.includes('binary✓');
            })()
            """
        )
        try await harness.until(
            """
            (() => {
                const thought = (\(thoughtButton))('思考');
                return thought?.getAttribute('aria-expanded') === 'false' &&
                    thought.querySelector('[role="progressbar"]') === null;
            })()
            """
        )
        try await harness.click("思考")
        try await harness.until(
            "(\(thoughtButton))('思考')?.getAttribute('aria-expanded') === 'true' && document.body.innerText.includes('先检查会话目录。')"
        )
        try await harness.until(
            "document.querySelector('nav[aria-label=\"会话列表\"]')?.textContent?.includes('Native Agent') === true"
        )
        // Denied tool call stays directly visible without being hidden inside a collapsed success group.
        let deniedRow =
            "Array.from(document.querySelectorAll('[data-history-message=\"assistant\"] [role=button][aria-expanded]')).find(row=>row.textContent.includes('printf denied'))"
        try await harness.until("\(deniedRow)?.getAttribute('aria-expanded') === 'false'")
        _ = try await harness.web.evaluateJavaScript("\(deniedRow).click()")
        let deniedDetails = "document.getElementById(\(deniedRow).getAttribute('aria-controls'))"
        try await harness.until(
            """
            (() => {
                const details = \(deniedDetails);
                if (!details) return false;
                const metadata = new Map(Array.from(details.querySelectorAll('dt'), label => [
                    label.textContent, label.nextElementSibling?.textContent
                ]));
                return metadata.get('执行状态') === '执行失败' &&
                    metadata.get('失败原因') === '权限拒绝' &&
                    metadata.get('权限判定')?.startsWith('已拒绝') &&
                    metadata.get('权限判定')?.includes('没有本次操作的授权');
            })()
            """
        )
        _ = try await harness.web.evaluateJavaScript("\(deniedRow).click()")
        let callRow =
            "Array.from(document.querySelectorAll('[data-history-message=\"assistant\"] [role=button][aria-expanded]')).find(row=>row.textContent.includes('exec_command') && row.textContent.includes('pwd'))"
        _ = try await harness.web.evaluateJavaScript("\(callRow).click()")
        let callDetails = "document.getElementById(\(callRow).getAttribute('aria-controls'))"
        try await harness.until(
            "\(callDetails)?.textContent.includes('background✓') && \(callDetails)?.textContent.includes('/workspace') && \(callDetails)?.textContent.includes('已允许') && \(callDetails)?.textContent.includes('符合当前工作目录的操作范围')"
        )
        _ = try await harness.web.evaluateJavaScript("\(callRow).click()")
        try await harness.until("document.querySelector('button[aria-label=\"复制消息\"]') !== null")
        // Verify Apple child-app bootstrap seeds data-reduce-transparency, selector hits ONLY ChatLayout's blurLayer,
        // and nested SessionSidebar keeps long titles ellipsized with actions inside bounds.
        let bootstrapScript = try AppPresentation.bootstrap(
            snapshot: ["preferences": ["appearance": "system", "reduceMotion": false]],
            presentationId: "reduce-transparency-check",
            reduceTransparency: true
        )
        XCTAssertTrue(
            bootstrapScript.source.contains("root.dataset.reduceTransparency = \"true\";"),
            "Child-app bootstrap must seed data-reduce-transparency before first paint")
        let blurToggleOk =
            try await harness.web.evaluateJavaScript(
                """
                (() => {
                    const matched = document.querySelectorAll('.agent-chat.astryx-chat-layout > :last-child > div:empty');
                    if (matched.length !== 1) return 'match-count:' + matched.length;
                    const layer = matched[0];
                    const before = getComputedStyle(layer).backdropFilter || getComputedStyle(layer).webkitBackdropFilter || 'none';
                    document.documentElement.dataset.reduceTransparency = 'true';
                    const csAfter = getComputedStyle(layer);
                    const after = csAfter.backdropFilter || csAfter.webkitBackdropFilter || 'none';
                    const bgAfter = csAfter.backgroundImage || '';
                    document.documentElement.dataset.reduceTransparency = 'false';
                    const restored = getComputedStyle(layer).backdropFilter || getComputedStyle(layer).webkitBackdropFilter || 'none';
                    const nav = document.querySelector('[data-agent-sessions-nav]');
                    const navRect = nav?.getBoundingClientRect();
                    const nestedGroup = nav?.querySelector('[role="group"] [role="group"]');
                    const nestedGridCols = nestedGroup ? getComputedStyle(nestedGroup).gridTemplateColumns : '';
                    const actionBtns = Array.from(nav?.querySelectorAll('button[aria-label*="的操作"]') ?? []);
                    const actionsInside = Boolean(navRect && actionBtns.length > 0 && actionBtns.every(b => b.getBoundingClientRect().right <= navRect.right + 1));
                    return before.includes('blur') && after === 'none' && bgAfter.includes('linear-gradient') && restored.includes('blur') && actionsInside && nestedGridCols.length > 0
                        ? 'ok'
                        : JSON.stringify({before, after, bgAfter, restored, actionsInside, nestedGridCols, actionCount: actionBtns.length});
                })()
                """
            ) as? String
        XCTAssertEqual(
            blurToggleOk, "ok",
            "Agent blurLayer fallback (1 exact match) and SessionSidebar action bounds must hold in WebKit")
        try await harness.activateToolbar("sidebar")
        try await harness.until(
            "(document.querySelector('nav[aria-label=\"会话列表\"]')?.getBoundingClientRect().width ?? 999) < 100"
        )
        try await harness.activateToolbar("sidebar")
        try await harness.until(
            "(document.querySelector('nav[aria-label=\"会话列表\"]')?.getBoundingClientRect().width ?? 0) >= 200"
        )
        try await harness.click("服务器连接：已连接")
        try await harness.until(
            """
            (() => {
                const dialog = document.querySelector('dialog[open]');
                return dialog?.innerText.includes('服务器连接') && dialog.innerText.includes('webkit-agent')
                    && Array.from(dialog.querySelectorAll('button')).some(b => b.textContent.trim() === '完成' && b.getClientRects().length);
            })()
            """
        )
        try await harness.click("完成")
        try await harness.until("!document.querySelector('dialog[open]')")
        try await harness.until("document.querySelector('button[aria-label=\"Agent 设置\"]') !== null")
        _ = try await harness.web.evaluateJavaScript(
            """
            (()=>{const e=document.querySelector('.agent-chat');
            e.dispatchEvent(new WheelEvent('wheel',{deltaY:-300,bubbles:true}));
            e.scrollTop=230;e.dispatchEvent(new Event('scroll'));})()
            """)
        // 等待 content-visibility 与滚动容器布局稳定后再记录基线位置。
        try await harness.waitForScrollSettled(selector: ".agent-chat")
        let before =
            try await harness.web.evaluateJavaScript(
                "document.querySelector('.agent-chat').scrollTop") as! Double
        XCTAssertGreaterThan(before, 0)
        try await harness.click("选择模型")
        try await harness.until(
            "document.querySelector('[data-agent-model-switch=\"true\"]') !== null"
        )
        _ = try await harness.web.evaluateJavaScript(
            "document.querySelector('[data-agent-model-switch=\"true\"]')?.click()"
        )
        try await harness.until(
            "document.querySelector('[data-agent-model-group=\"fixture-provider\"] [data-agent-model-option=\"fixture-provider/fixture2\"]') !== null"
        )
        _ = try await harness.web.evaluateJavaScript(
            "document.querySelector('[data-agent-model-option=\"fixture-provider/fixture2\"]')?.click()"
        )
        try await harness.until(
            "document.querySelector('button[aria-label=\"选择模型\"]')?.textContent.includes('Fixture 2') === true"
        )
        _ = try await harness.web.evaluateJavaScript(
            "document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true }))"
        )
        // 负向观测窗口：停留 250ms 确认仅切换模型不会引起对话滚动位置迟到跳动。
        try await Task.sleep(for: .milliseconds(250))
        let after =
            try await harness.web.evaluateJavaScript(
                "document.querySelector('.agent-chat').scrollTop") as! Double
        XCTAssertEqual(
            after, before, accuracy: 2, "model-only updates must preserve the transcript reading position")
        try await harness.until("!document.body.textContent.includes('模型切换正在进行')")
        // Agent Settings opens as an in-app subpage (not a modal dialog) and returning preserves reading position.
        try await harness.click("Agent 设置")
        try await harness.until(
            "document.querySelector('[data-agent-settings=\"true\"]') !== null && !document.querySelector('dialog[open]')"
        )
        try await harness.click("返回对话")
        try await harness.until("document.querySelector('[data-agent-settings=\"true\"]') === null")
        // 负向观测窗口：停留 250ms 确认从 Agent 设置返回后对话滚动位置不会迟到跳动。
        try await Task.sleep(for: .milliseconds(250))
        let afterSettings =
            try await harness.web.evaluateJavaScript(
                "document.querySelector('.agent-chat').scrollTop") as! Double
        XCTAssertEqual(
            afterSettings, before, accuracy: 2,
            "returning from Agent Settings must preserve the transcript reading position")
        try await harness.capture(client.appendingPathComponent("test-artifacts/agent-webkit.png"))
        _ = try await harness.web.evaluateJavaScript(
            """
            (()=>{const e=document.querySelector('#agent-message [contenteditable]');
            e.textContent='保留这份草稿';
            e.dispatchEvent(new Event('input',{bubbles:true})); })()
            """)
        try await harness.until(
            "document.querySelector('#agent-message [contenteditable]').textContent==='保留这份草稿'")
        try await harness.waitForSnapshot(
            matching: {
                dictionary(dictionary($0["state"])["drafts"])["session"] as? String == "保留这份草稿"
            },
            description: "Agent draft durably committed"
        )
        harness.web.reload()
        try await harness.until(
            "document.querySelector('#agent-message [contenteditable]')?.textContent==='保留这份草稿'")
        try await harness.until("document.body.textContent.includes('binary✓')")
        harness.web.setFrameSize(NSSize(width: 420, height: 700))
        try await harness.until(
            "innerWidth === 420 && document.querySelector('dialog nav[aria-label=\"会话列表\"]') !== null"
        )
        try await harness.activateToolbar("new")
        try await harness.until("document.body.innerText.includes('想完成什么任务？')")
        try await harness.activateToolbar("sidebar")
        try await harness.until(
            "Array.from(document.querySelectorAll('dialog[open] nav[aria-label=\"会话列表\"] button')).some(button => button.textContent.trim() === 'Native Agent')"
        )
        try await harness.click("Native Agent")
        try await harness.until("!document.querySelector('dialog[open]')")
        try await harness.until("document.body.textContent.includes('binary✓')")
        try await harness.until("document.documentElement.scrollWidth<=420")
        try await harness.capture(client.appendingPathComponent("test-artifacts/agent-narrow-webkit.png"))
        _ = try await harness.web.evaluateJavaScript(
            """
            (() => { const input = document.querySelector('#agent-message [contenteditable]');
                input.textContent = '流式交互验收'; input.dispatchEvent(new Event('input', {bubbles:true}));
            })()
            """)
        try await harness.until("!document.querySelector('button[aria-label=发送]').disabled")
        try await harness.click("发送")
        let liveThought =
            "document.querySelector('[data-history-message=interactive-reply] button[aria-expanded]')"
        try await harness.until("\(liveThought)?.getAttribute('aria-expanded') === 'false'")
        _ = try await harness.web.evaluateJavaScript("\(liveThought).click()")
        try await harness.until("document.body.innerText.includes('继续。')")
        _ = try await harness.web.evaluateJavaScript("\(deniedRow).scrollIntoView(); \(deniedRow).click()")
        try await harness.until(
            "\(deniedRow)?.getAttribute('aria-expanded') === 'true' && \(deniedDetails)?.textContent.includes('没有本次操作的授权') && document.body.textContent.includes('继续。继续。')"
        )
        try await harness.click("停止")
        try await harness.until(
            "document.body.innerText.includes('已取消') && !document.body.innerText.includes('正在生成')")
        harness.web.setFrameSize(NSSize(width: 420, height: 300))
        try await harness.until("innerHeight === 300")
        _ = try await harness.web.evaluateJavaScript(
            "(()=>{ document.querySelector('#agent-message [contenteditable]')?.focus(); return true; })()")
        try await harness.until(
            """
            (()=>{ const input = document.querySelector('#agent-message [contenteditable]');
            const rect = input?.getBoundingClientRect();
            return Boolean(input && rect && document.activeElement === input && rect.top >= 0 && rect.bottom <= 300); })()
            """
        )
    }

    func testLargeHistoryCanOpenAndContinueInTheMacRuntime() async throws {
        _ = NSApplication.shared
        let native = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let data = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let core = try HostCore(
            dataRoot: data,
            builtins: native.deletingLastPathComponent().appendingPathComponent("dist/builtins"),
            launcher: native.appendingPathComponent(".build/c-core/process_launcher"),
            executable: testRuntimeExecutable(native: native),
            credentials: InMemoryCredentialStore())
        defer {
            core.shutdown()
            try? FileManager.default.removeItem(at: data)
        }
        _ = try await login(
            core, url: XCTUnwrap(ProcessInfo.processInfo.environment["SKYNET_TEST_GATEWAY"]),
            username: "fragment-history")
        let harness = WebHarness(core: core, entry: try XCTUnwrap(core.appCatalog.entries["agent"]))
        defer { harness.close() }
        try await harness.until("document.querySelector('button[aria-label=\"服务器连接：已连接\"]') !== null")
        try await harness.until(
            "Array.from(document.querySelectorAll('nav[aria-label=\"会话列表\"] button')).some(button => button.textContent.trim() === '大消息验收')"
        )
        try await harness.click("大消息验收")
        try await harness.until("document.body.innerText.includes('已记住代号青舟17。')")
        try await harness.until("document.querySelectorAll('[data-history-message]').length === 20")
        _ = try await harness.web.evaluateJavaScript(
            """
            (()=>{ const chat=document.querySelector('.agent-chat');
            chat.dispatchEvent(new WheelEvent('wheel',{deltaY:-300,bubbles:true}));
            chat.scrollTop=0; chat.dispatchEvent(new Event('scroll')); })()
            """)
        try await harness.until("document.querySelectorAll('[data-history-message]').length === 30")
        try await harness.until("document.querySelector('.agent-chat').scrollTop > 100")

        _ = try await harness.web.evaluateJavaScript(
            """
            (()=>{ const e=document.querySelector('#agent-message [contenteditable]');
            e.textContent='请回复约定的代号'; e.dispatchEvent(new Event('input',{bubbles:true})); })()
            """)
        try await harness.until("!document.querySelector('button[aria-label=发送]').disabled")
        try await harness.click("发送")
        try await harness.until("document.body.innerText.split('青舟17').length >= 3")
    }

    func testAppCenterCoversAndResponsiveAppCatalog() async throws {
        _ = NSApplication.shared
        let native = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let data = FileManager.default.temporaryDirectory.appendingPathComponent(
            "app-center-\(UUID().uuidString)")
        let core = try HostCore(
            dataRoot: data,
            builtins: native.deletingLastPathComponent().appendingPathComponent("dist/builtins"),
            launcher: native.appendingPathComponent(".build/c-core/process_launcher"),
            executable: testRuntimeExecutable(native: native),
            credentials: InMemoryCredentialStore())
        defer {
            core.shutdown()
            try? FileManager.default.removeItem(at: data)
        }
        _ = try await login(
            core, url: XCTUnwrap(ProcessInfo.processInfo.environment["SKYNET_TEST_GATEWAY"]),
            username: "app-center-test")
        let harness = WebHarness(core: core, entry: try XCTUnwrap(core.appCatalog.entries["app-center"]))
        defer { harness.close() }
        try await harness.until("document.querySelectorAll('[data-discover-app]').length === 3")
        try await harness.untilToolbar("refresh", labelContaining: "刷新")
        try await harness.until(
            """
            Array.from(document.querySelectorAll('[data-discover-app] img')).filter(image => image.complete && image.naturalWidth > 0).length === 2
                && document.querySelector('[data-discover-app="calendar"] [data-app-icon-tile="fallback"] svg') !== null
                && document.querySelector('[data-discover-app="calendar"]').innerText.includes('日历')
                && document.querySelectorAll('nav button[aria-label*="导航"]').length === 0
            """)
        let positions =
            "Array.from(document.querySelectorAll('[data-discover-app]'), item => item.getBoundingClientRect())"
        // Explore uses a two-column grouped grid at wide widths and collapses to a single column at narrow widths.
        try await harness.until(
            "(() => { const p = \(positions); return Math.abs(p[1].top - p[0].top) <= 2 && p[1].left > p[0].left; })()"
        )
        harness.web.setFrameSize(NSSize(width: 320, height: 640))
        try await harness.until(
            """
            \(positions)[1].top >= \(positions)[0].bottom
                && document.documentElement.scrollWidth <= innerWidth
            """)
        // The product page exposes permissions before showing the install confirmation.
        _ = try await harness.web.evaluateJavaScript(
            "document.querySelector('[data-discover-app=\"calendar\"] button:not([data-discover-action])')?.click()"
        )
        try await harness.until("document.body.innerText.includes('权限与隐私')")
        try await harness.click("获取")
        try await harness.until(
            "document.querySelector('[role=alertdialog]')?.innerText.includes('calendar.example.test') === true"
        )
        try await harness.click("取消")
        try await harness.until("document.querySelector('dialog[open]') === null")
        try await harness.click("获取")
        try await harness.until("document.querySelector('[role=alertdialog]') !== null")
        _ = try await harness.web.evaluateJavaScript(
            "Array.from(document.querySelectorAll('[role=alertdialog] button')).find(button => button.textContent.trim() === '获取').click()"
        )
        try await harness.until(
            "document.querySelector('dialog[open]') === null && document.body.innerText.includes('打开')")
        try await harness.click("返回探索")
        try await harness.until(
            "document.activeElement?.closest('[data-discover-app]')?.dataset.discoverApp === 'calendar'"
        )
        try await harness.activateToolbar("sidebar")
        try await harness.until("document.querySelector('dialog[open]') !== null")
        try await harness.click("已安装")
        try await harness.until("document.querySelector('dialog[open]') === null")
        try await harness.until("document.querySelector('[aria-label=\"已安装的应用\"]')?.innerText.includes('日历')")
        try await harness.activateToolbar("sidebar")
        try await harness.until("document.querySelector('dialog[open]') !== null")
        try await harness.click("探索")
        try await harness.until("document.querySelector('dialog[open]') === null")
        try await harness.until("document.querySelectorAll('[data-discover-app]').length === 3")

        // Discover search filters results, preserves query & focus across detail return, and clear restores catalog.
        _ = try await harness.web.evaluateJavaScript(
            """
            (() => {
                const search = document.querySelector('input[placeholder*="搜索"]');
                Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set.call(search, '日历');
                search.dispatchEvent(new Event('input', {bubbles:true}));
            })()
            """)
        try await harness.until("document.querySelectorAll('[data-discover-app]').length === 1")
        _ = try await harness.web.evaluateJavaScript(
            "document.querySelector('[data-discover-app=\"calendar\"] button:not([data-discover-action])')?.click()"
        )
        try await harness.until("document.body.innerText.includes('权限与隐私')")
        try await harness.click("返回探索")
        try await harness.until(
            """
            document.querySelector('input[placeholder*="搜索"]')?.value === '日历'
                && document.querySelectorAll('[data-discover-app]').length === 1
                && document.activeElement?.closest('[data-discover-app]')?.dataset.discoverApp === 'calendar'
            """)
        _ = try await harness.web.evaluateJavaScript(
            """
            (() => {
                const search = document.querySelector('input[placeholder*="搜索"]');
                Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set.call(search, '');
                search.dispatchEvent(new Event('input', {bubbles:true}));
            })()
            """)
        try await harness.until("document.querySelectorAll('[data-discover-app]').length === 3")

        try await harness.activateToolbar("sidebar")
        try await harness.until("document.querySelector('dialog[open]') !== null")
        try await harness.click("服务管理")
        try await harness.until("document.querySelector('dialog[open]') === null")
        try await harness.until("document.querySelectorAll('article').length === 6")
        try await harness.until(
            "document.body.innerText.includes('2 项待审申请')")

        // Status filter narrows to pending items and resets back to all.
        try await harness.click("查看待审")
        try await harness.until("document.querySelectorAll('article').length === 2")
        // 320px 窄屏下状态筛选折叠进 OverflowList 溢出菜单，需打开「筛选：待审」菜单再选「全部」，不能穿透点击 inert 隐藏项。
        try await harness.click("筛选：待审")
        try await harness.until(
            "Array.from(document.querySelectorAll('[role=menuitem]')).some(item => item.textContent.trim() === '全部')"
        )
        _ = try await harness.web.evaluateJavaScript(
            "Array.from(document.querySelectorAll('[role=menuitem]')).find(item => item.textContent.trim() === '全部').click()"
        )
        try await harness.until("document.querySelectorAll('article').length === 6")

        let buttons =
            "Array.from(document.querySelectorAll('article'), row => Array.from(row.querySelectorAll('button'), b => b.textContent.trim()).filter(Boolean).join(','))"
        try await harness.until(
            "JSON.stringify(\(buttons)) === JSON.stringify(['','停用,下架','批准,拒绝','','','批准,拒绝,启用,下架'])")

        // Service detail renders in the main pane (no drawer) with scoped sections, and returning preserves filter & focus.
        try await harness.click("查看 Agent 详情")
        try await harness.until(
            "document.querySelector('[data-service-detail=\"agent\"]')?.innerText.includes('运行状态') === true && document.querySelector('dialog[open]') === null"
        )
        try await harness.click("返回服务管理")
        try await harness.until(
            "document.querySelector('[data-service-detail]') === null && document.querySelectorAll('article').length === 6 && document.activeElement?.closest('[data-service-id]')?.dataset.serviceId === 'agent'"
        )
        try await harness.click("查看 已上架 详情")
        try await harness.until(
            "document.querySelector('[data-service-detail=\"update\"]') !== null && document.body.innerText.includes('正式服务') && document.body.innerText.includes('待审申请')"
        )
        try await harness.click("待审申请")
        try await harness.until(
            "document.querySelector('[data-service-scope=\"pending\"]')?.innerText.includes('版本更新待审批') === true"
        )
        try await harness.click("返回服务管理")
        try await harness.until("document.querySelectorAll('article').length === 6")

        try await harness.click("停用")
        try await harness.until("document.querySelector('[role=alertdialog]') !== null")
        _ = try await harness.web.evaluateJavaScript(
            "Array.from(document.querySelectorAll('[role=alertdialog] button')).find(b => b.textContent.trim() === '停用').click()"
        )
        try await harness.until(
            """
            \(buttons)[1] === '启用,下架' && (() => {
                const button = Array.from(document.querySelectorAll('article')[1].querySelectorAll('button')).find(b => b.textContent.trim() === '启用');
                return button != null && !button.disabled && button.getAttribute('aria-disabled') !== 'true';
            })()
            """)
        _ = try await harness.web.evaluateJavaScript(
            "Array.from(document.querySelectorAll('article')[1].querySelectorAll('button')).find(b => b.textContent.trim() === '启用')?.click()"
        )
        try await harness.until("\(buttons)[1] === '停用,下架'")
        try await harness.until("document.documentElement.scrollWidth <= innerWidth")
    }

    func testAppCenterPaginationLeaveGuardAndDetailOrder() async throws {
        _ = NSApplication.shared
        let native = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let data = FileManager.default.temporaryDirectory.appendingPathComponent(
            "app-center-polish-\(UUID().uuidString)")
        let core = try HostCore(
            dataRoot: data,
            builtins: native.deletingLastPathComponent().appendingPathComponent("dist/builtins"),
            launcher: native.appendingPathComponent(".build/c-core/process_launcher"),
            executable: testRuntimeExecutable(native: native),
            credentials: InMemoryCredentialStore())
        defer {
            core.shutdown()
            try? FileManager.default.removeItem(at: data)
        }
        _ = try await login(
            core, url: XCTUnwrap(ProcessInfo.processInfo.environment["SKYNET_TEST_GATEWAY"]),
            username: "app-center-polish")
        let harness = WebHarness(core: core, entry: try XCTUnwrap(core.appCatalog.entries["app-center"]))
        defer { harness.close() }

        // Explore starts with 24 items, expands to 26, opens #25 at non-zero scroll, checks single H1,
        // overview strip, aligned macOS groups, initial focus, and restores scroll + focus via both back button and narrow Drawer.
        try await harness.until("document.querySelectorAll('[data-discover-app]').length === 24")
        try await harness.click("显示更多（剩余 2 项）")
        try await harness.until("document.querySelectorAll('[data-discover-app]').length === 26")
        let scrolledBeforeOpen =
            try await harness.web.evaluateJavaScript(
                """
                (() => {
                    const row = document.querySelector('[data-discover-app="app-25"]');
                    row?.scrollIntoView({ block: 'center', behavior: 'instant' });
                    const scroller = row?.closest('.astryx-layout-content') ?? document.scrollingElement;
                    return scroller ? scroller.scrollTop : 0;
                })()
                """) as? Double ?? 0
        XCTAssertGreaterThan(scrolledBeforeOpen, 200)
        _ = try await harness.web.evaluateJavaScript(
            "document.querySelector('[data-discover-app=\"app-25\"] button:not([data-discover-action])')?.click()"
        )
        try await harness.until(
            """
            (() => {
                const text = document.body.innerText;
                const desc = '用于验证扩展应用 25 的单次简介展示与分页返回。';
                const occurrences = text.split(desc).length - 1;
                const permIdx = text.indexOf('权限与隐私');
                const idIdx = text.indexOf('应用标识');
                const h1Count = document.querySelectorAll('h1').length;
                const groups = Array.from(document.querySelectorAll('[data-app-detail="true"] [data-macos-group="true"]'));
                const lefts = groups.map(el => el.getBoundingClientRect().left);
                const rights = groups.map(el => el.getBoundingClientRect().right);
                const aligned = groups.length >= 3
                    && (Math.max(...lefts) - Math.min(...lefts)) <= 1.5
                    && (Math.max(...rights) - Math.min(...rights)) <= 1.5;
                const hasOverview = document.querySelector('[data-app-overview-strip="true"]') !== null;
                const initialFocused = document.activeElement?.textContent?.trim() === '返回探索';
                return occurrences === 1 && permIdx > 0 && idIdx > permIdx
                    && h1Count === 1 && aligned && hasOverview && initialFocused;
            })()
            """
        )
        try await harness.click("返回探索")
        try await harness.until(
            """
            (() => {
                const row = document.querySelector('[data-discover-app="app-25"]');
                const scroller = row?.closest('.astryx-layout-content') ?? document.scrollingElement;
                return document.querySelectorAll('[data-discover-app]').length === 26
                    && (scroller?.scrollTop ?? 0) > 200
                    && document.activeElement?.closest('[data-discover-app]')?.dataset.discoverApp === 'app-25';
            })()
            """
        )

        // Narrow Drawer return (375px) must wait for modal dialog close and restore both scrollTop and app-25 focus.
        harness.web.setFrameSize(NSSize(width: 375, height: 640))
        try await harness.until(
            "innerWidth <= 400 && document.querySelector('nav[aria-label=\"应用中心导航\"]:not(dialog *)') === null"
        )
        _ = try await harness.web.evaluateJavaScript(
            """
            (() => {
                const row = document.querySelector('[data-discover-app="app-25"]');
                row?.scrollIntoView({ block: 'center', behavior: 'instant' });
                row?.querySelector('button:not([data-discover-action])')?.click();
            })()
            """
        )
        try await harness.until(
            "document.querySelector('[data-app-detail=\"true\"][data-app-detail-id=\"app-25\"]') !== null && document.activeElement?.textContent?.trim() === '返回探索'"
        )
        try await harness.activateToolbar("sidebar")
        try await harness.until("document.querySelector('dialog[open]') !== null")
        _ = try await harness.web.evaluateJavaScript(
            """
            Array.from(document.querySelectorAll('dialog[open] nav[aria-label="应用中心导航"] button'))
                .find(b => b.textContent.trim().startsWith('探索'))?.click()
            """
        )
        try await harness.until(
            """
            (() => {
                const row = document.querySelector('[data-discover-app="app-25"]');
                const scroller = row?.closest('.astryx-layout-content') ?? document.scrollingElement;
                return document.querySelector('dialog[open]') === null
                    && document.querySelector('[data-app-detail]') === null
                    && (scroller?.scrollTop ?? 0) > 200
                    && document.activeElement?.closest('[data-discover-app]')?.dataset.discoverApp === 'app-25';
            })()
            """
        )

        // Restore wide desktop width and verify Installed grouped icons & inline Services filter pills.
        harness.web.setFrameSize(NSSize(width: 1280, height: 800))
        try await harness.until("innerWidth >= 1000")
        try await harness.click("已安装")
        try await harness.until(
            """
            document.querySelector('[data-app-center-section="installed"] [data-macos-group="true"]') !== null
                && document.querySelector('[data-installed-app="agent"] [data-app-icon-tile="artwork"]') !== null
            """
        )

        // Services expands to 26, displays all 5 status filters inline at wide width, opens #25, shows dirty badge,
        // guards unsaved parameter edits on leave, and keeps 26 + focus on return.
        try await harness.click("服务管理")
        try await harness.until("document.querySelectorAll('article[data-service-id]').length === 24")
        try await harness.until(
            """
            (() => {
                const group = document.querySelector('[aria-label="按状态筛选服务"]');
                if (!group) return false;
                const visible = Array.from(group.querySelectorAll('button'))
                    .filter(b => !b.closest('[inert]') && !b.closest('[aria-hidden="true"]'))
                    .map(b => b.innerText.trim());
                return ['全部', '待审', '运行中', '已停止', '需关注'].every(label => visible.includes(label));
            })()
            """
        )
        try await harness.click("显示更多（剩余 2 项）")
        try await harness.until("document.querySelectorAll('article[data-service-id]').length === 26")
        try await harness.click("查看 服务 25 详情")
        try await harness.until(
            """
            (() => {
                const detail = document.querySelector('[data-service-detail="svc-25"]');
                if (!detail) return false;
                const hasDuplicateScopeHeading = Array.from(detail.querySelectorAll('h2')).some(h => h.textContent.trim() === '正式服务');
                const groups = Array.from(detail.querySelectorAll('[data-macos-group="true"]'));
                const lefts = groups.map(el => el.getBoundingClientRect().left);
                const aligned = groups.length >= 2 && (Math.max(...lefts) - Math.min(...lefts)) <= 1.5;
                const initialFocused = document.activeElement?.textContent?.trim() === '返回服务管理';
                return !hasDuplicateScopeHeading && aligned && initialFocused && detail.innerText.includes('实例数');
            })()
            """
        )
        _ = try await harness.web.evaluateJavaScript(
            """
            (() => {
                const label = Array.from(document.querySelectorAll('label')).find(l => l.textContent.includes('实例数'));
                const input = label?.htmlFor ? document.getElementById(label.htmlFor) : document.querySelector('[data-service-detail="svc-25"] input');
                if (!input) return false;
                Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set.call(input, '7');
                input.dispatchEvent(new Event('input', { bubbles: true }));
                return true;
            })()
            """
        )
        try await harness.until(
            """
            (() => {
                const label = Array.from(document.querySelectorAll('label')).find(l => l.textContent.includes('实例数'));
                const input = label?.htmlFor ? document.getElementById(label.htmlFor) : document.querySelector('[data-service-detail="svc-25"] input');
                const dirtyBadge = document.querySelector('[data-service-dirty-badge="true"]')?.textContent?.trim();
                return input?.value === '7' && dirtyBadge === '未保存修改';
            })()
            """
        )
        try await harness.click("返回服务管理")
        try await harness.until(
            "document.querySelector('[role=alertdialog]')?.innerText.includes('放弃未保存的参数修改？') === true"
        )
        try await harness.click("继续编辑")
        try await harness.until(
            """
            (() => {
                if (document.querySelector('[role=alertdialog]') !== null) return false;
                const label = Array.from(document.querySelectorAll('label')).find(l => l.textContent.includes('实例数'));
                const input = label?.htmlFor ? document.getElementById(label.htmlFor) : document.querySelector('[data-service-detail="svc-25"] input');
                return input?.value === '7';
            })()
            """
        )
        try await harness.click("返回服务管理")
        try await harness.until(
            "document.querySelector('[role=alertdialog]')?.innerText.includes('放弃未保存的参数修改？') === true"
        )
        try await harness.click("放弃修改")
        try await harness.until(
            """
            document.querySelector('[data-service-detail]') === null
                && document.querySelectorAll('article[data-service-id]').length === 26
                && document.activeElement?.closest('[data-service-id]')?.dataset.serviceId === 'svc-25'
            """
        )
    }

    func testPackagedSettingsBridgeThemeAndResponsiveLayout() async throws {
        _ = NSApplication.shared
        let native = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let client = native.deletingLastPathComponent()
        let data = FileManager.default.temporaryDirectory.appendingPathComponent(
            "skynet-webkit-\(UUID().uuidString)")
        let core = try HostCore(
            dataRoot: data, builtins: client.appendingPathComponent("dist/builtins"),
            launcher: native.appendingPathComponent(".build/c-core/process_launcher"),
            executable: testRuntimeExecutable(native: native),
            credentials: InMemoryCredentialStore())
        _ = try await login(
            core, url: XCTUnwrap(ProcessInfo.processInfo.environment["SKYNET_TEST_GATEWAY"]),
            username: "settings")
        let entry = try XCTUnwrap(core.appCatalog.entries["settings"])
        let harness = WebHarness(core: core, entry: entry)
        defer {
            harness.close()
            core.shutdown()
            try? FileManager.default.removeItem(at: data)
        }
        try await harness.until("document.body.innerText.includes('外观与显示')")
        try await harness.until("typeof window.__skynetTransport?.postMessage === 'function'")
        try await harness.waitForPresentation(1)
        XCTAssertEqual(harness.presentations[0]["section"] as? String, "外观与显示")
        try await harness.untilToolbar("sidebar", labelContaining: "设置导航")
        try await harness.until(
            "document.documentElement.dataset.astryxTheme==='neutral'"
        )
        try await harness.until(
            "parseFloat(getComputedStyle(document.querySelector('.astryx-card')).borderRadius)>0")
        try await harness.click("深色")
        try await harness.until("document.documentElement.dataset.theme==='dark'")
        _ = try await harness.web.evaluateJavaScript(
            "document.querySelector('input[aria-label=\"暮色\"]').click()"
        )
        try await harness.until(
            "document.querySelector('input[aria-label=\"暮色\"]')?.checked === true"
        )
        // Verify Liquid Glass intensity slider renders at default 35, respects Reduce Transparency without overwriting saved value, and re-enables cleanly.
        try await harness.until(
            """
            (() => {
                const slider = document.querySelector('[data-glass-intensity-section] [role="slider"]');
                const valText = document.querySelector('[data-glass-intensity-value]')?.textContent ?? '';
                return Boolean(slider && slider.getAttribute('aria-valuemin') === '0' && slider.getAttribute('aria-valuemax') === '100' && slider.getAttribute('aria-valuenow') === '35' && valText.includes('35'));
            })()
            """
        )
        let glassA11yOk =
            try await harness.web.evaluateJavaScript(
                """
                (() => {
                    document.documentElement.dataset.reduceTransparency = 'true';
                    return true;
                })()
                """
            ) as? Bool
        XCTAssertEqual(glassA11yOk, true)
        try await harness.until(
            """
            document.querySelector('[data-glass-intensity-section] [role="slider"]')?.getAttribute('aria-disabled') === 'true'
                && document.querySelector('[data-glass-preview]')?.dataset.glassBlocked === 'true'
            """
        )
        _ = try await harness.web.evaluateJavaScript(
            "delete document.documentElement.dataset.reduceTransparency"
        )
        try await harness.until(
            """
            document.querySelector('[data-glass-intensity-section] [role="slider"]')?.getAttribute('aria-disabled') !== 'true'
                && document.querySelector('[data-glass-intensity-section] [role="slider"]')?.getAttribute('aria-valuenow') === '35'
                && document.querySelector('[data-glass-preview]')?.dataset.glassBlocked === 'false'
            """
        )
        // Verify HostCore preferences.set strictly rejects Bool/String/NaN/Infinity/out-of-range and persists 0..100 cleanly.
        let settingsLease = core.attach(appId: "settings") { _ in }
        defer { core.detach(settingsLease) }
        for badInput: [String: Any] in [
            ["glassIntensity": true],
            ["glassIntensity": false],
            ["glassIntensity": "50"],
            ["glassIntensity": -1],
            ["glassIntensity": 101],
            ["glassIntensity": NSNull()],
            ["glassIntensity": Double.nan],
            ["glassIntensity": Double.infinity],
        ] {
            let rejected = expectation(description: "invalid glassIntensity rejected")
            core.request(lease: settingsLease, kind: "preferences.set", input: badInput) { result in
                if case .success = result { XCTFail("Invalid glassIntensity accepted: \(badInput)") }
                rejected.fulfill()
            }
            await fulfillment(of: [rejected], timeout: TestTimeouts.short)
        }
        for (validVal, expectedBlur) in [
            (0, "18px"), (72, "35px"), (100, "40px"), (AccountPreferences.defaultGlassIntensity, "28px"),
        ] {
            let saved = expectation(description: "valid glassIntensity \(validVal) accepted")
            core.request(lease: settingsLease, kind: "preferences.set", input: ["glassIntensity": validVal]) {
                result in
                if case .failure(let err) = result {
                    XCTFail("Valid glassIntensity \(validVal) rejected: \(err)")
                }
                saved.fulfill()
            }
            await fulfillment(of: [saved], timeout: TestTimeouts.short)
            try await harness.until(
                "document.querySelector('[data-glass-intensity-section] [role=\"slider\"]')?.getAttribute('aria-valuenow') === '\(validVal)' && document.documentElement.dataset.glassIntensity === '\(validVal)' && getComputedStyle(document.documentElement).getPropertyValue('--skynet-pill-blur').trim() === '\(expectedBlur)'"
            )
        }
        try await harness.capture(client.appendingPathComponent("test-artifacts/settings-webkit.png"))
        harness.web.setFrameSize(NSSize(width: 420, height: 700))
        try await harness.until(
            "innerWidth === 420 && document.querySelector('dialog nav[aria-label=\"设置导航\"]') !== null && document.querySelector('[data-settings-content]').clientWidth <= innerWidth"
        )
        let overflowing =
            try await harness.web.evaluateJavaScript("document.documentElement.scrollWidth > 420") as? Bool
        XCTAssertEqual(overflowing, false)
        try await harness.activateToolbar("sidebar")
        try await harness.until(
            "document.querySelector('dialog[open]')?.innerText.includes('外观与显示') === true"
        )
        try await harness.activateToolbar("sidebar")
        try await harness.until("document.querySelector('dialog[open]') === null")
        try await harness.capture(client.appendingPathComponent("test-artifacts/settings-narrow-webkit.png"))
        harness.web.reload()
        try await harness.until(
            "document.body.innerText.includes('桌面壁纸') && document.documentElement.dataset.theme==='dark'")
        try await harness.waitForPresentation(2)
        XCTAssertEqual(harness.presentations[1]["section"] as? String, "外观与显示")
        XCTAssertEqual(harness.presentations[1]["dark"] as? Bool, true)
        try await harness.until(
            "window.__skynetInitialSnapshot.state.section==='appearance' && document.querySelector('[data-wallpaper-preview]').style.background.includes('data:image/webp;base64,') && document.querySelector('[data-wallpaper-preview]').style.background.includes('--wallpaper-') && document.querySelector('[data-glass-preview=\"true\"]')?.getAttribute('data-liquid-glass-region') === 'true'"
        )
        try await harness.until(
            "document.querySelector('input[role=switch]').parentElement.getBoundingClientRect().width>=28")
        harness.web.setFrameSize(NSSize(width: 240, height: 700))
        try await harness.until(
            "innerWidth === 240 && getComputedStyle(document.querySelector('[data-wallpaper-choices]')).gridTemplateColumns.split(' ').length===1"
        )
        try await harness.until(
            "document.querySelector('[data-settings-content]').scrollWidth <= document.querySelector('[data-settings-content]').clientWidth"
        )
        harness.web.setFrameSize(NSSize(width: 1200, height: 780))
        try await harness.until(
            "Array.from(document.querySelectorAll('nav[aria-label=\"设置导航\"] button')).some(b => !b.closest('dialog:not([open])') && b.getClientRects().length > 0 && b.textContent.trim() === '应用')"
        )
        try await harness.click("应用")
        try await harness.until(
            "document.querySelector('h1')?.textContent==='应用' && document.querySelector('ul[aria-label=\"内置\"]') !== null"
        )
        _ = try await harness.web.evaluateJavaScript(
            "Array.from(document.querySelectorAll('ul[aria-label=\"内置\"] li')).find(row => row.textContent.includes('设置')).querySelector('button')?.click()"
        )
        try await harness.until(
            "document.body.innerText.includes('共享动作') && document.body.innerText.includes('应用包大小') && !document.body.innerText.includes('构建')"
        )
        let appDetailLayout =
            try await harness.web.evaluateJavaScript(
                """
                (()=>{
                    const headings = Array.from(document.querySelectorAll('h1'));
                    const groups = Array.from(document.querySelectorAll('[data-app-detail=\"true\"] [data-macos-group=\"true\"]'));
                    const lefts = groups.map(el => el.getBoundingClientRect().left);
                    const rights = groups.map(el => el.getBoundingClientRect().right);
                    const maxLeftSpread = lefts.length ? Math.max(...lefts) - Math.min(...lefts) : 999;
                    const maxRightSpread = rights.length ? Math.max(...rights) - Math.min(...rights) : 999;
                    return {
                        h1Count: headings.length,
                        h1Text: headings[0]?.textContent?.trim() ?? '',
                        hasArtworkIcon: document.querySelector('[data-app-detail=\"true\"] [data-settings-app-icon=\"artwork\"]') !== null,
                        groupCount: groups.length,
                        maxLeftSpread,
                        maxRightSpread
                    };
                })()
                """) as? [String: Any]
        XCTAssertEqual(appDetailLayout?["h1Count"] as? Int, 1)
        XCTAssertEqual(appDetailLayout?["h1Text"] as? String, "设置")
        XCTAssertEqual(appDetailLayout?["hasArtworkIcon"] as? Bool, true)
        XCTAssertEqual(appDetailLayout?["groupCount"] as? Int, 5)
        XCTAssertLessThanOrEqual(appDetailLayout?["maxLeftSpread"] as? Double ?? 999, 1.0)
        XCTAssertLessThanOrEqual(appDetailLayout?["maxRightSpread"] as? Double ?? 999, 1.0)
        try await harness.click("返回应用")
        try await harness.until(
            "document.querySelector('h1')?.textContent==='应用' && document.activeElement?.closest('[data-settings-app]')?.dataset.settingsApp === 'settings'"
        )
        _ = try await harness.web.evaluateJavaScript(
            "Array.from(document.querySelectorAll('ul[aria-label=\"内置\"] li')).find(row => row.textContent.includes('设置')).querySelector('button')?.click()"
        )
        try await harness.until(
            "document.querySelector('[data-app-detail=\"true\"][data-app-detail-id=\"settings\"]') !== null")
        try await harness.click("应用")
        try await harness.until(
            "document.querySelector('h1')?.textContent==='应用' && document.activeElement?.closest('[data-settings-app]')?.dataset.settingsApp === 'settings'"
        )
        try await harness.activateToolbar("sidebar")
        try await harness.until(
            "(document.querySelector('nav[aria-label=\"设置导航\"]')?.getBoundingClientRect().width ?? 999) < 100"
        )
        try await harness.activateToolbar("sidebar")
        try await harness.until(
            "(document.querySelector('nav[aria-label=\"设置导航\"]')?.getBoundingClientRect().width ?? 0) >= 200"
        )
        try await harness.click("关于")
        try await harness.until(
            "document.querySelector('h1')?.textContent==='关于' && document.querySelector('button[aria-label=\"复制诊断信息\"]') !== null"
        )
        try await harness.until(
            "document.querySelector('button[aria-label=\"刷新版本\"]') !== null"
        )
        let aboutClean =
            try await harness.web.evaluateJavaScript(
                """
                (()=>{
                    const text=document.querySelector('[data-settings-content]')?.innerText ?? '';
                    return text.includes('Skynet Agent')
                        && text.includes('Gateway')
                        && !text.includes('独立进程隔离')
                        && !text.includes('Worker 隔离')
                        && !text.includes('支持分屏')
                        && !/\\+[0-9a-f]{12}/i.test(text);
                })()
                """) as? Bool
        XCTAssertEqual(aboutClean, true)
        let agent = WebHarness(core: core, entry: try XCTUnwrap(core.appCatalog.entries["agent"]))
        defer { agent.close() }
        try await agent.untilToolbar("new", labelContaining: "新建会话")
        try await agent.waitForPresentation(1)
        XCTAssertEqual(agent.presentations[0]["dark"] as? Bool, true)
        // Verify unified single sidebar toggle across Settings and Agent: SideNav never renders a second collapse button.
        let duplicateCollapseButtons =
            try await agent.web.evaluateJavaScript(
                "document.querySelectorAll('nav[aria-label=\"会话列表\"] button[aria-label*=\"收起\"], nav[aria-label=\"会话列表\"] button[aria-label*=\"展开\"]').length"
            ) as? Int
        XCTAssertEqual(duplicateCollapseButtons, 0)
        // Verify Settings SideNav also has zero duplicate heading/collapse button and zero bottom version card.
        let settingsNavClean =
            try await harness.web.evaluateJavaScript(
                """
                (()=>{
                    const nav=document.querySelector('nav[aria-label=\"设置导航\"]');
                    if(!nav)return false;
                    const hasDuplicateHeading=Array.from(nav.querySelectorAll('h1,h2,h3')).some(h=>h.textContent.trim()==='设置');
                    const hasCollapseBtn=nav.querySelector('button[aria-label*=\"收起\"], button[aria-label*=\"展开\"]')!==null;
                    const hasVersionFooter=nav.innerText.includes('macOS ·');
                    return !hasDuplicateHeading && !hasCollapseBtn && !hasVersionFooter;
                })()
                """) as? Bool
        XCTAssertEqual(settingsNavClean, true)
    }

    func testSettingsPermissionsEditorSingleSaveConflictAndFocus() async throws {
        _ = NSApplication.shared
        let native = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let client = native.deletingLastPathComponent()
        let gatewayURL = try XCTUnwrap(ProcessInfo.processInfo.environment["SKYNET_TEST_GATEWAY"])
        let data = FileManager.default.temporaryDirectory.appendingPathComponent(
            "skynet-webkit-\(UUID().uuidString)")
        let core = try HostCore(
            dataRoot: data, builtins: client.appendingPathComponent("dist/builtins"),
            launcher: native.appendingPathComponent(".build/c-core/process_launcher"),
            executable: testRuntimeExecutable(native: native),
            credentials: InMemoryCredentialStore())
        _ = try await login(core, url: gatewayURL, username: "permissions-super")
        let settingsEntry = try XCTUnwrap(core.appCatalog.entries["settings"])
        let agentEntry = try XCTUnwrap(core.appCatalog.entries["agent"])
        let harness = WebHarness(core: core, entry: settingsEntry)
        defer {
            harness.close()
            core.shutdown()
            try? FileManager.default.removeItem(at: data)
        }

        // 1. Apple HostCore boundary: non-settings app cannot call setPermissions, and legacy actions are rejected.
        let agentLease = core.attach(appId: agentEntry.manifest.id) { _ in }
        defer { core.detach(agentLease) }
        do {
            _ = try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<[String: Any], Error>) in
                core.request(
                    lease: agentLease,
                    kind: "user-management.setPermissions",
                    input: [
                        "user_id": "u-target",
                        "expected_system_role": "user",
                        "expected_app_admin_ids": ["app-center"],
                        "app_admin_changes": [["app_id": "agent", "enabled": true]],
                    ]
                ) { result in
                    continuation.resume(with: result)
                }
            }
            XCTFail("Expected non-settings app to be rejected from user-management.setPermissions")
        } catch {
            XCTAssertTrue(String(describing: error).contains("需要内置设置应用"))
        }

        let settingsLease = core.attach(appId: settingsEntry.manifest.id) { _ in }
        defer { core.detach(settingsLease) }
        for legacyKind in ["user-management.setSystemRole", "user-management.setAppAdmin"] {
            do {
                _ = try await withCheckedThrowingContinuation {
                    (continuation: CheckedContinuation<[String: Any], Error>) in
                    core.request(lease: settingsLease, kind: legacyKind, input: ["user_id": "u-target"]) {
                        result in
                        continuation.resume(with: result)
                    }
                }
                XCTFail("Expected removed action \(legacyKind) to be rejected")
            } catch {
                XCTAssertTrue(String(describing: error).contains("Unsupported bridge operation"))
            }
        }

        func fetchFixtureRequests(_ name: String) async throws -> (Int, [[String: Any]]) {
            let url = try XCTUnwrap(URL(string: "\(gatewayURL)/fixture/requests?name=\(name)"))
            let (raw, response) = try await URLSession.shared.data(from: url)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [String: Any])
            let count = json["count"] as? Int ?? 0
            let items = json["items"] as? [[String: Any]] ?? []
            return (count, items)
        }

        func pushPermissionsChanged() async throws {
            let url = try XCTUnwrap(URL(string: "\(gatewayURL)/fixture/push-permissions-changed"))
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            let (_, response) = try await URLSession.shared.data(for: req)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        }

        try await harness.until("document.body.innerText.includes('外观与显示')")
        try await harness.until("document.body.innerText.includes('用户管理')")
        try await harness.click("用户管理")
        try await harness.until(
            "document.querySelector('[data-user-row=\"u-target\"]') !== null && document.querySelector('[data-user-row=\"u-ops\"]') !== null"
        )

        let (writesBefore, _) = try await fetchFixtureRequests("UserManagementSetPermissionsReq")

        // 2. Open ops-admin: verify super_admin hides app list, downgrade restores explicit grants, cancel emits 0 writes & 0 toast & restores exact user_id focus.
        _ = try await harness.web.evaluateJavaScript(
            "document.querySelector('[data-edit-user=\"u-ops\"]')?.click()")
        try await harness.until(
            "document.querySelector('[data-permissions-editor=\"true\"][data-target-user=\"u-ops\"]') !== null"
        )
        _ = try await harness.web.evaluateJavaScript(
            "document.querySelector('input[type=\"radio\"][value=\"super_admin\"]')?.click()")
        try await harness.until(
            "document.querySelector('[data-super-admin-note=\"true\"]')?.textContent.includes('超级管理员拥有所有应用的管理权限') === true && document.querySelector('[data-app-permissions-group]') === null && document.querySelector('[data-permissions-dirty-badge=\"true\"]')?.textContent?.trim() === '未保存修改' && document.querySelector('[data-permissions-role-consequence=\"true\"]') !== null"
        )
        _ = try await harness.web.evaluateJavaScript(
            "document.querySelector('input[type=\"radio\"][value=\"admin\"]')?.click()")
        try await harness.until(
            """
            (()=>{
                const group=document.querySelector('[data-app-permissions-group]');
                if(!group)return false;
                const label=Array.from(group.querySelectorAll('label')).find(l=>l.textContent.includes('Agent'));
                const agent=label?.htmlFor ? document.getElementById(label.htmlFor) : null;
                return agent?.checked === true;
            })()
            """)
        _ = try await harness.web.evaluateJavaScript(
            """
            (()=>{
                const group=document.querySelector('[data-app-permissions-group]');
                const label=Array.from(group.querySelectorAll('label')).find(l=>l.textContent.includes('应用中心'));
                if(label?.htmlFor) document.getElementById(label.htmlFor)?.click();
            })()
            """)
        try await harness.until(
            "document.querySelector('[data-permissions-editor=\"true\"]')?.dataset.dirty === 'true'")
        let (writesWhileEditing, _) = try await fetchFixtureRequests("UserManagementSetPermissionsReq")
        XCTAssertEqual(writesWhileEditing, writesBefore)

        try await harness.click("取消")
        try await harness.until(
            "document.querySelector('[data-permissions-editor]') === null && document.querySelector('[data-edit-user=\"u-ops\"]') !== null"
        )
        let cancelCheck =
            try await harness.web.evaluateJavaScript(
                """
                ({
                    activeEditUser: document.activeElement?.getAttribute('data-edit-user') ?? null,
                    toastCount: document.querySelectorAll('[data-toast-id]').length
                })
                """) as? [String: Any]
        XCTAssertEqual(cancelCheck?["activeEditUser"] as? String, "u-ops")
        XCTAssertEqual(cancelCheck?["toastCount"] as? Int, 0)
        let (writesAfterCancel, _) = try await fetchFixtureRequests("UserManagementSetPermissionsReq")
        XCTAssertEqual(writesAfterCancel, writesBefore)

        // 3. Open skynet-test-user: verify 0px radio/checkbox left alignment, background refresh preserves draft, single Save sends role + explicit false + true.
        _ = try await harness.web.evaluateJavaScript(
            "document.querySelector('[data-edit-user=\"u-target\"]')?.click()")
        try await harness.until(
            "document.querySelector('[data-permissions-editor=\"true\"][data-target-user=\"u-target\"]') !== null"
        )
        let leftDelta =
            try await harness.web.evaluateJavaScript(
                """
                (()=>{
                    const radio=document.querySelector('input[type=\"radio\"]')?.parentElement;
                    const cb=document.querySelector('[data-app-permissions-group] input[type=\"checkbox\"]')?.parentElement;
                    if(!radio||!cb)return 999;
                    return Math.abs(radio.getBoundingClientRect().left - cb.getBoundingClientRect().left);
                })()
                """) as? Double
        XCTAssertLessThanOrEqual(leftDelta ?? 999, 1.5)

        _ = try await harness.web.evaluateJavaScript(
            """
            (()=>{
                document.querySelector('input[type=\"radio\"][value=\"admin\"]')?.click();
                const group=document.querySelector('[data-app-permissions-group]');
                const labels=Array.from(group.querySelectorAll('label'));
                const ac=labels.find(l=>l.textContent.includes('应用中心'));
                const ag=labels.find(l=>l.textContent.includes('Agent'));
                if(ac?.htmlFor) document.getElementById(ac.htmlFor)?.click();
                if(ag?.htmlFor) document.getElementById(ag.htmlFor)?.click();
            })()
            """)
        try await harness.until(
            "document.querySelector('[data-permissions-editor=\"true\"]')?.dataset.dirty === 'true'")

        // Trigger a real background UserManagementChangedNtf refresh while editor is open with unsaved draft.
        let (listsBeforePush, _) = try await fetchFixtureRequests("UserManagementListReq")
        try await pushPermissionsChanged()
        try await waitUntil(
            timeout: TestTimeouts.short,
            description: "后台权限变更推送触发 UserManagementListReq 刷新"
        ) {
            let (listsNow, _) = try await fetchFixtureRequests("UserManagementListReq")
            return listsNow > listsBeforePush
        }
        let (listsAfterPush, _) = try await fetchFixtureRequests("UserManagementListReq")
        XCTAssertGreaterThan(listsAfterPush, listsBeforePush)
        try await harness.until(
            "document.querySelector('[data-permissions-editor=\"true\"][data-target-user=\"u-target\"][data-dirty=\"true\"]') !== null"
        )

        try await harness.click("保存")
        try await harness.until(
            "document.querySelector('[data-permissions-editor]') === null && document.querySelector('[data-user-row=\"u-target\"]')?.innerText.includes('系统管理员') === true && document.querySelector('[data-user-row=\"u-target\"]')?.innerText.includes('Agent') === true"
        )
        let focusAfterSave =
            try await harness.web.evaluateJavaScript(
                "document.activeElement?.getAttribute('data-edit-user') ?? null") as? String
        XCTAssertEqual(focusAfterSave, "u-target")

        let (writesAfterSave, saveItems) = try await fetchFixtureRequests("UserManagementSetPermissionsReq")
        XCTAssertEqual(writesAfterSave, writesBefore + 1)
        let savedReq = try XCTUnwrap(saveItems.last)
        XCTAssertEqual(savedReq["user_id"] as? String, "u-target")
        XCTAssertEqual(savedReq["system_role"] as? String, "admin")
        let savedChanges = savedReq["app_admin_changes"] as? [[String: Any]] ?? []
        XCTAssertTrue(
            savedChanges.contains {
                ($0["app_id"] as? String) == "app-center" && ($0["enabled"] as? Bool) == false
            })
        XCTAssertTrue(
            savedChanges.contains { ($0["app_id"] as? String) == "agent" && ($0["enabled"] as? Bool) == true }
        )

        // 4. Short window 375x380 concurrent conflict: disables Save, scrolls alert automatically into view, reload latest & retry succeeds.
        // WebHarness 未聚焦窗口下 Astryx Toast 会暂停自动关闭计时器与退场过渡，切 375x380 矮窗前先关闭上一条通知避免遮挡右下角「保存」。
        try await harness.click("关闭通知")
        try await harness.until(
            """
            (()=>{
                if(document.visibilityState==='hidden'&&typeof document.getAnimations==='function'){
                    for(const anim of document.getAnimations()){
                        if(anim.effect?.getTiming().iterations!==Infinity&&anim.playState!=='finished'){
                            try{anim.finish();}catch{}
                        }
                    }
                }
                return !document.body.innerText.includes('已更新「skynet-test-user」的权限');
            })()
            """)
        harness.web.setFrameSize(NSSize(width: 375, height: 380))
        try await harness.until("innerWidth === 375 && innerHeight === 380")
        _ = try await harness.web.evaluateJavaScript(
            "document.querySelector('[data-edit-user=\"u-conflict\"]')?.click()")
        try await harness.until(
            "document.querySelector('[data-permissions-editor=\"true\"][data-target-user=\"u-conflict\"]') !== null"
        )
        _ = try await harness.web.evaluateJavaScript(
            """
            (()=>{
                const group=document.querySelector('[data-app-permissions-group]');
                const label=Array.from(group.querySelectorAll('label')).find(l=>l.textContent.includes('Agent'));
                if(label?.htmlFor) document.getElementById(label.htmlFor)?.click();
                const scroller=document.querySelector('[data-settings-content]')?.parentElement;
                if(scroller) scroller.scrollTop = scroller.scrollHeight;
            })()
            """)
        try await harness.click("保存")
        try await harness.until(
            "document.querySelector('[data-permissions-alert=\"true\"][data-alert-kind=\"conflict\"]') !== null"
        )
        let conflictInfo =
            try await harness.web.evaluateJavaScript(
                """
                (()=>{
                    const alert=document.querySelector('[data-permissions-alert=\"true\"]');
                    const rect=alert.getBoundingClientRect();
                    const saveBtn=Array.from(document.querySelectorAll('[data-permissions-actions] button')).find(b=>b.textContent.trim()==='保存');
                    const conflictHeadingCount = (alert.innerText.split('权限已被他人更新').length - 1);
                    return {
                        blocking: document.querySelector('[data-permissions-editor]')?.dataset.blocking === 'true',
                        saveDisabled: saveBtn?.disabled === true || saveBtn?.getAttribute('aria-disabled') === 'true',
                        inView: rect.top >= -2 && rect.bottom <= window.innerHeight + 2,
                        conflictHeadingCount
                    };
                })()
                """) as? [String: Any]
        XCTAssertEqual(conflictInfo?["blocking"] as? Bool, true)
        XCTAssertEqual(conflictInfo?["saveDisabled"] as? Bool, true)
        XCTAssertEqual(conflictInfo?["inView"] as? Bool, true)
        XCTAssertEqual(conflictInfo?["conflictHeadingCount"] as? Int, 1)

        // Clicking disabled Save during conflict must emit zero extra write requests.
        let (writesDuringConflict, _) = try await fetchFixtureRequests("UserManagementSetPermissionsReq")
        try await harness.click("保存", requireEnabled: false)
        // 负向观测窗口：等待 150ms 确认冲突态点击禁用的「保存」按钮不会发出异步写请求。
        try await Task.sleep(for: .milliseconds(150))
        let (writesAfterBlockedSave, _) = try await fetchFixtureRequests("UserManagementSetPermissionsReq")
        XCTAssertEqual(writesAfterBlockedSave, writesDuringConflict)

        try await harness.click("加载最新权限")
        try await harness.until(
            """
            (()=>{
                if(document.querySelector('[data-permissions-alert]') !== null)return false;
                const group=document.querySelector('[data-app-permissions-group]');
                const label=Array.from(group.querySelectorAll('label')).find(l=>l.textContent.includes('Agent'));
                const agent=label?.htmlFor ? document.getElementById(label.htmlFor) : null;
                return agent?.checked === true;
            })()
            """)
        _ = try await harness.web.evaluateJavaScript(
            """
            (()=>{
                const group=document.querySelector('[data-app-permissions-group]');
                const label=Array.from(group.querySelectorAll('label')).find(l=>l.textContent.includes('应用中心'));
                if(label?.htmlFor) document.getElementById(label.htmlFor)?.click();
            })()
            """)
        try await harness.click("保存")
        try await harness.until("document.querySelector('[data-permissions-editor]') === null")

        // 5. Uncertain timeout / write-result unknown: shows 保存结果待确认, blocks Save, reconciles via 核对最新权限.
        harness.web.setFrameSize(NSSize(width: 1200, height: 780))
        try await harness.until("innerWidth === 1200")
        _ = try await harness.web.evaluateJavaScript(
            "document.querySelector('[data-edit-user=\"u-uncertain\"]')?.click()")
        try await harness.until(
            "document.querySelector('[data-permissions-editor=\"true\"][data-target-user=\"u-uncertain\"]') !== null"
        )
        _ = try await harness.web.evaluateJavaScript(
            """
            (()=>{
                const group=document.querySelector('[data-app-permissions-group]');
                const label=Array.from(group.querySelectorAll('label')).find(l=>l.textContent.includes('Agent'));
                if(label?.htmlFor) document.getElementById(label.htmlFor)?.click();
            })()
            """)
        try await harness.click("保存")
        try await harness.until(
            "document.querySelector('[data-permissions-alert=\"true\"][data-alert-kind=\"uncertain\"]') !== null && document.querySelector('[data-permissions-editor]')?.dataset.blocking === 'true'"
        )
        try await harness.click("核对最新权限")
        try await harness.until(
            "document.querySelector('[data-permissions-editor]') === null && document.querySelector('[data-user-row=\"u-uncertain\"]')?.innerText.includes('Agent') === true"
        )
    }

    func testNativeAppWebViewInteractionBaseline() async throws {
        _ = NSApplication.shared
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let workspace = tests.appendingPathComponent("../../../../dist/workspace").standardizedFileURL
        config.setURLSchemeHandler(AppAssets(bundledWorkspace: workspace), forURLScheme: "skynet-host")
        config.userContentController.addUserScript(
            WKUserScript(
                source: """
                    const apps = [{id:'agent', name:'Agent', builtin:true}, {id:'settings', name:'设置', builtin:true}];
                    const snapshot = {
                        revision:1, user:{userId:'test', username:'测试', url:'http://localhost'}, apps, capabilities:{splitView:true},
                        preferences:{appearance:'light', wallpaper:'coast', reduceMotion:true},
                        workspace:{mode:'desktop', panes:[], recent:[], ratio:0.5, layouts:{wide:{desktop:['agent'], dock:['settings']}, narrow:{desktop:['agent'], dock:['settings']}}}
                    };
                    window.webkit = {messageHandlers:{workspace:{postMessage:async ({kind}) =>
                        kind === 'initial' ? snapshot : null}}};
                    """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let web = AppWebView(frame: NSRect(x: 0, y: 0, width: 1024, height: 780), configuration: config)
        defer { web.stopLoading() }
        XCTAssertFalse(web.allowsLinkPreview)
        XCTAssertFalse(web.allowsBackForwardNavigationGestures)
        XCTAssertFalse(web.allowsMagnification)
        XCTAssertFalse(web.configuration.preferences.javaScriptCanOpenWindowsAutomatically)
        XCTAssertFalse(web.configuration.preferences.isElementFullscreenEnabled)

        let menu = NSMenu(title: "Context")
        let reloadItem = NSMenuItem(title: "重新载入", action: nil, keyEquivalent: "")
        reloadItem.identifier = NSUserInterfaceItemIdentifier("WKMenuItemIdentifierReload")
        let downloadImg = NSMenuItem(title: "存储图像", action: nil, keyEquivalent: "")
        downloadImg.identifier = NSUserInterfaceItemIdentifier("WKMenuItemIdentifierDownloadImage")
        let copyItem = NSMenuItem(title: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "")
        copyItem.identifier = NSUserInterfaceItemIdentifier("WKMenuItemIdentifierCopy")
        let pasteItem = NSMenuItem(title: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "")
        pasteItem.identifier = NSUserInterfaceItemIdentifier("WKMenuItemIdentifierPaste")
        let inspectItem = NSMenuItem(title: "检查元素", action: nil, keyEquivalent: "")
        inspectItem.identifier = NSUserInterfaceItemIdentifier("WKMenuItemIdentifierInspectElement")
        menu.addItem(.separator())
        menu.addItem(reloadItem)
        menu.addItem(.separator())
        menu.addItem(copyItem)
        menu.addItem(.separator())
        menu.addItem(.separator())
        menu.addItem(downloadImg)
        menu.addItem(pasteItem)
        menu.addItem(inspectItem)
        menu.addItem(.separator())
        AppWebView.sanitizeContextMenu(menu)
        XCTAssertEqual(menu.items.map(\.title), ["拷贝", "", "粘贴"])

        web.load(URLRequest(url: URL(string: "skynet-host://workspace/index.html")!))
        let readyCondition = "document.querySelector('[data-launcher-button]') !== null"
        try await waitForWeb(web, readyCondition, description: "Workspace launcher rendered")
        let checks =
            try await web.evaluateJavaScript(
                """
                (() => {
                    const bodyStyle = getComputedStyle(document.body);
                    const label = document.querySelector('[data-drop-area="desktop"]');
                    const ctx = new MouseEvent('contextmenu', {bubbles: true, cancelable: true});
                    label.dispatchEvent(ctx);
                    const drag = new Event('dragstart', {bubbles: true, cancelable: true});
                    label.dispatchEvent(drag);
                    const saveKey = new KeyboardEvent('keydown', {key: 's', metaKey: true, bubbles: true, cancelable: true});
                    label.dispatchEvent(saveKey);
                    const selectAllKey = new KeyboardEvent('keydown', {key: 'a', metaKey: true, bubbles: true, cancelable: true});
                    label.dispatchEvent(selectAllKey);
                    return {
                        userSelect: bodyStyle.webkitUserSelect || bodyStyle.userSelect,
                        contextBlocked: ctx.defaultPrevented,
                        dragBlocked: drag.defaultPrevented,
                        saveBlocked: saveKey.defaultPrevented,
                        selectAllBlocked: selectAllKey.defaultPrevented
                    };
                })()
                """) as? [String: Any]
        XCTAssertEqual(checks?["userSelect"] as? String, "none")
        XCTAssertEqual(checks?["contextBlocked"] as? Bool, true)
        XCTAssertEqual(checks?["dragBlocked"] as? Bool, true)
        XCTAssertEqual(checks?["saveBlocked"] as? Bool, true)
        XCTAssertEqual(checks?["selectAllBlocked"] as? Bool, true)

        // macOS AppWebView 必须实现 runOpenPanelWith 以便网页 FileInput 打开原生文件选择框。
        let openPanelSelector = #selector(
            WKUIDelegate.webView(_:runOpenPanelWith:initiatedByFrame:completionHandler:))
        XCTAssertEqual(web.uiDelegate?.responds(to: openPanelSelector), true)
    }

    func testDockLiquidGlassStage1BDynamicsAndAccessibilityInRealWebKit() async throws {
        _ = NSApplication.shared
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let workspace = tests.appendingPathComponent("../../../../dist/workspace").standardizedFileURL
        config.setURLSchemeHandler(AppAssets(bundledWorkspace: workspace), forURLScheme: "skynet-host")
        config.userContentController.addUserScript(
            WKUserScript(
                source: """
                    const apps = [
                        {id:'agent', name:'Agent', version:'1.1.0', builtin:true, permissions:[], status:'running', pid:1, actions:{}},
                        {id:'settings', name:'设置', version:'1.0.0', builtin:true, permissions:[], status:'stopped', pid:0, actions:{}},
                        {id:'app-center', name:'应用中心', version:'1.0.0', builtin:true, permissions:[], status:'stopped', pid:0, actions:{}}
                    ];
                    window.__snapshot = {
                        revision: 1,
                        user: {userId:'u1', username:'tester', url:'http://127.0.0.1:18787'},
                        apps,
                        capabilities: {platform:'macos', splitView:true, installApplications:true, runtimeIsolation:'process'},
                        preferences: {appearance:'dark', wallpaper:'forest', reduceMotion:false},
                        workspace: {mode:'desktop', panes:[], recent:['agent'], ratio:0.5, layouts:{
                            wide:{desktop:['app-center'], dock:['agent', 'settings']},
                            narrow:{desktop:['app-center'], dock:['agent', 'settings']}
                        }}
                    };
                    window.__commands = [];
                    window.webkit = {messageHandlers:{workspace:{postMessage:async (message) => {
                        if (message.kind === 'initial') return window.__snapshot;
                        if (message.kind === 'command') {
                            window.__commands.push(message);
                            if ((message.name === 'dock' || message.name === 'undock') && message.input) {
                                const tier = message.input.tier || 'wide';
                                const appId = message.input.appId;
                                const before = message.input.beforeAppId || '';
                                const cur = window.__snapshot.workspace.layouts[tier];
                                const dock = cur.dock.filter(x => x !== appId);
                                const desktop = cur.desktop.filter(x => x !== appId);
                                const target = message.name === 'dock' ? dock : desktop;
                                const idx = before ? target.indexOf(before) : target.length;
                                target.splice(idx < 0 ? target.length : idx, 0, appId);
                                window.__snapshot = {
                                    ...window.__snapshot,
                                    revision: window.__snapshot.revision + 1,
                                    workspace: {
                                        ...window.__snapshot.workspace,
                                        layouts: {
                                            ...window.__snapshot.workspace.layouts,
                                            [tier]: {desktop, dock}
                                        }
                                    }
                                };
                                window.dispatchEvent(new CustomEvent('workspace:snapshot', {detail: window.__snapshot}));
                                return {accepted: true};
                            }
                        }
                        return null;
                    }}}};
                    """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 1024, height: 760), configuration: config)
        let window = hostInVisibleWindow(web)
        defer {
            window.orderOut(nil)
            web.stopLoading()
        }
        web.load(URLRequest(url: URL(string: "skynet-host://workspace/index.html")!))

        func until(_ expr: String, message: String) async throws {
            for _ in 0..<120 {
                if (try? await web.evaluateJavaScript(expr)) as? Bool == true { return }
                try await Task.sleep(for: .milliseconds(80))
            }
            let diag = try? await web.evaluateJavaScript(
                "JSON.stringify({hidden:document.hidden,vis:document.visibilityState,rt:document.documentElement.dataset.reduceTransparency,glass:document.querySelector('[data-drop-area=dock]')?.dataset.dockGlass,topGlass:document.querySelector('[data-liquid-glass-region]')?.dataset.glassRegionActive,canvasDisplay:document.querySelector('[data-dock-liquid-glass]')?.style.display,canvasW:document.querySelector('[data-dock-liquid-glass]')?.getBoundingClientRect().width})"
            )
            XCTFail("Timed out: \(message) diag=\(diag ?? "")")
        }

        // 1. Active Stage 1B WebGL Dock mounts cleanly on dark forest wallpaper
        try await until(
            """
            (() => {
                const dock = document.querySelector('[data-drop-area="dock"]');
                const canvas = document.querySelector('[data-dock-liquid-glass]');
                return Boolean(dock && dock.dataset.dockGlass === 'webgl' && canvas && getComputedStyle(canvas).display !== 'none');
            })()
            """,
            message: "Stage 1B Dock Liquid Glass mounted in real WebKit"
        )

        // 2. Native workspace:accessibility reduceTransparency=true hides entire glass surface immediately
        _ = try await web.evaluateJavaScript(
            "window.dispatchEvent(new CustomEvent('workspace:accessibility', {detail: {reduceTransparency: true}}))"
        )
        try await until(
            """
            (() => {
                const dock = document.querySelector('[data-drop-area="dock"]');
                const canvas = document.querySelector('[data-dock-liquid-glass]');
                return document.documentElement.dataset.reduceTransparency === 'true'
                    && dock?.dataset.dockGlass === undefined
                    && getComputedStyle(canvas).display === 'none';
            })()
            """,
            message: "workspace:accessibility reduceTransparency=true disables Dock Liquid Glass cleanly"
        )

        // 3. Toggling reduceTransparency back to false restores WebGL Liquid Glass cleanly at runtime
        _ = try await web.evaluateJavaScript(
            "window.dispatchEvent(new CustomEvent('workspace:accessibility', {detail: {reduceTransparency: false}}))"
        )
        try await until(
            """
            (() => {
                const dock = document.querySelector('[data-drop-area="dock"]');
                const canvas = document.querySelector('[data-dock-liquid-glass]');
                return document.documentElement.dataset.reduceTransparency === 'false'
                    && dock?.dataset.dockGlass === 'webgl'
                    && getComputedStyle(canvas).display !== 'none';
            })()
            """,
            message: "workspace:accessibility reduceTransparency=false restores Dock Liquid Glass cleanly"
        )

        // 4. Adding a Dock slot expands smoothly with ZERO adjacent button overlap & ZERO glass overflow,
        //    and settles to compact S1 2pt-pad canvas bounds (+4pt total).
        let dockWBefore =
            try await web.evaluateJavaScript(
                "document.querySelector('[data-drop-area=\"dock\"]')?.getBoundingClientRect().width ?? 0"
            ) as? Double ?? 0
        let expandMetrics =
            try await web.callAsyncJavaScript(
                """
                return await new Promise((resolve) => {
                    let maxOverlap = 0;
                    let maxOverflow = 0;
                    const t0 = performance.now();
                    window.__snapshot = {
                        ...window.__snapshot,
                        revision: window.__snapshot.revision + 1,
                        workspace: {
                            ...window.__snapshot.workspace,
                            layouts: {
                                wide: {desktop: [], dock: ['agent', 'settings', 'app-center']},
                                narrow: {desktop: [], dock: ['agent', 'settings', 'app-center']}
                            }
                        }
                    };
                    window.dispatchEvent(new CustomEvent('workspace:snapshot', {detail: window.__snapshot}));
                    const sample = () => {
                        const dock = document.querySelector('[data-drop-area="dock"]');
                        if (dock) {
                            const dr = dock.getBoundingClientRect();
                            const btns = Array.from(dock.querySelectorAll('[data-launcher-button]'))
                                .map((el) => ({ r: el.getBoundingClientRect(), op: parseFloat(getComputedStyle(el).opacity) }))
                                .filter((b) => b.r.width > 0.2 && b.op > 0.01)
                                .sort((a, b) => a.r.left - b.r.left);
                            for (let i = 0; i < btns.length; i++) {
                                maxOverflow = Math.max(maxOverflow, dr.left - btns[i].r.left, btns[i].r.right - dr.right);
                                if (i > 0) {
                                    maxOverlap = Math.max(maxOverlap, btns[i - 1].r.right - btns[i].r.left);
                                }
                            }
                        }
                        if (performance.now() - t0 >= 380) {
                            clearInterval(timer);
                            resolve({ maxOverlap, maxOverflow });
                        }
                    };
                    const timer = setInterval(sample, 16);
                    sample();
                });
                """,
                contentWorld: .page) as? [String: Any]
        XCTAssertLessThanOrEqual((expandMetrics?["maxOverlap"] as? Double) ?? 99, 0.5)
        XCTAssertLessThanOrEqual((expandMetrics?["maxOverflow"] as? Double) ?? 99, 0.5)
        try await until(
            """
            (() => {
                const dock = document.querySelector('[data-drop-area="dock"]');
                const canvas = document.querySelector('[data-dock-liquid-glass]');
                if (!dock || !canvas) return false;
                const dr = dock.getBoundingClientRect();
                const cr = canvas.getBoundingClientRect();
                return dock.dataset.dockGlass === 'webgl'
                    && dr.width > \(dockWBefore) + 50
                    && Math.abs(cr.width - (dr.width + 4)) < 2
                    && Math.abs(cr.height - (dr.height + 4)) < 2;
            })()
            """,
            message:
                "After slot expansion settles, WebGL S1 glass canvas matches exact 2pt-pad compact bounds"
        )

        // 5. Escape cancels an active desktop->Dock drag even when focus is on BODY,
        //    clears preview, releases pointer capture, and subsequent pointerup commits zero commands.
        _ = try await web.evaluateJavaScript(
            """
            window.__commands = [];
            window.__snapshot = {
                ...window.__snapshot,
                revision: window.__snapshot.revision + 1,
                workspace: {
                    ...window.__snapshot.workspace,
                    layouts: {
                        wide: {desktop: ['app-center'], dock: ['agent', 'settings']},
                        narrow: {desktop: ['app-center'], dock: ['agent', 'settings']}
                    }
                }
            };
            window.dispatchEvent(new CustomEvent('workspace:snapshot', {detail: window.__snapshot}));
            """
        )
        try await until(
            "document.querySelector('[data-drop-area=\"desktop\"] [data-launcher=\"app-center\"] [data-launcher-button]') !== null",
            message: "app-center returned to desktop before Escape drag test"
        )
        let escResult =
            try await web.callAsyncJavaScript(
                """
                return await new Promise((resolve) => {
                    const btn = document.querySelector('[data-drop-area="desktop"] [data-launcher="app-center"] [data-launcher-button]');
                    const root = document.querySelector('[data-layout-tier]');
                    const dock = document.querySelector('[data-drop-area="dock"]');
                    const br = btn.getBoundingClientRect();
                    const dr = dock.getBoundingClientRect();
                    const sx = br.left + br.width / 2, sy = br.top + br.height / 2;
                    const dx = dr.left + dr.width / 2, dy = dr.top + dr.height / 2;
                    btn.dispatchEvent(new PointerEvent('pointerdown', {bubbles: true, cancelable: true, pointerId: 11, isPrimary: true, button: 0, clientX: sx, clientY: sy}));
                    root.dispatchEvent(new PointerEvent('pointermove', {bubbles: true, cancelable: true, pointerId: 11, isPrimary: true, clientX: sx, clientY: sy + 20}));
                    root.dispatchEvent(new PointerEvent('pointermove', {bubbles: true, cancelable: true, pointerId: 11, isPrimary: true, clientX: dx, clientY: dy}));
                    setTimeout(() => {
                        const previewBeforeEsc = document.querySelector('[data-drag-preview]') !== null;
                        if (document.activeElement && document.activeElement !== document.body) {
                            document.activeElement.blur();
                        }
                        const activeTag = document.activeElement?.tagName ?? '';
                        document.body.dispatchEvent(new KeyboardEvent('keydown', {key: 'Escape', bubbles: true, cancelable: true}));
                        setTimeout(() => {
                            const previewAfterEsc = document.querySelector('[data-drag-preview]') !== null;
                            const capturedAfterEsc = root.hasPointerCapture(11);
                            root.dispatchEvent(new PointerEvent('pointerup', {bubbles: true, cancelable: true, pointerId: 11, isPrimary: true, button: 0, clientX: dx, clientY: dy}));
                            setTimeout(() => {
                                resolve({
                                    previewBeforeEsc,
                                    activeTag,
                                    previewAfterEsc,
                                    capturedAfterEsc,
                                    commandCount: window.__commands.length,
                                    dockIds: Array.from(document.querySelectorAll('[data-drop-area="dock"] [data-launcher]')).map(el => el.getAttribute('data-launcher'))
                                });
                            }, 80);
                        }, 60);
                    }, 80);
                });
                """,
                contentWorld: .page) as? [String: Any]
        XCTAssertEqual(escResult?["previewBeforeEsc"] as? Bool, true)
        XCTAssertEqual(escResult?["activeTag"] as? String, "BODY")
        XCTAssertEqual(escResult?["previewAfterEsc"] as? Bool, false)
        XCTAssertEqual(escResult?["capturedAfterEsc"] as? Bool, false)
        XCTAssertEqual(escResult?["commandCount"] as? Int, 0)
        XCTAssertEqual(escResult?["dockIds"] as? [String], ["agent", "settings"])

        // 6. Pre-threshold (<8px) press + Escape cancels without firing 'open' on mouseup/click,
        //    while subsequent normal mouse clicks and keyboard activation remain unaffected.
        let preThresholdResult =
            try await web.callAsyncJavaScript(
                """
                return await new Promise((resolve) => {
                    const btn = document.querySelector('[data-drop-area="desktop"] [data-launcher="app-center"] [data-launcher-button]');
                    const root = document.querySelector('[data-layout-tier]');
                    const br = btn.getBoundingClientRect();
                    const sx = br.left + br.width / 2, sy = br.top + br.height / 2;

                    // (a) Press, move 3px (<8px threshold), press Escape, release + click on same button -> must NOT open
                    window.__commands = [];
                    btn.dispatchEvent(new PointerEvent('pointerdown', {bubbles: true, cancelable: true, pointerId: 12, isPrimary: true, button: 0, clientX: sx, clientY: sy}));
                    root.dispatchEvent(new PointerEvent('pointermove', {bubbles: true, cancelable: true, pointerId: 12, isPrimary: true, clientX: sx + 3, clientY: sy + 2}));
                    document.body.dispatchEvent(new KeyboardEvent('keydown', {key: 'Escape', bubbles: true, cancelable: true}));
                    btn.dispatchEvent(new PointerEvent('pointerup', {bubbles: true, cancelable: true, pointerId: 12, isPrimary: true, button: 0, clientX: sx + 3, clientY: sy + 2}));
                    btn.dispatchEvent(new MouseEvent('click', {bubbles: true, cancelable: true, detail: 1, button: 0, clientX: sx + 3, clientY: sy + 2}));
                    const afterEscCancelCount = window.__commands.length;

                    // (b) Immediate next normal mouse click -> must open normally
                    window.__commands = [];
                    btn.dispatchEvent(new PointerEvent('pointerdown', {bubbles: true, cancelable: true, pointerId: 13, isPrimary: true, button: 0, clientX: sx, clientY: sy}));
                    btn.dispatchEvent(new PointerEvent('pointerup', {bubbles: true, cancelable: true, pointerId: 13, isPrimary: true, button: 0, clientX: sx, clientY: sy}));
                    btn.dispatchEvent(new MouseEvent('click', {bubbles: true, cancelable: true, detail: 1, button: 0, clientX: sx, clientY: sy}));
                    const afterNormalClickCmd = window.__commands[0]?.name ?? null;

                    // (c) Pre-threshold Escape + release outside (no click), then keyboard activation (detail=0) -> must open
                    window.__commands = [];
                    btn.dispatchEvent(new PointerEvent('pointerdown', {bubbles: true, cancelable: true, pointerId: 14, isPrimary: true, button: 0, clientX: sx, clientY: sy}));
                    document.body.dispatchEvent(new KeyboardEvent('keydown', {key: 'Escape', bubbles: true, cancelable: true}));
                    root.dispatchEvent(new PointerEvent('pointerup', {bubbles: true, cancelable: true, pointerId: 14, isPrimary: true, button: 0, clientX: 5, clientY: 5}));
                    btn.dispatchEvent(new MouseEvent('click', {bubbles: true, cancelable: true, detail: 0}));
                    const afterKeyboardCmd = window.__commands[0]?.name ?? null;

                    // (d) Pre-threshold Escape + release outside (no click), then next normal mouse click -> must open
                    window.__commands = [];
                    btn.dispatchEvent(new PointerEvent('pointerdown', {bubbles: true, cancelable: true, pointerId: 15, isPrimary: true, button: 0, clientX: sx, clientY: sy}));
                    document.body.dispatchEvent(new KeyboardEvent('keydown', {key: 'Escape', bubbles: true, cancelable: true}));
                    root.dispatchEvent(new PointerEvent('pointerup', {bubbles: true, cancelable: true, pointerId: 15, isPrimary: true, button: 0, clientX: 5, clientY: 5}));
                    btn.dispatchEvent(new PointerEvent('pointerdown', {bubbles: true, cancelable: true, pointerId: 16, isPrimary: true, button: 0, clientX: sx, clientY: sy}));
                    btn.dispatchEvent(new PointerEvent('pointerup', {bubbles: true, cancelable: true, pointerId: 16, isPrimary: true, button: 0, clientX: sx, clientY: sy}));
                    btn.dispatchEvent(new MouseEvent('click', {bubbles: true, cancelable: true, detail: 1, button: 0, clientX: sx, clientY: sy}));
                    const afterReleaseOutsideThenClickCmd = window.__commands[0]?.name ?? null;

                    resolve({
                        afterEscCancelCount,
                        afterNormalClickCmd,
                        afterKeyboardCmd,
                        afterReleaseOutsideThenClickCmd,
                    });
                });
                """,
                contentWorld: .page) as? [String: Any]
        XCTAssertEqual(preThresholdResult?["afterEscCancelCount"] as? Int, 0)
        XCTAssertEqual(preThresholdResult?["afterNormalClickCmd"] as? String, "open")
        XCTAssertEqual(preThresholdResult?["afterKeyboardCmd"] as? String, "open")
        XCTAssertEqual(preThresholdResult?["afterReleaseOutsideThenClickCmd"] as? String, "open")
    }

    func testSettingsAppDetailLongListFocusAndDrawerReturn() async throws {
        _ = NSApplication.shared
        let native = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let client = native.deletingLastPathComponent()
        let dataRoot = FileManager.default.temporaryDirectory.appendingPathComponent(
            "skynet-settings-longlist-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dataRoot) }
        let catalog = try AppCatalog(
            root: dataRoot, builtins: client.appendingPathComponent("dist/builtins"))
        let settingsEntry = try XCTUnwrap(catalog.entries["settings"])

        final class LongListSettingsBridge: NSObject, WKScriptMessageHandler {
            weak var web: WKWebView?
            var reduceMotion = false
            func makeSnapshot() -> [String: Any] {
                var apps: [[String: Any]] = [
                    [
                        "id": "agent", "name": "Agent", "version": "1.13.10", "source": "builtin",
                        "size": 2_516_582, "permissions": ["gateway", "user.identity"],
                        "networkOrigins": [], "status": "running", "pid": 1001, "actions": [:],
                    ],
                    [
                        "id": "app-center", "name": "应用中心", "version": "2.6.6", "source": "builtin",
                        "size": 1_684_275, "permissions": ["gateway"],
                        "networkOrigins": [], "status": "running", "pid": 1002, "actions": [:],
                    ],
                    [
                        "id": "settings", "name": "设置", "version": "1.5.5", "source": "builtin",
                        "size": 1_245_184, "permissions": ["host.preferences", "user.identity"],
                        "networkOrigins": [], "status": "running", "pid": 1003,
                        "actions": ["navigation.open": ["title": "打开设置分类"]],
                    ],
                ]
                for idx in 1...37 {
                    let padded = String(format: "%02d", idx)
                    apps.append([
                        "id": "ext-app-\(padded)",
                        "name": "扩展工作流应用 \(padded)",
                        "version": "1.0.\(idx)",
                        "description": "用于验证长列表滚动位置、返回按钮与抽屉返回焦点的扩展应用 \(padded)。",
                        "source": "catalog",
                        "distributor": "apps.internal.skynet.dev",
                        "size": 1_048_576 + idx * 4096,
                        "permissions": ["gateway", "user.identity"],
                        "networkOrigins": ["https://ext-\(padded).internal.skynet.dev"],
                        "status": idx == 28 ? "failed" : "stopped",
                        "error": idx == 28 ? "模拟连接中断" : "",
                        "pid": 0,
                        "actions": ["run.check": ["title": "执行检查"]],
                    ])
                }
                return [
                    "appId": "settings",
                    "generation": 1,
                    "revision": 2,
                    "systemRole": "user",
                    "user": [
                        "userId": "u-long", "username": "long-list-user", "url": "http://127.0.0.1:18787",
                    ],
                    "preferences": [
                        "appearance": "light",
                        "wallpaper": "forest",
                        "reduceMotion": reduceMotion,
                        "glassIntensity": 35,
                    ],
                    "capabilities": [
                        "platform": "macos",
                        "splitView": true,
                        "installApplications": true,
                        "runtimeIsolation": "process",
                    ],
                    "state": ["section": "apps"],
                    "apps": apps,
                ]
            }
            func emit(_ payload: [String: Any]) {
                guard let data = try? JSONSerialization.data(withJSONObject: payload),
                    let json = String(data: data, encoding: .utf8)
                else { return }
                web?.evaluateJavaScript(
                    "window.dispatchEvent(new CustomEvent('skynet:message',{detail:\(json)}))")
            }
            func pushSnapshot() {
                emit(["kind": "snapshot", "value": makeSnapshot()])
            }
            func userContentController(
                _ controller: WKUserContentController, didReceive message: WKScriptMessage
            ) {
                guard let body = message.body as? [String: Any],
                    let kind = body["kind"] as? String,
                    let reqId = body["requestId"] as? String
                else { return }
                switch kind {
                case "snapshot":
                    emit(["kind": "reply", "requestId": reqId, "value": makeSnapshot()])
                default:
                    emit(["kind": "reply", "requestId": reqId, "value": [:]])
                }
            }
        }

        let bridge = LongListSettingsBridge()
        let snapData = try JSONSerialization.data(withJSONObject: bridge.makeSnapshot())
        let snapJSON = try XCTUnwrap(String(data: snapData, encoding: .utf8))
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(AppAssets(entry: settingsEntry), forURLScheme: "skynet-app")
        config.userContentController.add(bridge, name: "skynet")
        config.userContentController.addUserScript(
            WKUserScript(
                source: """
                    window.__skynetPresentationId = 'p-long-list';
                    window.__skynetInitialSnapshot = \(snapJSON);
                    window.__skynetTransport = {
                        postMessage(payload) { window.webkit.messageHandlers.skynet.postMessage(payload); }
                    };
                    (() => {
                        const root = document.documentElement;
                        root.dataset.astryxTheme = 'neutral';
                        root.dataset.theme = 'light';
                        root.dataset.reduceMotion = 'false';
                        root.dataset.reduceTransparency = 'false';
                    })();
                    """,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            )
        )
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 1280, height: 756), configuration: config)
        let window = hostInVisibleWindow(web)
        bridge.web = web
        defer {
            config.userContentController.removeScriptMessageHandler(forName: "skynet")
            web.stopLoading()
            window.orderOut(nil)
            window.contentView = nil
        }
        web.load(URLRequest(url: URL(string: "skynet-app://settings/ui/index.html")!))

        func waitJS(_ expr: String, description: String) async throws {
            try await waitUntil(
                timeout: TestTimeouts.standard,
                description: description,
                diagnostics: {
                    (try? await web.evaluateJavaScript(
                        """
                        JSON.stringify({
                            h1: document.querySelector('h1')?.textContent ?? null,
                            detail: document.querySelector('[data-app-detail]')?.getAttribute('data-app-detail-id') ?? null,
                            dialogOpen: document.querySelector('dialog[open]') !== null,
                            activeTag: document.activeElement?.tagName ?? null,
                            activeText: document.activeElement?.textContent?.trim()?.slice(0, 40) ?? null,
                            activeApp: document.activeElement?.closest('[data-settings-app]')?.dataset.settingsApp ?? null,
                            scrollTop: document.querySelector('[data-settings-content]')?.parentElement?.scrollTop ?? -1
                        })
                        """
                    )) as? String ?? ""
                },
                condition: {
                    (try? await web.evaluateJavaScript(expr)) as? Bool == true
                }
            )
        }

        let targetAppId = "ext-app-28"
        try await waitJS(
            "document.querySelector('[data-settings-app=\"\(targetAppId)\"] button') !== null",
            description: "40 apps list rendered"
        )

        // Scroll far down so scrollTop is meaningfully non-zero, then focus & activate target row via keyboard semantics.
        let initialScroll =
            try await web.evaluateJavaScript(
                """
                (() => {
                    const row = document.querySelector('[data-settings-app="\(targetAppId)"]');
                    const scroller = document.querySelector('[data-settings-content]')?.parentElement;
                    row.scrollIntoView({ block: 'center', behavior: 'instant' });
                    const saved = scroller.scrollTop;
                    const btn = row.querySelector('button');
                    btn.focus({ preventScroll: true });
                    btn.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true, detail: 0 }));
                    return saved;
                })()
                """) as? Double ?? 0
        XCTAssertGreaterThan(
            initialScroll, 500, "Expected non-zero long-list scrollTop before opening detail")

        // Verify initial focus inside AppDetail lands on "返回应用" (not BODY).
        try await waitJS(
            "document.querySelector('[data-app-detail=\"true\"][data-app-detail-id=\"\(targetAppId)\"]') !== null && document.activeElement?.tagName === 'BUTTON' && document.activeElement?.textContent?.trim() === '返回应用'",
            description: "AppDetail mounted with initial focus on 返回应用"
        )

        // Path 1: Return via focused "返回应用" button (keyboard activation) -> restores scrollTop + row focus.
        _ = try await web.evaluateJavaScript(
            "document.activeElement.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true, detail: 0 }))"
        )
        try await waitJS(
            "document.querySelector('h1')?.textContent === '应用' && document.activeElement?.closest('[data-settings-app]')?.dataset.settingsApp === '\(targetAppId)'",
            description: "Path 1 (back button) restored exact row focus"
        )
        let scrollAfterBack =
            try await web.evaluateJavaScript(
                "document.querySelector('[data-settings-content]')?.parentElement?.scrollTop ?? -1")
            as? Double ?? -1
        XCTAssertEqual(scrollAfterBack, initialScroll, accuracy: 2.0)

        // Subsequent keyboard action on focused row immediately re-opens exact same AppDetail!
        _ = try await web.evaluateJavaScript(
            "document.activeElement.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true, detail: 0 }))"
        )
        try await waitJS(
            "document.querySelector('[data-app-detail=\"true\"][data-app-detail-id=\"\(targetAppId)\"]') !== null && document.activeElement?.textContent?.trim() === '返回应用'",
            description: "Keyboard reactivation re-opened AppDetail"
        )

        // Path 2: Return via wide sidebar "应用" button -> restores scrollTop + row focus.
        _ = try await web.evaluateJavaScript(
            """
            Array.from(document.querySelectorAll('nav[aria-label="设置导航"] button'))
                .find(b => !b.closest('dialog') && b.textContent.includes('应用'))?.click()
            """)
        try await waitJS(
            "document.querySelector('h1')?.textContent === '应用' && document.activeElement?.closest('[data-settings-app]')?.dataset.settingsApp === '\(targetAppId)'",
            description: "Path 2 (wide sidebar) restored exact row focus"
        )
        let scrollAfterSidebar =
            try await web.evaluateJavaScript(
                "document.querySelector('[data-settings-content]')?.parentElement?.scrollTop ?? -1")
            as? Double ?? -1
        XCTAssertEqual(scrollAfterSidebar, initialScroll, accuracy: 2.0)

        // Path 3A & 3B: Narrow Drawer return at 375px (normal motion) and 420px (reduceMotion: true).
        for (width, reduced) in [(CGFloat(375), false), (CGFloat(420), true)] {
            bridge.reduceMotion = reduced
            bridge.pushSnapshot()
            web.setFrameSize(NSSize(width: width, height: 700))
            try await waitJS(
                "innerWidth === \(Int(width)) && document.documentElement.dataset.reduceMotion === '\(reduced ? "true" : "false")' && document.querySelector('nav[aria-label=\"设置导航\"]:not(dialog *)') === null",
                description: "Resized to narrow \(Int(width))px (reduceMotion=\(reduced))"
            )
            let narrowScroll =
                try await web.evaluateJavaScript(
                    """
                    (() => {
                        const row = document.querySelector('[data-settings-app="\(targetAppId)"]');
                        const scroller = document.querySelector('[data-settings-content]')?.parentElement;
                        row.scrollIntoView({ block: 'center', behavior: 'instant' });
                        const saved = scroller.scrollTop;
                        row.querySelector('button').click();
                        return saved;
                    })()
                    """) as? Double ?? 0
            XCTAssertGreaterThan(narrowScroll, 500, "Expected non-zero narrow scrollTop at \(Int(width))px")
            try await waitJS(
                "document.querySelector('[data-app-detail=\"true\"][data-app-detail-id=\"\(targetAppId)\"]') !== null && document.activeElement?.textContent?.trim() === '返回应用'",
                description: "Narrow AppDetail focused 返回应用 at \(Int(width))px"
            )
            // Open narrow SettingsDrawer via host toolbar event, then click "应用" inside the modal drawer.
            _ = try await web.evaluateJavaScript(
                "window.dispatchEvent(new CustomEvent('skynet:toolbar', {detail: {id: 'sidebar', presentationId: 'p-long-list'}}));"
            )
            try await waitJS(
                "document.querySelector('dialog[open]') !== null",
                description: "Narrow SettingsDrawer opened at \(Int(width))px"
            )
            _ = try await web.evaluateJavaScript(
                """
                Array.from(document.querySelectorAll('dialog[open] nav[aria-label="设置导航"] button'))
                    .find(b => b.textContent.includes('应用'))?.click()
                """)
            // Wait for Drawer native modal close + focus restoration to exact list row (never BODY).
            try await waitJS(
                "document.querySelector('dialog[open]') === null && document.querySelector('h1')?.textContent === '应用' && document.activeElement?.closest('[data-settings-app]')?.dataset.settingsApp === '\(targetAppId)'",
                description:
                    "Path 3 (narrow Drawer \(Int(width))px reduceMotion=\(reduced)) restored exact row focus after modal close"
            )
            let restoredNarrowScroll =
                try await web.evaluateJavaScript(
                    "document.querySelector('[data-settings-content]')?.parentElement?.scrollTop ?? -1")
                as? Double
                ?? -1
            XCTAssertEqual(restoredNarrowScroll, narrowScroll, accuracy: 2.0)

            // Verify immediate keyboard follow-up works on the restored row button.
            _ = try await web.evaluateJavaScript(
                "document.activeElement.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true, detail: 0 }))"
            )
            try await waitJS(
                "document.querySelector('[data-app-detail=\"true\"][data-app-detail-id=\"\(targetAppId)\"]') !== null && document.activeElement?.textContent?.trim() === '返回应用'",
                description: "Subsequent keyboard activation worked after Drawer return at \(Int(width))px"
            )
            // Return cleanly to list for next iteration.
            _ = try await web.evaluateJavaScript("document.activeElement.click()")
            try await waitJS(
                "document.querySelector('h1')?.textContent === '应用'",
                description: "Returned to list after keyboard verification at \(Int(width))px"
            )
        }
    }

    func testAppCenterInstalledLongListMoreTriggerFocusAndReturn() async throws {
        _ = NSApplication.shared
        let native = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let client = native.deletingLastPathComponent()
        let dataRoot = FileManager.default.temporaryDirectory.appendingPathComponent(
            "skynet-appcenter-installed-focus-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dataRoot) }
        let catalog = try AppCatalog(
            root: dataRoot, builtins: client.appendingPathComponent("dist/builtins"))
        let appCenterEntry = try XCTUnwrap(catalog.entries["app-center"])

        final class InstalledLongListBridge: NSObject, WKScriptMessageHandler {
            weak var web: WKWebView?
            var openedApps: [String] = []
            func makeSnapshot() -> [String: Any] {
                var apps: [[String: Any]] = [
                    [
                        "id": "agent", "name": "Agent", "version": "1.13.10", "source": "builtin",
                        "size": 2_516_582, "permissions": ["gateway", "user.identity"],
                        "networkOrigins": [], "status": "running", "pid": 1001, "actions": [:],
                    ],
                    [
                        "id": "app-center", "name": "应用中心", "version": "2.6.7", "source": "builtin",
                        "size": 1_684_275, "permissions": ["user.identity", "host.apps"],
                        "networkOrigins": [], "status": "running", "pid": 1002, "actions": [:],
                    ],
                    [
                        "id": "settings", "name": "设置", "version": "1.5.5", "source": "builtin",
                        "size": 1_245_184, "permissions": ["host.preferences", "user.identity"],
                        "networkOrigins": [], "status": "running", "pid": 1003, "actions": [:],
                    ],
                ]
                for idx in 1...27 {
                    let padded = String(format: "%02d", idx)
                    apps.append([
                        "id": "inst-\(padded)",
                        "name": "扩展应用 \(padded)",
                        "version": "1.0.\(idx)",
                        "description": "用于验证已安装长列表分页、搜索词、滚动与更多操作按钮焦点恢复 \(padded)。",
                        "source": "catalog",
                        "distributor": "http://127.0.0.1:18787",
                        "digest": "digest-inst-\(padded)",
                        "size": 524_288 + idx * 1024,
                        "permissions": ["gateway"],
                        "networkOrigins": [],
                        "status": "stopped",
                        "pid": 0,
                        "actions": [:],
                    ])
                }
                return [
                    "appId": "app-center",
                    "generation": 1,
                    "revision": 2,
                    "systemRole": "user",
                    "user": [
                        "userId": "u-inst", "username": "inst-user", "url": "http://127.0.0.1:18787",
                    ],
                    "preferences": [
                        "appearance": "light",
                        "wallpaper": "forest",
                        "reduceMotion": false,
                        "glassIntensity": 35,
                    ],
                    "capabilities": [
                        "platform": "macos",
                        "splitView": true,
                        "installApplications": true,
                        "runtimeIsolation": "process",
                    ],
                    "state": ["revision": 1],
                    "apps": apps,
                ]
            }
            func emit(_ payload: [String: Any]) {
                guard let data = try? JSONSerialization.data(withJSONObject: payload),
                    let json = String(data: data, encoding: .utf8)
                else { return }
                web?.evaluateJavaScript(
                    "window.dispatchEvent(new CustomEvent('skynet:message',{detail:\(json)}))")
            }
            func userContentController(
                _ controller: WKUserContentController, didReceive message: WKScriptMessage
            ) {
                guard let body = message.body as? [String: Any],
                    let kind = body["kind"] as? String,
                    let reqId = body["requestId"] as? String
                else { return }
                switch kind {
                case "snapshot":
                    emit(["kind": "reply", "requestId": reqId, "value": makeSnapshot()])
                case "app-center.list":
                    emit([
                        "kind": "reply",
                        "requestId": reqId,
                        "value": ["administrator": false, "catalog": [], "services": []],
                    ])
                case "apps.open":
                    if let input = body["input"] as? [String: Any],
                        let appId = input["appId"] as? String
                    {
                        openedApps.append(appId)
                    }
                    emit(["kind": "reply", "requestId": reqId, "value": [:]])
                default:
                    emit(["kind": "reply", "requestId": reqId, "value": [:]])
                }
            }
        }

        let bridge = InstalledLongListBridge()
        let snapData = try JSONSerialization.data(withJSONObject: bridge.makeSnapshot())
        let snapJSON = try XCTUnwrap(String(data: snapData, encoding: .utf8))
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(AppAssets(entry: appCenterEntry), forURLScheme: "skynet-app")
        config.userContentController.add(bridge, name: "skynet")
        config.userContentController.addUserScript(
            WKUserScript(
                source: """
                    window.__skynetPresentationId = 'p-installed-focus';
                    window.__skynetInitialSnapshot = \(snapJSON);
                    window.__skynetTransport = {
                        postMessage(payload) { window.webkit.messageHandlers.skynet.postMessage(payload); }
                    };
                    (() => {
                        const root = document.documentElement;
                        root.dataset.astryxTheme = 'neutral';
                        root.dataset.theme = 'light';
                        root.dataset.reduceMotion = 'false';
                        root.dataset.reduceTransparency = 'false';
                    })();
                    """,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            )
        )
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 1280, height: 756), configuration: config)
        let window = hostInVisibleWindow(web)
        bridge.web = web
        defer {
            config.userContentController.removeScriptMessageHandler(forName: "skynet")
            web.stopLoading()
            window.orderOut(nil)
            window.contentView = nil
        }
        web.load(URLRequest(url: URL(string: "skynet-app://app-center/ui/index.html")!))

        func waitJS(_ expr: String, description: String) async throws {
            try await waitUntil(
                timeout: TestTimeouts.standard,
                description: description,
                diagnostics: {
                    (try? await web.evaluateJavaScript(
                        """
                        JSON.stringify({
                            h1: document.querySelector('h1')?.textContent ?? null,
                            detail: document.querySelector('[data-app-detail]')?.getAttribute('data-app-detail-id') ?? null,
                            dialogOpen: document.querySelector('dialog[open]') !== null,
                            installedCount: document.querySelectorAll('[data-installed-app]').length,
                            search: document.querySelector('input[type="search"]')?.value ?? null,
                            activeTag: document.activeElement?.tagName ?? null,
                            activeLabel: document.activeElement?.getAttribute('aria-label') ?? document.activeElement?.textContent?.trim()?.slice(0, 30) ?? null,
                            activeIsMore: document.activeElement?.hasAttribute('data-app-more-trigger') ?? false,
                            activeApp: document.activeElement?.closest('[data-installed-app]')?.dataset.installedApp ?? null,
                            scrollTop: document.querySelector('[data-app-center-content]')?.parentElement?.scrollTop ?? -1
                        })
                        """
                    )) as? String ?? ""
                },
                condition: {
                    (try? await web.evaluateJavaScript(expr)) as? Bool == true
                }
            )
        }

        let targetId = "inst-26"
        try await waitJS(
            "document.querySelector('nav[aria-label=\"应用中心导航\"]') !== null",
            description: "App Center loaded"
        )
        _ = try await web.evaluateJavaScript(
            "Array.from(document.querySelectorAll('nav button')).find(b => b.textContent.trim().startsWith('已安装'))?.click()"
        )
        try await waitJS(
            "document.querySelectorAll('[data-installed-app]').length === 24",
            description: "Installed page initially shows 24 paginated items"
        )
        _ = try await web.evaluateJavaScript(
            "Array.from(document.querySelectorAll('button')).find(b => b.textContent.includes('显示更多'))?.click()"
        )
        try await waitJS(
            "document.querySelectorAll('[data-installed-app]').length === 30",
            description: "Installed page expanded to all 30 items"
        )

        func openTargetViaMoreMenu() async throws -> Double {
            let scrollBefore =
                try await web.evaluateJavaScript(
                    """
                    (() => {
                        const row = document.querySelector('[data-installed-app="\(targetId)"]');
                        row?.scrollIntoView({ block: 'center', behavior: 'instant' });
                        const scroller = document.querySelector('[data-app-center-content]')?.parentElement;
                        const top = scroller ? scroller.scrollTop : 0;
                        row?.querySelector('button[data-app-more-trigger]')?.click();
                        return top;
                    })()
                    """) as? Double ?? 0
            try await waitJS(
                "Array.from(document.querySelectorAll('[role=menuitem]')).some(item => item.textContent.trim() === '查看详情' && item.getClientRects().length > 0)",
                description: "More menu opened with visible 查看详情"
            )
            _ = try await web.evaluateJavaScript(
                "Array.from(document.querySelectorAll('[role=menuitem]')).find(item => item.textContent.trim() === '查看详情' && item.getClientRects().length > 0)?.click()"
            )
            try await waitJS(
                "document.querySelector('[data-app-detail=\"true\"][data-app-detail-id=\"\(targetId)\"]') !== null && document.activeElement?.textContent?.trim() === '返回已安装'",
                description: "Opened installed detail with initial focus on 返回已安装"
            )
            return scrollBefore
        }

        // Path 1: Return via "返回已安装" button -> pagination (30), scrollTop (> 200), and focus on exact more-trigger button (NOT 打开).
        let scrollPath1 = try await openTargetViaMoreMenu()
        XCTAssertGreaterThan(scrollPath1, 200)
        _ = try await web.evaluateJavaScript(
            "Array.from(document.querySelectorAll('button')).find(b => b.textContent.trim() === '返回已安装')?.click()"
        )
        try await waitJS(
            """
            document.querySelector('[data-app-detail]') === null
                && document.querySelectorAll('[data-installed-app]').length === 30
                && document.activeElement?.hasAttribute('data-app-more-trigger') === true
                && document.activeElement?.closest('[data-installed-app]')?.dataset.installedApp === '\(targetId)'
            """,
            description: "Path 1 (back button) restored 30 items and focus on more-trigger button"
        )
        let restoredScroll1 =
            try await web.evaluateJavaScript(
                "document.querySelector('[data-app-center-content]')?.parentElement?.scrollTop ?? -1")
            as? Double ?? -1
        XCTAssertEqual(restoredScroll1, scrollPath1, accuracy: 2.0)

        // Activating the focused element via keyboard opens the more menu instead of launching the app.
        _ = try await web.evaluateJavaScript(
            "document.activeElement.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true, detail: 0 }))"
        )
        try await waitJS(
            "Array.from(document.querySelectorAll('[role=menuitem]')).some(item => item.textContent.trim() === '查看详情' && item.getClientRects().length > 0)",
            description: "Activating restored focus opens more menu instead of launching app"
        )
        XCTAssertTrue(bridge.openedApps.isEmpty, "Activating restored focus must not trigger app.open")
        // Close the reopened menu by selecting 查看详情 to enter Path 2 cleanly.
        _ = try await web.evaluateJavaScript(
            "Array.from(document.querySelectorAll('[role=menuitem]')).find(item => item.textContent.trim() === '查看详情' && item.getClientRects().length > 0)?.click()"
        )
        try await waitJS(
            "document.querySelector('[data-app-detail=\"true\"][data-app-detail-id=\"\(targetId)\"]') !== null && document.activeElement?.textContent?.trim() === '返回已安装'",
            description: "Path 2 entered detail from restored more-trigger menu"
        )

        // Path 2: Return via wide SideNav "已安装" -> pagination (30), scrollTop, and focus on more-trigger button.
        let scrollPath2 = restoredScroll1
        _ = try await web.evaluateJavaScript(
            "Array.from(document.querySelectorAll('nav[aria-label=\"应用中心导航\"] button')).find(b => b.textContent.trim().startsWith('已安装'))?.click()"
        )
        try await waitJS(
            """
            document.querySelector('[data-app-detail]') === null
                && document.querySelectorAll('[data-installed-app]').length === 30
                && document.activeElement?.hasAttribute('data-app-more-trigger') === true
                && document.activeElement?.closest('[data-installed-app]')?.dataset.installedApp === '\(targetId)'
            """,
            description: "Path 2 (wide sidebar) restored 30 items and focus on more-trigger button"
        )
        let restoredScroll2 =
            try await web.evaluateJavaScript(
                "document.querySelector('[data-app-center-content]')?.parentElement?.scrollTop ?? -1")
            as? Double ?? -1
        XCTAssertEqual(restoredScroll2, scrollPath2, accuracy: 2.0)

        // Path 3: Narrow 375px Drawer return -> waits for modal close, restores 30 items, scrollTop, and more-trigger focus.
        web.setFrameSize(NSSize(width: 375, height: 640))
        try await waitJS(
            "innerWidth <= 400 && document.querySelector('nav[aria-label=\"应用中心导航\"]:not(dialog *)') === null",
            description: "Switched to 375px narrow Drawer layout"
        )
        let scrollPath3 = try await openTargetViaMoreMenu()
        XCTAssertGreaterThan(scrollPath3, 200)
        _ = try await web.evaluateJavaScript(
            "window.dispatchEvent(new CustomEvent('skynet:toolbar', { detail: { id: 'sidebar', presentationId: 'p-installed-focus' } }))"
        )
        try await waitJS(
            "document.querySelector('dialog[open]') !== null", description: "Narrow Drawer opened")
        _ = try await web.evaluateJavaScript(
            "Array.from(document.querySelectorAll('dialog[open] nav[aria-label=\"应用中心导航\"] button')).find(b => b.textContent.trim().startsWith('已安装'))?.click()"
        )
        try await waitJS(
            """
            document.querySelector('dialog[open]') === null
                && document.querySelector('[data-app-detail]') === null
                && document.querySelectorAll('[data-installed-app]').length === 30
                && document.activeElement?.hasAttribute('data-app-more-trigger') === true
                && document.activeElement?.closest('[data-installed-app]')?.dataset.installedApp === '\(targetId)'
            """,
            description:
                "Path 3 (narrow Drawer) restored 30 items, scrollTop, and focus on more-trigger button"
        )
        let restoredScroll3 =
            try await web.evaluateJavaScript(
                "document.querySelector('[data-app-center-content]')?.parentElement?.scrollTop ?? -1")
            as? Double ?? -1
        XCTAssertEqual(restoredScroll3, scrollPath3, accuracy: 2.0)

        // Path 4: Search query preserved alongside more-trigger focus restoration across narrow Drawer return.
        _ = try await web.evaluateJavaScript(
            """
            (() => {
                const input = document.querySelector('input[type="search"]');
                Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set.call(input, '扩展应用 2');
                input.dispatchEvent(new Event('input', { bubbles: true }));
            })()
            """
        )
        try await waitJS(
            "document.querySelectorAll('[data-installed-app]').length === 10",
            description: "Search filtered Installed list to 10 items (02, 12, 20..27)"
        )
        _ = try await openTargetViaMoreMenu()
        _ = try await web.evaluateJavaScript(
            "window.dispatchEvent(new CustomEvent('skynet:toolbar', { detail: { id: 'sidebar', presentationId: 'p-installed-focus' } }))"
        )
        try await waitJS(
            "document.querySelector('dialog[open]') !== null",
            description: "Drawer reopened with active search")
        _ = try await web.evaluateJavaScript(
            "Array.from(document.querySelectorAll('dialog[open] nav[aria-label=\"应用中心导航\"] button')).find(b => b.textContent.trim().startsWith('已安装'))?.click()"
        )
        try await waitJS(
            """
            document.querySelector('dialog[open]') === null
                && document.querySelector('input[type="search"]')?.value === '扩展应用 2'
                && document.querySelectorAll('[data-installed-app]').length === 10
                && document.activeElement?.hasAttribute('data-app-more-trigger') === true
                && document.activeElement?.closest('[data-installed-app]')?.dataset.installedApp === '\(targetId)'
            """,
            description: "Narrow Drawer return preserved search query, filtered list, and more-trigger focus"
        )
    }

    func testAgentStage4DReadingStreamingImeSettingsAndFilesInRealWebKit() async throws {
        _ = NSApplication.shared
        let native = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let client = native.deletingLastPathComponent()
        let dataRoot = FileManager.default.temporaryDirectory.appendingPathComponent(
            "skynet-agent-stage4d-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dataRoot) }
        let catalog = try AppCatalog(
            root: dataRoot, builtins: client.appendingPathComponent("dist/builtins"))
        let agentEntry = try XCTUnwrap(catalog.entries["agent"])

        final class AgentStage4DBridge: NSObject, WKScriptMessageHandler {
            weak var web: WKWebView?
            var revision = 2
            var sentTexts: [String] = []
            var liveReplyText = "正在跑并发回归用例，前半段已通过。"
            var running = true
            var selectedId = "sess-4d"
            var mutateHistA2 = false
            var attachToHistU3 = false
            var prependOlderHistory = false

            func makeSnapshot() -> [String: Any] {
                let baseMs: Int64 = 1_766_560_000_000
                var messages: [[String: Any]] = []
                if prependOlderHistory {
                    messages.append([
                        "id": "older-u1",
                        "role": 1,
                        "content": "前插历史提问：检查最早的连接池配置。",
                        "created_at": baseMs - 900_000,
                        "status": 2,
                        "run_id": "",
                        "error": NSNull(),
                        "ret": 1,
                        "tool_calls": [],
                        "reasoning": [],
                        "replies": [],
                    ])
                    messages.append([
                        "id": "older-a1",
                        "role": 2,
                        "content": "",
                        "created_at": baseMs - 880_000,
                        "status": 2,
                        "run_id": "run-older",
                        "error": NSNull(),
                        "ret": 1,
                        "tool_calls": [],
                        "reasoning": [],
                        "replies": [["position": 1, "text": "前插历史回复：默认上限 256。"]],
                    ])
                }
                for idx in 1...6 {
                    var userMsg: [String: Any] = [
                        "id": "hist-u-\(idx)",
                        "role": 1,
                        "content": "第 \(idx) 轮排查问题：核对路由分发超时上限与连接池释放路径。",
                        "created_at": baseMs - Int64((12 - idx) * 60_000),
                        "status": 2,
                        "run_id": "",
                        "error": NSNull(),
                        "ret": 1,
                        "tool_calls": [],
                        "reasoning": [],
                        "replies": [],
                    ]
                    if idx == 3 && attachToHistU3 {
                        userMsg["attachments"] = [
                            [
                                "name": "trace-4d.log",
                                "mime_type": "text/plain",
                                "size_bytes": 2048,
                                "kind": "file",
                                "path": ".skynet-attachments/trace-4d.log",
                            ]
                        ]
                    }
                    messages.append(userMsg)
                    var toolCalls: [[String: Any]] = []
                    if idx == 2 {
                        toolCalls = [
                            [
                                "position": 1,
                                "id": "tc-deny-4d",
                                "name": "exec_command",
                                "arguments": "{\"cmd\":\"cat /etc/skynet-prod/secret.env\"}",
                                "status": mutateHistA2 ? "completed" : "denied",
                                "permission_reason": mutateHistA2 ? "已复核白名单路径" : "路径超出工作区",
                                "permission_allowed": mutateHistA2,
                                "output": mutateHistA2 ? "ok" : "",
                                "truncated": false,
                                "changed_files": [],
                                "error": "",
                                "process_id": "",
                                "run_id": "run-\(idx)",
                                "working_directory": "/workspace",
                            ]
                        ]
                    }
                    let histReply: String
                    if idx == 2 && mutateHistA2 {
                        histReply =
                            "第 2 轮已更新补充说明：工具状态已复核通过。\n\n```lua\nctx.deadline_ms = math.min(ctx.deadline_ms or 15000, 15000) -- keep_long_identifier_intact_on_narrow_viewport\n```"
                    } else if idx == 2 {
                        histReply =
                            "第 2 轮分析完成：\n\n```lua\nctx.deadline_ms = math.min(ctx.deadline_ms or 15000, 15000) -- keep_long_identifier_intact_on_narrow_viewport\n```"
                    } else {
                        histReply = "第 \(idx) 轮分析完成：路由与连接池检查通过，继续核对下一模块边界。"
                    }
                    messages.append([
                        "id": "hist-a-\(idx)",
                        "role": 2,
                        "content": "",
                        "created_at": baseMs - Int64((12 - idx) * 60_000 - 15_000),
                        "status": 2,
                        "run_id": "run-\(idx)",
                        "error": NSNull(),
                        "ret": 1,
                        "tool_calls": toolCalls,
                        "reasoning": [],
                        "replies": [["position": 2, "text": histReply]],
                    ])
                }
                messages.append([
                    "id": "live-a",
                    "role": 2,
                    "content": "",
                    "created_at": baseMs,
                    "status": running ? 1 : 2,
                    "run_id": running ? "run-live" : "",
                    "error": NSNull(),
                    "ret": running ? 0 : 1,
                    "tool_calls": [],
                    "reasoning": [],
                    "replies": [["position": 1, "text": liveReplyText]],
                ])
                return [
                    "appId": "agent",
                    "generation": 1,
                    "revision": revision,
                    "systemRole": "super_admin",
                    "permissionsRevision": 1,
                    "user": [
                        "userId": "u-4d", "username": "agent-4d", "url": "http://127.0.0.1:18787",
                    ],
                    "preferences": [
                        "appearance": "light",
                        "wallpaper": "forest",
                        "reduceMotion": false,
                        "glassIntensity": 35,
                    ],
                    "capabilities": [
                        "platform": "macos",
                        "splitView": true,
                        "installApplications": true,
                        "runtimeIsolation": "process",
                    ],
                    "apps": [],
                    "state": [
                        "version": 1,
                        "sequence": revision,
                        "configuration": [
                            "url": "http://127.0.0.1:18787/agent",
                            "username": "agent-4d",
                            "userId": "u-4d",
                            "enabled": true,
                        ],
                        "connection": [
                            "status": "online",
                            "epoch": 1,
                            "gatewayOnline": true,
                            "pending": [:],
                        ],
                        "sessions": [
                            "sess-4d": [
                                "cloud_project": "core-gateway",
                                "model_id": "gemini-3-pro",
                                "permission_model_id": "",
                                "session": [
                                    "id": "sess-4d",
                                    "title": "Stage 4D 长对话流式验收",
                                    "updated_at": baseMs,
                                    "revision": revision,
                                    "message_start": prependOlderHistory ? 0 : 2,
                                    "run_id": running ? "run-live" : "",
                                    "cancelling": false,
                                    "messages": messages,
                                ],
                            ],
                            "sess-other": [
                                "cloud_project": "core-gateway",
                                "model_id": "gemini-3-pro",
                                "permission_model_id": "",
                                "session": [
                                    "id": "sess-other",
                                    "title": "独立会话碰撞校验",
                                    "updated_at": baseMs - 10_000,
                                    "revision": revision,
                                    "run_id": "",
                                    "cancelling": false,
                                    "messages": [
                                        [
                                            "id": "hist-u-1",
                                            "role": 1,
                                            "content": "另一会话的独立消息内容",
                                            "created_at": baseMs - 20_000,
                                            "status": 2,
                                            "run_id": "",
                                            "error": NSNull(),
                                            "ret": 1,
                                            "tool_calls": [],
                                            "reasoning": [],
                                            "replies": [],
                                        ]
                                    ],
                                ],
                            ],
                        ],
                        "models": [
                            ["id": "gemini-3-pro", "name": "Gemini 3 Pro", "image_input": true],
                            ["id": "gemini-3-flash", "name": "Gemini 3 Flash", "image_input": true],
                        ],
                        "defaultModelId": "gemini-3-pro",
                        "maxMessageLength": 65536,
                        "selectedId": selectedId,
                        "drafts": [:],
                        "draftVersion": 1,
                        "buffered": [],
                        "syncing": false,
                        "error": "",
                        "notice": "",
                        "projects": [
                            [
                                "id": "proj-core",
                                "cloud_project": "core-gateway",
                                "display_name": "核心网关重构",
                                "pinned": true,
                            ]
                        ],
                        "projectPreferences": [:],
                        "cloudStorage": [
                            "usage": [
                                "used_bytes": 162_529_280,
                                "limit_mib": 1024,
                                "projects": [
                                    ["project_id": "proj-core", "name": "核心网关重构", "used_bytes": 162_529_280]
                                ],
                            ],
                            "policy": [
                                "limit_mib": 1024,
                                "default_limit_mib": 512,
                                "overridden": true,
                            ],
                            "usageError": "",
                            "adminError": "",
                            "notice": "",
                        ],
                        "modelProvider": [
                            "settings": [
                                "revision": "rev-1",
                                "providers": [
                                    [
                                        "id": "primary",
                                        "name": "主力供应商",
                                        "api_mode": "openai_responses",
                                        "base_url": "https://api.internal.skynet.dev/v1",
                                        "api_key_configured": true,
                                        "reasoning_efforts": ["low", "medium", "high"],
                                        "models": [
                                            [
                                                "id": "gemini-3-pro",
                                                "name": "Gemini 3 Pro",
                                                "image_input": true,
                                            ]
                                        ],
                                    ]
                                ],
                                "default_model_id": "primary/gemini-3-pro",
                                "permission_model_id": "",
                                "supported_api_modes": [
                                    [
                                        "id": "openai_responses",
                                        "label": "OpenAI Responses",
                                        "default_reasoning_efforts": [
                                            "low", "medium", "high", "xhigh", "max",
                                        ],
                                        "url_hint": "支持 Responses API 的基础地址，请求时追加 /responses 与 /models。",
                                    ]
                                ],
                            ],
                            "error": "",
                            "notice": "",
                        ],
                    ],
                ]
            }

            func emit(_ payload: [String: Any]) {
                guard let data = try? JSONSerialization.data(withJSONObject: payload),
                    let json = String(data: data, encoding: .utf8)
                else { return }
                web?.evaluateJavaScript(
                    """
                    (() => {
                        const detail = \(json);
                        if (window.__instrumentSnapshot && detail?.value?.state) {
                            window.__instrumentSnapshot(detail.value);
                        }
                        window.dispatchEvent(new CustomEvent('skynet:message', { detail }));
                    })()
                    """
                )
            }

            func pushSnapshot() {
                revision += 1
                emit(["kind": "snapshot", "value": makeSnapshot()])
            }

            func userContentController(
                _ controller: WKUserContentController, didReceive message: WKScriptMessage
            ) {
                guard let body = message.body as? [String: Any],
                    let kind = body["kind"] as? String,
                    let reqId = body["requestId"] as? String
                else { return }
                switch kind {
                case "snapshot":
                    emit(["kind": "reply", "requestId": reqId, "value": makeSnapshot()])
                case "command":
                    let input = body["input"] as? [String: Any]
                    let name = input?["name"] as? String ?? ""
                    let inner = input?["payload"] as? [String: Any] ?? [:]
                    if name == "chat.send" || name == "chat.steer" {
                        sentTexts.append(inner["text"] as? String ?? "")
                    }
                    emit(["kind": "reply", "requestId": reqId, "value": [:]])
                case "http.request":
                    let filesResp: [String: Any] = [
                        "project_id": "proj-core",
                        "path": "",
                        "truncated": false,
                        "entries": [
                            [
                                "name": "server", "path": "server", "kind": "dir", "size_bytes": 0,
                                "mtime": 1_766_550_000,
                            ],
                            [
                                "name": "router.lua", "path": "router.lua", "kind": "file",
                                "size_bytes": 14_208, "mtime": 1_766_559_100,
                            ],
                            [
                                "name": "architecture-preview.png", "path": "architecture-preview.png",
                                "kind": "file", "size_bytes": 248_910, "mtime": 1_766_510_000,
                            ],
                        ],
                    ]
                    let bodyData = try! JSONSerialization.data(withJSONObject: filesResp)
                    let bodyStr = String(data: bodyData, encoding: .utf8)!
                    emit([
                        "kind": "reply",
                        "requestId": reqId,
                        "value": [
                            "status": 200,
                            "headers": ["content-type": "application/json"],
                            "body": bodyStr,
                        ],
                    ])
                default:
                    emit(["kind": "reply", "requestId": reqId, "value": [:]])
                }
            }
        }

        let bridge = AgentStage4DBridge()
        let snapData = try JSONSerialization.data(withJSONObject: bridge.makeSnapshot())
        let snapJSON = try XCTUnwrap(String(data: snapData, encoding: .utf8))
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(AppAssets(entry: agentEntry), forURLScheme: "skynet-app")
        config.userContentController.add(bridge, name: "skynet")
        config.userContentController.addUserScript(
            WKUserScript(
                source: """
                    window.__skynetPresentationId = 'p-agent-4d';
                    window.__countingHistExecs = false;
                    window.__histExecLog = [];
                    window.__instrumentSnapshot = function(snap) {
                        const sessions = snap?.state?.sessions || {};
                        for (const entry of Object.values(sessions)) {
                            const list = entry?.session?.messages || [];
                            for (const m of list) {
                                if (m.status === 1 || Object.prototype.hasOwnProperty.call(m, 'attachments')) {
                                    continue;
                                }
                                // Non-enumerable probe: JSON.stringify ignores it completely,
                                // while React MessageRow execution reads message.attachments on every render.
                                Object.defineProperty(m, 'attachments', {
                                    configurable: true,
                                    enumerable: false,
                                    get() {
                                        if (window.__countingHistExecs) window.__histExecLog.push(m.id);
                                        return undefined;
                                    }
                                });
                            }
                        }
                        return snap;
                    };
                    window.__skynetInitialSnapshot = window.__instrumentSnapshot(\(snapJSON));
                    window.__skynetTransport = {
                        postMessage(payload) { window.webkit.messageHandlers.skynet.postMessage(payload); }
                    };
                    (() => {
                        const root = document.documentElement;
                        root.dataset.astryxTheme = 'neutral';
                        root.dataset.theme = 'light';
                        root.dataset.reduceMotion = 'false';
                        root.dataset.reduceTransparency = 'false';
                    })();
                    """,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            )
        )
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 1280, height: 756), configuration: config)
        let window = hostInVisibleWindow(web)
        bridge.web = web
        defer {
            config.userContentController.removeScriptMessageHandler(forName: "skynet")
            web.stopLoading()
            window.orderOut(nil)
            window.contentView = nil
        }
        web.load(URLRequest(url: URL(string: "skynet-app://agent/ui/index.html")!))

        func waitJS(_ expr: String, description: String) async throws {
            try await waitUntil(
                timeout: TestTimeouts.standard,
                description: description,
                diagnostics: {
                    (try? await web.evaluateJavaScript(
                        """
                        JSON.stringify({
                            count: document.querySelectorAll('[data-history-message]').length,
                            liveText: document.querySelector('[data-history-message="live-a"]')?.textContent?.slice(-80) ?? null,
                            scrollTop: document.querySelector('.agent-chat')?.scrollTop ?? -1,
                            settings: document.querySelector('[data-agent-settings="true"]') !== null,
                            filesMode: document.querySelector('[data-project-files-mode]')?.getAttribute('data-project-files-mode') ?? null,
                            activeTag: document.activeElement?.tagName ?? null,
                            activeText: document.activeElement?.textContent?.trim()?.slice(0, 30) ?? null
                        })
                        """
                    )) as? String ?? ""
                },
                condition: {
                    (try? await web.evaluateJavaScript(expr)) as? Bool == true
                }
            )
        }

        try await waitJS(
            "document.querySelectorAll('[data-history-message]').length === 13 && document.querySelector('[data-agent-session-live-status]') !== null",
            description: "Agent 4D long conversation rendered with live status indicator"
        )

        // 1. Denied tool row visibly shows non-shrinking "权限拒绝" badge + command without expanding, and project bar respects reduce-transparency fallback.
        let readingChecks =
            try await web.evaluateJavaScript(
                """
                (() => {
                    const row = document.querySelector('[data-history-message="hist-a-2"] [role=button]');
                    const txt = row?.innerText ?? '';
                    const deniedBadge = Array.from(row?.querySelectorAll('*') || []).find(el => el.textContent?.trim() === '权限拒绝' && el.children.length === 0);
                    const deniedVisible = Boolean(deniedBadge && deniedBadge.scrollWidth <= deniedBadge.clientWidth + 1 && txt.includes('cat /etc/skynet-prod/secret.env'));
                    const bar = document.querySelector('[data-agent-project-bar="true"]');
                    const beforeFilter = bar ? (getComputedStyle(bar).backdropFilter || getComputedStyle(bar).webkitBackdropFilter || 'none') : 'none';
                    document.documentElement.dataset.reduceTransparency = 'true';
                    const afterFilter = bar ? (getComputedStyle(bar).backdropFilter || getComputedStyle(bar).webkitBackdropFilter || 'none') : 'none';
                    document.documentElement.dataset.reduceTransparency = 'false';
                    return { deniedVisible, beforeBlur: beforeFilter.includes('blur'), afterSolid: afterFilter === 'none' };
                })()
                """) as? [String: Any]
        XCTAssertEqual(readingChecks?["deniedVisible"] as? Bool, true)
        XCTAssertEqual(readingChecks?["beforeBlur"] as? Bool, true)
        XCTAssertEqual(readingChecks?["afterSolid"] as? Bool, true)

        // 2. Streaming deltas MUST NOT remount historical DOM, re-execute historical MessageRow components, or hijack user scroll-up position!
        let pinnedTop =
            try await web.evaluateJavaScript(
                """
                (() => {
                    const scroller = document.querySelector('.agent-chat');
                    scroller.dispatchEvent(new WheelEvent('wheel', { deltaY: -300, bubbles: true }));
                    scroller.scrollTop = 240;
                    scroller.dispatchEvent(new Event('scroll'));
                    window.__histRefs = Array.from(document.querySelectorAll('[data-history-message]'))
                        .filter(el => el.dataset.historyMessage !== 'live-a');
                    window.__histExecLog = [];
                    window.__countingHistExecs = true;
                    return scroller.scrollTop;
                })()
                """) as? Double ?? 0
        XCTAssertGreaterThan(pinnedTop, 180)
        for step in 1...5 {
            bridge.liveReplyText += "\n- 流式增量检查段 \(step)：验证长对话不重建历史消息节点、不抢夺滚动位置。"
            bridge.pushSnapshot()
            try await waitJS(
                "document.querySelector('[data-history-message=\"live-a\"]')?.textContent?.includes('流式增量检查段 \(step)') === true",
                description: "Streaming delta \(step) rendered"
            )
        }
        try await Task.sleep(for: .milliseconds(160))
        let streamStability =
            try await web.evaluateJavaScript(
                """
                (() => {
                    window.__countingHistExecs = false;
                    const current = Array.from(document.querySelectorAll('[data-history-message]'))
                        .filter(el => el.dataset.historyMessage !== 'live-a');
                    const sameRefs = current.length === window.__histRefs.length && current.every((el, idx) => el === window.__histRefs[idx]);
                    return {
                        sameRefs,
                        histExecLog: [...window.__histExecLog],
                        scrollTop: document.querySelector('.agent-chat').scrollTop
                    };
                })()
                """) as? [String: Any]
        XCTAssertEqual(
            streamStability?["sameRefs"] as? Bool, true, "Streaming must never remount historical messages")
        XCTAssertEqual(
            streamStability?["histExecLog"] as? [String], [],
            "Fresh-snapshot non-enumerable probe must observe 0 historical MessageRow executions during streaming"
        )
        XCTAssertEqual(
            streamStability?["scrollTop"] as? Double ?? -1, pinnedTop, accuracy: 2.0,
            "Streaming must never hijack user scroll-up reading position")

        // 2b. Mutating ONE completed message must re-execute ONLY that row & refresh its DOM, then return to 0 on the next delta!
        _ = try await web.evaluateJavaScript("window.__histExecLog = []; window.__countingHistExecs = true;")
        bridge.mutateHistA2 = true
        bridge.pushSnapshot()
        try await waitJS(
            "document.querySelector('[data-history-message=\"hist-a-2\"]')?.textContent?.includes('工具状态已复核通过') === true && !document.querySelector('[data-history-message=\"hist-a-2\"]')?.textContent?.includes('权限拒绝')",
            description: "Mutated historical message hist-a-2 refreshed in DOM"
        )
        let mutatedExecs =
            try await web.evaluateJavaScript(
                "(() => { window.__countingHistExecs = false; return [...window.__histExecLog]; })()")
            as? [String]
        XCTAssertEqual(
            mutatedExecs, ["hist-a-2"],
            "Mutating hist-a-2 must re-execute strictly hist-a-2 (not 0 and not all 12 rows)")

        // Next delta with no further historical change must immediately return to 0!
        _ = try await web.evaluateJavaScript("window.__histExecLog = []; window.__countingHistExecs = true;")
        bridge.liveReplyText += "\n- 历史变更后恢复零重执行确认。"
        bridge.pushSnapshot()
        try await waitJS(
            "document.querySelector('[data-history-message=\"live-a\"]')?.textContent?.includes('恢复零重执行确认') === true",
            description: "Post-mutation streaming delta rendered"
        )
        let afterMutateExecs =
            try await web.evaluateJavaScript(
                "(() => { window.__countingHistExecs = false; return [...window.__histExecLog]; })()")
            as? [String]
        XCTAssertEqual(
            afterMutateExecs, [],
            "Next unchanged delta must immediately return to 0 historical executions")

        // 2c. Adding an attachment to hist-u-3 updates hist-u-3 without re-executing the other 11 unchanged rows.
        _ = try await web.evaluateJavaScript("window.__histExecLog = []; window.__countingHistExecs = true;")
        bridge.attachToHistU3 = true
        bridge.pushSnapshot()
        try await waitJS(
            "document.querySelector('[data-history-message=\"hist-u-3\"]')?.textContent?.includes('trace-4d.log') === true",
            description: "Attachment added to hist-u-3 rendered"
        )
        let afterAttachExecs =
            try await web.evaluateJavaScript(
                "(() => { window.__countingHistExecs = false; return [...window.__histExecLog]; })()")
            as? [String]
        XCTAssertEqual(
            afterAttachExecs, [],
            "Adding attachment to hist-u-3 must not re-execute any other unchanged historical row")

        // 2d. Prepending older history mounts only the newly prepended rows without re-executing existing completed rows.
        _ = try await web.evaluateJavaScript("window.__histExecLog = []; window.__countingHistExecs = true;")
        bridge.prependOlderHistory = true
        bridge.pushSnapshot()
        try await waitJS(
            "document.querySelector('[data-history-message=\"older-u1\"]') !== null && document.querySelector('[data-history-message=\"older-a1\"]') !== null",
            description: "Prepended older messages rendered"
        )
        let afterPrependExecs =
            try await web.evaluateJavaScript(
                "(() => { window.__countingHistExecs = false; return [...window.__histExecLog]; })()")
            as? [String]
        XCTAssertEqual(
            afterPrependExecs, ["older-u1", "older-a1"],
            "Prepending older history must execute only the newly prepended messages")

        // 2e. Switching to another session with colliding ID hist-u-1 must not bleed cached references across sessions.
        bridge.selectedId = "sess-other"
        bridge.pushSnapshot()
        try await waitJS(
            "document.querySelector('[data-history-message=\"hist-u-1\"]')?.textContent?.includes('另一会话的独立消息内容') === true",
            description: "Session switch isolated colliding message ID"
        )
        bridge.selectedId = "sess-4d"
        bridge.pushSnapshot()
        try await waitJS(
            "document.querySelector('[data-history-message=\"hist-u-1\"]')?.textContent?.includes('第 1 轮排查问题') === true",
            description: "Returning to sess-4d restored original message"
        )

        // 3. Finish run -> test Chinese IME (composing Enter + WebKit same-tick compositionend Enter), Shift+Enter, and normal Enter!
        bridge.running = false
        bridge.pushSnapshot()
        try await waitJS(
            "document.querySelector('[data-agent-session-live-status]') === null",
            description: "Run completed cleanly"
        )
        _ = try await web.evaluateJavaScript(
            """
            (() => {
                const input = document.querySelector('#agent-message [contenteditable]');
                input.focus();
                input.dispatchEvent(new CompositionEvent('compositionstart', { bubbles: true, data: '' }));
                input.textContent = '中文输入法测试';
                input.dispatchEvent(new Event('input', { bubbles: true }));
                input.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', isComposing: true, bubbles: true, cancelable: true }));
                input.dispatchEvent(new CompositionEvent('compositionend', { bubbles: true, data: '中文输入法测试' }));
                // Simulate WebKit firing keydown(Enter, isComposing:false) in the exact same turn right after compositionend.
                input.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', isComposing: false, bubbles: true, cancelable: true }));
                // Multiline Shift+Enter must never send either.
                input.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', shiftKey: true, bubbles: true, cancelable: true }));
            })()
            """
        )
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(
            bridge.sentTexts.count, 0,
            "IME Enter, WebKit post-compositionend Enter, and Shift+Enter must not send")

        // Now after composition guard window (>40ms), plain Enter submits cleanly!
        _ = try await web.evaluateJavaScript(
            """
            (() => {
                const input = document.querySelector('#agent-message [contenteditable]');
                input.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', isComposing: false, shiftKey: false, bubbles: true, cancelable: true }));
            })()
            """
        )
        try await waitUntil(
            timeout: TestTimeouts.short, description: "Plain Enter submitted message after IME settled"
        ) {
            bridge.sentTexts == ["中文输入法测试"]
        }

        // 4. AgentSettings: initial focus on 返回对话, aligned data-macos-group on Models & Storage, closing restores composer focus!
        _ = try await web.evaluateJavaScript(
            "document.querySelector('button[aria-label=\"Agent 设置\"]')?.click()")
        try await waitJS(
            "document.querySelector('[data-agent-settings=\"true\"]') !== null && document.activeElement?.textContent?.trim() === '返回对话'",
            description: "AgentSettings opened with initial focus on 返回对话"
        )
        let settingsAlign =
            try await web.evaluateJavaScript(
                """
                (() => {
                    const groups = Array.from(document.querySelectorAll('[data-agent-settings] [data-macos-group="true"]'));
                    const lefts = groups.map(g => g.getBoundingClientRect().left);
                    const rights = groups.map(g => g.getBoundingClientRect().right);
                    return {
                        h1Count: document.querySelectorAll('h1').length,
                        count: groups.length,
                        leftSpread: lefts.length ? Math.max(...lefts) - Math.min(...lefts) : 999,
                        rightSpread: rights.length ? Math.max(...rights) - Math.min(...rights) : 999,
                    };
                })()
                """) as? [String: Any]
        XCTAssertEqual(settingsAlign?["h1Count"] as? Int, 1)
        XCTAssertEqual(settingsAlign?["count"] as? Int, 2)
        XCTAssertLessThanOrEqual(settingsAlign?["leftSpread"] as? Double ?? 999, 1.5)
        XCTAssertLessThanOrEqual(settingsAlign?["rightSpread"] as? Double ?? 999, 1.5)

        _ = try await web.evaluateJavaScript(
            "Array.from(document.querySelectorAll('button')).find(b => b.textContent.trim() === '返回对话')?.click()"
        )
        try await waitJS(
            "document.querySelector('[data-agent-settings=\"true\"]') === null && document.activeElement === document.querySelector('#agent-message [contenteditable]')",
            description: "Closing AgentSettings restored focus to Composer"
        )

        // 5. Narrow 420x700: Markdown code block preserves horizontal scroll (no mid-word slicing), ProjectFiles hides mtime & keeps all 3 action icons unclipped!
        window.setContentSize(NSSize(width: 420, height: 700))
        web.setFrameSize(NSSize(width: 420, height: 700))
        try await waitJS("innerWidth === 420", description: "Resized to narrow 420x700")
        let codeNoWrap =
            try await web.evaluateJavaScript(
                """
                (() => {
                    const pre = document.querySelector('[data-history-message="hist-a-2"] pre');
                    const code = pre?.querySelector('code');
                    if (!pre || !code) return 'missing';
                    pre.scrollIntoView({ behavior: 'instant', block: 'center' });
                    const ws = getComputedStyle(code).whiteSpace;
                    const hScroll = pre.scrollWidth > pre.clientWidth || code.scrollWidth > pre.clientWidth;
                    const codeH = code.getBoundingClientRect().height;
                    return ws === 'pre' && hScroll && codeH > 0 && codeH < 48
                        ? 'ok'
                        : JSON.stringify({ ws, preSW: pre.scrollWidth, preCW: pre.clientWidth, codeSW: code.scrollWidth, codeH });
                })()
                """) as? String
        XCTAssertEqual(
            codeNoWrap, "ok",
            "Narrow Markdown CodeBlock should scroll horizontally without slicing identifiers")

        let narrowPlaceholderNoOverlap =
            try await web.evaluateJavaScript(
                """
                (() => {
                    const ph = document.querySelector('#agent-message > [aria-hidden="true"]');
                    const opts = document.querySelector('.composer-options');
                    if (!ph || !opts) return true;
                    const phR = ph.getBoundingClientRect();
                    const optsR = opts.getBoundingClientRect();
                    return phR.bottom <= optsR.top + 1 && getComputedStyle(ph).whiteSpace === 'nowrap';
                })()
                """) as? Bool
        XCTAssertEqual(
            narrowPlaceholderNoOverlap, true,
            "Narrow composer placeholder must remain single-line and never collide with footerActions")

        _ = try await web.evaluateJavaScript(
            "(document.querySelector('[data-agent-project-files-full=\"true\"]')?.offsetParent ? document.querySelector('[data-agent-project-files-full=\"true\"]') : document.querySelector('[data-agent-project-files-compact=\"true\"]'))?.click()"
        )
        try await waitJS(
            "document.querySelector('[data-project-files-mode=\"page\"]') !== null && document.body.innerText.includes('router.lua') && document.activeElement?.textContent?.trim() === '返回对话'",
            description: "Narrow ProjectFiles page opened with initial focus on 返回对话"
        )
        // Verify container-driven ProjectFiles columns & unclipped clickable action buttons across ALL responsive widths!
        let filesMatrix: [(Int, Int, Bool)] = [
            (375, 650, false),
            (390, 844, false),
            (420, 700, false),
            (559, 650, true),
            (560, 650, true),
            (719, 650, true),
            (720, 650, false),
            (1280, 800, false),
        ]
        for (w, h, expectMtime) in filesMatrix {
            window.setContentSize(NSSize(width: w, height: h))
            web.setFrameSize(NSSize(width: w, height: h))
            try await waitJS("innerWidth === \(w)", description: "Resized ProjectFiles to \(w)x\(h)")
            try await waitJS(
                "Array.from(document.querySelectorAll('th')).some(th => th.textContent.includes('修改时间')) === \(expectMtime ? "true" : "false")",
                description: "ProjectFiles mtime visibility settled at \(w)x\(h)"
            )
            let filesCheck =
                try await web.evaluateJavaScript(
                    """
                    (() => {
                        const group = document.querySelector('[data-agent-files-group="true"]');
                        const gRect = group?.getBoundingClientRect();
                        const opsTh = Array.from(document.querySelectorAll('th')).find(th => th.textContent.includes('操作'));
                        const opsR = opsTh?.getBoundingClientRect();
                        const actions = Array.from(document.querySelectorAll('button[aria-label*="router.lua"]'));
                        const allInside = Boolean(gRect && actions.length === 3 && actions.every(b => {
                            const r = b.getBoundingClientRect();
                            return r.left >= gRect.left - 1 && r.right <= Math.min(gRect.right, innerWidth) + 1;
                        }));
                        const allClickable = Boolean(actions.length === 3 && actions.every(b => {
                            const r = b.getBoundingClientRect();
                            const hit = document.elementFromPoint((r.left + r.right) / 2, (r.top + r.bottom) / 2);
                            return hit && (hit === b || b.contains(hit));
                        }));
                        return {
                            opsHeaderInside: Boolean(opsR && gRect && opsR.right <= Math.min(gRect.right, innerWidth) + 1),
                            actionCount: actions.length,
                            allInside,
                            allClickable,
                            overflow: document.documentElement.scrollWidth > innerWidth + 1,
                        };
                    })()
                    """) as? [String: Any]
            XCTAssertEqual(filesCheck?["opsHeaderInside"] as? Bool, true, "操作 header clipped at \(w)px")
            XCTAssertEqual(filesCheck?["actionCount"] as? Int, 3, "Expected 3 action buttons at \(w)px")
            XCTAssertEqual(filesCheck?["allInside"] as? Bool, true, "Action buttons clipped at \(w)px")
            XCTAssertEqual(filesCheck?["allClickable"] as? Bool, true, "Action buttons occluded at \(w)px")
            XCTAssertEqual(filesCheck?["overflow"] as? Bool, false, "Page overflowed at \(w)px")
        }

        window.setContentSize(NSSize(width: 420, height: 700))
        web.setFrameSize(NSSize(width: 420, height: 700))
        try await waitJS(
            "innerWidth === 420 && document.querySelector('[data-project-files-mode=\"page\"]') !== null",
            description: "Returned to narrow 420 ProjectFiles page")
        _ = try await web.evaluateJavaScript(
            "Array.from(document.querySelectorAll('button')).find(b => b.textContent.trim() === '返回对话')?.click()"
        )
        try await waitJS(
            "document.querySelector('[data-project-files-mode]') === null && document.activeElement === document.querySelector('#agent-message [contenteditable]')",
            description: "Closing narrow ProjectFiles restored focus to Composer"
        )
    }

    func testAgentStage4DClosedLoopFlowsAndQuestionCardHeights() async throws {
        _ = NSApplication.shared
        let native = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let client = native.deletingLastPathComponent()
        let dataRoot = FileManager.default.temporaryDirectory.appendingPathComponent(
            "skynet-agent-4d-closedloop-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dataRoot) }
        let catalog = try AppCatalog(
            root: dataRoot, builtins: client.appendingPathComponent("dist/builtins"))
        let agentEntry = try XCTUnwrap(catalog.entries["agent"])

        final class ClosedLoopBridge: NSObject, WKScriptMessageHandler {
            weak var web: WKWebView?
            var revision = 2
            var selectedId = ""
            var selectedProject = ""
            var selectedModel = "gemini-3-pro"
            var selectedEffort = "medium"
            var drafts: [String: String] = [:]
            var historyLoaded = false
            var longRunActive = true
            var longFailed = false
            var questionRunActive = true
            var questionActive = true
            var commands: [(String, [String: Any])] = []

            func makeSnapshot() -> [String: Any] {
                let nowMs: Int64 = 1_766_560_000_000
                let appliedDiff1 = """
                    @@ -14,7 +14,9 @@
                     local function dispatch(req, ctx)
                         local route = routes[req.path]
                    -    if not route then
                    -        return 404, "not found"
                    -    end
                    +    if not route then
                    +        metrics.inc("gateway_route_miss_total", { path = req.path })
                    +        return 404, "route not found"
                    +    end
                    +    ctx.deadline_ms = math.min(ctx.deadline_ms or 15000, 15000)
                         return route.handle(req, ctx)
                     end
                    """
                let appliedDiff2 = """
                    @@ -42,3 +42,5 @@
                     local function release(conn)
                    -    conn:close()
                    +    if conn:in_flight() > 0 then
                    +        conn:drain_and_close(3000)
                    +    end
                     end
                    """
                var longMessages: [[String: Any]] = []
                if historyLoaded {
                    longMessages.append([
                        "id": "older-u1", "role": 1, "content": "更早历史消息：检查网关初始配置。",
                        "created_at": nowMs - 600_000, "status": 2, "run_id": "", "error": NSNull(), "ret": 0,
                        "tool_calls": [], "reasoning": [], "replies": [], "attachments": [],
                    ])
                }
                longMessages.append([
                    "id": "m-u1", "role": 1, "content": "检查连接池与路由分发超时。",
                    "created_at": nowMs - 300_000, "status": 2, "run_id": "", "error": NSNull(), "ret": 0,
                    "tool_calls": [], "reasoning": [], "replies": [], "attachments": [],
                ])
                longMessages.append([
                    "id": "m-a1", "role": 2,
                    "content": "完成双文件修复与校验。",
                    "created_at": nowMs - 200_000,
                    "status": longFailed ? 4 : (longRunActive ? 1 : 2),
                    "run_id": "run-long",
                    "error": longFailed ? ["message": "上游临时超时", "retryable": true] : NSNull(),
                    "ret": longFailed ? 1 : 0,
                    "tool_calls": [
                        [
                            "position": 1, "id": "tc-patch", "name": "apply_patch",
                            "arguments": "{\"patch\":\"...\"}", "status": "completed",
                            "permission_reason": "修改路由与连接池源码", "permission_allowed": true,
                            "output": "Applied 2 files", "exit_code": 0, "truncated": false,
                            "changed_files": [
                                "server/gateway/src/core/dispatch/router_v2_handler.lua",
                                "server/gateway/src/core/pool/connection_drain_pool.lua",
                            ],
                            "patch_diffs": [
                                [
                                    "path": "server/gateway/src/core/dispatch/router_v2_handler.lua",
                                    "operation": "update", "unified_diff": appliedDiff1,
                                ],
                                [
                                    "path": "server/gateway/src/core/pool/connection_drain_pool.lua",
                                    "operation": "update", "unified_diff": appliedDiff2,
                                ],
                            ],
                            "error": "", "process_id": "", "run_id": "run-long",
                            "working_directory": "/workspace",
                        ],
                        [
                            "position": 2, "id": "tc-denied", "name": "exec_command",
                            "arguments": "{\"cmd\":\"cat /etc/skynet-prod/secret.env\"}", "status": "denied",
                            "permission_reason": "越权访问", "permission_allowed": false,
                            "output": "", "truncated": false, "changed_files": [], "error": "权限拒绝",
                            "process_id": "", "run_id": "run-long", "working_directory": "/workspace",
                        ],
                    ],
                    "reasoning": [],
                    "replies": [["position": 3, "text": "完成双文件修复与校验。"]],
                    "attachments": [],
                ])
                let longSession: [String: Any] = [
                    "cloud_project": "proj-core",
                    "model_id": selectedModel,
                    "permission_model_id": "gemini-3-flash",
                    "reasoning_effort": selectedEffort,
                    "context_tokens": 85000,
                    "context_compaction_tokens": 100000,
                    "context_window": 128000,
                    "session": [
                        "id": "sess-long",
                        "title": "排查高并发连接池长尾延迟",
                        "updated_at": nowMs,
                        "revision": revision,
                        "message_start": historyLoaded ? 0 : 2,
                        "run_id": longRunActive ? "run-long" : "",
                        "cancelling": false,
                        "pending_steers": [],
                        "messages": longMessages,
                    ],
                ]
                var qSessionBody: [String: Any] = [
                    "id": "sess-question",
                    "title": "灰度发布策略确认",
                    "updated_at": nowMs - 10_000,
                    "revision": revision,
                    "message_start": 0,
                    "run_id": questionRunActive ? "run-q" : "",
                    "cancelling": false,
                    "pending_steers": [],
                    "messages": [
                        [
                            "id": "mq-1", "role": 2, "content": "请确认发布策略。",
                            "created_at": nowMs - 15_000, "status": questionRunActive ? 1 : 2,
                            "run_id": questionRunActive ? "run-q" : "",
                            "error": NSNull(), "ret": 0, "tool_calls": [], "reasoning": [],
                            "replies": [["position": 1, "text": "请确认发布策略。"]], "attachments": [],
                        ]
                    ],
                ]
                if questionActive && questionRunActive {
                    qSessionBody["pending_question"] = [
                        "run_id": "run-q", "call_id": "call-q1",
                        "questions": [
                            [
                                "id": "q1", "question": "确认这一组参数设置和部署方式吗？", "multi_select": false,
                                "options": [
                                    ["label": "是", "description": "保留当前设置并按灰度推进"],
                                    ["label": "否", "description": "我有其它考虑"],
                                ],
                            ],
                            [
                                "id": "q2", "question": "发布后需要自动执行哪些回归检查？", "multi_select": true,
                                "options": [
                                    ["label": "WebKit 回归", "description": "验证桌面布局与焦点"],
                                    ["label": "移动端检查", "description": "验证 iPhone 与 iPad"],
                                ],
                            ],
                        ],
                    ]
                }
                let qSession: [String: Any] = [
                    "cloud_project": "proj-core",
                    "model_id": selectedModel,
                    "permission_model_id": "gemini-3-flash",
                    "session": qSessionBody,
                ]
                var projPrefs: [String: String] = [:]
                if !selectedProject.isEmpty {
                    projPrefs["[\"http://127.0.0.1:18787\",\"u1\"]"] = selectedProject
                }
                return [
                    "appId": "agent", "generation": 1, "revision": revision,
                    "apps": [["id": "agent", "status": "ready"]],
                    "preferences": ["appearance": "light", "reduceMotion": false, "glassIntensity": 35],
                    "capabilities": ["platform": "macos"],
                    "state": [
                        "version": 1, "sequence": revision,
                        "configuration": [
                            "url": "http://127.0.0.1:18787", "username": "tester", "userId": "u1",
                            "enabled": true,
                        ],
                        "connection": [
                            "status": "online", "epoch": 1, "gatewayOnline": true, "pending": [:],
                        ],
                        "sessions": ["sess-long": longSession, "sess-question": qSession],
                        "models": [
                            [
                                "id": "gemini-3-pro", "name": "Gemini 3 Pro", "image_input": true,
                                "context_window": 1_000_000,
                                "reasoning_efforts": ["low", "medium", "high", "xhigh", "max"],
                                "provider_id": "primary", "provider_name": "主力供应商",
                                "model_id": "gemini-3-pro",
                            ],
                            [
                                "id": "gemini-3-flash", "name": "Gemini 3 Flash", "image_input": true,
                                "context_window": 1_000_000,
                                "reasoning_efforts": ["low", "medium", "high"],
                                "provider_id": "primary", "provider_name": "主力供应商",
                                "model_id": "gemini-3-flash",
                            ],
                        ],
                        "defaultModelId": selectedModel,
                        "defaultReasoningEffort": selectedEffort,
                        "defaultContextWindow": 128000,
                        "maxMessageLength": 20000,
                        "selectedId": selectedId,
                        "drafts": drafts,
                        "draftVersion": 1,
                        "buffered": [],
                        "syncing": false, "error": "", "notice": "",
                        "projects": [
                            [
                                "id": "proj-core",
                                "display_name": "核心网关重构超长项目名称验收回归测试核心网关重构超长项目名称验收回归",
                                "cloud_project": "proj-core",
                            ]
                        ],
                        "projectPreferences": projPrefs,
                        "cloudStorage": [
                            "usage": NSNull(), "policy": NSNull(), "usageError": "", "adminError": "",
                            "notice": "",
                        ],
                        "modelProvider": ["settings": NSNull(), "error": "", "notice": ""],
                    ],
                ]
            }

            func emit(_ payload: [String: Any]) {
                guard let data = try? JSONSerialization.data(withJSONObject: payload),
                    let json = String(data: data, encoding: .utf8)
                else { return }
                web?.evaluateJavaScript(
                    """
                    (() => {
                        const detail = \(json);
                        if (window.__instrumentSnapshot && detail?.value?.state) {
                            window.__instrumentSnapshot(detail.value);
                        }
                        window.dispatchEvent(new CustomEvent('skynet:message', { detail }));
                    })()
                    """
                )
            }

            func pushSnapshot() {
                revision += 1
                emit(["kind": "snapshot", "value": makeSnapshot()])
            }

            func userContentController(
                _ controller: WKUserContentController, didReceive message: WKScriptMessage
            ) {
                guard let body = message.body as? [String: Any],
                    let kind = body["kind"] as? String,
                    let reqId = body["requestId"] as? String
                else { return }
                switch kind {
                case "snapshot":
                    emit(["kind": "reply", "requestId": reqId, "value": makeSnapshot()])
                case "command":
                    let input = body["input"] as? [String: Any]
                    let name = input?["name"] as? String ?? ""
                    let payload = input?["payload"] as? [String: Any] ?? [:]
                    commands.append((name, payload))
                    switch name {
                    case "draft.set":
                        drafts[payload["target"] as? String ?? ""] = payload["text"] as? String ?? ""
                        emit(["kind": "reply", "requestId": reqId, "value": [:]])
                    case "project.select":
                        selectedProject = payload["id"] as? String ?? ""
                        emit(["kind": "reply", "requestId": reqId, "value": [:]])
                        pushSnapshot()
                    case "model.select":
                        selectedModel = payload["id"] as? String ?? selectedModel
                        if let effort = payload["reasoningEffort"] as? String, !effort.isEmpty {
                            selectedEffort = effort
                        }
                        emit(["kind": "reply", "requestId": reqId, "value": [:]])
                        pushSnapshot()
                    case "session.select":
                        selectedId = payload["id"] as? String ?? ""
                        emit(["kind": "reply", "requestId": reqId, "value": [:]])
                        pushSnapshot()
                    case "history.load":
                        historyLoaded = true
                        emit(["kind": "reply", "requestId": reqId, "value": [:]])
                        pushSnapshot()
                    case "chat.send":
                        let t = payload["target"] as? String ?? ""
                        drafts[t] = ""
                        emit(["kind": "reply", "requestId": reqId, "value": [:]])
                        pushSnapshot()
                    case "chat.cancel":
                        let target = payload["target"] as? String ?? ""
                        if target == "sess-question" {
                            questionActive = false
                            questionRunActive = false
                        } else {
                            longRunActive = false
                        }
                        emit(["kind": "reply", "requestId": reqId, "value": [:]])
                        pushSnapshot()
                    case "question.answer":
                        questionActive = false
                        questionRunActive = false
                        emit(["kind": "reply", "requestId": reqId, "value": [:]])
                        pushSnapshot()
                    default:
                        emit(["kind": "reply", "requestId": reqId, "value": [:]])
                    }
                case "http.request":
                    let input = body["input"] as? [String: Any]
                    let path = input?["path"] as? String ?? ""
                    if path.contains("preview") {
                        emit([
                            "kind": "reply", "requestId": reqId,
                            "value": [
                                "status": 200,
                                "headers": ["content-type": "text/plain"],
                                "body": "local function dispatch(req, ctx) return 200 end\n",
                            ],
                        ])
                    } else {
                        let filesResp: [String: Any] = [
                            "project_id": "proj-core", "path": "", "truncated": false,
                            "entries": [
                                [
                                    "name": "router_v2_handler.lua", "path": "router_v2_handler.lua",
                                    "kind": "file", "size_bytes": 14_208, "mtime": 1_766_559_100,
                                ]
                            ],
                        ]
                        let bodyStr = String(
                            data: try! JSONSerialization.data(withJSONObject: filesResp), encoding: .utf8)!
                        emit([
                            "kind": "reply", "requestId": reqId,
                            "value": [
                                "status": 200, "headers": ["content-type": "application/json"],
                                "body": bodyStr,
                            ],
                        ])
                    }
                default:
                    emit(["kind": "reply", "requestId": reqId, "value": [:]])
                }
            }
        }

        let bridge = ClosedLoopBridge()
        let snapData = try JSONSerialization.data(withJSONObject: bridge.makeSnapshot())
        let snapJSON = try XCTUnwrap(String(data: snapData, encoding: .utf8))
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(AppAssets(entry: agentEntry), forURLScheme: "skynet-app")
        config.userContentController.add(bridge, name: "skynet")
        config.userContentController.addUserScript(
            WKUserScript(
                source: """
                    window.__skynetPresentationId = 'p-agent-4d-closed';
                    window.__skynetInitialSnapshot = \(snapJSON);
                    window.__skynetTransport = {
                        postMessage(payload) { window.webkit.messageHandlers.skynet.postMessage(payload); }
                    };
                    document.documentElement.dataset.astryxTheme = 'neutral';
                    document.documentElement.dataset.theme = 'light';
                    """,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            )
        )
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 1280, height: 800), configuration: config)
        let window = hostInVisibleWindow(web)
        bridge.web = web
        defer {
            config.userContentController.removeScriptMessageHandler(forName: "skynet")
            web.stopLoading()
            window.orderOut(nil)
            window.contentView = nil
        }
        web.load(URLRequest(url: URL(string: "skynet-app://agent/ui/index.html")!))

        func waitJS(_ expr: String, description: String) async throws {
            try await waitUntil(
                timeout: TestTimeouts.standard,
                description: description,
                diagnostics: {
                    let dom =
                        (try? await web.evaluateJavaScript(
                            """
                            JSON.stringify({
                                drawer: document.querySelector('.composer-drawer')?.innerText ?? null,
                                draft: document.querySelector('#agent-message [contenteditable]')?.textContent ?? null,
                                sendAria: document.querySelector('button[aria-label="发送"]')?.getAttribute('aria-disabled') ?? null
                            })
                            """)) as? String ?? ""
                    return
                        "selectedProject=\(bridge.selectedProject) cmds=\(bridge.commands.map(\.0)) dom=\(dom)"
                },
                condition: { (try? await web.evaluateJavaScript(expr)) as? Bool == true }
            )
        }

        try await waitJS(
            "document.querySelector('[data-agent-landing]') !== null", description: "WelcomeView loaded")

        // A. No project selected: editable, cannot send; selecting project, declining template overwrite, and switching model preserve draft!
        let draftCheck1 =
            try await web.evaluateJavaScript(
                """
                (() => {
                    const input = document.querySelector('#agent-message [contenteditable]');
                    input.focus();
                    input.textContent = '保留我的原始草稿';
                    input.dispatchEvent(new Event('input', { bubbles: true }));
                    const sendBtn = document.querySelector('button[aria-label="发送"]');
                    sendBtn?.click();
                    return {
                        sendDisabled: Boolean(sendBtn && (sendBtn.disabled || sendBtn.getAttribute('aria-disabled') === 'true')),
                        draft: input.textContent,
                    };
                })()
                """) as? [String: Any]
        XCTAssertEqual(draftCheck1?["sendDisabled"] as? Bool, true)
        XCTAssertEqual(draftCheck1?["draft"] as? String, "保留我的原始草稿")
        XCTAssertFalse(
            bridge.commands.contains(where: { $0.0 == "chat.send" }),
            "Send without selected project must not dispatch chat.send")

        // Select project -> draft stays intact & send becomes enabled!
        _ = try await web.evaluateJavaScript("document.querySelector('.composer-drawer button')?.click()")
        try await waitJS(
            "Array.from(document.querySelectorAll('[role=menuitem]')).some(i => i.textContent.includes('核心网关重构') && i.getClientRects().length > 0)",
            description: "ProjectPicker opened")
        _ = try await web.evaluateJavaScript(
            "Array.from(document.querySelectorAll('[role=menuitem]')).find(i => i.textContent.includes('核心网关重构') && i.getClientRects().length > 0)?.click()"
        )
        try await waitJS(
            "(() => { const b = document.querySelector('button[aria-label=\"发送\"]'); return Boolean(b && !b.disabled && b.getAttribute('aria-disabled') !== 'true'); })()",
            description: "Project selected and send enabled")
        let draftAfterProject =
            try await web.evaluateJavaScript(
                "document.querySelector('#agent-message [contenteditable]')?.textContent") as? String
        XCTAssertEqual(draftAfterProject, "保留我的原始草稿")

        // Pick starter template -> draft-protection dialog appears -> Keep original draft!
        _ = try await web.evaluateJavaScript(
            "Array.from(document.querySelectorAll('button')).find(b => b.textContent.trim() === '排查问题')?.click()"
        )
        try await waitJS(
            "document.querySelector('[data-draft-prompt-dialog=\"true\"]') !== null",
            description: "Draft protection dialog opened")
        _ = try await web.evaluateJavaScript(
            "Array.from(document.querySelectorAll('button')).find(b => b.textContent.trim() === '保留原文')?.click()"
        )
        try await waitJS(
            "document.querySelector('[data-draft-prompt-dialog=\"true\"]') === null",
            description: "Draft protection dialog closed")
        let draftAfterTemplate =
            try await web.evaluateJavaScript(
                "document.querySelector('#agent-message [contenteditable]')?.textContent") as? String
        XCTAssertEqual(draftAfterTemplate, "保留我的原始草稿")

        // Open two-step effort/model popover -> adjust reasoning effort via slider -> switch model -> draft stays intact!
        _ = try await web.evaluateJavaScript("document.querySelector('button[aria-label=\"选择模型\"]')?.click()")
        try await waitJS(
            "document.querySelector('[data-agent-model-popover=\"effort\"]') !== null && document.querySelector('.agent-effort-slider [role=\"slider\"]') !== null",
            description: "Effort slider popover opened")
        _ = try await web.evaluateJavaScript(
            "document.querySelector('.agent-effort-slider [role=\"slider\"]')?.dispatchEvent(new KeyboardEvent('keydown', { key: 'ArrowRight', bubbles: true }))"
        )
        try await waitJS(
            "document.querySelector('button[aria-label=\"选择模型\"]')?.textContent?.includes('高') === true",
            description: "Reasoning effort updated to high")
        _ = try await web.evaluateJavaScript(
            "document.querySelector('[data-agent-model-switch=\"true\"]')?.click()"
        )
        try await waitJS(
            "document.querySelector('[data-agent-model-option=\"gemini-3-flash\"]') !== null",
            description: "Model list opened from effort popover")
        _ = try await web.evaluateJavaScript(
            "document.querySelector('[data-agent-model-option=\"gemini-3-flash\"]')?.click()"
        )
        try await waitJS(
            "document.querySelector('button[aria-label=\"选择模型\"]')?.textContent?.includes('Gemini 3 Flash') === true",
            description: "Model switched")
        _ = try await web.evaluateJavaScript(
            "document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true }))"
        )
        try await waitJS(
            "document.querySelector('[data-agent-context-ring=\"true\"][role=\"meter\"]') !== null",
            description: "Context usage ring rendered")
        let draftAfterModel =
            try await web.evaluateJavaScript(
                "document.querySelector('#agent-message [contenteditable]')?.textContent") as? String
        XCTAssertEqual(draftAfterModel, "保留我的原始草稿")

        // B. Search sidebar -> open long session -> verify 32-char project top bar & denied badge at 375/720/300 -> expand 2-file Diff -> load older history!
        _ = try await web.evaluateJavaScript(
            """
            (() => {
                const search = document.querySelector('input[type="search"]');
                const desc = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value');
                desc.set.call(search, '排查');
                search.dispatchEvent(new Event('input', { bubbles: true }));
            })()
            """)
        try await waitJS(
            "document.body.innerText.includes('排查高并发连接池长尾延迟')", description: "Sidebar search matched session")
        _ = try await web.evaluateJavaScript(
            "Array.from(document.querySelectorAll('[data-agent-sessions-nav] button, [data-agent-sessions-nav] a, [data-agent-sessions-nav] [role=button]')).find(el => el.textContent.includes('排查高并发连接池长尾延迟'))?.click()"
        )
        try await waitJS(
            "document.querySelector('[data-history-message=\"m-a1\"]') !== null",
            description: "Long session opened")

        // Verify 375, 720, and ultra-narrow 300 top bar & tool failure badge
        for (w, h, expectCompact) in [(375, 380, false), (720, 650, false), (300, 650, true)] {
            window.setContentSize(NSSize(width: w, height: h))
            web.setFrameSize(NSSize(width: w, height: h))
            try await waitJS(
                "innerWidth === \(w) && (\(w) >= 720 ? document.querySelector('[data-agent-sessions-nav]:not(dialog *)') !== null : document.querySelector('[data-agent-sessions-nav]:not(dialog *)') === null)",
                description: "Resized to \(w)x\(h)")
            let barAndBadge =
                try await web.evaluateJavaScript(
                    """
                    (() => {
                        const fullBtn = document.querySelector('[data-agent-project-files-full="true"]');
                        const compactBtn = document.querySelector('[data-agent-project-files-compact="true"]');
                        const activeBtn = fullBtn && getComputedStyle(fullBtn).display !== 'none' ? fullBtn : compactBtn;
                        const barR = document.querySelector('[data-agent-project-bar="true"]')?.getBoundingClientRect();
                        const btnR = activeBtn?.getBoundingClientRect();
                        const statusR = document.querySelector('[data-agent-session-live-status="true"]')?.getBoundingClientRect();
                        const toolRow = Array.from(document.querySelectorAll('[data-history-message="m-a1"] [role=button]')).find(el => el.innerText.includes('权限拒绝'));
                        const badge = Array.from(toolRow?.querySelectorAll('*') || []).find(el => el.textContent?.trim() === '权限拒绝' && el.children.length === 0);
                        return {
                            isCompact: activeBtn === compactBtn,
                            accessibleName: activeBtn?.getAttribute('aria-label') || activeBtn?.textContent?.trim(),
                            btnInside: Boolean(btnR && barR && btnR.right <= barR.right + 1),
                            btnNotTruncated: activeBtn === compactBtn || (fullBtn && fullBtn.scrollWidth <= fullBtn.clientWidth + 1),
                            statusVisible: Boolean(statusR && statusR.width > 40),
                            badgeNotTruncated: Boolean(badge && badge.scrollWidth <= badge.clientWidth + 1),
                        };
                    })()
                    """) as? [String: Any]
            XCTAssertEqual(
                barAndBadge?["isCompact"] as? Bool, expectCompact, "Wrong files button mode at \(w)px")
            XCTAssertEqual(barAndBadge?["accessibleName"] as? String, "项目文件")
            XCTAssertEqual(barAndBadge?["btnInside"] as? Bool, true)
            XCTAssertEqual(barAndBadge?["btnNotTruncated"] as? Bool, true)
            XCTAssertEqual(barAndBadge?["statusVisible"] as? Bool, true)
            XCTAssertEqual(barAndBadge?["badgeNotTruncated"] as? Bool, true)
        }

        // Back to 1280x800: expand 2-file apply_patch, load older history, test steer, stop (protecting draft), retry, and FilePreviewDialog!
        window.setContentSize(NSSize(width: 1280, height: 800))
        web.setFrameSize(NSSize(width: 1280, height: 800))
        try await waitJS("innerWidth === 1280", description: "Restored 1280x800")
        _ = try await web.evaluateJavaScript(
            "Array.from(document.querySelectorAll('[data-history-message=\"m-a1\"] [role=button][aria-expanded]')).find(el => el.textContent.includes('apply_patch'))?.click()"
        )
        try await waitJS(
            "document.querySelectorAll('.agent-applied-diff').length === 2",
            description: "2-file AppliedPatchDiff expanded")
        _ = try await web.evaluateJavaScript(
            "Array.from(document.querySelectorAll('button')).find(b => b.textContent.trim() === '加载更早消息')?.click()"
        )
        try await waitJS(
            "document.querySelector('[data-history-message=\"older-u1\"]') !== null",
            description: "Older history loaded upward")
        XCTAssertTrue(bridge.commands.contains(where: { $0.0 == "history.load" }))

        // Steer send during active run
        _ = try await web.evaluateJavaScript(
            """
            (() => {
                const input = document.querySelector('#agent-message [contenteditable]');
                input.focus();
                input.textContent = '补充检查连接释放';
                input.dispatchEvent(new Event('input', { bubbles: true }));
            })()
            """)
        try await waitJS(
            "!Array.from(document.querySelectorAll('button')).find(b => b.textContent.trim() === '发送插话')?.disabled",
            description: "Steer send enabled")
        _ = try await web.evaluateJavaScript(
            "Array.from(document.querySelectorAll('button')).find(b => b.textContent.trim() === '发送插话')?.click()"
        )
        try await waitUntil(timeout: TestTimeouts.short, description: "Steer chat.send dispatched") {
            bridge.commands.contains(where: { $0.0 == "chat.send" && ($0.1["text"] as? String) == "补充检查连接释放" }
            )
        }

        // Unsent draft survives Stop (chat.cancel), then retry failed turn!
        _ = try await web.evaluateJavaScript(
            """
            (() => {
                const input = document.querySelector('#agent-message [contenteditable]');
                input.focus();
                input.textContent = '别丢我的草稿';
                input.dispatchEvent(new Event('input', { bubbles: true }));
            })()
            """)
        _ = try await web.evaluateJavaScript("document.querySelector('button[aria-label*=\"停止\"]')?.click()")
        try await waitUntil(timeout: TestTimeouts.short, description: "chat.cancel dispatched") {
            bridge.commands.contains(where: { $0.0 == "chat.cancel" })
        }
        let draftAfterCancel =
            try await web.evaluateJavaScript(
                "document.querySelector('#agent-message [contenteditable]')?.textContent") as? String
        XCTAssertEqual(draftAfterCancel, "别丢我的草稿")

        bridge.longFailed = true
        bridge.pushSnapshot()
        try await waitJS(
            "Array.from(document.querySelectorAll('button')).some(b => b.textContent.trim() === '重试本轮任务')",
            description: "Retry button visible on failed turn")
        _ = try await web.evaluateJavaScript(
            "Array.from(document.querySelectorAll('button')).find(b => b.textContent.trim() === '重试本轮任务')?.click()"
        )
        try await waitUntil(timeout: TestTimeouts.short, description: "chat.retry dispatched") {
            bridge.commands.contains(where: { $0.0 == "chat.retry" })
        }

        // Open ProjectFiles -> FilePreviewDialog -> close and confirm ProjectFiles context intact!
        _ = try await web.evaluateJavaScript(
            "document.querySelector('[data-agent-project-files-full=\"true\"]')?.click()")
        try await waitJS(
            "document.body.innerText.includes('router_v2_handler.lua')",
            description: "ProjectFiles panel opened")
        _ = try await web.evaluateJavaScript(
            "document.querySelector('button[aria-label=\"预览文件 router_v2_handler.lua\"]')?.click()")
        try await waitJS(
            "document.querySelector('dialog[open] pre, dialog[open] code')?.textContent?.includes('dispatch(req, ctx)') === true",
            description: "FilePreviewDialog rendered code")
        _ = try await web.evaluateJavaScript(
            "Array.from(document.querySelectorAll('dialog[open] button')).find(b => b.textContent.trim() === '关闭')?.click()"
        )
        try await waitJS(
            "document.querySelector('dialog[open]') === null && document.body.innerText.includes('router_v2_handler.lua')",
            description: "Closing FilePreviewDialog restored ProjectFiles context")
        _ = try await web.evaluateJavaScript(
            "document.querySelector('button[aria-label=\"收起项目文件\"]')?.click()")
        try await waitJS(
            "document.querySelector('[data-project-files-drawer=\"true\"]') === null",
            description: "Closed ProjectFiles side panel")

        // C. Multi-question QuestionCard with empty / 1-line live draft / 4-line saved draft across 390x320, 375x380, 420x415:
        // heading, error alert, first invalid item, submit, and stop button MUST stay unobstructed; answer & cancel restore draft!
        func assertQuestionBounds(w: Int, h: Int, expectPreservedDraft: Bool, label: String) async throws {
            window.setContentSize(NSSize(width: w, height: h))
            web.setFrameSize(NSSize(width: w, height: h))
            try await waitJS(
                "innerWidth === \(w) && innerHeight === \(h)",
                description: "Resized QuestionCard to \(w)x\(h) (\(label))")
            let qBounds =
                try await web.evaluateJavaScript(
                    """
                    (() => {
                        const bar = document.querySelector('[data-agent-project-bar="true"]')?.getBoundingClientRect();
                        const card = document.querySelector('[data-agent-question-card="true"]')?.getBoundingClientRect();
                        const h4 = document.querySelector('[data-agent-question-card="true"] h4')?.getBoundingClientRect();
                        const err = document.querySelector('[data-agent-question-error="true"]')?.getBoundingClientRect();
                        const scroll = document.querySelector('.agent-question-scroll')?.getBoundingClientRect();
                        const firstInv = document.querySelector('[data-question-error="true"]')?.getBoundingClientRect();
                        const submit = document.querySelector('[data-agent-question-card="true"] button[type="submit"]');
                        const subR = submit?.getBoundingClientRect();
                        const subHit = subR ? document.elementFromPoint((subR.left + subR.right)/2, (subR.top + subR.bottom)/2) : null;
                        const stop = document.querySelector('button[aria-label*="停止"]');
                        const stopR = stop?.getBoundingClientRect();
                        const stopHit = stopR ? document.elementFromPoint((stopR.left + stopR.right)/2, (stopR.top + stopR.bottom)/2) : null;
                        const summary = document.querySelector('[data-agent-waiting-summary="true"]')?.textContent ?? '';
                        const minTop = bar ? bar.bottom : 0;
                        return {
                            cardClear: Boolean(card && card.top >= minTop - 1),
                            headingClear: Boolean(h4 && h4.top >= minTop - 1 && h4.bottom <= innerHeight),
                            errClear: Boolean(err && err.height >= 18 && err.top >= minTop - 1 && err.bottom <= innerHeight),
                            firstInvalidVisible: Boolean(scroll && firstInv && firstInv.bottom > scroll.top + 8 && firstInv.top < scroll.bottom - 8),
                            submitHit: Boolean(subHit && submit && (subHit === submit || submit.contains(subHit))),
                            stopHit: Boolean(stopHit && stop && (stopHit === stop || stop.contains(stopHit))),
                            hasDraftHint: summary.includes('已保留草稿'),
                            noDupBanner: !document.body.innerText.includes('请先在上方问题卡片'),
                        };
                    })()
                    """) as? [String: Any]
            XCTAssertEqual(
                qBounds?["cardClear"] as? Bool, true,
                "QuestionCard overlapped top bar at \(w)x\(h) (\(label))")
            XCTAssertEqual(
                qBounds?["headingClear"] as? Bool, true, "Heading clipped at \(w)x\(h) (\(label))")
            XCTAssertEqual(qBounds?["errClear"] as? Bool, true, "Error bar clipped at \(w)x\(h) (\(label))")
            XCTAssertEqual(
                qBounds?["firstInvalidVisible"] as? Bool, true,
                "First invalid item unreadable at \(w)x\(h) (\(label))")
            XCTAssertEqual(
                qBounds?["submitHit"] as? Bool, true, "Submit unreachable at \(w)x\(h) (\(label))")
            XCTAssertEqual(qBounds?["stopHit"] as? Bool, true, "Stop unreachable at \(w)x\(h) (\(label))")
            XCTAssertEqual(
                qBounds?["hasDraftHint"] as? Bool, expectPreservedDraft,
                "Waiting summary draft hint mismatch at \(w)x\(h) (\(label))")
            XCTAssertEqual(
                qBounds?["noDupBanner"] as? Bool, true,
                "Duplicate yellow warning banner must not appear at \(w)x\(h) (\(label))")
        }

        // C1. Type 1-line draft in running session BEFORE question arrives at 390x320 -> receive question -> empty submit!
        bridge.questionRunActive = true
        bridge.questionActive = false
        bridge.selectedId = "sess-question"
        bridge.pushSnapshot()
        window.setContentSize(NSSize(width: 390, height: 320))
        web.setFrameSize(NSSize(width: 390, height: 320))
        try await waitJS(
            "innerWidth === 390 && innerHeight === 320 && document.querySelector('#agent-message [contenteditable]') !== null",
            description: "Running sess-question ready at 390x320 before question arrives")
        _ = try await web.evaluateJavaScript(
            """
            (() => {
                const input = document.querySelector('#agent-message [contenteditable]');
                input.focus();
                input.textContent = '顺便再检查一下。';
                input.dispatchEvent(new Event('input', { bubbles: true }));
            })()
            """)
        bridge.questionActive = true
        bridge.pushSnapshot()
        try await waitJS(
            "document.querySelector('[data-agent-question-card=\"true\"]') !== null",
            description: "QuestionCard arrived with 1-line draft")
        _ = try await web.evaluateJavaScript(
            "document.querySelector('[data-agent-question-card=\"true\"] button[type=\"submit\"]')?.click()")
        try await waitJS(
            "document.querySelector('[data-agent-question-error=\"true\"]') !== null",
            description: "Validation error shown for 1-line draft")
        try await assertQuestionBounds(w: 390, h: 320, expectPreservedDraft: true, label: "1-line-live")

        // C2. Enter waiting session with 4-line saved draft -> verify 375x380, 420x415, 390x320!
        let fourLineDraft = "还有待补充的要点，先不要提交。\n还有待补充的要点，先不要提交。\n还有待补充的要点，先不要提交。\n还有待补充的要点，先不要提交。"
        bridge.drafts["sess-question"] = fourLineDraft
        bridge.selectedId = "sess-long"
        bridge.pushSnapshot()
        try await waitJS(
            "document.querySelector('[data-agent-question-card=\"true\"]') === null",
            description: "Left sess-question")
        bridge.selectedId = "sess-question"
        bridge.pushSnapshot()
        try await waitJS(
            "document.querySelector('[data-agent-question-card=\"true\"]') !== null",
            description: "Re-entered sess-question with 4-line saved draft")
        _ = try await web.evaluateJavaScript(
            "document.querySelector('[data-agent-question-card=\"true\"] button[type=\"submit\"]')?.click()")
        try await waitJS(
            "document.querySelector('[data-agent-question-error=\"true\"]') !== null",
            description: "Validation error shown for 4-line saved draft")
        for (w, h) in [(375, 380), (420, 415), (390, 320)] {
            try await assertQuestionBounds(w: w, h: h, expectPreservedDraft: true, label: "4-line-saved")
        }

        // C3. Fill Q1/Q2 + IME in 其他补充 -> resize 390x320 -> 390x844 -> submit -> verify 4-line draft restored & no accidental chat.send!
        let sendCountBeforeAnswer = bridge.commands.filter { $0.0 == "chat.send" }.count
        _ = try await web.evaluateJavaScript(
            """
            (() => {
                const card = document.querySelector('[data-agent-question-card="true"]');
                card.querySelector('input[type="radio"]')?.click();
                const cbs = Array.from(card.querySelectorAll('input[type="checkbox"]'));
                cbs.forEach(cb => cb.click());
                const other = card.querySelector('input[type="text"]');
                if (other) {
                    other.focus();
                    other.dispatchEvent(new CompositionEvent('compositionstart', { bubbles: true, data: '' }));
                    const desc = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value');
                    desc.set.call(other, '灰度期间关注错误率');
                    other.dispatchEvent(new Event('input', { bubbles: true }));
                    other.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', isComposing: true, bubbles: true, cancelable: true }));
                    other.dispatchEvent(new CompositionEvent('compositionend', { bubbles: true, data: '灰度期间关注错误率' }));
                    other.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', isComposing: false, bubbles: true, cancelable: true }));
                }
            })()
            """)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertFalse(
            bridge.commands.contains(where: { $0.0 == "question.answer" }),
            "IME confirmation Enter in QuestionCard 其他补充 must not submit form")

        window.setContentSize(NSSize(width: 390, height: 844))
        web.setFrameSize(NSSize(width: 390, height: 844))
        try await waitJS(
            "innerWidth === 390 && innerHeight === 844", description: "Resized QuestionCard to 390x844")
        let kept =
            try await web.evaluateJavaScript(
                """
                (() => {
                    const card = document.querySelector('[data-agent-question-card="true"]');
                    return {
                        radioChecked: Boolean(card.querySelector('input[type="radio"]:checked')),
                        checkedBoxes: card.querySelectorAll('input[type="checkbox"]:checked').length,
                        otherValue: card.querySelector('input[type="text"]')?.value ?? '',
                    };
                })()
                """) as? [String: Any]
        XCTAssertEqual(kept?["radioChecked"] as? Bool, true)
        XCTAssertEqual(kept?["checkedBoxes"] as? Int, 2)
        XCTAssertEqual(kept?["otherValue"] as? String, "灰度期间关注错误率")

        _ = try await web.evaluateJavaScript(
            "document.querySelector('[data-agent-question-card=\"true\"] button[type=\"submit\"]')?.click()")
        try await waitJS(
            "document.querySelector('[data-agent-question-card=\"true\"]') === null",
            description: "QuestionCard cleared after valid submit")
        XCTAssertEqual(bridge.commands.filter { $0.0 == "question.answer" }.count, 1)
        XCTAssertEqual(
            bridge.commands.filter { $0.0 == "chat.send" }.count, sendCountBeforeAnswer,
            "Answering QuestionCard must not accidentally send preserved draft")
        let restoredAfterAnswer =
            try await web.evaluateJavaScript(
                """
                (() => {
                    const el = document.querySelector('#agent-message [contenteditable]');
                    const r = el?.getBoundingClientRect();
                    return { visible: Boolean(r && r.height > 20), text: el?.textContent ?? '' };
                })()
                """) as? [String: Any]
        XCTAssertEqual(restoredAfterAnswer?["visible"] as? Bool, true)
        XCTAssertEqual(restoredAfterAnswer?["text"] as? String, fourLineDraft)

        // C4. Re-enter waiting question and click Stop (chat.cancel) -> 4-line draft still restored cleanly!
        bridge.questionRunActive = true
        bridge.questionActive = true
        bridge.pushSnapshot()
        try await waitJS(
            "document.querySelector('[data-agent-question-card=\"true\"]') !== null",
            description: "QuestionCard re-shown for cancel recovery test")
        _ = try await web.evaluateJavaScript("document.querySelector('button[aria-label*=\"停止\"]')?.click()")
        try await waitJS(
            "document.querySelector('[data-agent-question-card=\"true\"]') === null",
            description: "QuestionCard cleared after Stop cancel")
        let restoredAfterCancel =
            try await web.evaluateJavaScript(
                """
                (() => {
                    const el = document.querySelector('#agent-message [contenteditable]');
                    const r = el?.getBoundingClientRect();
                    return { visible: Boolean(r && r.height > 20), text: el?.textContent ?? '' };
                })()
                """) as? [String: Any]
        XCTAssertEqual(restoredAfterCancel?["visible"] as? Bool, true)
        XCTAssertEqual(restoredAfterCancel?["text"] as? String, fourLineDraft)
        XCTAssertEqual(
            bridge.commands.filter { $0.0 == "chat.send" }.count, sendCountBeforeAnswer,
            "Cancelling waiting question must not accidentally send preserved draft")
    }
}

@MainActor
private final class WebHarness: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    let web: WKWebView
    private let core: HostCore
    private var lease: UUID?
    private var snapshot: [String: Any]?
    private var loaded = false
    private var started = false
    private var presentationId = UUID().uuidString
    private var toolbarItems: [[String: Any]] = []
    private(set) var presentations: [[String: Any]] = []
    private var snapshotWaiters: [(id: UUID, predicate: ([String: Any]) -> Bool, resume: () -> Void)] = []

    init(core: HostCore, entry: AppCatalog.Entry) {
        self.core = core
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(AppAssets(entry: entry), forURLScheme: "skynet-app")
        web = WKWebView(frame: NSRect(x: 0, y: 0, width: 1200, height: 780), configuration: config)
        super.init()
        config.userContentController.add(self, name: "skynet")
        web.navigationDelegate = self
        lease = core.attach(appId: entry.manifest.id) { [weak self] snapshot in
            DispatchQueue.main.async {
                guard let self else { return }
                self.snapshot = snapshot
                var remaining: [(id: UUID, predicate: ([String: Any]) -> Bool, resume: () -> Void)] = []
                for waiter in self.snapshotWaiters {
                    if waiter.predicate(snapshot) {
                        waiter.resume()
                    } else {
                        remaining.append(waiter)
                    }
                }
                self.snapshotWaiters = remaining
                if self.loaded { self.emit(["kind": "snapshot", "value": snapshot]) }
                if !self.started {
                    self.started = true
                    self.web.load(
                        URLRequest(url: URL(string: "skynet-app://\(entry.manifest.id)/ui/index.html")!))
                }
            }
        }
    }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let id = body["requestId"] as? String,
            let kind = body["kind"] as? String, let lease
        else { return }
        if kind == "view.toolbar", body["presentationId"] as? String == presentationId {
            toolbarItems = dictionary(body["input"])["items"] as? [[String: Any]] ?? []
            emit(["requestId": id, "value": [:]])
            return
        }
        if kind == "view.ready" {
            guard body["presentationId"] as? String == presentationId else { return }
            web.evaluateJavaScript(
                """
                ({dark: document.documentElement.dataset.theme==='dark',
                  section: document.querySelector('h1')?.textContent})
                """
            ) { [weak self] value, error in
                XCTAssertNil(error)
                if let value = value as? [String: Any] { self?.presentations.append(value) }
                self?.emit(["requestId": id, "value": [:]])
            }
            return
        }
        core.request(lease: lease, kind: kind, input: dictionary(body["input"])) { [weak self] result in
            DispatchQueue.main.async {
                switch result {
                case .success(let value): self?.emit(["requestId": id, "value": value])
                case .failure(let error): self?.emit(["requestId": id, "error": String(describing: error)])
                }
            }
        }
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loaded = true
        if let snapshot { emit(["kind": "snapshot", "value": snapshot]) }
    }
    func webView(
        _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        do {
            loaded = false
            toolbarItems = []
            presentationId = UUID().uuidString
            let controller = web.configuration.userContentController
            controller.removeAllUserScripts()
            controller.addUserScript(
                try AppPresentation.bootstrap(snapshot: snapshot ?? [:], presentationId: presentationId))
            decisionHandler(.allow)
        } catch {
            XCTFail("Cannot prepare presentation: \(error)")
            decisionHandler(.cancel)
        }
    }
    private func emit(_ message: [String: Any]) {
        guard let data = try? jsonData(message), let json = String(data: data, encoding: .utf8) else {
            return
        }
        web.evaluateJavaScript("window.dispatchEvent(new CustomEvent('skynet:message',{detail:\(json)}))")
    }
    private func diagnostics() async -> String {
        let rev = snapshot?["revision"] ?? "nil"
        let toolbars = toolbarItems.compactMap { $0["id"] as? String }.joined(separator: ",")
        let webState =
            (try? await web.evaluateJavaScript(
                "JSON.stringify({readyState:document.readyState,visibility:document.visibilityState,identity:window.__skynetPresentationId,text:document.body?.innerText?.slice(0,400)})"
            )) as? String ?? "<eval-failed>"
        return "presentationId=\(presentationId) revision=\(rev) toolbar=[\(toolbars)] web=\(webState)"
    }

    func waitForSnapshot(
        matching predicate: @escaping ([String: Any]) -> Bool,
        timeout: TimeInterval = TestTimeouts.standard,
        description: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        if let current = snapshot, predicate(current) { return }
        let waiterId = UUID()
        let matched = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            var resumed = false
            let finish: (Bool) -> Void = { ok in
                guard !resumed else { return }
                resumed = true
                self.snapshotWaiters.removeAll { $0.id == waiterId }
                continuation.resume(returning: ok)
            }
            self.snapshotWaiters.append((id: waiterId, predicate: predicate, resume: { finish(true) }))
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
                finish(false)
            }
        }
        if !matched {
            let detail = await diagnostics()
            XCTFail(
                "Timed out after \(String(format: "%.1f", timeout))s waiting for snapshot: \(description)\n\(detail)",
                file: file, line: line)
            throw failure("snapshot", "Timed out waiting for snapshot: \(description)")
        }
    }

    func waitForScrollSettled(
        selector: String,
        timeout: TimeInterval = TestTimeouts.short,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let selectorJSON = String(data: try jsonData(selector), encoding: .utf8)!
        var previous: Double?
        var stableSamples = 0
        // WebHarness 的 WKWebView 不挂载到可见窗口，避免依赖可能暂停的 requestAnimationFrame，
        // 统一由 Swift 侧 waitUntil 控制总超时，连续两次采样 scrollTop 稳定即返回。
        try await waitUntil(
            timeout: timeout,
            pollInterval: .milliseconds(50),
            description: "Scroll settled for \(selector)",
            diagnostics: { await self.diagnostics() },
            file: file,
            line: line,
            condition: {
                guard
                    let current =
                        (try? await self.web.evaluateJavaScript(
                            "document.querySelector(\(selectorJSON))?.scrollTop")) as? Double,
                    current.isFinite
                else {
                    previous = nil
                    stableSamples = 0
                    return false
                }
                if let prev = previous, abs(current - prev) < 0.5 {
                    stableSamples += 1
                    if stableSamples >= 2 { return true }
                } else {
                    stableSamples = 0
                }
                previous = current
                return false
            }
        )
    }

    func untilToolbar(
        _ action: String, labelContaining: String, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        try await waitUntil(
            timeout: TestTimeouts.standard,
            description: "Missing toolbar action: \(action)",
            diagnostics: { await self.diagnostics() },
            file: file,
            line: line,
            condition: {
                self.toolbarItems.contains(where: {
                    $0["id"] as? String == action
                        && ($0["label"] as? String)?.contains(labelContaining) == true
                })
            }
        )
    }
    func activateToolbar(_ action: String, file: StaticString = #filePath, line: UInt = #line) async throws {
        try await waitUntil(
            timeout: TestTimeouts.standard,
            description: "Missing declared toolbar action: \(action)",
            diagnostics: { await self.diagnostics() },
            file: file,
            line: line,
            condition: {
                let choices = self.toolbarItems.flatMap { ($0["choices"] as? [[String: Any]]) ?? [$0] }
                return choices.contains(where: { $0["id"] as? String == action })
            }
        )
        _ = try await web.callAsyncJavaScript(
            "window.dispatchEvent(new CustomEvent('skynet:toolbar', {detail: {id, presentationId}}));",
            arguments: ["id": action, "presentationId": presentationId], in: nil, contentWorld: .page)
    }
    func click(
        _ label: String, requireEnabled: Bool = true, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let json = String(data: try jsonData(label), encoding: .utf8)!
        let checkEnabled = requireEnabled ? "true" : "false"
        var lastReason = "none"
        try await waitUntil(
            timeout: TestTimeouts.standard,
            description: "Click WebKit control: \(label) (requireEnabled=\(requireEnabled))",
            diagnostics: {
                let base = await self.diagnostics()
                return "\(base)\nclickDiag=\(lastReason)"
            },
            file: file,
            line: line,
            condition: {
                let result =
                    try? await self.web.evaluateJavaScript(
                        """
                        (()=>{
                            // WebHarness 的 WKWebView 不挂载到可见窗口，hidden 态下 WebKit 会暂停有限 CSS 过渡（如 Drawer 滑入、SideNavItem 展开）；
                            // 推进这些已启动但被挂起的有限过渡到终态，不绕过真实遮挡、inert 或不可见校验。
                            if(document.visibilityState==='hidden'&&typeof document.getAnimations==='function'){
                                for(const anim of document.getAnimations()){
                                    if(anim.effect?.getTiming().iterations!==Infinity&&anim.playState!=='finished'){
                                        try{anim.finish();}catch{}
                                    }
                                }
                            }
                            const dialogs=Array.from(document.querySelectorAll('dialog[open]'));
                            const root=dialogs[dialogs.length-1]??document;
                            const isInert=el=>{
                                for(let n=el;n;n=n.parentElement){
                                    if(n.inert||n.hasAttribute('inert'))return true;
                                }
                                return false;
                            };
                            const reasons=[];
                            const labelOf=b=>b.getAttribute('aria-label')||b.textContent.trim();
                            const buttons=Array.from(root.querySelectorAll('button')).filter(b=>
                                b.getAttribute('aria-label')===\(json)||b.textContent.trim()===\(json)
                            );
                            if(buttons.length===0)return {ok:false,reason:'no-button-in-'+(dialogs.length?'dialog':'document')};
                            const visibleHit=b=>{
                                const rect=b.getBoundingClientRect();
                                if(rect.width<=0||rect.height<=0)return {ok:false,reason:'zero-rect'};
                                const left=Math.max(0,rect.left),right=Math.min(window.innerWidth,rect.right);
                                const top=Math.max(0,rect.top),bottom=Math.min(window.innerHeight,rect.bottom);
                                if(right<=left||bottom<=top)return {ok:false,reason:'out-of-viewport:'+Math.round(rect.left)+','+Math.round(rect.top)+','+Math.round(rect.right)+','+Math.round(rect.bottom)+'/'+window.innerWidth+'x'+window.innerHeight};
                                if(!\(checkEnabled))return {ok:true};
                                const cx=left+(right-left)/2,cy=top+(bottom-top)/2;
                                const hit=document.elementFromPoint(cx,cy);
                                if(!hit||(hit!==b&&!b.contains(hit))){
                                    return {ok:false,reason:'occluded-by:'+(hit?hit.tagName+'['+(hit.getAttribute('role')||'')+']('+((hit.textContent||'').trim().slice(0,24))+')':'null')+'@'+Math.round(cx)+','+Math.round(cy)};
                                }
                                return {ok:true};
                            };
                            // 有打开弹窗时只查最顶层弹窗内部，并校验可见性、inert 与命中区域（必要时滚动入视口）。
                            for(const b of buttons){
                                if(b.closest('[hidden], dialog:not([open])')){reasons.push('hidden-ancestor');continue;}
                                if(isInert(b)){reasons.push('inert');continue;}
                                if(b.getClientRects().length===0){reasons.push('no-rects');continue;}
                                const style=getComputedStyle(b);
                                if(style.display==='none'||style.visibility==='hidden'||style.visibility==='collapse'||Number.parseFloat(style.opacity)===0){
                                    reasons.push('style:'+style.display+'/'+style.visibility+'/opacity='+style.opacity);
                                    continue;
                                }
                                if(\(checkEnabled)&&(b.disabled||b.getAttribute('aria-disabled')==='true'||style.pointerEvents==='none')){
                                    reasons.push('disabled-or-pe:'+b.disabled+'/'+b.getAttribute('aria-disabled')+'/'+style.pointerEvents);
                                    continue;
                                }
                                let check=visibleHit(b);
                                if(!check.ok){
                                    b.scrollIntoView({block:'center',inline:'center',behavior:'instant'});
                                    check=visibleHit(b);
                                }
                                if(!check.ok){reasons.push(check.reason);continue;}
                                b.click();
                                return {ok:true};
                            }
                            return {ok:false,reason:reasons.join('; ')||'unmatched:'+labelOf(buttons[0])};
                        })()
                        """) as? [String: Any]
                if result?["ok"] as? Bool == true { return true }
                if let reason = result?["reason"] as? String { lastReason = reason }
                return false
            }
        )
    }
    func until(_ condition: String, file: StaticString = #filePath, line: UInt = #line) async throws {
        try await waitUntil(
            timeout: TestTimeouts.standard,
            description: "WebKit condition: \(condition)",
            diagnostics: { await self.diagnostics() },
            file: file,
            line: line,
            condition: {
                (try? await self.web.evaluateJavaScript(condition)) as? Bool == true
            }
        )
    }
    func waitForPresentation(_ count: Int, file: StaticString = #filePath, line: UInt = #line) async throws {
        try await waitUntil(
            timeout: TestTimeouts.standard,
            description: "Presentation \(count) ready",
            diagnostics: { await self.diagnostics() },
            file: file,
            line: line,
            condition: {
                self.presentations.count >= count
            }
        )
    }
    func close() {
        if let lease { core.detach(lease) }
        web.configuration.userContentController.removeScriptMessageHandler(forName: "skynet")
        web.stopLoading()
    }
    func capture(_ url: URL) async throws {
        let image = try await web.takeSnapshot(configuration: nil)
        let tiff = try XCTUnwrap(image.tiffRepresentation)
        let png = try XCTUnwrap(NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]))
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try png.write(to: url)
    }
}
