import CoreFoundation
import CryptoKit
import Foundation
import OSLog

struct InstalledApp: Codable, Equatable {
    enum Source: String, Codable { case catalog }
    let digest: String
    let permissions: [String]
    let networkOrigins: [String]
    let source: Source
    let distributor: String

    private enum CodingKeys: String, CodingKey {
        case digest = "package"
        case permissions, networkOrigins, source, distributor
    }

    func stateKey(_ id: String) -> String {
        let hash = AppManifest.sha256(Data(distributor.utf8))
        return "catalog-\(hash.prefix(16))-\(id)"
    }
}

public struct AppManifest: Codable {
    public struct StoreMetadata: Codable, Equatable {
        public let category: String?
        public let introduction: String?
        public let releaseNotes: String?
        public let icon: String?
        public let screenshots: [String]?
    }
    public struct Action: Codable {
        public let title: String
        public let input: JSONSchema
        public let output: JSONSchema
    }
    public let schemaVersion: Int
    public let id: String
    public let name: String
    public let version: String
    public let description: String?
    public let store: StoreMetadata?
    public private(set) var build: String?
    public private(set) var digest: String?
    public internal(set) var size = 0
    let sessionDefaults: [String: JSONValue]?
    public let stateVersion: Int
    public let minimumHostVersion: Int
    public let permissions: [String]
    public let networkOrigins: [String]
    public let actions: [String: Action]
    public let files: [String: String]

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, id, name, version, description, store, sessionDefaults, stateVersion
        case minimumHostVersion, permissions, networkOrigins, actions, files
    }

    static func sha256(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    mutating func identify(_ data: Data) {
        let hash = Self.sha256(data)
        digest = hash
        build = String(hash.prefix(12))
    }

    public var summary: [String: Any] {
        var result: [String: Any] = [
            "id": id, "name": name, "version": version, "build": build as Any? ?? NSNull(),
            "digest": digest as Any? ?? NSNull(), "description": description as Any? ?? NSNull(),
            "permissions": permissions, "networkOrigins": networkOrigins, "size": size,
            "actions": actions.mapValues {
                ["title": $0.title, "input": $0.input.value, "output": $0.output.value]
            },
        ]
        if let category = store?.category, !category.isEmpty { result["category"] = category }
        if let introduction = store?.introduction, !introduction.isEmpty {
            result["introduction"] = introduction
        }
        if let releaseNotes = store?.releaseNotes, !releaseNotes.isEmpty {
            result["releaseNotes"] = releaseNotes
        }
        if let icon = store?.icon, !icon.isEmpty { result["icon"] = icon }
        if let screenshots = store?.screenshots, !screenshots.isEmpty {
            result["screenshots"] = screenshots
        }
        return result
    }
}

/// Preserve a schema as JSON while retaining Codable manifests.
public struct JSONSchema: Codable {
    public let value: [String: Any]
    public init(from decoder: Decoder) throws {
        let value = try JSONValue(from: decoder)
        guard let object = value.object as? [String: Any] else { throw failure("schema", "Invalid schema") }
        self.value = object
    }
    public func encode(to encoder: Encoder) throws { try JSONValue(value).encode(to: encoder) }
}

enum JSONValue: Codable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])
    init(_ value: Any) throws {
        if value is NSNull {
            self = .null
        } else if let number = value as? NSNumber {
            self =
                CFGetTypeID(number) == CFBooleanGetTypeID()
                ? .bool(number.boolValue) : .number(number.doubleValue)
        } else if let string = value as? String {
            self = .string(string)
        } else if let array = value as? [Any] {
            self = .array(try array.map(JSONValue.init))
        } else if let object = value as? [String: Any] {
            self = .object(try object.mapValues(JSONValue.init))
        } else {
            throw failure("json", "Unsupported value")
        }
    }
    var object: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let value): return value
        case .number(let value): return value
        case .string(let value): return value
        case .array(let value): return value.map(\.object)
        case .object(let value): return value.mapValues(\.object)
        }
    }
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let bool = try? container.decode(Bool.self) {
            self = .bool(bool)
        } else if let number = try? container.decode(Double.self) {
            self = .number(number)
        } else if let string = try? container.decode(String.self) {
            self = .string(string)
        } else if let array = try? container.decode([JSONValue].self) {
            self = .array(array)
        } else {
            self = .object(try container.decode([String: JSONValue].self))
        }
    }
    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }
}

public final class AppCatalog {
    public struct Entry {
        public let manifest: AppManifest
        public let root: URL
        public let builtin: Bool
        var installation: InstalledApp? = nil

        var stateKey: String { installation?.stateKey(manifest.id) ?? manifest.id }
    }
    public private(set) var entries: [String: Entry] = [:]
    private let root: URL
    private let packages: URL
    private let fm = FileManager.default
    public init(root: URL, builtins: URL) throws {
        self.root = root
        self.packages = root.appendingPathComponent("packages", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        for folder in try fm.contentsOfDirectory(at: builtins, includingPropertiesForKeys: nil)
        where folder.pathExtension == "skapp" {
            let manifest = try verify(folder, builtin: true)
            entries[manifest.id] = Entry(manifest: manifest, root: folder, builtin: true)
        }
    }

    /// Returns the records that still match a verified package. The caller drops
    /// the rest so a damaged install can neither block distributors nor linger unremovable.
    @discardableResult
    func loadInstalled(_ installed: [String: InstalledApp]) throws -> [String: InstalledApp] {
        try fm.createDirectory(at: packages, withIntermediateDirectories: true)
        let log = Logger(subsystem: "app.skynet.agent", category: "AppCatalog")
        var loaded: [String: InstalledApp] = [:]
        for (id, record) in installed.sorted(by: { $0.key < $1.key }) {
            do {
                guard Self.validDigest(record.digest), entries[id] == nil,
                    record.source == .catalog, !record.distributor.isEmpty
                else { throw failure("package", "安装记录无效") }
                let folder = packages.appendingPathComponent(record.digest)
                let manifest = try verify(folder)
                guard manifest.id == id, manifest.digest == record.digest,
                    Set(manifest.permissions) == Set(record.permissions),
                    Set(manifest.networkOrigins) == Set(record.networkOrigins)
                else { throw failure("package", "包与安装记录不符") }
                entries[id] = Entry(manifest: manifest, root: folder, builtin: false, installation: record)
                loaded[id] = record
            } catch {
                log.error(
                    "应用 \(id, privacy: .public) 无法加载，已移除安装记录: \(String(describing: error), privacy: .public)"
                )
            }
        }
        let retained = Set(loaded.values.map(\.digest))
        for folder in try fm.contentsOfDirectory(at: packages, includingPropertiesForKeys: nil)
        where !retained.contains(folder.lastPathComponent) {
            try? fm.removeItem(at: folder)
        }
        for folder in try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            if folder.lastPathComponent.hasPrefix(".stage-")
                || folder.lastPathComponent.hasPrefix(".download-")
                || folder.pathExtension == "skapp" || folder.lastPathComponent.hasPrefix(".removed-")
            {
                try? fm.removeItem(at: folder)
            }
        }
        return loaded
    }

    static let storeCategories: Set<String> = [
        "productivity", "developer", "utilities", "media", "collaboration", "information", "lifestyle",
    ]
    static let maxStoreIconBytes = 512 * 1024
    static let maxStoreScreenshotBytes = 2 * 1024 * 1024

    static func validID(_ id: String) -> Bool {
        id.utf8.count <= 63
            && id.range(of: #"^[a-z][a-z0-9]*(?:-[a-z0-9]+)*\z"#, options: .regularExpression) != nil
    }

    static func validDigest(_ digest: String) -> Bool {
        digest.utf8.count == 64
            && digest.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func safePath(_ path: String) -> Bool {
        !path.isEmpty && path.utf8.count <= 1024 && !path.contains("\\")
            && !path.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
            && path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
                !$0.isEmpty && $0 != "." && $0 != ".."
            }
    }

    static func safeStoreAssetPath(_ path: String) -> Bool {
        guard path.hasPrefix("store/"), path.utf8.count > 6, path.utf8.count <= 256,
            !path.hasSuffix("/"), !path.contains("//"), !path.contains("\\"),
            !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        else { return false }
        return path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { part in
            !part.isEmpty && part != "." && part != ".."
                && part.range(of: #"^[A-Za-z0-9._@+~-]+\z"#, options: .regularExpression) != nil
        }
    }

    public static func detectSafeRasterMime(_ data: Data) -> String? {
        guard data.count >= 12 else { return nil }
        let bytes = [UInt8](data.prefix(24))
        if bytes[0] == 0x89 && bytes[1] == 0x50 && bytes[2] == 0x4E && bytes[3] == 0x47
            && bytes[4] == 0x0D && bytes[5] == 0x0A && bytes[6] == 0x1A && bytes[7] == 0x0A
        {
            return "image/png"
        }
        if bytes[0] == 0x52 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x46
            && bytes[8] == 0x57 && bytes[9] == 0x45 && bytes[10] == 0x42 && bytes[11] == 0x50
        {
            if bytes.count >= 21 && bytes[12] == 0x56 && bytes[13] == 0x50 && bytes[14] == 0x38
                && bytes[15] == 0x58 && (bytes[20] & 0x02) != 0
            {
                return nil
            }
            return "image/webp"
        }
        if bytes[0] == 0xFF && bytes[1] == 0xD8 {
            return "image/jpeg"
        }
        return nil
    }

    private static func validMultiLine(_ value: String, maxChars: Int) -> Bool {
        guard value.unicodeScalars.count <= maxChars else { return false }
        return !value.unicodeScalars.contains { scalar in
            let v = scalar.value
            return (v <= 8) || v == 11 || v == 12 || (v >= 14 && v <= 31) || v == 127
        }
    }

    public func verify(_ folder: URL, builtin: Bool = false) throws -> AppManifest {
        let manifestFile = folder.appendingPathComponent("manifest.json")
        let rootAttributes = try folder.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
        let manifestAttributes = try manifestFile.resourceValues(forKeys: [
            .isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey,
        ])
        guard rootAttributes.isSymbolicLink != true, rootAttributes.isDirectory == true,
            manifestAttributes.isSymbolicLink != true, manifestAttributes.isRegularFile == true,
            (manifestAttributes.fileSize ?? Int.max) <= 65_536
        else {
            throw failure("package", "Expected a regular, bounded app manifest")
        }
        let manifestData = try Data(contentsOf: manifestFile)
        guard manifestData.count <= 65_536 else { throw failure("size", "Manifest too large") }
        var manifest = try JSONDecoder().decode(AppManifest.self, from: manifestData)
        manifest.identify(manifestData)
        guard manifest.schemaVersion == 1, manifest.minimumHostVersion == 1,
            manifest.stateVersion == 1,
            Self.validID(manifest.id),
            manifest.version.range(of: "^[0-9]+\\.[0-9]+\\.[0-9]+$", options: .regularExpression) != nil,
            !manifest.name.isEmpty, manifest.name.unicodeScalars.count <= 64,
            manifest.description.map({ $0.unicodeScalars.count <= 120 }) ?? true,
            manifest.files["ui/index.html"] != nil, manifest.files["runtime.js"] != nil,
            manifest.files.count <= 256, manifest.actions.count <= 64
        else {
            throw failure("manifest", "Unsupported or incomplete app manifest")
        }
        let reserved: Set<String> = ["host.preferences", "host.apps"]
        for permission in manifest.permissions {
            guard permission.count <= 160,
                !permission.hasPrefix("host.") || (builtin && reserved.contains(permission)),
                permission == "storage" || reserved.contains(permission)
                    || permission == "network" || permission == "gateway"
                    || permission == "user.identity"
                    || permission.hasPrefix("apps.call:")
            else {
                throw failure("permission", "Unsupported app permission: \(permission)")
            }
        }
        guard manifest.networkOrigins.count <= 16 else { throw failure("network", "Too many origins") }
        for origin in manifest.networkOrigins {
            guard let url = URL(string: origin), let host = url.host,
                url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
                url.path.isEmpty || url.path == "/",
                url.scheme == "wss"
                    || (url.scheme == "ws" && ["127.0.0.1", "localhost", "::1"].contains(host))
            else {
                throw failure("network", "Only exact wss origins or explicit loopback ws are supported")
            }
        }
        for (name, action) in manifest.actions {
            guard name.range(of: "^[a-z][a-zA-Z0-9.]{0,63}$", options: .regularExpression) != nil,
                !action.title.isEmpty, action.title.count <= 128
            else {
                throw failure("action", "Invalid action name or title")
            }
            try Schema.check(action.input.value)
            try Schema.check(action.output.value)
        }
        var actual = Set<String>()
        var total = manifestData.count
        guard let enumerator = fm.enumerator(atPath: folder.path) else {
            throw failure("package", "Cannot enumerate app")
        }
        var entryCount = 0
        for case let path as String in enumerator {
            entryCount += 1
            guard entryCount <= 512 else { throw failure("size", "Too many package entries") }
            let file = folder.appendingPathComponent(path)
            let attributes = try file.resourceValues(forKeys: [
                .isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey, .fileSizeKey,
            ])
            guard attributes.isSymbolicLink != true else {
                throw failure("path", "App packages cannot contain symlinks")
            }
            if attributes.isDirectory == true { continue }
            guard attributes.isRegularFile == true else { throw failure("path", "Unsupported app file type") }
            if path == "manifest.json" { continue }
            guard Self.safePath(path),
                let digest = manifest.files[path],
                (attributes.fileSize ?? Int.max) <= 16_777_216
            else { throw failure("path", "Unexpected app file: \(path)") }
            let data = try Data(contentsOf: file)
            total += data.count
            guard total <= 67_108_864,
                SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == digest
            else {
                throw failure("integrity", "App digest or size mismatch: \(path)")
            }
            actual.insert(path)
        }
        guard actual == Set(manifest.files.keys) else { throw failure("integrity", "Missing app files") }
        if let rawObj = try? JSONSerialization.jsonObject(with: manifestData) as? [String: Any],
            let rawStore = rawObj["store"]
        {
            guard let storeDict = rawStore as? [String: Any],
                Set(storeDict.keys).isSubset(of: [
                    "category", "introduction", "releaseNotes", "icon", "screenshots",
                ])
            else {
                throw failure("manifest", "应用商店资料字段无效")
            }
        }
        if let storeMeta = manifest.store {
            if let category = storeMeta.category, !category.isEmpty {
                guard Self.storeCategories.contains(category) else {
                    throw failure("manifest", "应用分类不在允许范围内")
                }
            }
            if let introduction = storeMeta.introduction, !introduction.isEmpty {
                guard Self.validMultiLine(introduction, maxChars: 2000) else {
                    throw failure("manifest", "应用详细介绍格式无效")
                }
            }
            if let releaseNotes = storeMeta.releaseNotes, !releaseNotes.isEmpty {
                guard Self.validMultiLine(releaseNotes, maxChars: 500) else {
                    throw failure("manifest", "版本更新说明格式无效")
                }
            }
            if let icon = storeMeta.icon, !icon.isEmpty {
                guard Self.safeStoreAssetPath(icon), manifest.files[icon] != nil else {
                    throw failure("manifest", "应用图标路径无效或缺失")
                }
                let iconData = try Data(contentsOf: folder.appendingPathComponent(icon))
                guard iconData.count <= Self.maxStoreIconBytes,
                    let mime = Self.detectSafeRasterMime(iconData),
                    mime == "image/png" || mime == "image/webp"
                else {
                    throw failure("manifest", "应用图标格式或大小无效")
                }
            }
            if let screenshots = storeMeta.screenshots {
                guard screenshots.count <= 5 else {
                    throw failure("manifest", "应用展示图数量超过上限")
                }
                var seen = Set<String>()
                for shot in screenshots {
                    guard Self.safeStoreAssetPath(shot), seen.insert(shot).inserted,
                        manifest.files[shot] != nil
                    else {
                        throw failure("manifest", "应用展示图路径无效或重复")
                    }
                    let shotData = try Data(contentsOf: folder.appendingPathComponent(shot))
                    guard shotData.count <= Self.maxStoreScreenshotBytes,
                        Self.detectSafeRasterMime(shotData) != nil
                    else {
                        throw failure("manifest", "应用展示图格式或大小无效")
                    }
                }
            }
        }
        manifest.size = total
        return manifest
    }

    /// Prepare and probe before replacing the active package. Caller persists
    /// grants and stops the old runtime only after this transaction succeeds.
    func stage(_ source: URL) throws -> (AppManifest, URL) {
        _ = try verify(source)
        let staging = root.appendingPathComponent(".stage-\(UUID().uuidString)")
        do {
            try fm.copyItem(at: source, to: staging)
            return (try verify(staging), staging)
        } catch {
            try? fm.removeItem(at: staging)
            throw error
        }
    }

    func downloadDirectory() throws -> URL {
        let folder = root.appendingPathComponent(".download-\(UUID().uuidString)")
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }

    func prepare(_ manifest: AppManifest, staging: URL, record: InstalledApp) throws -> Entry {
        let destination = packages.appendingPathComponent(record.digest)
        if fm.fileExists(atPath: destination.path) {
            guard try verify(destination).digest == record.digest else {
                throw failure("integrity", "本地包缓存摘要不符")
            }
        } else {
            try fm.moveItem(at: staging, to: destination)
        }
        return Entry(manifest: manifest, root: destination, builtin: false, installation: record)
    }

    func set(_ id: String, entry: Entry?) { entries[id] = entry }

    func discard(_ entry: Entry?) {
        guard let entry, !entry.builtin, !entries.values.contains(where: { $0.root == entry.root }) else {
            return
        }
        try? fm.removeItem(at: entry.root)
    }
}
