import XCTest

@testable import SkynetHostCore

final class WorkspaceTests: XCTestCase {
    func testDesktopInsertionRecoveryAndAppCatalogChanges() throws {
        var workspace = Workspace()
        let apps: Set<String> = ["agent", "settings", "notes"]
        workspace.reconcileLaunchers(knownApps: apps)
        XCTAssertEqual(workspace.layouts.wide.dock, ["agent", "settings"])
        XCTAssertEqual(workspace.layouts.wide.desktop, ["notes"])
        XCTAssertEqual(workspace.layouts.narrow.dock, ["agent", "settings"])
        XCTAssertEqual(workspace.layouts.narrow.desktop, ["notes"])
        try workspace.apply(
            "undock", ["appId": "settings", "beforeAppId": "notes", "tier": "wide"], knownApps: apps)
        try workspace.apply(
            "undock", ["appId": "agent", "beforeAppId": "notes", "tier": "wide"], knownApps: apps)
        XCTAssertThrowsError(
            try workspace.apply(
                "dock", ["appId": "settings", "beforeAppId": "notes", "tier": "wide"], knownApps: apps))
        workspace = try JSONDecoder().decode(Workspace.self, from: JSONEncoder().encode(workspace))
        XCTAssertEqual(workspace.layouts.wide.desktop, ["settings", "agent", "notes"])
        XCTAssertEqual(workspace.layouts.wide.dock, [])
        XCTAssertEqual(workspace.layouts.narrow.dock, ["agent", "settings"])
        XCTAssertEqual(workspace.layouts.narrow.desktop, ["notes"])
        workspace.reconcileLaunchers(knownApps: ["agent", "settings", "calendar"])
        XCTAssertEqual(workspace.layouts.wide.desktop, ["settings", "agent", "calendar"])
        XCTAssertEqual(workspace.layouts.narrow.dock, ["agent", "settings"])
        XCTAssertEqual(workspace.layouts.narrow.desktop, ["calendar"])
    }

    func testDockOrderSurvivesRelaunchIncludingEmptyDock() throws {
        let apps: Set<String> = ["settings", "agent", "app-center"]
        var workspace = Workspace()
        XCTAssertEqual(workspace.layouts.wide.dock, ["agent", "settings", "app-center"])
        XCTAssertEqual(workspace.layouts.narrow.dock, ["agent", "settings", "app-center"])
        try workspace.apply(
            "dock", ["appId": "settings", "beforeAppId": "agent", "tier": "wide"], knownApps: apps)
        workspace = try JSONDecoder().decode(Workspace.self, from: JSONEncoder().encode(workspace))
        XCTAssertEqual(workspace.layouts.wide.dock, ["settings", "agent", "app-center"])
        XCTAssertEqual(workspace.layouts.narrow.dock, ["agent", "settings", "app-center"])
        for id in workspace.layouts.wide.dock {
            try workspace.apply("undock", ["appId": id, "tier": "wide"], knownApps: apps)
        }
        for id in workspace.layouts.narrow.dock {
            try workspace.apply("undock", ["appId": id, "tier": "narrow"], knownApps: apps)
        }
        workspace = try JSONDecoder().decode(Workspace.self, from: JSONEncoder().encode(workspace))
        XCTAssertEqual(workspace.layouts.wide.dock, [])
        XCTAssertEqual(workspace.layouts.narrow.dock, [])
        XCTAssertEqual(workspace.mode, "desktop")
        XCTAssertTrue(workspace.recent.isEmpty)

        // Existing saved single-app Dock must stay intact rather than being reset to the 3-app default.
        let savedLegacyJSON = Data(
            """
            {"layouts":{"wide":{"dock":["agent"],"desktop":["app-center","settings"]},"narrow":{"dock":["agent"],"desktop":["app-center","settings"]}}}
            """.utf8)
        var saved = try JSONDecoder().decode(Workspace.self, from: savedLegacyJSON)
        saved.reconcileLaunchers(knownApps: apps)
        XCTAssertEqual(saved.layouts.wide.dock, ["agent"])
        XCTAssertEqual(saved.layouts.wide.desktop, ["app-center", "settings"])
        XCTAssertEqual(saved.layouts.narrow.dock, ["agent"])
        XCTAssertEqual(saved.layouts.narrow.desktop, ["app-center", "settings"])
    }

    func testTwoTierDockLimitsAndNarrowDerivation() throws {
        let apps = Set((1...9).map { "a\($0)" })
        let wideOnlyJSON = Data(
            """
            {"layouts":{"wide":{"dock":["a1","a2","a3","a4","a5","a6"],"desktop":["a7","a8","a9"]}}}
            """.utf8)
        var workspace = try JSONDecoder().decode(Workspace.self, from: wideOnlyJSON)
        XCTAssertEqual(workspace.layouts.wide.dock, ["a1", "a2", "a3", "a4", "a5", "a6"])
        XCTAssertEqual(workspace.layouts.narrow.dock, ["a1", "a2", "a3", "a4"])
        XCTAssertEqual(workspace.layouts.narrow.desktop, ["a5", "a6", "a7", "a8", "a9"])

        XCTAssertThrowsError(
            try workspace.apply("dock", ["appId": "a5", "tier": "narrow"], knownApps: apps)
        ) { error in
            XCTAssertEqual((error as? HostError)?.code, "input")
        }
        try workspace.apply(
            "dock", ["appId": "a4", "beforeAppId": "a1", "tier": "narrow"], knownApps: apps)
        XCTAssertEqual(workspace.layouts.narrow.dock, ["a4", "a1", "a2", "a3"])

        try workspace.apply("dock", ["appId": "a7", "tier": "wide"], knownApps: apps)
        try workspace.apply("dock", ["appId": "a8", "tier": "wide"], knownApps: apps)
        XCTAssertEqual(workspace.layouts.wide.dock.count, Workspace.wideDockLimit)
        XCTAssertThrowsError(
            try workspace.apply("dock", ["appId": "a9", "tier": "wide"], knownApps: apps))
        XCTAssertThrowsError(
            try workspace.apply("dock", ["appId": "a9"], knownApps: apps)
        ) { error in
            XCTAssertEqual((error as? HostError)?.code, "input")
        }
        XCTAssertThrowsError(
            try workspace.apply("undock", ["appId": "a1"], knownApps: apps)
        ) { error in
            XCTAssertEqual((error as? HostError)?.code, "input")
        }

        let oversizedJSON = Data(
            """
            {"layouts":{"wide":{"dock":["a1","a2","a3","a4","a5","a6","a7","a8","a9"],"desktop":[]},"narrow":{"dock":["a1","a2","a3","a4","a5"],"desktop":["a6"]}}}
            """.utf8)
        var clamped = try JSONDecoder().decode(Workspace.self, from: oversizedJSON)
        clamped.reconcileLaunchers(knownApps: apps)
        XCTAssertEqual(clamped.layouts.wide.dock.count, Workspace.wideDockLimit)
        XCTAssertEqual(clamped.layouts.wide.desktop, ["a9"])
        XCTAssertEqual(clamped.layouts.narrow.dock.count, Workspace.narrowDockLimit)
        XCTAssertEqual(clamped.layouts.narrow.dock, ["a1", "a2", "a3", "a4"])
        XCTAssertEqual(clamped.layouts.narrow.desktop, ["a5", "a6", "a7", "a8", "a9"])

        // Uninstalled apps in wide.dock must be stripped BEFORE deriving missing narrow.dock (matches Web).
        let staleWideOnlyJSON = Data(
            """
            {"layouts":{"wide":{"dock":["removed","a1","a2","a3","a4","a5"]}}}
            """.utf8)
        var reconciled = try JSONDecoder().decode(Workspace.self, from: staleWideOnlyJSON)
        reconciled.reconcileLaunchers(knownApps: Set(["a1", "a2", "a3", "a4", "a5"]))
        XCTAssertEqual(reconciled.layouts.wide.dock, ["a1", "a2", "a3", "a4", "a5"])
        XCTAssertEqual(reconciled.layouts.narrow.dock, ["a1", "a2", "a3", "a4"])
        XCTAssertEqual(reconciled.layouts.narrow.desktop, ["a5"])
    }

    func testColdLaunchLoadsOnlyLauncherOrderAndVerifiedAgentData() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let gateway = "http://localhost:18787"
        let user = ["url": gateway, "username": "alice", "userId": "id-a"]
        let legacy = try DocumentStore(root: root.appendingPathComponent("state"))
        let key = "agent-" + AccountSession.key(gateway: gateway, identity: "alice")
        try legacy.write(
            key, ["state": ["configuration": user, "selectedId": "s", "drafts": ["s": "draft"]]])
        let apps: Set<String> = ["settings", "agent"]
        let other = try AccountSession(
            dataRoot: root, user: user.merging(["userId": "id-b"]) { _, b in b }, knownApps: apps)
        XCTAssertNil(try other.store.read("agent"))
        let login = try AccountSession(dataRoot: root, user: user, knownApps: apps)
        try login.apply("dock", ["appId": "settings", "tier": "wide"], knownApps: apps)
        try login.apply("undock", ["appId": "agent", "tier": "narrow"], knownApps: apps)
        try login.apply("undock", ["appId": "settings", "tier": "narrow"], knownApps: apps)
        try login.apply("open", ["appId": "agent"], knownApps: apps)
        try login.apply("split", ["appId": "agent", "edge": "right"], knownApps: apps)
        try login.apply("resize", ["ratio": 0.6], knownApps: apps)
        var preferences = login.preferences
        preferences.wallpaper = "forest"
        try login.save(preferences)
        let relaunched = try AccountSession(dataRoot: root, user: user, knownApps: apps)
        XCTAssertEqual(relaunched.preferences.wallpaper, "forest")
        XCTAssertEqual(relaunched.preferences.workspace.layouts, login.preferences.workspace.layouts)
        XCTAssertEqual(relaunched.preferences.workspace.layouts.wide.dock, ["agent", "settings"])
        XCTAssertEqual(relaunched.preferences.workspace.layouts.narrow.dock, [])
        XCTAssertEqual(relaunched.preferences.workspace.mode, "desktop")
        XCTAssertEqual(relaunched.preferences.workspace.ratio, 0.5)
        XCTAssertTrue(relaunched.preferences.workspace.recent.isEmpty)
        XCTAssertTrue(relaunched.preferences.workspace.panes.isEmpty)
        XCTAssertEqual(
            dictionary(try relaunched.store.read("agent")?["state"])["drafts"] as? [String: String],
            ["s": "draft"])
        XCTAssertNil(try legacy.read(key))
    }

    func testSplitDesktopLaunchAndRestore() throws {
        var workspace = Workspace()
        let apps: Set<String> = ["settings", "agent"]
        try workspace.apply("open", ["appId": "settings"], knownApps: apps)
        try workspace.apply("split", ["appId": "settings", "edge": "left"], knownApps: apps)
        XCTAssertEqual(workspace.panes, ["settings", nil])
        try workspace.apply("resize", ["ratio": 1.0 / 3.0], knownApps: apps)
        try workspace.apply("open", ["appId": "agent"], knownApps: apps)
        XCTAssertEqual(workspace.panes, ["settings", "agent"])
        try workspace.apply("overview", [:], knownApps: apps)
        try workspace.apply("restore", ["appId": "agent"], knownApps: apps)
        XCTAssertEqual(workspace.panes, ["settings", "agent"])
        XCTAssertEqual(workspace.ratio, 1.0 / 3.0)
        try workspace.apply("close", ["appId": "settings"], knownApps: apps)
        XCTAssertEqual(workspace.panes, [nil, "agent"])
        try workspace.apply("home", [:], knownApps: apps)
        XCTAssertEqual(workspace.mode, "desktop")
    }

    func testRejectUnknownAppsAndInvalidRatios() throws {
        var workspace = Workspace()
        XCTAssertThrowsError(try workspace.apply("open", ["appId": "missing"], knownApps: []))
        XCTAssertThrowsError(try workspace.apply("resize", ["ratio": Double.nan], knownApps: []))
        XCTAssertThrowsError(try workspace.apply("resize", ["ratio": 2], knownApps: []))
        for ratio in [0.0, 0.32, 0.68, 1.0] {
            XCTAssertThrowsError(try workspace.apply("resize", ["ratio": ratio], knownApps: []))
        }
        for ratio in [1.0 / 3, 0.5, 2.0 / 3] {
            try workspace.apply("resize", ["ratio": ratio], knownApps: [])
            XCTAssertEqual(workspace.ratio, ratio)
        }
    }

    func testSplitSwapsKeepBothAppsAndTheirWidths() throws {
        var workspace = Workspace()
        let apps: Set<String> = ["settings", "agent"]
        try workspace.apply("open", ["appId": "settings"], knownApps: apps)
        try workspace.apply("split", ["appId": "settings", "edge": "left"], knownApps: apps)
        try workspace.apply("resize", ["ratio": 1.0 / 3], knownApps: apps)
        try workspace.apply("open", ["appId": "agent"], knownApps: apps)
        try workspace.apply("split", ["appId": "settings", "edge": "right"], knownApps: apps)
        XCTAssertEqual(workspace.panes, ["agent", "settings"])
        XCTAssertEqual(workspace.ratio, 2.0 / 3)
        try workspace.apply("split", ["appId": "agent", "edge": "left"], knownApps: apps)
        XCTAssertEqual(workspace.panes, ["agent", "settings"])
        try workspace.apply("split", ["appId": "agent", "edge": "right"], knownApps: apps)
        XCTAssertEqual(workspace.panes, ["settings", "agent"])
        XCTAssertEqual(workspace.ratio, 1.0 / 3, accuracy: 0.000001)
    }

    func testEmptyOverviewStaysDismissible() throws {
        var workspace = Workspace()
        let apps: Set<String> = ["agent"]
        try workspace.apply("open", ["appId": "agent"], knownApps: apps)
        try workspace.apply("overview", [:], knownApps: apps)
        try workspace.apply("close", ["appId": "agent"], knownApps: apps)
        XCTAssertEqual(workspace.mode, "overview")
        XCTAssertTrue(workspace.recent.isEmpty)
        try workspace.apply("home", [:], knownApps: apps)
        XCTAssertEqual(workspace.mode, "desktop")
    }

    func testCollapseKeepsTheOtherPaneAndBothAppsInBackground() throws {
        let apps: Set<String> = ["settings", "agent"]
        for panes: [String?] in [["settings", "agent"], ["settings", nil], [nil, "agent"]] {
            for edge in ["left", "right"] {
                var workspace = Workspace()
                workspace.mode = "apps"
                workspace.panes = panes
                workspace.ratio = edge == "left" ? 1.0 / 3 : 2.0 / 3
                workspace.recent = ["agent", "settings"]
                let remaining = panes[edge == "left" ? 1 : 0]
                try workspace.apply("collapse", ["edge": edge], knownApps: apps)
                XCTAssertEqual(workspace.panes, remaining.map { [$0] } ?? [])
                XCTAssertEqual(workspace.mode, remaining == nil ? "desktop" : "apps")
                XCTAssertEqual(workspace.recent, ["agent", "settings"])
                XCTAssertEqual(workspace.ratio, 0.5)
            }
        }
    }

    func testCollapseRejectsInvalidEdgeAndInactiveSplit() throws {
        let apps: Set<String> = ["settings", "agent"]
        var workspace = Workspace()
        workspace.mode = "apps"
        workspace.panes = ["settings", "agent"]
        for input: [String: Any] in [[:], ["edge": "middle"], ["edge": 1]] {
            XCTAssertThrowsError(try workspace.apply("collapse", input, knownApps: apps))
            XCTAssertEqual(workspace.panes, ["settings", "agent"])
        }
        for mode in ["desktop", "overview"] {
            workspace.mode = mode
            XCTAssertThrowsError(try workspace.apply("collapse", ["edge": "left"], knownApps: apps))
            XCTAssertEqual(workspace.mode, mode)
            XCTAssertEqual(workspace.panes, ["settings", "agent"])
        }
        workspace.mode = "apps"
        for panes: [String?] in [[], ["settings"]] {
            workspace.panes = panes
            XCTAssertThrowsError(try workspace.apply("collapse", ["edge": "right"], knownApps: apps))
            XCTAssertEqual(workspace.panes, panes)
        }
    }

    func testActionSchemasAreClosedAndValidateValues() throws {
        let schema: [String: Any] = [
            "type": "object", "properties": ["name": ["type": "string", "maxLength": 8]],
            "required": ["name"], "additionalProperties": false,
        ]
        try Schema.check(schema)
        try Schema.validate(["name": "Agent"], against: schema)
        XCTAssertThrowsError(try Schema.validate(["name": "Agent", "secret": 1], against: schema))
        XCTAssertThrowsError(try Schema.validate(["name": true], against: schema))
        XCTAssertThrowsError(try Schema.check(["type": "string", "pattern": ".*"]))
        for malformed: [String: Any] in [
            ["type": "object", "additionalProperties": false, "required": ["missing"]],
            ["type": "object", "additionalProperties": false, "properties": "invalid"],
            ["type": "array", "items": true],
            ["type": "string", "maxLength": true],
            ["type": "string", "minLength": 9, "maxLength": 8],
            ["type": "integer", "minimum": "0"],
            ["type": "boolean", "minimum": 0],
            ["type": "integer", "enum": ["wrong"]],
        ] {
            XCTAssertThrowsError(try Schema.check(malformed), "\(malformed)")
        }
    }

    func testGlassIntensityDefaultsLegacyDecodingExtremesAndAccountIsolation() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let apps: Set<String> = ["settings", "agent"]

        // Legacy JSON missing glassIntensity decodes cleanly to default 35.
        let legacyJSON = Data(
            """
            {"appearance":"dark","wallpaper":"forest","reduceMotion":true,"workspace":{"layouts":{"wide":{"dock":["agent"],"desktop":["settings"]},"narrow":{"dock":["agent"],"desktop":["settings"]}}}}
            """.utf8)
        let decodedLegacy = try JSONDecoder().decode(AccountPreferences.self, from: legacyJSON)
        XCTAssertEqual(decodedLegacy.appearance, "dark")
        XCTAssertEqual(decodedLegacy.wallpaper, "forest")
        XCTAssertEqual(decodedLegacy.reduceMotion, true)
        XCTAssertEqual(decodedLegacy.glassIntensity, AccountPreferences.defaultGlassIntensity)

        // Out-of-range corrupted values normalize safely back to default.
        let invalidJSON = Data(#"{"glassIntensity":150}"#.utf8)
        XCTAssertEqual(
            try JSONDecoder().decode(AccountPreferences.self, from: invalidJSON).glassIntensity,
            AccountPreferences.defaultGlassIntensity)

        // Extreme 0 and 100 survive relaunch per (gateway, userId) and stay isolated across accounts & gateways.
        let userA = ["url": "http://localhost:18787", "username": "alice", "userId": "id-a"]
        let userB = ["url": "http://localhost:18787", "username": "bob", "userId": "id-b"]
        let userAGw2 = ["url": "http://localhost:19999", "username": "alice", "userId": "id-a"]

        let sessionA = try AccountSession(dataRoot: root, user: userA, knownApps: apps)
        XCTAssertEqual(sessionA.preferences.glassIntensity, AccountPreferences.defaultGlassIntensity)
        var prefsA = sessionA.preferences
        prefsA.glassIntensity = 0
        try sessionA.save(prefsA)

        let relaunchedA = try AccountSession(dataRoot: root, user: userA, knownApps: apps)
        XCTAssertEqual(relaunchedA.preferences.glassIntensity, 0)

        prefsA.glassIntensity = 100
        try relaunchedA.save(prefsA)
        XCTAssertEqual(
            try AccountSession(dataRoot: root, user: userA, knownApps: apps).preferences.glassIntensity,
            100)

        // Different account on same gateway and same account on different gateway stay at default.
        XCTAssertEqual(
            try AccountSession(dataRoot: root, user: userB, knownApps: apps).preferences.glassIntensity,
            AccountPreferences.defaultGlassIntensity)
        XCTAssertEqual(
            try AccountSession(dataRoot: root, user: userAGw2, knownApps: apps).preferences.glassIntensity,
            AccountPreferences.defaultGlassIntensity)
    }
}
