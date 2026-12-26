import CoreFoundation
import Foundation
import OSLog

#if os(macOS)
    import AppKit
#endif

/// Native ownership survives React trees and WebView leases. All mutable state
/// is confined to one serial queue; external effects return through that queue.
public final class HostCore {
    public typealias Reply = (Result<[String: Any], Error>) -> Void
    public typealias Observer = ([String: Any]) -> Void
    public let queue = DispatchQueue(label: "app.skynet.host", qos: .userInitiated)
    let appCatalog: AppCatalog
    private let dataRoot: URL
    private let documentURL: URL
    private let makeRuntime: (DispatchQueue, Int, Int) throws -> BusinessRuntime
    private let serverAuthorization: ServerAuthorization
    private let credentials: CredentialStore
    var openExternalURL: ((URL) -> Bool)?
    public var chooseDownloadDestination: ((String, @escaping (URL?) -> Void) -> Void)?
    private var presentDownloadedFile: ((URL, String, @escaping (Result<Bool, Error>) -> Void) -> Void)?
    private static let appHttpConcurrencyLimit = 3
    private static let appleUploadChunkBytes = 256 * 1024
    private static let maxStagedUploadsPerApp = 8
    private static let stagedUploadIdleSeconds: TimeInterval = 30
    private final class StagedUpload {
        let uploadId: String
        let appId: String
        let lease: UUID
        let path: String
        let headers: [String: Any]?
        let contentType: String?
        let totalBytes: Int
        var receivedBytes = 0
        var nextSeq = 0
        let tempURL: URL
        var fileHandle: FileHandle?
        var idleTimer: DispatchWorkItem?

        init(
            uploadId: String, appId: String, lease: UUID, path: String,
            headers: [String: Any]?, contentType: String?, totalBytes: Int,
            tempURL: URL, fileHandle: FileHandle
        ) {
            self.uploadId = uploadId
            self.appId = appId
            self.lease = lease
            self.path = path
            self.headers = headers
            self.contentType = contentType
            self.totalBytes = totalBytes
            self.tempURL = tempURL
            self.fileHandle = fileHandle
        }

        func cleanup(removeFile: Bool = true) {
            idleTimer?.cancel()
            idleTimer = nil
            try? fileHandle?.close()
            fileHandle = nil
            if removeFile {
                try? FileManager.default.removeItem(at: tempURL)
            }
        }
    }
    private final class AppHttpQueue {
        var active = 0
        var waiters: [(start: () -> Void, cancel: () -> Void)] = []
    }
    private var httpQueues: [String: AppHttpQueue] = [:]
    private var catalogAssetCache: [String: (Data, String)] = [:]
    private var catalogAssetOrder: [String] = []
    private var catalogAssetInflight: [String: [(Result<(Data, String), Error>) -> Void]] = [:]
    private var catalogAssetActive = 0
    private var catalogAssetWaiters: [() -> Void] = []
    private var catalogAssetEpoch: UInt64 = 0
    private var stagedUploads: [String: StagedUpload] = [:]
    private var suspended = false
    private var suspendedApps: [String] = []
    private var suspendedUser: [String: Any]?
    private struct InstallDocument: Codable { let apps: [String: InstalledApp] }
    private var installedApps: [String: InstalledApp]
    private var appOperations: [String: AppOperation] = [:]
    private var account: AccountSession?
    private var revision = 0
    private var observers: [UUID: Observer] = [:]
    private var leases: [UUID: (String, Observer)] = [:]
    private var apps: [String: AppActor] = [:]
    private var generations: [String: Int] = [:]
    private var quarantined: [String: String] = [:]
    private let logger = Logger(subsystem: "app.skynet.agent", category: "HostCore")
    private var stopped = false
    private let builtins: URL
    private var catalogRevision = 0
    private var loggingIn = false
    private var loggingOut = false
    private var restoreGeneration = 0
    private var rememberSession = false
    private var authState: [String: Any] = ["status": "idle"]
    private var systemRole = "user"
    private var permissionsRevision = 0
    private lazy var gateway = GatewaySession(builtins: builtins, queue: queue) { [weak self] event in
        guard let self else { return }
        switch event {
        case .online:
            self.refreshSystemRole()
            self.broadcastGateway(["kind": "status", "status": "online"])
        case .offline(let message):
            self.broadcastGateway(["kind": "status", "status": "offline", "message": message])
        case .rejected(let message):
            for operation in Array(self.appOperations.values) {
                self.finish(operation, .failure(failure("lease", "网关连接已结束")))
            }
            self.systemRole = "user"
            for id in Array(self.apps.keys) { self.stopApp(id) }
            if !self.suspended && !self.stopped {
                if !self.loggingOut {
                    let saved = self.credentials.load()
                    self.credentials.clear()
                    var nextAuth: [String: Any] = ["status": "idle", "message": message]
                    if let saved {
                        nextAuth["url"] = saved.url
                        nextAuth["username"] = saved.username
                    }
                    self.authState = nextAuth
                }
                self.rememberSession = false
                self.endAccount()
            }
            self.publish()
        case .notification(let app, let data):
            if self.apps[app] != nil, (try? self.require(app, "gateway")) != nil {
                self.enqueue(
                    app, type: "command", name: "$gateway",
                    payload: ["kind": "notification", "app": app, "data": data]
                ) { _ in }
            }
        case .platform(let name, let app, let data):
            if name == "UserManagementChangedNtf" {
                self.refreshSystemRole()
            }
            if name == "AppCenterChangedNtf" || name == "UserManagementChangedNtf" {
                self.catalogRevision += 1
                if self.apps["app-center"] != nil {
                    self.enqueue("app-center", type: "command", name: "$appCatalog", payload: [:]) { _ in }
                }
                self.broadcastGateway(["kind": "notification", "app": app, "data": data])
            }
            self.publish()
        }
    }

    private func broadcastGateway(_ payload: [String: Any]) {
        for id in Array(apps.keys) where (try? require(id, "gateway")) != nil {
            enqueue(id, type: "command", name: "$gateway", payload: payload) { _ in }
        }
    }

    private func refreshSystemRole() {
        guard let id = gateway.user?["userId"] as? String else { return }
        gateway.request("UserManagementSelfReq", input: [:]) { result in
            guard self.gateway.user?["userId"] as? String == id else { return }
            self.systemRole = (try? result.get()["system_role"] as? String) ?? "user"
            self.permissionsRevision += 1
            self.publish()
        }
    }
    private lazy var resources = ResourceBroker(queue: queue) { [weak self] appId, event in
        self?.enqueue(appId, type: "command", name: "$resource", payload: event) { _ in }
    }

    private final class AppActor {
        let entry: AppCatalog.Entry
        let generation: Int
        var maximumFrame = 1_048_576
        var runtime: BusinessRuntime?
        var state: Any = NSNull()
        var revision = 0
        var ready = false
        var busy = false
        var error: String?
        var tasks: [String: UUID] = [:]
        var interrupted: [String] = []
        var mailbox: [([String: Any], Reply)] = []
        init(entry: AppCatalog.Entry, generation: Int) {
            self.entry = entry
            self.generation = generation
        }
    }

    /// Installs fail when no chunk arrives for `idle`, and never run past `total`.
    /// Small gateway frames need many round trips, so progress, not size, keeps a download alive.
    public struct InstallTimeouts {
        public var idle: DispatchTimeInterval
        public var total: DispatchTimeInterval
        public init(idle: DispatchTimeInterval = .seconds(30), total: DispatchTimeInterval = .seconds(1800)) {
            self.idle = idle
            self.total = total
        }
    }

    private final class AppOperation {
        let token = UUID()
        let appId: String
        let account: AccountSession
        let lease: UUID?
        let generation: Int
        var deadline: DispatchTime?
        var idle: DispatchWorkItem?
        var reply: Reply?
        var staging: URL?
        var manifest: AppManifest?
        var prepared: AppCatalog.Entry?
        var probe: BusinessRuntime?

        init(appId: String, account: AccountSession, lease: UUID?, generation: Int) {
            self.appId = appId
            self.account = account
            self.lease = lease
            self.generation = generation
        }
    }

    private let installTimeouts: InstallTimeouts

    public init(
        dataRoot: URL, builtins: URL, launcher: URL? = nil, executable: URL? = nil,
        installTimeouts: InstallTimeouts = InstallTimeouts(),
        credentials: CredentialStore = KeychainCredentialStore(),
        openExternalURL: ((URL) -> Bool)? = nil
    ) throws {
        self.installTimeouts = installTimeouts
        self.credentials = credentials
        self.openExternalURL = openExternalURL
        self.dataRoot = dataRoot
        self.builtins = builtins
        try FileManager.default.createDirectory(at: dataRoot, withIntermediateDirectories: true)
        self.serverAuthorization = try ServerAuthorization(root: dataRoot)
        #if os(macOS)
            guard let launcher, let executable else {
                throw failure("runtime", "macOS runtime paths required")
            }
            let profile = dataRoot.appendingPathComponent("runtime.sb")
            self.makeRuntime = {
                try RuntimeProcess(
                    queue: $0, launcher: launcher, executable: executable, profile: profile, generation: $1,
                    maximumFrame: $2)
            }
        #else
            self.makeRuntime = { EmbeddedRuntime(queue: $0, generation: $1, maximumFrame: $2) }
        #endif
        self.documentURL = dataRoot.appendingPathComponent("host.json")
        self.appCatalog = try AppCatalog(root: dataRoot.appendingPathComponent("apps"), builtins: builtins)
        installedApps = [:]
        #if os(macOS)
            if FileManager.default.fileExists(atPath: documentURL.path) {
                let data = try Data(contentsOf: documentURL)
                installedApps = try JSONDecoder().decode(InstallDocument.self, from: data).apps
            }
            let loaded = try appCatalog.loadInstalled(installedApps)
            if loaded != installedApps {
                try JSONEncoder().encode(InstallDocument(apps: loaded)).write(
                    to: documentURL, options: .atomic)
                installedApps = loaded
            }
            // The profile is generated by the trusted host, never supplied by apps.
            func escaped(_ path: String) -> String {
                path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            }
            let sandbox = """
                (version 1)
                (deny default)
                (allow process-exec (literal "\(escaped(executable.path))"))
                (allow file-read-metadata)
                (allow file-read* (literal "/") (subpath "/System") (subpath "/usr/lib") (subpath "/private/var/db/dyld")
                    (literal "\(escaped(executable.path))") (literal "/dev/urandom") (literal "/dev/null"))
                (allow file-write* (literal "/dev/null"))
                (allow sysctl-read)
                (allow mach-lookup (global-name "com.apple.system.logger"))
                (allow signal (target self))
                """
            try Data(sandbox.utf8).write(to: profile, options: .atomic)
        #endif
        logger.info(
            "HostCore initialized; host=\(self.fullHostVersion(), privacy: .public) apps=[\(self.localAppVersionsSummary(), privacy: .public)] runtime=JavaScriptCore"
        )
    }

    private func fullVersion(_ version: String, build: String?) -> String {
        let cleanVersion = version.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanVersion.isEmpty else { return "unreported" }
        let cleanBuild = build?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return cleanBuild.isEmpty ? cleanVersion : "\(cleanVersion)+\(cleanBuild)"
    }

    private func fullHostVersion() -> String {
        let info = Bundle.main.infoDictionary ?? [:]
        return fullVersion(
            info["CFBundleShortVersionString"] as? String ?? "",
            build: info["SkynetBuildID"] as? String)
    }

    private func localAppVersionsSummary() -> String {
        appCatalog.entries.values
            .sorted { $0.manifest.id < $1.manifest.id }
            .map { "\($0.manifest.id)=\(fullVersion($0.manifest.version, build: $0.manifest.build))" }
            .joined(separator: ",")
    }

    private func saveInstallations(_ candidate: [String: InstalledApp]) throws {
        try JSONEncoder().encode(InstallDocument(apps: candidate)).write(to: documentURL, options: .atomic)
        installedApps = candidate
    }

    private func endAccount() {
        for operation in Array(appOperations.values) {
            finish(operation, .failure(failure("lease", "安装会话已结束")))
        }
        cleanupStagedUploads { _ in true }
        let droppedQueues = Array(httpQueues.values)
        httpQueues.removeAll()
        for q in droppedQueues {
            let waiters = q.waiters
            q.waiters.removeAll()
            for waiter in waiters {
                waiter.cancel()
            }
        }
        catalogAssetEpoch &+= 1
        catalogAssetCache.removeAll()
        catalogAssetOrder.removeAll()
        let droppedAssets = catalogAssetInflight
        catalogAssetInflight.removeAll()
        catalogAssetWaiters.removeAll()
        catalogAssetActive = 0
        for listeners in droppedAssets.values {
            for done in listeners {
                done(.failure(failure("lease", "账号会话已结束")))
            }
        }
        leases.removeAll()
        suspendedUser = nil
        suspendedApps.removeAll()
        account = nil
    }

    public func setDownloadPresenter(
        _ presenter: ((URL, String, @escaping (Result<Bool, Error>) -> Void) -> Void)?
    ) {
        queue.async {
            self.presentDownloadedFile = presenter
        }
    }

    private func beginAccount(_ user: [String: Any]) throws {
        account = try AccountSession(dataRoot: dataRoot, user: user, knownApps: Set(appCatalog.entries.keys))
        let gw = (gateway.version ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        logger.info(
            "HostCore connected; host=\(self.fullHostVersion(), privacy: .public) gateway=\(gw.isEmpty ? "unreported" : gw, privacy: .public) apps=[\(self.localAppVersionsSummary(), privacy: .public)]"
        )
    }

    public func observe(_ observer: @escaping Observer) -> UUID {
        let id = UUID()
        queue.async {
            self.observers[id] = observer
            observer(self.snapshot())
        }
        return id
    }
    public func unobserve(_ id: UUID) { queue.async { self.observers[id] = nil } }

    public func attach(appId: String, observer: @escaping Observer) -> UUID {
        let lease = UUID()
        queue.async {
            do {
                _ = try self.ensureApp(appId)
                self.leases[lease] = (appId, observer)
                observer(self.appSnapshot(appId))
            } catch { observer(["error": String(describing: error)]) }
        }
        return lease
    }
    public func detach(_ lease: UUID) {
        queue.async {
            self.leases[lease] = nil
            self.cleanupStagedUploads { $0.lease == lease }
            for operation in Array(self.appOperations.values) where operation.lease == lease {
                self.finish(operation, .failure(failure("lease", "安装请求已过期")))
            }
        }
    }

    private func cleanupStagedUploads(where predicate: (StagedUpload) -> Bool) {
        for (id, upload) in Array(stagedUploads) where predicate(upload) {
            stagedUploads.removeValue(forKey: id)
            upload.cleanup()
        }
    }

    private func scheduleStagedUploadIdle(_ upload: StagedUpload) {
        upload.idleTimer?.cancel()
        let uploadId = upload.uploadId
        let item = DispatchWorkItem { [weak self] in
            guard let self, let current = self.stagedUploads.removeValue(forKey: uploadId) else { return }
            current.cleanup()
        }
        upload.idleTimer = item
        queue.asyncAfter(deadline: .now() + Self.stagedUploadIdleSeconds, execute: item)
    }

    private func enqueueAppHttp(
        _ appId: String,
        onCancel: @escaping () -> Void,
        work: @escaping (@escaping () -> Void) -> Void
    ) {
        let queueObj =
            httpQueues[appId]
            ?? {
                let created = AppHttpQueue()
                httpQueues[appId] = created
                return created
            }()
        let start: () -> Void = { [weak self] in
            var released = false
            let release: () -> Void = {
                guard let self else { return }
                self.queue.async {
                    guard !released else { return }
                    released = true
                    guard self.httpQueues[appId] === queueObj else { return }
                    if !queueObj.waiters.isEmpty {
                        let next = queueObj.waiters.removeFirst()
                        next.start()
                    } else {
                        queueObj.active = max(0, queueObj.active - 1)
                        if queueObj.active == 0 {
                            self.httpQueues.removeValue(forKey: appId)
                        }
                    }
                }
            }
            work(release)
        }
        if queueObj.active < Self.appHttpConcurrencyLimit {
            queueObj.active += 1
            start()
        } else {
            queueObj.waiters.append((start: start, cancel: onCancel))
        }
    }

    private static func sanitizeDownloadFilename(_ raw: String?) -> String {
        let disallowed = CharacterSet(charactersIn: "/\\<>:\"|?*").union(.controlCharacters)
        let cleaned = (raw ?? "")
            .unicodeScalars
            .map { disallowed.contains($0) ? "_" : String($0) }
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty || cleaned.allSatisfy({ $0 == "." }) {
            return "download"
        }
        return String(cleaned.prefix(200))
    }

    public func fetchAsset(
        appId: String, path: String,
        completion: @escaping (Result<(Data, String), Error>) -> Void
    ) {
        queue.async {
            do {
                guard self.gateway.user != nil else {
                    throw failure("gateway", "网关连接不可用")
                }
                try self.require(appId, "gateway")
                _ = try GatewaySession.validateAppHttpPath(appId: appId, rawPath: path)
                self.enqueueAppHttp(
                    appId,
                    onCancel: {
                        completion(.failure(failure("gateway", "账号会话已结束")))
                    }
                ) { [weak self] release in
                    guard let self else {
                        release()
                        completion(.failure(failure("host", "宿主已停止")))
                        return
                    }
                    self.gateway.appHttpAsset(appId: appId, path: path) { result in
                        release()
                        completion(result)
                    }
                }
            } catch {
                completion(.failure(error))
            }
        }
    }

    public func fetchInstalledAppIcon(
        appId: String, digest: String,
        completion: @escaping (Result<(Data, String), Error>) -> Void
    ) {
        queue.async {
            guard self.gateway.user != nil else {
                completion(.failure(failure("login", "请先登录")))
                return
            }
            guard AppCatalog.validID(appId), AppCatalog.validDigest(digest),
                let entry = self.appCatalog.entries[appId],
                entry.manifest.digest == digest,
                let iconPath = entry.manifest.store?.icon,
                AppCatalog.safeStoreAssetPath(iconPath),
                entry.manifest.files[iconPath] != nil
            else {
                completion(.failure(failure("asset", "应用图标不可用")))
                return
            }
            let fileURL = entry.root.appendingPathComponent(iconPath)
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let data = try Data(contentsOf: fileURL)
                    guard data.count <= AppCatalog.maxStoreIconBytes,
                        let mime = AppCatalog.detectSafeRasterMime(data),
                        mime == "image/png" || mime == "image/webp"
                    else {
                        throw failure("asset", "应用图标格式或大小无效")
                    }
                    completion(.success((data, mime)))
                } catch {
                    completion(.failure(error))
                }
            }
        }
    }

    public func fetchCatalogAsset(
        appId: String, digest: String, path: String,
        completion: @escaping (Result<(Data, String), Error>) -> Void
    ) {
        queue.async {
            guard self.gateway.user != nil, let currentAccount = self.account else {
                completion(.failure(failure("login", "请先登录")))
                return
            }
            guard AppCatalog.validID(appId), AppCatalog.validDigest(digest),
                AppCatalog.safeStoreAssetPath(path)
            else {
                completion(.failure(failure("asset", "展示素材参数无效")))
                return
            }
            if let entry = self.appCatalog.entries[appId], entry.manifest.digest == digest {
                if entry.manifest.files[path] != nil {
                    let fileURL = entry.root.appendingPathComponent(path)
                    DispatchQueue.global(qos: .userInitiated).async {
                        do {
                            let data = try Data(contentsOf: fileURL)
                            guard data.count <= AppCatalog.maxStoreScreenshotBytes,
                                let mime = AppCatalog.detectSafeRasterMime(data)
                            else {
                                throw failure("asset", "展示素材图片格式无效")
                            }
                            completion(.success((data, mime)))
                        } catch {
                            completion(.failure(error))
                        }
                    }
                    return
                }
                if entry.builtin {
                    completion(.failure(failure("asset", "内置应用展示素材不存在")))
                    return
                }
            }
            let cacheKey = "\(appId):\(digest):\(path)"
            if let cached = self.catalogAssetCache[cacheKey] {
                if let idx = self.catalogAssetOrder.firstIndex(of: cacheKey) {
                    self.catalogAssetOrder.remove(at: idx)
                    self.catalogAssetOrder.append(cacheKey)
                }
                completion(.success(cached))
                return
            }
            if var waiters = self.catalogAssetInflight[cacheKey] {
                waiters.append(completion)
                self.catalogAssetInflight[cacheKey] = waiters
                return
            }
            self.catalogAssetInflight[cacheKey] = [completion]
            let startGeneration = self.gateway.generation
            let downloadEpoch = self.catalogAssetEpoch
            let startDownload = { [weak self] in
                guard let self, self.catalogAssetEpoch == downloadEpoch else { return }
                var buffer = Data()
                var expectedSize: Int?
                let chunkSize = ClientPackageDownload.chunkSize
                let maxBase64Len = ((chunkSize + 2) / 3) * 4

                func finishDownload(_ result: Result<(Data, String), Error>) {
                    guard self.catalogAssetEpoch == downloadEpoch else { return }
                    if self.catalogAssetActive > 0 {
                        self.catalogAssetActive -= 1
                    }
                    if !self.catalogAssetWaiters.isEmpty {
                        let next = self.catalogAssetWaiters.removeFirst()
                        self.catalogAssetActive += 1
                        next()
                    }
                    if case .success(let value) = result,
                        self.account === currentAccount,
                        self.gateway.generation == startGeneration
                    {
                        self.catalogAssetCache[cacheKey] = value
                        self.catalogAssetOrder.removeAll { $0 == cacheKey }
                        self.catalogAssetOrder.append(cacheKey)
                        if self.catalogAssetOrder.count > 64 {
                            let oldest = self.catalogAssetOrder.removeFirst()
                            self.catalogAssetCache.removeValue(forKey: oldest)
                        }
                    }
                    let listeners = self.catalogAssetInflight.removeValue(forKey: cacheKey) ?? []
                    for done in listeners { done(result) }
                }

                func readChunk(offset: Int) {
                    guard self.catalogAssetEpoch == downloadEpoch else { return }
                    guard self.account === currentAccount, self.gateway.generation == startGeneration else {
                        finishDownload(.failure(failure("lease", "账号会话已结束")))
                        return
                    }
                    self.gateway.request(
                        "AppCenterClientPackageFileReq",
                        input: [
                            "app_id": appId,
                            "digest": digest,
                            "path": path,
                            "offset": offset,
                            "max_bytes": chunkSize,
                        ]
                    ) { result in
                        guard self.catalogAssetEpoch == downloadEpoch else { return }
                        guard self.account === currentAccount,
                            self.gateway.generation == startGeneration
                        else {
                            finishDownload(.failure(failure("lease", "账号会话已结束")))
                            return
                        }
                        switch result {
                        case .failure(let error):
                            finishDownload(.failure(error))
                        case .success(let reply):
                            guard let length = reply["size"] as? Int,
                                length >= offset,
                                length <= AppCatalog.maxStoreScreenshotBytes,
                                expectedSize == nil || length == expectedSize,
                                let encoded = reply["data"] as? String,
                                encoded.utf8.count <= maxBase64Len,
                                let chunk = Data(base64Encoded: encoded),
                                chunk.count <= chunkSize,
                                chunk.count <= length - offset,
                                chunk.count > 0 || length == offset
                            else {
                                finishDownload(.failure(failure("asset", "展示素材分块长度无效")))
                                return
                            }
                            expectedSize = length
                            buffer.append(chunk)
                            let nextOffset = offset + chunk.count
                            if nextOffset == length {
                                guard let mime = AppCatalog.detectSafeRasterMime(buffer) else {
                                    finishDownload(.failure(failure("asset", "展示素材图片格式无效")))
                                    return
                                }
                                finishDownload(.success((buffer, mime)))
                            } else {
                                readChunk(offset: nextOffset)
                            }
                        }
                    }
                }
                readChunk(offset: 0)
            }
            if self.catalogAssetActive < 4 {
                self.catalogAssetActive += 1
                startDownload()
            } else {
                self.catalogAssetWaiters.append(startDownload)
            }
        }
    }

    public func package(appId: String, completion: @escaping (AppCatalog.Entry?) -> Void) {
        queue.async { completion(self.appCatalog.entries[appId]) }
    }

    static func ensureOpenTestOriginAllowed(_ origin: String?) throws {
        if let origin, !ServerOrigin.isLoopbackOrigin(origin) {
            throw failure(
                "capability",
                "外网单域名部署暂不支持在远程浏览器打开独立测试版（Agent 集群内浏览器自测仍正常可用）"
            )
        }
    }

    private static func optionalBool(_ value: Any?, field: String, code: String) throws -> Bool {
        guard let value else { return true }
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
            throw failure(code, "\(field) 必须是布尔值")
        }
        return number.boolValue
    }

    /// Identity comes from the native-created lease, not an appId in JSON.
    public func request(
        lease: UUID, kind: String, input: [String: Any],
        downloadPresenter: ((URL, String, @escaping (Result<Bool, Error>) -> Void) -> Void)? = nil,
        completion: @escaping Reply
    ) {
        queue.async {
            guard self.gateway.user != nil, let (appId, _) = self.leases[lease] else {
                completion(.failure(failure("lease", "View lease expired")))
                return
            }
            let reply: Reply = { result in
                guard self.leases[lease]?.0 == appId else { return }
                completion(result)
            }
            do {
                guard try jsonData(input).count <= 1_048_576 else {
                    throw failure("size", "Bridge input too large")
                }
                switch kind {
                case "snapshot": reply(.success(self.appSnapshot(appId)))
                case "settings.onlineVersions":
                    guard appId == "settings", self.appCatalog.entries[appId]?.builtin == true else {
                        throw failure("permission", "需要内置设置应用")
                    }
                    self.gateway.catalog { result in
                        reply(
                            result.map {
                                let entries = $0["catalog"] as? [[String: Any]] ?? []
                                let online = entries.filter { $0["online"] as? Bool == true }
                                let summary =
                                    online
                                    .sorted {
                                        ($0["app_id"] as? String ?? "") < ($1["app_id"] as? String ?? "")
                                    }
                                    .map { item -> String in
                                        let id = item["app_id"] as? String ?? ""
                                        let ver = (item["version"] as? String ?? "").trimmingCharacters(
                                            in: .whitespacesAndNewlines)
                                        return "\(id)=\(ver.isEmpty ? "unreported" : ver)"
                                    }
                                    .joined(separator: ",")
                                let gw = (self.gateway.version ?? "").trimmingCharacters(
                                    in: .whitespacesAndNewlines)
                                self.logger.info(
                                    "HostCore onlineVersions; host=\(self.fullHostVersion(), privacy: .public) gateway=\(gw.isEmpty ? "unreported" : gw, privacy: .public) online=[\(summary, privacy: .public)]"
                                )
                                return ["online": online]
                            })
                    }
                case "user-management.list", "user-management.create", "user-management.setPermissions",
                    "user-management.registration", "user-management.setRegistration":
                    guard appId == "settings", self.appCatalog.entries[appId]?.builtin == true else {
                        throw failure("permission", "需要内置设置应用")
                    }
                    let messages = [
                        "user-management.list": "UserManagementListReq",
                        "user-management.create": "UserManagementCreateReq",
                        "user-management.setPermissions": "UserManagementSetPermissionsReq",
                        "user-management.registration": "UserManagementRegistrationReq",
                        "user-management.setRegistration": "UserManagementSetRegistrationReq",
                    ]
                    self.gateway.request(messages[kind]!, input: input, completion: reply)
                case "infrastructure.get", "infrastructure.test", "infrastructure.saveGitea":
                    guard appId == "settings", self.appCatalog.entries[appId]?.builtin == true else {
                        throw failure("permission", "需要内置设置应用")
                    }
                    let messages = [
                        "infrastructure.get": "AppCenterInfraGetReq",
                        "infrastructure.test": "AppCenterInfraTestReq",
                        "infrastructure.saveGitea": "AppCenterInfraSaveGiteaReq",
                    ]
                    self.gateway.request(messages[kind]!, input: input, completion: reply)
                case "app-center.asset":
                    guard appId == "app-center", self.appCatalog.entries[appId]?.builtin == true,
                        self.gateway.user != nil
                    else { throw failure("permission", "需要登录应用中心") }
                    guard let targetId = input["appId"] as? String, AppCatalog.validID(targetId),
                        let targetDigest = input["digest"] as? String, AppCatalog.validDigest(targetDigest),
                        let assetPath = input["path"] as? String, AppCatalog.safeStoreAssetPath(assetPath)
                    else {
                        throw failure("asset", "展示素材参数无效")
                    }
                    reply(
                        .success([
                            "url": "skynet-app://app-center/_catalog/\(targetId)/\(targetDigest)/\(assetPath)"
                        ]))
                case "host.appIcon":
                    guard ["settings", "app-center"].contains(appId),
                        self.appCatalog.entries[appId]?.builtin == true,
                        self.gateway.user != nil
                    else { throw failure("permission", "应用没有该宿主权限") }
                    guard let targetId = input["appId"] as? String, AppCatalog.validID(targetId) else {
                        throw failure("package", "应用图标参数无效")
                    }
                    let requestedDigest = input["digest"] as? String
                    if let requestedDigest, !requestedDigest.isEmpty, !AppCatalog.validDigest(requestedDigest)
                    {
                        throw failure("package", "应用图标参数无效")
                    }
                    if let targetEntry = self.appCatalog.entries[targetId],
                        let iconPath = targetEntry.manifest.store?.icon, !iconPath.isEmpty,
                        let entryDigest = targetEntry.manifest.digest,
                        requestedDigest == nil || requestedDigest == "" || requestedDigest == entryDigest
                    {
                        reply(.success(["url": "skynet-app://\(appId)/_app-icon/\(targetId)/\(entryDigest)"]))
                    } else {
                        reply(.success([:]))
                    }
                case "app-center.list", "app-center.createApp", "app-center.reviewCreate",
                    "app-center.reviewTestQuota", "app-center.removeTest", "app-center.set",
                    "app-center.review", "app-center.remove", "app-center.settingsSet",
                    "app-center.testSettingsSet", "app-center.runAiReview":
                    guard appId == "app-center", self.appCatalog.entries[appId]?.builtin == true,
                        self.gateway.user != nil
                    else { throw failure("permission", "需要登录应用中心") }
                    if kind == "app-center.list" {
                        self.gateway.catalog(completion: reply)
                        return
                    }
                    let messages = [
                        "app-center.createApp": "AppCenterCreateAppReq",
                        "app-center.reviewCreate": "AppCenterReviewCreateReq",
                        "app-center.reviewTestQuota": "AppCenterReviewTestQuotaReq",
                        "app-center.removeTest": "AppCenterRemoveTestReq",
                        "app-center.set": "AppCenterSetReq", "app-center.review": "AppCenterReviewReq",
                        "app-center.remove": "AppCenterRemoveReq",
                        "app-center.settingsSet": "AppCenterSettingsSetReq",
                        "app-center.testSettingsSet": "AppCenterTestSettingsSetReq",
                        "app-center.runAiReview": "AppCenterRunAiReviewReq",
                    ]
                    self.gateway.request(messages[kind]!, input: input, completion: reply)
                case "view.error":
                    let message = String((input["message"] as? String ?? "Unknown view failure").prefix(2048))
                    self.report(failure("view", message), appId: appId)
                    reply(.success([:]))
                case "http.request":
                    try self.require(appId, "gateway")
                    let method = (input["method"] as? String) ?? "GET"
                    let path = (input["path"] as? String) ?? ""
                    let body = input["body"] as? String
                    let headers = input["headers"] as? [String: Any]
                    _ = try GatewaySession.validateAppHttpPath(appId: appId, rawPath: path)
                    self.enqueueAppHttp(
                        appId,
                        onCancel: {
                            reply(.failure(failure("gateway", "账号会话已结束")))
                        }
                    ) { [weak self] release in
                        guard let self else {
                            release()
                            reply(.failure(failure("host", "宿主已停止")))
                            return
                        }
                        self.gateway.appHttpRequest(
                            appId: appId, method: method, path: path, body: body, headers: headers
                        ) { result in
                            release()
                            reply(result)
                        }
                    }
                case "http.uploadBegin":
                    try self.require(appId, "gateway")
                    let path = (input["path"] as? String) ?? ""
                    _ = try GatewaySession.validateAppHttpPath(appId: appId, rawPath: path)
                    guard !(input["totalBytes"] is Bool),
                        let totalBytes = input["totalBytes"] as? Int,
                        totalBytes >= 0, totalBytes <= GatewaySession.maxHttpUploadBytes
                    else {
                        throw failure("size", "上传文件大小无效或超过 64 MiB 上限")
                    }
                    let activeForApp = self.stagedUploads.values.filter { $0.appId == appId }.count
                    guard activeForApp < Self.maxStagedUploadsPerApp else {
                        throw failure("busy", "在途分块上传数已达上限，请稍后重试")
                    }
                    let uploadId = UUID().uuidString
                    let tempURL = FileManager.default.temporaryDirectory
                        .appendingPathComponent("skynet-upload-\(uploadId).tmp")
                    FileManager.default.createFile(atPath: tempURL.path, contents: nil)
                    let handle = try FileHandle(forWritingTo: tempURL)
                    let staged = StagedUpload(
                        uploadId: uploadId, appId: appId, lease: lease, path: path,
                        headers: input["headers"] as? [String: Any],
                        contentType: input["contentType"] as? String,
                        totalBytes: totalBytes, tempURL: tempURL, fileHandle: handle)
                    self.stagedUploads[uploadId] = staged
                    self.scheduleStagedUploadIdle(staged)
                    reply(
                        .success([
                            "uploadId": uploadId,
                            "chunkBytes": Self.appleUploadChunkBytes,
                        ]))
                case "http.uploadChunk":
                    try self.require(appId, "gateway")
                    guard let uploadId = input["uploadId"] as? String,
                        let staged = self.stagedUploads[uploadId],
                        staged.appId == appId, staged.lease == lease,
                        !(input["seq"] is Bool),
                        let seq = input["seq"] as? Int,
                        let base64 = input["dataBase64"] as? String
                    else {
                        throw failure("http", "无效的分块上传会话")
                    }
                    guard seq == staged.nextSeq else {
                        throw failure("http", "分块上传序号不连续")
                    }
                    guard let chunk = Data(base64Encoded: base64),
                        chunk.count <= Self.appleUploadChunkBytes,
                        staged.receivedBytes + chunk.count <= staged.totalBytes,
                        let handle = staged.fileHandle
                    else {
                        throw failure("size", "分块数据无效或超过声明大小")
                    }
                    try handle.write(contentsOf: chunk)
                    staged.receivedBytes += chunk.count
                    staged.nextSeq += 1
                    self.scheduleStagedUploadIdle(staged)
                    reply(.success(["receivedBytes": staged.receivedBytes]))
                case "http.uploadCommit":
                    try self.require(appId, "gateway")
                    guard let uploadId = input["uploadId"] as? String,
                        let staged = self.stagedUploads[uploadId],
                        staged.appId == appId, staged.lease == lease
                    else {
                        throw failure("http", "无效的分块上传会话")
                    }
                    self.stagedUploads.removeValue(forKey: uploadId)
                    guard staged.receivedBytes == staged.totalBytes else {
                        staged.cleanup()
                        throw failure("http", "分块上传数据不完整")
                    }
                    staged.cleanup(removeFile: false)
                    let tempURL = staged.tempURL
                    self.enqueueAppHttp(
                        appId,
                        onCancel: {
                            try? FileManager.default.removeItem(at: tempURL)
                            reply(.failure(failure("gateway", "账号会话已结束")))
                        }
                    ) { [weak self] release in
                        guard let self else {
                            try? FileManager.default.removeItem(at: tempURL)
                            release()
                            reply(.failure(failure("host", "宿主已停止")))
                            return
                        }
                        self.gateway.appHttpUploadFile(
                            appId: appId, path: staged.path, fileURL: tempURL,
                            contentType: staged.contentType, headers: staged.headers
                        ) { result in
                            try? FileManager.default.removeItem(at: tempURL)
                            release()
                            reply(result)
                        }
                    }
                case "http.uploadAbort":
                    try self.require(appId, "gateway")
                    if let uploadId = input["uploadId"] as? String,
                        let staged = self.stagedUploads[uploadId],
                        staged.appId == appId
                    {
                        self.stagedUploads.removeValue(forKey: uploadId)
                        staged.cleanup()
                    }
                    reply(.success([:]))
                case "http.assetUrl":
                    try self.require(appId, "gateway")
                    let path = (input["path"] as? String) ?? ""
                    _ = try GatewaySession.validateAppHttpPath(appId: appId, rawPath: path)
                    reply(.success(["url": "skynet-app://\(appId)/_http\(path)"]))
                case "http.download":
                    try self.require(appId, "gateway")
                    let path = (input["path"] as? String) ?? ""
                    _ = try GatewaySession.validateAppHttpPath(appId: appId, rawPath: path)
                    let filename = Self.sanitizeDownloadFilename(input["filename"] as? String)
                    #if os(macOS)
                        let pickDestination: (@escaping (URL?) -> Void) -> Void = { done in
                            if let chooser = self.chooseDownloadDestination {
                                chooser(filename, done)
                                return
                            }
                            DispatchQueue.main.async {
                                let panel = NSSavePanel()
                                panel.nameFieldStringValue = filename
                                panel.canCreateDirectories = true
                                let response = panel.runModal()
                                done(response == .OK ? panel.url : nil)
                            }
                        }
                        pickDestination { [weak self] chosen in
                            guard let self else { return }
                            self.queue.async {
                                guard let destination = chosen else {
                                    reply(.success(["cancelled": true]))
                                    return
                                }
                                self.enqueueAppHttp(
                                    appId,
                                    onCancel: {
                                        reply(.failure(failure("gateway", "账号会话已结束")))
                                    }
                                ) { [weak self] release in
                                    guard let self else {
                                        release()
                                        reply(.failure(failure("host", "宿主已停止")))
                                        return
                                    }
                                    self.gateway.appHttpDownload(
                                        appId: appId, path: path, destination: destination
                                    ) { result in
                                        release()
                                        switch result {
                                        case .success: reply(.success([:]))
                                        case .failure(let error): reply(.failure(error))
                                        }
                                    }
                                }
                            }
                        }
                    #else
                        let tempDir = FileManager.default.temporaryDirectory
                            .appendingPathComponent("skynet-dl-\(UUID().uuidString)", isDirectory: true)
                        let tempDest = tempDir.appendingPathComponent(filename)
                        self.enqueueAppHttp(
                            appId,
                            onCancel: {
                                try? FileManager.default.removeItem(at: tempDir)
                                reply(.failure(failure("gateway", "账号会话已结束")))
                            }
                        ) { [weak self] release in
                            guard let self else {
                                try? FileManager.default.removeItem(at: tempDir)
                                release()
                                reply(.failure(failure("host", "宿主已停止")))
                                return
                            }
                            self.gateway.appHttpDownload(
                                appId: appId, path: path, destination: tempDest
                            ) { result in
                                release()
                                switch result {
                                case .failure(let error):
                                    try? FileManager.default.removeItem(at: tempDir)
                                    reply(.failure(error))
                                case .success:
                                    guard let presenter = downloadPresenter ?? self.presentDownloadedFile
                                    else {
                                        try? FileManager.default.removeItem(at: tempDir)
                                        reply(.failure(failure("capability", "当前界面暂不支持导出文件")))
                                        return
                                    }
                                    presenter(tempDest, filename) { presentResult in
                                        self.queue.async {
                                            try? FileManager.default.removeItem(at: tempDir)
                                            switch presentResult {
                                            case .success(let completed):
                                                reply(.success(completed ? [:] : ["cancelled": true]))
                                            case .failure(let error):
                                                reply(.failure(error))
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    #endif
                case "command":
                    guard let name = input["name"] as? String, !name.hasPrefix("$") else {
                        throw failure("command", "Invalid app command")
                    }
                    self.enqueue(
                        appId, type: "command", name: name, payload: input["payload"] ?? NSNull(),
                        completion: reply)
                case "action":
                    guard let target = input["target"] as? String, let name = input["name"] as? String else {
                        throw failure("action", "Target and action required")
                    }
                    try self.call(
                        caller: appId, target: target, action: name, input: input["input"] ?? NSNull(),
                        completion: reply)
                case "task.cancel":
                    guard let id = input["taskId"] as? String, let actor = self.apps[appId],
                        actor.tasks[id] != nil
                    else { throw failure("task", "Unknown pending task") }
                    guard actor.error == nil, actor.mailbox.count < 64 else {
                        throw failure("unavailable", actor.error ?? "App mailbox full")
                    }
                    var tasks = actor.tasks
                    tasks[id] = nil
                    try self.commit(actor, state: actor.state, tasks: tasks)
                    self.enqueue(
                        appId, type: "command", name: "$effect",
                        payload: ["id": id, "error": "cancelled"], completion: { _ in })
                    reply(.success([:]))
                case "preferences.set":
                    try self.require(appId, "host.preferences")
                    try self.setPreferences(input)
                    reply(.success(self.preferences()))
                case "apps.install":
                    try self.require(appId, "host.apps")
                    try self.installFromCatalog(input, lease: lease, reply: reply)
                case "apps.remove":
                    try self.require(appId, "host.apps")
                    guard let target = input["appId"] as? String else { throw failure("app", "App required") }
                    try self.remove(target)
                    reply(.success([:]))
                case "apps.open":
                    try self.require(appId, "host.apps")
                    guard let target = input["appId"] as? String else { throw failure("app", "App required") }
                    self.workspace("open", input: ["appId": target]) { reply($0.map { _ in [:] }) }
                case "apps.openTest":
                    try self.require(appId, "host.apps")
                    #if os(iOS)
                        throw failure("capability", "iOS 暂不支持打开独立测试版，请在 Web 或 macOS 客户端打开")
                    #else
                        guard let target = input["appId"] as? String, AppCatalog.validID(target) else {
                            throw failure("app", "应用 ID 无效")
                        }
                        let asAdmin = try Self.optionalBool(input["asAdmin"], field: "asAdmin", code: "app")
                        try Self.ensureOpenTestOriginAllowed(self.gateway.user?["url"] as? String)
                        self.gateway.request(
                            "AppCenterOpenTestReq",
                            input: ["app_id": target, "as_admin": asAdmin]
                        ) { [weak self] result in
                            guard let self else { return }
                            switch result {
                            case .failure(let error):
                                reply(.failure(error))
                            case .success(let body):
                                guard let rawURL = body["test_url"] as? String,
                                    let url = URL(string: rawURL),
                                    let scheme = url.scheme?.lowercased(),
                                    scheme == "http" || scheme == "https",
                                    url.user == nil && url.password == nil,
                                    let host = url.host?.lowercased(),
                                    let portRange = host.range(
                                        of: "^skynet-test-[0-9a-f]{12}-([0-9]+)\\.localhost$",
                                        options: .regularExpression
                                    ),
                                    portRange == host.startIndex..<host.endIndex,
                                    let suffixDash = host.lastIndex(of: "-"),
                                    let dotLocal = host.range(of: ".localhost", options: .backwards),
                                    let expectedPort = Int(
                                        host[host.index(after: suffixDash)..<dotLocal.lowerBound]),
                                    (url.port ?? (scheme == "https" ? 443 : 80)) == expectedPort
                                else {
                                    reply(.failure(failure("app", "服务端返回的测试链接无效")))
                                    return
                                }
                                if let opener = self.openExternalURL {
                                    if opener(url) {
                                        reply(.success([:]))
                                    } else {
                                        reply(.failure(failure("app", "无法在系统浏览器中打开测试链接")))
                                    }
                                    return
                                }
                                #if os(macOS)
                                    DispatchQueue.main.async {
                                        let opened = NSWorkspace.shared.open(url)
                                        self.queue.async {
                                            if opened {
                                                reply(.success([:]))
                                            } else {
                                                reply(.failure(failure("app", "无法在系统浏览器中打开测试链接")))
                                            }
                                        }
                                    }
                                #else
                                    reply(.failure(failure("capability", "当前平台不支持打开测试链接")))
                                #endif
                            }
                        }
                    #endif
                default: throw failure("bridge", "Unsupported bridge operation")
                }
            } catch {
                self.report(error, appId: appId)
                reply(.failure(error))
            }
        }
    }

    private func persistResumeToken(url: String, username: String) {
        guard let token = gateway.currentResumeToken, !token.isEmpty else { return }
        do {
            try credentials.save(SavedLogin(url: url, username: username, token: token))
        } catch {
            report(error)
        }
    }

    public func restore(completion: (() -> Void)? = nil) {
        queue.async {
            guard !self.stopped, !self.suspended, !self.loggingIn, self.gateway.user == nil else {
                completion?()
                return
            }
            guard let saved = self.credentials.load() else {
                self.authState = ["status": "idle"]
                self.publish()
                completion?()
                return
            }
            guard let url = try? ServerOrigin.parse(saved.url) else {
                self.credentials.clear()
                self.authState = ["status": "idle"]
                self.publish()
                completion?()
                return
            }
            self.restoreGeneration += 1
            let currentRestore = self.restoreGeneration
            self.loggingIn = true
            self.authState = ["status": "restoring", "url": url, "username": saved.username]
            self.publish()
            let finish: Reply = { result in
                guard self.restoreGeneration == currentRestore else {
                    completion?()
                    return
                }
                self.loggingIn = false
                do {
                    let user = try result.get()
                    guard !self.stopped, !self.suspended else {
                        throw failure("login", "登录已中断")
                    }
                    try self.beginAccount(user)
                    self.rememberSession = true
                    self.persistResumeToken(url: url, username: saved.username)
                    self.authState = ["status": "idle"]
                    self.refreshSystemRole()
                    self.publish()
                    completion?()
                } catch {
                    self.gateway.close()
                    if (error as? HostError)?.code == "rejected" {
                        self.credentials.clear()
                        self.authState = [
                            "status": "idle",
                            "url": url,
                            "username": saved.username,
                            "message": String(describing: error),
                        ]
                    } else {
                        self.authState = [
                            "status": "retry",
                            "url": url,
                            "username": saved.username,
                            "message": String(describing: error),
                        ]
                    }
                    self.report(error)
                    self.publish()
                    completion?()
                }
            }
            let connect: Reply = { approval in
                self.queue.async {
                    guard self.restoreGeneration == currentRestore else {
                        completion?()
                        return
                    }
                    do {
                        _ = try approval.get()
                        guard !self.stopped, !self.suspended else { throw failure("login", "登录已中断") }
                        try self.gateway.resume(
                            url: url, username: saved.username, token: saved.token, completion: finish)
                    } catch { finish(.failure(error)) }
                }
            }
            if ServerOrigin.isSecure(url) {
                self.serverAuthorization.authorize(url, completion: connect)
            } else {
                connect(.success([:]))
            }
        }
    }

    public func workspace(_ command: String, input: [String: Any] = [:], completion: Reply? = nil) {
        queue.async {
            do {
                if command == "auth.retry" {
                    if self.gateway.user != nil {
                        completion?(.success(self.snapshot()))
                        return
                    }
                    self.restore { completion?(.success(self.snapshot())) }
                    return
                }
                if command == "auth.forget" {
                    if self.gateway.user != nil {
                        completion?(.success(self.snapshot()))
                        return
                    }
                    self.restoreGeneration += 1
                    self.loggingIn = false
                    self.rememberSession = false
                    self.gateway.close()
                    self.credentials.clear()
                    self.authState = ["status": "idle"]
                    self.publish()
                    completion?(.success(self.snapshot()))
                    return
                }
                if command == "registration.status" {
                    guard !self.suspended, !self.stopped, let raw = input["url"] as? String
                    else { throw failure("login", "无法开始登录") }
                    let url = try ServerOrigin.parse(raw)
                    let probe: Reply = { approval in
                        self.queue.async {
                            do {
                                _ = try approval.get()
                                guard !self.suspended, !self.stopped else {
                                    throw failure("login", "登录已中断")
                                }
                                try self.gateway.registrationStatus(url: url) { result in
                                    switch result {
                                    case .success(let value):
                                        guard !self.stopped, !self.suspended else {
                                            completion?(.failure(failure("login", "登录已中断")))
                                            return
                                        }
                                        completion?(.success(value))
                                    case .failure(let error):
                                        self.report(error)
                                        completion?(.failure(error))
                                    }
                                }
                            } catch {
                                self.report(error)
                                completion?(.failure(error))
                            }
                        }
                    }
                    if ServerOrigin.isSecure(url) {
                        self.serverAuthorization.authorize(url, completion: probe)
                    } else {
                        probe(.success([:]))
                    }
                    return
                }
                if ["login", "register"].contains(command) {
                    guard !self.loggingIn, self.gateway.user == nil, !self.suspended, !self.stopped,
                        let raw = input["url"] as? String
                    else { throw failure("login", "无法开始登录") }
                    let url = try ServerOrigin.parse(raw)
                    let username = (input["username"] as? String ?? "").trimmingCharacters(
                        in: CharacterSet(charactersIn: " \t\r\n\u{0b}\u{0c}"))
                    let password = input["password"] as? String ?? ""
                    let rememberMe = try Self.optionalBool(
                        input["rememberMe"], field: "rememberMe", code: "login")
                    guard (1...32).contains(username.unicodeScalars.count) else {
                        throw failure("login", "用户名须为 1–32 个字符")
                    }
                    guard (6...256).contains(password.utf8.count) else {
                        throw failure("login", "密码长度须为 6–256 字节")
                    }
                    self.restoreGeneration += 1
                    self.loggingIn = true
                    let connect: Reply = { approval in
                        self.queue.async {
                            let finished: Reply = { result in
                                self.loggingIn = false
                                do {
                                    let user = try result.get()
                                    guard !self.stopped, !self.suspended else {
                                        throw failure("login", "登录已中断")
                                    }
                                    try self.beginAccount(user)
                                    self.rememberSession = rememberMe
                                    if rememberMe {
                                        self.persistResumeToken(url: url, username: username)
                                    } else {
                                        self.credentials.clear()
                                    }
                                    self.authState = ["status": "idle"]
                                    self.refreshSystemRole()
                                    self.publish()
                                    completion?(.success(self.snapshot()))
                                } catch {
                                    self.gateway.close()
                                    self.report(error)
                                    completion?(.failure(error))
                                }
                            }
                            do {
                                _ = try approval.get()
                                guard !self.suspended, !self.stopped else { throw failure("login", "登录已中断") }
                                if command == "register" {
                                    try self.gateway.register(
                                        url: url, username: username, password: password,
                                        bootstrapKey: input["bootstrapKey"] as? String ?? "",
                                        rememberMe: rememberMe, completion: finished)
                                } else {
                                    try self.gateway.login(
                                        url: url, username: username, password: password,
                                        rememberMe: rememberMe, completion: finished)
                                }
                            } catch { finished(.failure(error)) }
                        }
                    }
                    if ServerOrigin.isSecure(url) {
                        self.serverAuthorization.authorize(url, completion: connect)
                    } else {
                        connect(.success([:]))
                    }
                    return
                }
                guard self.gateway.user != nil else { throw failure("login", "请先登录宿主应用") }
                if command == "logout" {
                    guard !self.loggingOut else { throw failure("logout", "正在退出登录") }
                    let currentUser = self.gateway.user
                    let logoutURL = currentUser?["url"] as? String
                    let logoutUsername = currentUser?["username"] as? String
                    let hadSavedCredentials = self.rememberSession || self.credentials.load() != nil
                    self.loggingOut = true
                    self.gateway.setPaused(true)
                    self.gateway.logout { result in
                        defer { self.loggingOut = false }
                        if case .failure(let error) = result {
                            self.gateway.setPaused(false)
                            if self.gateway.user == nil && !self.stopped && !self.suspended {
                                if hadSavedCredentials, let url = logoutURL, let username = logoutUsername {
                                    self.authState = [
                                        "status": "retry",
                                        "url": url,
                                        "username": username,
                                        "message": String(describing: error),
                                    ]
                                } else {
                                    self.authState = [
                                        "status": "idle",
                                        "message": String(describing: error),
                                    ]
                                }
                                self.publish()
                            }
                            completion?(.failure(error))
                            return
                        }
                        for id in Array(self.apps.keys) { self.stopApp(id) }
                        self.rememberSession = false
                        self.credentials.clear()
                        self.authState = ["status": "idle"]
                        self.gateway.close()
                        self.endAccount()
                        self.publish()
                        completion?(.success(self.snapshot()))
                    }
                    return
                }
                guard let account = self.account else { throw failure("login", "请先登录宿主应用") }
                try account.apply(command, input, knownApps: Set(self.appCatalog.entries.keys))
                if let id = input["appId"] as? String,
                    ["open", "restore", "split"].contains(command)
                {
                    _ = try self.ensureApp(id)
                }
                if command == "close", let id = input["appId"] as? String { self.stopApp(id) }
                self.publish()
                completion?(.success(self.snapshot()))
            } catch {
                self.report(error)
                completion?(.failure(error))
            }
        }
    }

    private func ensureApp(_ id: String) throws -> AppActor {
        guard let user = gateway.user, let account else { throw failure("login", "请先登录宿主应用") }
        if let error = quarantined[id] { throw failure("runtime", error) }
        if let actor = apps[id] { return actor }
        guard apps.count < 16 else { throw failure("limit", "At most 16 apps may run at once") }
        guard !stopped, !suspended, let entry = appCatalog.entries[id] else {
            throw failure("app", "App unavailable or host suspended")
        }
        let generation = (generations[id] ?? 0) + 1
        generations[id] = generation
        let actor = AppActor(entry: entry, generation: generation)
        if let saved = try account.store.read(entry.stateKey) {
            actor.state = saved["state"] ?? NSNull()
            if var state = actor.state as? [String: Any], let defaults = entry.manifest.sessionDefaults {
                for (key, initial) in defaults { state[key] = account.pages[id]?[key] ?? initial.object }
                actor.state = state
            }
            actor.revision = saved["revision"] as? Int ?? 0
            actor.interrupted = saved["pendingTasks"] as? [String] ?? []
            actor.tasks = Dictionary(uniqueKeysWithValues: actor.interrupted.map { ($0, UUID()) })
        }
        let code = try String(contentsOf: entry.root.appendingPathComponent("runtime.js"), encoding: .utf8)
        if entry.manifest.permissions.contains("gateway") || (entry.builtin && id == "agent") {
            // A turn can carry the previous JSON state alongside a Base64 event and escaped tool text.
            actor.maximumFrame += max(
                GatewaySession.maxMessageBytes * 4, try jsonData(["state": actor.state]).count * 2)
        }
        let runtime = try makeRuntime(queue, generation, actor.maximumFrame)
        actor.runtime = runtime
        apps[id] = actor
        runtime.onFailure = { [weak self, weak actor] error in
            guard let self, let actor, self.apps[id] === actor else { return }
            actor.error = String(describing: error)
            #if os(iOS)
                if (error as? HostError)?.code == "timeout" {
                    // iOS cannot force-stop a JSC thread. Refuse repeated VM creation
                    // after a timed-out built-in instead of accumulating stuck VMs.
                    self.quarantined[id] = String(describing: error)
                }
            #endif
            actor.ready = false
            actor.tasks.removeAll()
            self.resources.close(appId: id)
            let pending = actor.mailbox
            actor.mailbox.removeAll()
            for (_, reply) in pending { reply(.failure(error)) }
            self.report(error, appId: id)
            self.publish()
        }
        runtime.request(["type": "load", "code": code, "state": actor.state]) {
            [weak self, weak actor] result in
            guard let self, let actor, self.apps[id] === actor else { return }
            do {
                let value = try result.get()
                try self.commit(actor, state: value["state"] ?? NSNull())
                var startup: [([String: Any], Reply)] = []
                if !actor.interrupted.isEmpty {
                    startup.append(
                        (
                            [
                                "type": "command", "name": "$interrupted",
                                "payload": ["tasks": actor.interrupted],
                            ], { _ in }
                        ))
                }
                startup.append((["type": "start", "name": "$start", "payload": NSNull()], { _ in }))
                if (try? self.require(id, "user.identity")) != nil {
                    startup.append((["type": "command", "name": "$user", "payload": user], { _ in }))
                }
                if (try? self.require(id, "gateway")) != nil {
                    startup.append(
                        (
                            [
                                "type": "command", "name": "$gateway",
                                "payload": [
                                    "kind": "status",
                                    "status": self.gateway.isOnline ? "online" : "offline",
                                ],
                            ], { _ in }
                        ))
                }
                actor.mailbox.insert(contentsOf: startup, at: 0)
                actor.ready = true
                self.pump(actor)
            } catch {
                actor.error = String(describing: error)
                actor.runtime?.stop(error)
                self.report(error, appId: id)
            }
            self.publish()
        }
        return actor
    }

    private func enqueue(_ id: String, type: String, name: String, payload: Any, completion: @escaping Reply)
    {
        do {
            let actor = try ensureApp(id)
            guard actor.error == nil, actor.mailbox.count < 64 else {
                throw failure("unavailable", actor.error ?? "App mailbox full")
            }
            actor.mailbox.append((["type": type, "name": name, "payload": payload], completion))
            pump(actor)
        } catch { completion(.failure(error)) }
    }

    private func pump(_ actor: AppActor) {
        guard actor.ready, !actor.busy, !actor.mailbox.isEmpty, let runtime = actor.runtime else { return }
        let (message, reply) = actor.mailbox.removeFirst()
        let id = actor.entry.manifest.id
        actor.busy = true
        var frame = message
        frame["state"] = actor.state
        runtime.request(frame) { [weak self, weak actor] result in
            guard let self, let actor, self.apps[id] === actor else {
                reply(.failure(failure("generation", "App generation expired")))
                return
            }
            actor.busy = false
            do {
                let value = try result.get()
                let action =
                    message["type"] as? String == "action"
                    ? actor.entry.manifest.actions[message["name"] as? String ?? ""] : nil
                if let action {
                    try Schema.validate(value["result"] ?? NSNull(), against: action.output.value)
                }
                let effects = value["effects"] as? [[String: Any]] ?? []
                guard effects.count <= 16 else { throw failure("effects", "Too many effects") }
                var tasks = actor.tasks
                if message["name"] as? String == "$interrupted" {
                    for id in actor.interrupted { tasks[id] = nil }
                }
                for effect in effects {
                    guard let id = effect["id"] as? String, !id.isEmpty, id.count <= 128, tasks[id] == nil,
                        effect["kind"] is String
                    else { throw failure("effects", "Invalid or duplicate effect id") }
                    tasks[id] = UUID()
                }
                guard tasks.count <= 64 else { throw failure("effects", "Too many pending tasks") }
                try self.commit(actor, state: value["state"] ?? NSNull(), tasks: tasks)
                if message["name"] as? String == "$interrupted" { actor.interrupted.removeAll() }
                reply(.success(["result": value["result"] ?? NSNull(), "revision": actor.revision]))
                let snapshot = self.appSnapshot(id)
                for (appId, observer) in self.leases.values where appId == id { observer(snapshot) }
                // Effects start only after a durable commit; failures are events,
                // never automatic replay of an irreversible side effect.
                for effect in effects { self.perform(effect, actor: actor) }
            } catch {
                self.report(error, appId: id)
                reply(.failure(error))
            }
            self.pump(actor)
        }
    }

    private func commit(_ actor: AppActor, state: Any, tasks: [String: UUID]? = nil) throws {
        let next = actor.revision + 1
        let pending = tasks ?? actor.tasks
        guard let account else { throw failure("login", "登录已结束") }
        let id = actor.entry.manifest.id
        var stored = state
        var page: [String: Any] = [:]
        if let defaults = actor.entry.manifest.sessionDefaults, var object = state as? [String: Any] {
            for key in defaults.keys { page[key] = object.removeValue(forKey: key) }
            stored = object
        }
        try account.store.write(
            actor.entry.stateKey,
            ["state": stored, "revision": next, "pendingTasks": Array(pending.keys)],
            maximum: actor.maximumFrame)
        account.pages[id] = page.isEmpty ? nil : page
        actor.state = state
        actor.revision = next
        actor.tasks = pending
    }

    private func perform(_ effect: [String: Any], actor: AppActor) {
        let appId = actor.entry.manifest.id
        guard let id = effect["id"] as? String, id.count <= 128,
            let kind = effect["kind"] as? String, let token = actor.tasks[id]
        else { return }
        let complete: Reply = { [weak self, weak actor] result in
            guard let self, let actor, self.apps[appId] === actor, actor.tasks[id] == token else { return }
            actor.tasks[id] = nil
            var event: [String: Any] = ["id": id]
            switch result {
            case .success(let value): event["value"] = value
            case .failure(let error):
                event["error"] = String(describing: error)
                self.report(error, appId: appId)
            }
            self.enqueue(appId, type: "command", name: "$effect", payload: event) { _ in }
        }
        do {
            let input = dictionary(effect["input"])
            switch kind {
            case "apps.call":
                guard let target = input["target"] as? String, let name = input["name"] as? String else {
                    throw failure("action", "Target/action missing")
                }
                try call(
                    caller: appId, target: target, action: name, input: input["input"] ?? NSNull(),
                    completion: complete)
            case "gateway.request":
                try require(appId, "gateway")
                guard let data = input["data"] as? String, !data.isEmpty else {
                    throw failure("protocol", "网关请求负载无效")
                }
                gateway.sendAppRequest(appId: appId, data: data, completion: complete)
            case "socket.open", "socket.send", "socket.close":
                try require(appId, "network")
                try resources.request(
                    appId: appId, generation: actor.generation, kind: kind, input: input,
                    origins: actor.entry.installation?.networkOrigins
                        ?? actor.entry.manifest.networkOrigins,
                    completion: complete)
            case "timer.wait":
                try resources.request(
                    appId: appId, generation: actor.generation, kind: kind, input: input,
                    origins: [], completion: complete)
            default: throw failure("capability", "Unsupported effect")
            }
        } catch { complete(.failure(error)) }
    }

    private func call(caller: String, target: String, action: String, input: Any, completion: @escaping Reply)
        throws
    {
        try require(caller, "apps.call:\(target):\(action)")
        guard let schema = appCatalog.entries[target]?.manifest.actions[action] else {
            throw failure("action", "Unknown exported action")
        }
        try Schema.validate(input, against: schema.input.value)
        enqueue(target, type: "action", name: action, payload: input, completion: completion)
    }

    private func require(_ appId: String, _ permission: String) throws {
        guard let entry = appCatalog.entries[appId], entry.manifest.permissions.contains(permission),
            entry.builtin || entry.installation?.permissions.contains(permission) == true
        else {
            throw failure("permission", "\(appId) lacks \(permission)")
        }
    }

    private func preferences() -> [String: Any] {
        let document = account?.preferences ?? AccountPreferences()
        return [
            "appearance": document.appearance, "wallpaper": document.wallpaper,
            "reduceMotion": document.reduceMotion,
            "glassIntensity": document.glassIntensity,
        ]
    }
    private func setPreferences(_ input: [String: Any]) throws {
        guard let account else { throw failure("login", "登录已结束") }
        var candidate = account.preferences
        guard Set(input.keys).isSubset(of: ["appearance", "wallpaper", "reduceMotion", "glassIntensity"])
        else {
            throw failure("preferences", "Unknown preference")
        }
        if let raw = input["appearance"] {
            guard let value = raw as? String else {
                throw failure("preferences", "Appearance must be a string")
            }
            guard ["system", "light", "dark"].contains(value) else {
                throw failure("preferences", "Invalid appearance")
            }
            candidate.appearance = value
        }
        if let raw = input["wallpaper"] {
            guard let value = raw as? String else {
                throw failure("preferences", "Wallpaper must be a string")
            }
            guard ["coast", "dusk", "forest"].contains(value) else {
                throw failure("preferences", "Invalid wallpaper")
            }
            candidate.wallpaper = value
        }
        if let raw = input["reduceMotion"] {
            guard let value = raw as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else {
                throw failure("preferences", "Reduce motion must be a boolean")
            }
            candidate.reduceMotion = value.boolValue
        }
        if let raw = input["glassIntensity"] {
            guard let value = raw as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() else {
                throw failure("preferences", "Glass intensity must be a number")
            }
            let number = value.doubleValue
            guard number.isFinite,
                number >= Double(AccountPreferences.minGlassIntensity),
                number <= Double(AccountPreferences.maxGlassIntensity)
            else {
                throw failure("preferences", "Invalid glass intensity")
            }
            candidate.glassIntensity = Int(number.rounded())
        }
        try account.save(candidate)
        publish()
    }

    private func summary(_ entry: AppCatalog.Entry) -> [String: Any] {
        var result = entry.manifest.summary
        let actor = apps[entry.manifest.id]
        result["source"] = entry.installation?.source.rawValue ?? "builtin"
        result["distributor"] = entry.installation?.distributor
        result["status"] =
            actor?.error != nil || quarantined[entry.manifest.id] != nil
            ? "failed" : actor?.ready == true ? "running" : actor == nil ? "stopped" : "starting"
        result["error"] = actor?.error ?? quarantined[entry.manifest.id]
        result["pid"] = actor?.runtime?.pid ?? 0
        return result
    }
    private func appSnapshot(_ id: String) -> [String: Any] {
        var value: [String: Any] = [
            "appId": id, "generation": apps[id]?.generation ?? 0, "revision": apps[id]?.revision ?? 0,
            "state": apps[id]?.state ?? NSNull(), "preferences": preferences(),
            "apps": appCatalog.entries.values.sorted { $0.manifest.id < $1.manifest.id }.map(summary),
            "capabilities": capabilities,
            "user": (try? require(id, "user.identity")) != nil ? gateway.user as Any? ?? NSNull() : NSNull(),
            "error": apps[id]?.error as Any? ?? NSNull(),
        ]
        if id == "settings" {
            value["systemRole"] = systemRole
            value["permissionsRevision"] = permissionsRevision
            let info = Bundle.main.infoDictionary ?? [:]
            value["about"] =
                [
                    "clientVersion": info["CFBundleShortVersionString"] as? String ?? "",
                    "build": info["SkynetBuildID"] as? String ?? "",
                    "gatewayVersion": gateway.version ?? "",
                    "catalogRevision": catalogRevision,
                ] as [String: Any]
        }
        return value
    }
    private func snapshot() -> [String: Any] {
        [
            "revision": revision,
            "workspace": gateway.user == nil
                ? Workspace().snapshot : account?.preferences.workspace.snapshot ?? Workspace().snapshot,
            "preferences": preferences(),
            "capabilities": capabilities,
            "user": gateway.user as Any? ?? NSNull(),
            "auth": authState,
            "apps": appCatalog.entries.values.sorted { $0.manifest.id < $1.manifest.id }.map(summary),
        ]
    }
    private func publish() {
        revision += 1
        let value = snapshot()
        for observer in Array(observers.values) { observer(value) }
        for (appId, observer) in Array(leases.values) { observer(appSnapshot(appId)) }
    }

    private func report(_ error: Error, appId: String = "host") {
        logger.error(
            "app=\(appId, privacy: .public) generation=\(self.apps[appId]?.generation ?? 0) revision=\(self.apps[appId]?.revision ?? 0) code=\((error as? HostError)?.code ?? "native", privacy: .public) error=\(String(describing: error), privacy: .public)"
        )
    }
    private func stopApp(_ id: String) {
        cleanupStagedUploads { $0.appId == id }
        guard let actor = apps.removeValue(forKey: id) else { return }
        actor.runtime?.stop()
        resources.close(appId: id)
        for (_, reply) in actor.mailbox { reply(.failure(failure("stopped", "App closed"))) }
    }
    private func remove(_ id: String) throws {
        try requireInstallationCapability()
        guard let account, let old = appCatalog.entries[id], !old.builtin else {
            throw failure("app", "只能卸载已安装的应用")
        }
        guard appOperations[id] == nil else { throw failure("busy", "该应用正在安装或更新") }
        var candidate = installedApps
        candidate[id] = nil
        try saveInstallations(candidate)
        appCatalog.set(id, entry: nil)
        logger.info(
            "HostCore packageRemoved; appId=\(id, privacy: .public) version=\(self.fullVersion(old.manifest.version, build: old.manifest.build), privacy: .public) digest=\(old.manifest.digest ?? "", privacy: .public)"
        )
        let known = Set(appCatalog.entries.keys)
        var prefs = account.preferences
        if prefs.workspace.panes.contains(id) {
            var closingKnown = known
            closingKnown.insert(id)
            try prefs.workspace.apply("close", ["appId": id], knownApps: closingKnown)
        }
        prefs.workspace.reconcileLaunchers(knownApps: known)
        prefs.workspace.recent.removeAll { $0 == id }
        do {
            try account.save(prefs)
        } catch {
            account.preferences = prefs
            report(error, appId: id)
        }
        account.pages[id] = nil
        stopApp(id)
        appCatalog.discard(old)
        publish()
    }

    private func requireInstallationCapability() throws {
        guard capabilities["installApplications"] as? Bool == true else {
            throw failure("capability", "此平台仅运行随安装包交付的内置应用")
        }
    }

    private func checkSource(_ id: String, distributor: String) throws {
        guard appCatalog.entries[id]?.builtin != true else {
            throw failure("builtin", "不能替换内置应用")
        }
        if let old = installedApps[id], old.distributor != distributor {
            throw failure("source", "应用来源不同，请先卸载原有应用")
        }
        if let current = installedApps.values.first?.distributor, current != distributor {
            throw failure("source", "本机应用由 \(current) 分发")
        }
    }

    private func beginOperation(_ id: String, lease: UUID?) throws -> AppOperation {
        try requireInstallationCapability()
        guard let account, gateway.user != nil, !stopped, !suspended else {
            throw failure("login", "登录已结束")
        }
        if let lease {
            guard let owner = leases[lease]?.0 else { throw failure("lease", "安装请求已过期") }
            try require(owner, "host.apps")
        }
        guard appOperations[id] == nil else { throw failure("busy", "该应用正在安装或更新") }
        let operation = AppOperation(
            appId: id, account: account, lease: lease, generation: gateway.generation)
        appOperations[id] = operation
        return operation
    }

    private func startDeadline(_ operation: AppOperation, reply: @escaping Reply) {
        let deadline = DispatchTime.now() + installTimeouts.total
        operation.deadline = deadline
        operation.reply = reply
        queue.asyncAfter(deadline: deadline) { [weak self, weak operation] in
            guard let self, let operation else { return }
            self.finish(operation, .failure(failure("timeout", "应用安装超时")))
        }
    }

    /// Each received chunk restarts the download's idle timer; probing afterwards is bounded by `total` only.
    private func progress(_ operation: AppOperation) {
        guard appOperations[operation.appId] === operation else { return }
        operation.idle?.cancel()
        let idle = DispatchWorkItem { [weak self, weak operation] in
            guard let self, let operation else { return }
            self.finish(operation, .failure(failure("timeout", "应用安装长时间没有进展")))
        }
        operation.idle = idle
        queue.asyncAfter(deadline: .now() + installTimeouts.idle, execute: idle)
    }

    private func checkOperation(_ operation: AppOperation) throws {
        guard appOperations[operation.appId] === operation,
            account === operation.account, gateway.user != nil, gateway.generation == operation.generation,
            !stopped, !suspended, operation.lease.map({ leases[$0] != nil }) ?? true
        else { throw failure("lease", "安装请求已过期") }
        if let deadline = operation.deadline, DispatchTime.now() >= deadline {
            throw failure("timeout", "应用安装超时")
        }
    }

    private func finish(_ operation: AppOperation, _ result: Result<[String: Any], Error>) {
        guard appOperations[operation.appId] === operation else { return }
        appOperations[operation.appId] = nil
        operation.idle?.cancel()
        operation.idle = nil
        let respond = operation.reply
        operation.reply = nil
        operation.probe?.stop()
        operation.probe = nil
        if let staging = operation.staging { try? FileManager.default.removeItem(at: staging) }
        appCatalog.discard(operation.prepared)
        if case .failure(let error) = result { report(error, appId: operation.appId) }
        respond?(result)
    }

    private func installFromCatalog(_ input: [String: Any], lease: UUID, reply: @escaping Reply) throws {
        try requireInstallationCapability()
        guard let id = input["appId"] as? String, AppCatalog.validID(id),
            let digest = input["digest"] as? String, AppCatalog.validDigest(digest),
            let base = input["baseDigest"] as? String, base.isEmpty || AppCatalog.validDigest(base),
            let permissions = input["permissions"] as? [String],
            let origins = input["networkOrigins"] as? [String],
            let distributor = gateway.user?["url"] as? String
        else { throw failure("package", "应用安装参数无效") }
        try checkSource(id, distributor: distributor)
        let operation = try beginOperation(id, lease: lease)
        startDeadline(operation, reply: reply)
        do {
            // The UI's grant delta is only valid against this installed version.
            guard (appCatalog.entries[id]?.manifest.digest ?? "") == base else {
                throw failure("stale", "已装版本发生变化，请刷新后重新确认")
            }
            let folder = try appCatalog.downloadDirectory()
            operation.staging = folder
            let downloader = ClientPackageDownload(
                id: id, digest: digest, folder: folder,
                request: { args, answer in
                    self.gateway.request("AppCenterClientPackageFileReq", input: args, completion: answer)
                },
                active: { (try? self.checkOperation(operation)) != nil },
                progress: { self.progress(operation) })
            progress(operation)
            downloader.run(permissions: permissions, origins: origins) { result in
                operation.idle?.cancel()
                operation.idle = nil
                do {
                    try self.checkOperation(operation)
                    try result.get()
                    let manifest = try self.appCatalog.verify(folder)
                    guard manifest.digest == digest else { throw failure("integrity", "客户端包摘要不符") }
                    try self.probeInstall(operation, manifest: manifest, distributor: distributor)
                } catch { self.finish(operation, .failure(error)) }
            }
        } catch { finish(operation, .failure(error)) }
    }

    internal func installPreparedCatalog(
        _ source: URL, lease: UUID, expectedPermissions: [String], completion: @escaping Reply
    ) {
        queue.async {
            var operation: AppOperation?
            do {
                try self.requireInstallationCapability()
                guard let owner = self.leases[lease]?.0 else { throw failure("lease", "安装请求已过期") }
                try self.require(owner, "host.apps")
                guard let distributor = self.gateway.user?["url"] as? String, !distributor.isEmpty else {
                    throw failure("login", "登录已结束")
                }
                let id = try self.appCatalog.verify(source).id
                try self.checkSource(id, distributor: distributor)
                let pending = try self.beginOperation(id, lease: lease)
                operation = pending
                self.startDeadline(pending, reply: completion)
                let (manifest, staging) = try self.appCatalog.stage(source)
                pending.staging = staging
                guard manifest.id == id else { throw failure("package", "暂存期间应用标识发生变化") }
                guard Set(manifest.permissions) == Set(expectedPermissions) else {
                    throw failure("permission", "未确认暂存清单")
                }
                try self.probeInstall(pending, manifest: manifest, distributor: distributor)
            } catch {
                if let operation {
                    self.finish(operation, .failure(error))
                } else {
                    completion(.failure(error))
                }
            }
        }
    }

    private func probeInstall(
        _ operation: AppOperation, manifest: AppManifest, distributor: String
    ) throws {
        try checkOperation(operation)
        let id = operation.appId
        guard manifest.id == id, let digest = manifest.digest, let staging = operation.staging else {
            throw failure("package", "安装包无效")
        }
        let record = InstalledApp(
            digest: digest, permissions: manifest.permissions, networkOrigins: manifest.networkOrigins,
            source: .catalog, distributor: distributor)
        let entry = try appCatalog.prepare(manifest, staging: staging, record: record)
        operation.prepared = entry
        let saved = try operation.account.store.read(entry.stateKey)?["state"] ?? NSNull()
        let code = try String(contentsOf: entry.root.appendingPathComponent("runtime.js"), encoding: .utf8)
        let probe = try makeRuntime(queue, (generations[id] ?? 0) + 1, 1_048_576)
        operation.probe = probe
        probe.request(["type": "load", "code": code, "state": saved]) { result in
            do {
                try self.checkOperation(operation)
                _ = try result.get()
                try self.checkSource(id, distributor: distributor)
                let old = self.appCatalog.entries[id]
                var candidate = self.installedApps
                candidate[id] = record
                try self.saveInstallations(candidate)
                self.appCatalog.set(id, entry: entry)
                self.logger.info(
                    "HostCore packageInstalled; appId=\(id, privacy: .public) action=\(old == nil ? "install" : "update", privacy: .public) version=\(self.fullVersion(entry.manifest.version, build: entry.manifest.build), privacy: .public) digest=\(digest, privacy: .public)"
                )
                var prefs = operation.account.preferences
                prefs.workspace.reconcileLaunchers(knownApps: Set(self.appCatalog.entries.keys))
                if prefs.workspace.layouts != operation.account.preferences.workspace.layouts {
                    do {
                        try operation.account.save(prefs)
                    } catch {
                        operation.account.preferences = prefs
                        self.report(error, appId: id)
                    }
                } else {
                    operation.account.preferences = prefs
                }
                self.stopApp(id)
                self.appCatalog.discard(old)
                self.publish()
                self.finish(operation, .success(self.summary(entry)))
            } catch { self.finish(operation, .failure(error)) }
        }
    }

    public func shutdown(completion: (() -> Void)? = nil) {
        queue.async {
            self.stopped = true
            self.restoreGeneration += 1
            self.gateway.shutdown()
            for id in Array(self.apps.keys) { self.stopApp(id) }
            self.resources.shutdown()
            self.observers.removeAll()
            self.endAccount()
            completion?()
        }
    }

    private var capabilities: [String: Any] {
        #if os(macOS)
            return [
                "platform": "macos", "splitView": true, "installApplications": true,
                "runtimeIsolation": "process",
            ]
        #else
            return [
                "platform": "ios", "splitView": true, "installApplications": false,
                "runtimeIsolation": "in-process",
            ]
        #endif
    }

    /// iOS background suspension is different from switching internal apps.
    /// Drop transport state; remote work continues on its actual execution owner.
    public func setBackgrounded(_ backgrounded: Bool, completion: (() -> Void)? = nil) {
        queue.async {
            guard !self.stopped, self.suspended != backgrounded else {
                completion?()
                return
            }
            self.suspended = backgrounded
            if backgrounded {
                if let user = self.gateway.user {
                    self.suspendedUser = user
                    self.suspendedApps = Array(self.apps.keys)
                }
                self.gateway.close(preserveResume: true)
                for id in Array(self.apps.keys) { self.stopApp(id) }
            } else if let user = self.suspendedUser, let url = user["url"] as? String,
                let username = user["username"] as? String
            {
                let previousAccount = self.account
                let apps = self.suspendedApps
                self.loggingIn = true
                let restored: Reply = { result in
                    self.loggingIn = false
                    // A second suspension can cancel the reconnect before identity arrives.
                    // Keep the same in-memory pages and retry on the next foreground transition.
                    if self.suspended && !self.stopped {
                        completion?()
                        return
                    }
                    if case .success(let identity) = result, self.account === previousAccount,
                        identity["userId"] as? String == user["userId"] as? String, !self.stopped,
                        !self.suspended
                    {
                        self.suspendedUser = nil
                        self.suspendedApps.removeAll()
                        if self.rememberSession {
                            self.persistResumeToken(url: url, username: username)
                        }
                        self.authState = ["status": "idle"]
                        self.refreshSystemRole()
                        for id in apps {
                            do { _ = try self.ensureApp(id) } catch { self.report(error, appId: id) }
                        }
                    } else {
                        self.gateway.close()
                        if case .failure(let error) = result {
                            if (error as? HostError)?.code == "rejected" {
                                self.credentials.clear()
                                self.authState = [
                                    "status": "idle",
                                    "url": url,
                                    "username": username,
                                    "message": String(describing: error),
                                ]
                            } else if self.rememberSession {
                                self.authState = [
                                    "status": "retry",
                                    "url": url,
                                    "username": username,
                                    "message": String(describing: error),
                                ]
                            } else {
                                self.authState = ["status": "idle"]
                            }
                        } else {
                            self.authState = ["status": "idle"]
                        }
                        self.rememberSession = false
                        self.endAccount()
                    }
                    self.publish()
                    completion?()
                }
                let fallbackToken = self.rememberSession ? self.credentials.load()?.token : nil
                do {
                    try self.gateway.resume(
                        url: url, username: username, token: fallbackToken, completion: restored)
                } catch {
                    restored(.failure(error))
                }
                return
            }
            completion?()
        }
    }

    #if os(iOS)
        public func setServerConfirmation(_ handler: @escaping (String, @escaping (Bool) -> Void) -> Void) {
            serverAuthorization.setConfirmation(handler)
        }
    #endif
}
