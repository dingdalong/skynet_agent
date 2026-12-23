import CryptoKit
import Foundation
import HostCoreNative

public struct LauncherLayout: Codable, Equatable {
    public static let defaultDock = ["agent", "settings", "app-center"]

    public var dock: [String]
    public var desktop: [String]

    private enum CodingKeys: String, CodingKey { case dock, desktop }

    public init(dock: [String] = LauncherLayout.defaultDock, desktop: [String] = []) {
        self.dock = dock
        self.desktop = desktop
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        dock = try container.decodeIfPresent([String].self, forKey: .dock) ?? Self.defaultDock
        desktop = try container.decodeIfPresent([String].self, forKey: .desktop) ?? []
    }
}

public struct WorkspaceLayouts: Codable, Equatable {
    public var wide: LauncherLayout
    public var narrow: LauncherLayout
    fileprivate var needsNarrowDerivation: Bool

    public init(
        wide: LauncherLayout = LauncherLayout(),
        narrow: LauncherLayout? = nil
    ) {
        self.wide = wide
        self.narrow = narrow ?? Self.deriveNarrow(from: wide)
        self.needsNarrowDerivation = narrow == nil
    }

    public static func == (lhs: WorkspaceLayouts, rhs: WorkspaceLayouts) -> Bool {
        lhs.wide == rhs.wide && lhs.narrow == rhs.narrow
    }

    public static func deriveNarrow(from wide: LauncherLayout) -> LauncherLayout {
        let kept = Array(wide.dock.prefix(Workspace.narrowDockLimit))
        let overflow = Array(wide.dock.dropFirst(Workspace.narrowDockLimit))
        return LauncherLayout(dock: kept, desktop: overflow + wide.desktop)
    }

    private enum CodingKeys: String, CodingKey { case wide, narrow }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedWide =
            try container.decodeIfPresent(LauncherLayout.self, forKey: .wide) ?? LauncherLayout()
        let decodedNarrow = try container.decodeIfPresent(LauncherLayout.self, forKey: .narrow)
        self.wide = decodedWide
        self.narrow = decodedNarrow ?? Self.deriveNarrow(from: decodedWide)
        self.needsNarrowDerivation = decodedNarrow == nil
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(wide, forKey: .wide)
        try container.encode(narrow, forKey: .narrow)
    }
}

public struct Workspace: Codable {
    public static let wideDockLimit = Int(sk_workspace_dock_limit("wide"))
    public static let narrowDockLimit = Int(sk_workspace_dock_limit("narrow"))

    private enum CodingKeys: String, CodingKey { case layouts }

    public var mode = "desktop"
    public var panes: [String?] = []
    public var ratio = 0.5
    public var recent: [String] = []
    public var layouts = WorkspaceLayouts()

    public init() {}

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        layouts = try container.decodeIfPresent(WorkspaceLayouts.self, forKey: .layouts) ?? WorkspaceLayouts()
    }

    private static func reconcile(
        _ layout: LauncherLayout, knownApps: Set<String>, dockLimit: Int
    ) -> LauncherLayout {
        var remaining = knownApps
        let validDock = layout.dock.filter { remaining.remove($0) != nil }
        let keptDock = Array(validDock.prefix(dockLimit))
        let overflowDock = Array(validDock.dropFirst(dockLimit))
        let placedDesktop = layout.desktop.filter { remaining.remove($0) != nil }
        return LauncherLayout(dock: keptDock, desktop: overflowDock + placedDesktop + remaining.sorted())
    }

    mutating func reconcileLaunchers(knownApps: Set<String>) {
        layouts.wide = Self.reconcile(layouts.wide, knownApps: knownApps, dockLimit: Self.wideDockLimit)
        if layouts.needsNarrowDerivation {
            layouts.narrow = WorkspaceLayouts.deriveNarrow(from: layouts.wide)
            layouts.needsNarrowDerivation = false
        }
        layouts.narrow = Self.reconcile(layouts.narrow, knownApps: knownApps, dockLimit: Self.narrowDockLimit)
    }

    public mutating func apply(_ command: String, _ input: [String: Any], knownApps: Set<String>) throws {
        guard let native = mode.withCString({ sk_workspace_create($0, ratio) }) else {
            throw failure("workspace", "Cannot allocate workspace transition")
        }
        defer { sk_workspace_destroy(native) }
        func check(_ code: Int32) throws {
            guard code == 0 else {
                let kind = String(cString: sk_workspace_error_kind(code))
                throw failure(kind, String(cString: sk_workspace_error(code)))
            }
        }
        for pane in panes {
            try check(
                pane.map { id in id.withCString { sk_workspace_add_pane(native, $0) } }
                    ?? sk_workspace_add_pane(native, nil))
        }
        for id in recent { try check(id.withCString { sk_workspace_add_recent(native, $0) }) }
        for (tier, layout) in [("wide", layouts.wide), ("narrow", layouts.narrow)] {
            for id in layout.dock { try check(sk_workspace_add_docked(native, tier, id)) }
            for id in layout.desktop { try check(sk_workspace_add_desktop(native, tier, id)) }
        }
        for id in knownApps { try check(id.withCString { sk_workspace_allow_app(native, $0) }) }
        let id = input["appId"] as? String ?? ""
        let edge = input["edge"] as? String ?? ""
        let requestedRatio = input["ratio"] as? Double
        let before = input["beforeAppId"] as? String ?? ""
        let tier = input["tier"] as? String ?? ""
        let code = command.withCString { command in
            id.withCString { id in
                edge.withCString { edge in
                    before.withCString { before in
                        tier.withCString { tier in
                            sk_workspace_apply(
                                native, command, id, edge,
                                requestedRatio == nil ? 0 : 1, requestedRatio ?? 0,
                                before, tier)
                        }
                    }
                }
            }
        }
        try check(code)
        // Only the trusted native owner commits this candidate. The C++ reducer
        // owns no UI, connection, task, storage, or callback lifetime.
        mode = String(cString: sk_workspace_mode(native))
        ratio = sk_workspace_ratio(native)
        panes = (0..<sk_workspace_pane_count(native)).map { index in
            sk_workspace_pane(native, index).map { String(cString: $0) }
        }
        recent = (0..<sk_workspace_recent_count(native)).map { index in
            String(cString: sk_workspace_recent(native, index))
        }
        func readLayout(_ tier: String) -> LauncherLayout {
            let dock = (0..<sk_workspace_dock_count(native, tier)).map {
                String(cString: sk_workspace_docked(native, tier, $0))
            }
            let desktop = (0..<sk_workspace_desktop_count(native, tier)).map {
                String(cString: sk_workspace_desktop(native, tier, $0))
            }
            return LauncherLayout(dock: dock, desktop: desktop)
        }
        layouts = WorkspaceLayouts(wide: readLayout("wide"), narrow: readLayout("narrow"))
    }

    public var snapshot: [String: Any] {
        [
            "mode": mode, "panes": panes.map { $0 as Any? ?? NSNull() }, "ratio": ratio, "recent": recent,
            "layouts": [
                "wide": ["dock": layouts.wide.dock, "desktop": layouts.wide.desktop],
                "narrow": ["dock": layouts.narrow.dock, "desktop": layouts.narrow.desktop],
            ],
        ]
    }
}

struct AccountPreferences: Codable {
    static let defaultGlassIntensity = 35
    static let minGlassIntensity = 0
    static let maxGlassIntensity = 100

    var workspace = Workspace()
    var appearance = "system"
    var wallpaper = "coast"
    var reduceMotion = false
    var glassIntensity = AccountPreferences.defaultGlassIntensity

    private enum CodingKeys: String, CodingKey {
        case workspace, appearance, wallpaper, reduceMotion, glassIntensity
    }

    init(
        workspace: Workspace = Workspace(),
        appearance: String = "system",
        wallpaper: String = "coast",
        reduceMotion: Bool = false,
        glassIntensity: Int = AccountPreferences.defaultGlassIntensity
    ) {
        self.workspace = workspace
        self.appearance = appearance
        self.wallpaper = wallpaper
        self.reduceMotion = reduceMotion
        self.glassIntensity = Self.normalizedGlassIntensity(glassIntensity)
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        workspace = try container.decodeIfPresent(Workspace.self, forKey: .workspace) ?? Workspace()
        appearance = try container.decodeIfPresent(String.self, forKey: .appearance) ?? "system"
        wallpaper = try container.decodeIfPresent(String.self, forKey: .wallpaper) ?? "coast"
        reduceMotion = try container.decodeIfPresent(Bool.self, forKey: .reduceMotion) ?? false
        if let decoded = try container.decodeIfPresent(Int.self, forKey: .glassIntensity) {
            glassIntensity = Self.normalizedGlassIntensity(decoded)
        } else {
            glassIntensity = Self.defaultGlassIntensity
        }
    }

    static func normalizedGlassIntensity(_ raw: Int) -> Int {
        (minGlassIntensity...maxGlassIntensity).contains(raw) ? raw : defaultGlassIntensity
    }
}

/// One instance per login, including repeat logins to the same account.
final class AccountSession {
    let root: URL
    let store: DocumentStore
    var pages: [String: [String: Any]] = [:]
    private let preferencesURL: URL
    var preferences: AccountPreferences

    static func key(gateway: String, identity: String) -> String {
        SHA256.hash(data: Data((gateway + "\u{0}" + identity).utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    init(dataRoot: URL, user: [String: Any], knownApps: Set<String>) throws {
        guard let url = user["url"] as? String, let id = user["userId"] as? String,
            let username = user["username"] as? String
        else { throw failure("login", "登录身份无效") }
        root = dataRoot.appendingPathComponent("accounts").appendingPathComponent(
            Self.key(gateway: url, identity: id))
        store = try DocumentStore(root: root.appendingPathComponent("state"))
        preferencesURL = root.appendingPathComponent("preferences.json")
        preferences =
            FileManager.default.fileExists(atPath: preferencesURL.path)
            ? try JSONDecoder().decode(AccountPreferences.self, from: Data(contentsOf: preferencesURL))
            : AccountPreferences()
        preferences.workspace.reconcileLaunchers(knownApps: knownApps)
        let oldKey = "agent-" + Self.key(gateway: url, identity: username)
        let oldFile = dataRoot.appendingPathComponent("state").appendingPathComponent(oldKey + ".json")
        if FileManager.default.fileExists(atPath: oldFile.path) {
            var record = try jsonObject(Data(contentsOf: oldFile))
            var state = dictionary(record["state"])
            let identity = dictionary(state["configuration"])
            if identity["url"] as? String == url, identity["username"] as? String == username,
                identity["userId"] as? String == id
            {
                if try store.read("agent") == nil {
                    state.removeValue(forKey: "selectedId")
                    record["state"] = state
                    try store.write("agent", record, maximum: Int.max)
                }
                try FileManager.default.removeItem(at: oldFile)
            }
        }
    }

    func save(_ candidate: AccountPreferences) throws {
        try JSONEncoder().encode(candidate).write(to: preferencesURL, options: .atomic)
        preferences = candidate
    }

    func apply(_ command: String, _ input: [String: Any], knownApps: Set<String>) throws {
        var candidate = preferences
        try candidate.workspace.apply(command, input, knownApps: knownApps)
        if candidate.workspace.layouts != preferences.workspace.layouts {
            try save(candidate)
        } else {
            preferences = candidate
        }
    }
}

final class DocumentStore {
    private let root: URL
    init(root: URL) throws {
        self.root = root
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    func read(_ key: String) throws -> [String: Any]? {
        let file = root.appendingPathComponent("\(key).json")
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        return try jsonObject(Data(contentsOf: file))
    }
    func write(_ key: String, _ value: [String: Any], maximum: Int = 1_048_576) throws {
        let data = try jsonData(value)
        guard data.count < maximum else { throw failure("storage", "App state exceeds \(maximum) bytes") }
        try data.write(to: root.appendingPathComponent("\(key).json"), options: [.atomic])
    }
}
