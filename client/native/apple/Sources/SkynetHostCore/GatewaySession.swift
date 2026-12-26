import Foundation
import JavaScriptCore

enum GatewayEvent {
    case online
    case offline(String)
    case rejected(String)
    case platform(name: String, app: String, data: String)
    case notification(app: String, data: String)
}

private final class AuthRedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

private final class GatewaySocketDelegate: NSObject, URLSessionWebSocketDelegate, URLSessionTaskDelegate {
    var onOpen: ((URLSessionWebSocketTask) -> Void)?
    var onClose: ((URLSessionWebSocketTask, URLSessionWebSocketTask.CloseCode, Data?) -> Void)?
    var onComplete: ((URLSessionTask, Error?) -> Void)?

    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession, webSocketTask: URLSessionWebSocketTask,
        didOpenWithProtocol protocol: String?
    ) {
        onOpen?(webSocketTask)
    }

    func urlSession(
        _ session: URLSession, webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?
    ) {
        onClose?(webSocketTask, closeCode, reason)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        onComplete?(task, error)
    }
}

struct GatewayFragmentCodec {
    static let marker: UInt8 = 5
    static let headerBytes = 9

    private var total: Int?
    private var received = 0
    private var parts: [Data] = []

    mutating func reset() {
        total = nil
        received = 0
        parts.removeAll(keepingCapacity: false)
    }

    static func encode(_ packet: Data) throws -> [Data] {
        guard !packet.isEmpty, packet.count <= WireLimits.maxMessageBytes else {
            throw failure("size", "业务消息超过整包上限 \(WireLimits.maxMessageBytes) 字节")
        }
        if packet.count <= WireLimits.fragmentChunkBytes {
            return [packet]
        }
        let chunkSize = WireLimits.fragmentChunkBytes
        var frames: [Data] = []
        frames.reserveCapacity((packet.count + chunkSize - 1) / chunkSize)
        var offset = 0
        var totalBE = UInt32(packet.count).bigEndian
        while offset < packet.count {
            let end = min(offset + chunkSize, packet.count)
            var offsetBE = UInt32(offset).bigEndian
            var frame = Data(capacity: headerBytes + (end - offset))
            frame.append(marker)
            withUnsafeBytes(of: &totalBE) { frame.append(contentsOf: $0) }
            withUnsafeBytes(of: &offsetBE) { frame.append(contentsOf: $0) }
            frame.append(packet[offset..<end])
            frames.append(frame)
            offset = end
        }
        return frames
    }

    mutating func receive(_ frame: Data) throws -> Data? {
        guard !frame.isEmpty else {
            throw failure("protocol", "空消息帧")
        }
        guard frame.count <= WireLimits.maxFrameBytes else {
            throw failure("size", "单帧消息超过上限 \(WireLimits.maxFrameBytes) 字节")
        }
        if frame[frame.startIndex] != Self.marker {
            guard total == nil else {
                throw failure("protocol", "分片传输未完成时收到非分片帧")
            }
            return frame
        }
        guard frame.count > Self.headerBytes else {
            throw failure("protocol", "分片帧头或载荷不完整")
        }
        let start = frame.startIndex
        let declaredTotal = Int(
            (UInt32(frame[start + 1]) << 24)
                | (UInt32(frame[start + 2]) << 16)
                | (UInt32(frame[start + 3]) << 8)
                | UInt32(frame[start + 4]))
        let offset = Int(
            (UInt32(frame[start + 5]) << 24)
                | (UInt32(frame[start + 6]) << 16)
                | (UInt32(frame[start + 7]) << 8)
                | UInt32(frame[start + 8]))
        let chunk = frame[(start + Self.headerBytes)...]
        guard declaredTotal <= WireLimits.maxMessageBytes else {
            throw failure("size", "业务消息超过整包上限 \(WireLimits.maxMessageBytes) 字节")
        }
        guard declaredTotal > WireLimits.fragmentChunkBytes else {
            throw failure("protocol", "小消息不允许分片")
        }
        guard chunk.count <= WireLimits.fragmentChunkBytes else {
            throw failure("size", "分片载荷超过上限")
        }
        guard offset + chunk.count <= declaredTotal else {
            throw failure("protocol", "分片偏移越界")
        }
        if offset + chunk.count < declaredTotal && chunk.count != WireLimits.fragmentChunkBytes {
            throw failure("protocol", "非末片大小无效")
        }
        if total == nil {
            guard offset == 0 else {
                throw failure("protocol", "首片偏移必须为 0")
            }
            total = declaredTotal
            received = chunk.count
            parts = [Data(chunk)]
            return nil
        }
        guard declaredTotal == total, offset == received else {
            throw failure("protocol", "分片总长或偏移不连续")
        }
        parts.append(Data(chunk))
        received = offset + chunk.count
        if received < declaredTotal {
            return nil
        }
        var complete = Data(capacity: declaredTotal)
        for part in parts { complete.append(part) }
        reset()
        return complete
    }
}

final class GatewaySession {
    static let maxFrameBytes = WireLimits.maxFrameBytes
    static let fragmentChunkBytes = WireLimits.fragmentChunkBytes
    static let maxMessageBytes = WireLimits.maxMessageBytes
    static let maxHttpPathBytes = 2048
    static let maxHttpUploadBytes = 64 * 1024 * 1024
    static let maxHttpAssetBytes = 5 * 1024 * 1024
    static let maxHttpTextResponseBytes = 4 * 1024 * 1024
    private static let allowedHttpMethods: Set<String> = ["GET", "POST", "PUT", "DELETE"]
    private static let forbiddenHttpHeaders: Set<String> = [
        "authorization", "cookie", "host", "origin", "referer",
        "connection", "content-length", "transfer-encoding", "upgrade",
    ]
    private static let safeRasterImageMimes: Set<String> = [
        "image/png", "image/jpeg", "image/webp", "image/gif",
    ]

    private enum PendingRequest {
        case platform(app: String, expected: String, reply: HostCore.Reply)
        case app(app: String, reply: HostCore.Reply)

        func fail(_ error: Error) {
            switch self {
            case .platform(_, _, let reply), .app(_, let reply):
                reply(.failure(error))
            }
        }
    }

    private let codecURL: URL
    private let queue: DispatchQueue
    private let event: (GatewayEvent) -> Void
    private let authSession: URLSession
    let httpSession: URLSession
    private let httpRequestTimeout: TimeInterval
    private let wsSession: URLSession
    private let wsDelegate = GatewaySocketDelegate()
    private var codec: JSContext?
    private(set) var generation = 0
    private var nextId = 1
    private var socketToken: UUID?
    private var activeTask: URLSessionWebSocketTask?
    private var openCompletion: ((Result<Void, Error>) -> Void)?
    private var openTimer: DispatchWorkItem?
    private var reconnectTimer: DispatchWorkItem?
    private var reconnectAttempt = 0
    private var paused = false
    private(set) var isOnline = false
    private var pending: [Int: PendingRequest] = [:]
    private var fragmentCodec = GatewayFragmentCodec()
    private var writeQueue: [(id: Int, frames: [Data], index: Int)] = []
    private var writing = false
    private var authTasks: [UUID: (isLogout: Bool, task: URLSessionDataTask)] = [:]
    private var httpTasks: [UUID: URLSessionTask] = [:]
    private(set) var version: String?
    private(set) var user: [String: Any]?
    private var authURL: String?
    private var resumeToken: String?
    var currentResumeToken: String? { resumeToken }

    init(
        builtins: URL, queue: DispatchQueue,
        httpRequestTimeout: TimeInterval = 35,
        httpResourceTimeout: TimeInterval = 60 * 60 * 24,
        event: @escaping (GatewayEvent) -> Void
    ) {
        self.codecURL = builtins.appendingPathComponent("gateway.js")
        self.queue = queue
        self.httpRequestTimeout = httpRequestTimeout
        self.event = event
        let authConfig = URLSessionConfiguration.ephemeral
        authConfig.httpCookieStorage = nil
        authConfig.urlCredentialStorage = nil
        authConfig.timeoutIntervalForRequest = 15
        self.authSession = URLSession(
            configuration: authConfig, delegate: AuthRedirectPolicy(), delegateQueue: nil)
        let httpConfig = URLSessionConfiguration.ephemeral
        httpConfig.httpCookieStorage = nil
        httpConfig.urlCredentialStorage = nil
        httpConfig.timeoutIntervalForRequest = httpRequestTimeout
        httpConfig.timeoutIntervalForResource = httpResourceTimeout
        self.httpSession = URLSession(
            configuration: httpConfig, delegate: AuthRedirectPolicy(), delegateQueue: nil)
        let wsConfig = URLSessionConfiguration.ephemeral
        wsConfig.httpCookieStorage = nil
        wsConfig.urlCredentialStorage = nil
        wsConfig.timeoutIntervalForRequest = 15
        self.wsSession = URLSession(
            configuration: wsConfig, delegate: wsDelegate, delegateQueue: nil)
        wsDelegate.onOpen = { [weak self] task in
            self?.queue.async { self?.handleSocketOpen(task) }
        }
        wsDelegate.onClose = { [weak self] task, closeCode, _ in
            self?.queue.async {
                self?.handleSocketDisconnected(task: task, closeCode: closeCode, error: nil)
            }
        }
        wsDelegate.onComplete = { [weak self] task, error in
            guard let wsTask = task as? URLSessionWebSocketTask else { return }
            self?.queue.async {
                self?.handleSocketDisconnected(task: wsTask, closeCode: wsTask.closeCode, error: error)
            }
        }
    }

    private func ensureCodec() throws -> JSContext {
        if let codec { return codec }
        let source = try String(contentsOf: codecURL, encoding: .utf8)
        guard let context = JSContext() else { throw failure("protocol", "网关协议初始化失败") }
        context.evaluateScript(source)
        guard context.exception == nil else { throw failure("protocol", "无法加载网关协议") }
        codec = context
        return context
    }

    private func authEndpoint(url: String, action: String) throws -> URL {
        try ServerOrigin.authURL(url, action: action)
    }

    private func authPost(
        url: String, action: String, body: [String: Any]? = nil, bearer: String? = nil,
        bearerMode: Bool = false, timeout: TimeInterval = 15, completion: @escaping HostCore.Reply
    ) throws {
        var request = URLRequest(url: try authEndpoint(url: url, action: action))
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("1", forHTTPHeaderField: "X-Skynet-Auth")
        if bearerMode {
            request.setValue("bearer", forHTTPHeaderField: "X-Skynet-Auth-Mode")
        }
        if let bearer, !bearer.isEmpty {
            request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let taskId = UUID()
        let task = authSession.dataTask(with: request) { [weak self] data, response, error in
            guard let self else { return }
            self.queue.async {
                self.authTasks.removeValue(forKey: taskId)
                if let error {
                    completion(.failure(failure("unavailable", error.localizedDescription)))
                    return
                }
                guard let http = response as? HTTPURLResponse else {
                    completion(.failure(failure("unavailable", "认证服务响应无效")))
                    return
                }
                let parsed = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                if http.statusCode == 200 {
                    guard let payload = parsed else {
                        completion(.failure(failure("unavailable", "认证服务响应格式无效")))
                        return
                    }
                    guard payload["ok"] as? Bool == true else {
                        let retryable =
                            payload["retryable"] as? Bool == true
                            || payload["state"] as? String == "unavailable"
                        let message = payload["message"] as? String ?? "服务器拒绝请求"
                        completion(.failure(failure(retryable ? "unavailable" : "rejected", message)))
                        return
                    }
                    completion(.success(payload))
                    return
                }
                let message = parsed?["message"] as? String ?? "暂时无法连接认证服务"
                let definitiveClientReject =
                    [400, 403, 405, 413].contains(http.statusCode)
                    && parsed?["ok"] as? Bool == false
                    && parsed?["state"] as? String == "rejected"
                    && parsed?["retryable"] as? Bool != true
                let code = definitiveClientReject ? "rejected" : "unavailable"
                completion(.failure(failure(code, message)))
            }
        }
        authTasks[taskId] = (action == "logout", task)
        task.resume()
    }

    private func openSocket(url: String, token: String, completion: @escaping (Result<Void, Error>) -> Void)
        throws
    {
        guard activeTask == nil else { throw failure("login", "登录连接已存在") }
        let wsURL = try ServerOrigin.socketURL(url)
        _ = try ensureCodec()
        var request = URLRequest(url: wsURL)
        request.timeoutInterval = 15
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let task = wsSession.webSocketTask(with: request)
        task.maximumMessageSize = Self.maxFrameBytes
        let tokenId = UUID()
        nextId = 1
        fragmentCodec.reset()
        writeQueue.removeAll()
        writing = false
        socketToken = tokenId
        activeTask = task
        openCompletion = completion
        openTimer?.cancel()
        let timer = DispatchWorkItem { [weak self] in
            guard let self, self.socketToken == tokenId, self.activeTask === task, self.openCompletion != nil
            else { return }
            self.handleSocketDisconnected(
                task: task, closeCode: .invalid, error: failure("timeout", "连接网关超时"))
        }
        openTimer = timer
        queue.asyncAfter(deadline: .now() + 15, execute: timer)
        task.resume()
    }

    private func handleSocketOpen(_ task: URLSessionWebSocketTask) {
        guard activeTask === task, let tokenId = socketToken else { return }
        openTimer?.cancel()
        openTimer = nil
        isOnline = true
        reconnectAttempt = 0
        receive(task: task, tokenId: tokenId)
        let done = openCompletion
        openCompletion = nil
        done?(.success(()))
    }

    private func failPending(_ error: Error) {
        let waiting = pending
        pending.removeAll()
        for (_, request) in waiting { request.fail(error) }
    }

    private func handleSocketDisconnected(
        task: URLSessionWebSocketTask, closeCode: URLSessionWebSocketTask.CloseCode, error: Error?
    ) {
        guard activeTask === task else { return }
        let statusCode = (task.response as? HTTPURLResponse)?.statusCode
        openTimer?.cancel()
        openTimer = nil
        activeTask = nil
        socketToken = nil
        fragmentCodec.reset()
        writeQueue.removeAll()
        writing = false
        let wasOnline = isOnline
        isOnline = false
        task.cancel(with: .goingAway, reason: nil)
        failPending(failure("gateway", "网关连接已断开"))
        if let done = openCompletion {
            openCompletion = nil
            if statusCode == 401 {
                done(.failure(failure("rejected", "登录会话已过期，请重新登录")))
            } else if statusCode == 403 {
                done(.failure(failure("rejected", "网关拒绝连接")))
            } else {
                done(.failure(error ?? failure("unavailable", "无法连接网关")))
            }
            return
        }
        guard wasOnline, user != nil else { return }
        let reason = error?.localizedDescription ?? "与服务器的连接已断开"
        event(.offline(reason))
        if !paused {
            scheduleReconnect(delayOverride: closeCode == .policyViolation ? 0.05 : 0.5)
        }
    }

    private func scheduleReconnect(delayOverride: TimeInterval? = nil) {
        guard user != nil, !paused, reconnectTimer == nil else { return }
        let accountGeneration = generation
        let delay =
            delayOverride ?? min(pow(2.0, Double(min(reconnectAttempt, 4))), 15.0)
        reconnectAttempt += 1
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.reconnectTimer = nil
            self.attemptReconnect(accountGeneration: accountGeneration)
        }
        reconnectTimer = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func attemptReconnect(accountGeneration: Int) {
        guard generation == accountGeneration, let url = authURL, let token = resumeToken,
            user != nil, activeTask == nil, !paused
        else { return }
        do {
            try openSocket(url: url, token: token) { [weak self] result in
                guard let self, self.generation == accountGeneration, !self.paused else { return }
                switch result {
                case .success:
                    self.event(.online)
                case .failure(let error):
                    if (error as? HostError)?.code == "rejected" {
                        let reason = String(describing: error)
                        self.close()
                        self.event(.rejected(reason))
                    } else {
                        self.scheduleReconnect()
                    }
                }
            }
        } catch {
            scheduleReconnect()
        }
    }

    private func connectSocket(
        url: String, username: String, userId: String, gatewayVersion: String, token: String,
        expectedGeneration: Int, preserveResumeOnFailure: Bool, completion: @escaping HostCore.Reply
    ) {
        guard self.generation == expectedGeneration else {
            completion(.failure(failure("login", "登录已中断")))
            return
        }
        do {
            try openSocket(url: url, token: token) { [weak self] result in
                guard let self else { return }
                guard self.generation == expectedGeneration else {
                    completion(.failure(failure("login", "登录已中断")))
                    return
                }
                switch result {
                case .success:
                    self.version = gatewayVersion
                    self.authURL = url
                    self.resumeToken = token
                    self.user = ["username": username, "userId": userId, "url": url]
                    completion(.success(self.user!))
                case .failure(let error):
                    if self.generation == expectedGeneration {
                        self.close(preserveResume: preserveResumeOnFailure)
                    }
                    completion(.failure(error))
                }
            }
        } catch {
            if self.generation == expectedGeneration {
                self.close(preserveResume: preserveResumeOnFailure)
            }
            completion(.failure(error))
        }
    }

    func registrationStatus(url: String, completion: @escaping HostCore.Reply) throws {
        try authPost(url: url, action: "status") { result in
            completion(
                result.flatMap { payload in
                    guard let status = payload["status"] as? String, !status.isEmpty else {
                        return .failure(failure("unavailable", "认证服务返回了无效的注册状态"))
                    }
                    return .success(["status": status])
                })
        }
    }

    func login(
        url: String, username: String, password: String, rememberMe: Bool,
        completion: @escaping HostCore.Reply
    ) throws {
        guard activeTask == nil, user == nil else { throw failure("login", "登录连接已存在") }
        let current = generation
        try authPost(
            url: url, action: "login",
            body: ["username": username, "password": password, "remember_me": rememberMe],
            bearerMode: true
        ) { result in
            guard self.generation == current else {
                completion(.failure(failure("login", "登录已中断")))
                return
            }
            do {
                let payload = try result.get()
                guard let returnedUser = payload["username"] as? String, returnedUser == username,
                    let userId = payload["user_id"] as? String, !userId.isEmpty,
                    let token = payload["token"] as? String, !token.isEmpty
                else { throw failure("login", "服务器没有返回有效会话") }
                let gatewayVersion = payload["gateway_version"] as? String ?? ""
                self.connectSocket(
                    url: url, username: returnedUser, userId: userId, gatewayVersion: gatewayVersion,
                    token: token, expectedGeneration: current, preserveResumeOnFailure: false,
                    completion: completion)
            } catch {
                completion(.failure(error))
            }
        }
    }

    func register(
        url: String, username: String, password: String, bootstrapKey: String, rememberMe: Bool,
        completion: @escaping HostCore.Reply
    ) throws {
        guard activeTask == nil, user == nil else { throw failure("login", "登录连接已存在") }
        let current = generation
        var body: [String: Any] = [
            "username": username,
            "password": password,
            "remember_me": rememberMe,
        ]
        if !bootstrapKey.isEmpty {
            body["bootstrap_key"] = bootstrapKey
        }
        try authPost(url: url, action: "register", body: body, bearerMode: true) { result in
            guard self.generation == current else {
                completion(.failure(failure("login", "登录已中断")))
                return
            }
            do {
                let payload = try result.get()
                guard let returnedUser = payload["username"] as? String, returnedUser == username,
                    let userId = payload["user_id"] as? String, !userId.isEmpty,
                    let token = payload["token"] as? String, !token.isEmpty
                else { throw failure("login", "服务器没有返回有效会话") }
                let gatewayVersion = payload["gateway_version"] as? String ?? ""
                self.connectSocket(
                    url: url, username: returnedUser, userId: userId, gatewayVersion: gatewayVersion,
                    token: token, expectedGeneration: current, preserveResumeOnFailure: false,
                    completion: completion)
            } catch {
                completion(.failure(error))
            }
        }
    }

    func resume(
        url: String, username: String, token: String? = nil, completion: @escaping HostCore.Reply
    ) throws {
        guard activeTask == nil, user == nil else { throw failure("login", "登录连接已存在") }
        guard let activeToken = token ?? resumeToken, !activeToken.isEmpty else {
            throw failure("rejected", "登录已过期，请重新输入密码")
        }
        let current = generation
        try authPost(url: url, action: "resume", bearer: activeToken) { result in
            guard self.generation == current else {
                completion(.failure(failure("login", "登录已中断")))
                return
            }
            do {
                let payload = try result.get()
                guard let returnedUser = payload["username"] as? String, returnedUser == username,
                    let userId = payload["user_id"] as? String, !userId.isEmpty
                else {
                    throw failure("login", "服务器没有返回有效会话")
                }
                let gatewayVersion = payload["gateway_version"] as? String ?? ""
                self.connectSocket(
                    url: url, username: returnedUser, userId: userId, gatewayVersion: gatewayVersion,
                    token: activeToken, expectedGeneration: current, preserveResumeOnFailure: true,
                    completion: completion)
            } catch {
                completion(.failure(error))
            }
        }
    }

    func setPaused(_ value: Bool) {
        paused = value
        if value {
            reconnectTimer?.cancel()
            reconnectTimer = nil
            return
        }
        if user != nil && !isOnline && activeTask == nil {
            reconnectAttempt = 0
            scheduleReconnect(delayOverride: 0.05)
        }
    }

    func logout(completion: @escaping HostCore.Reply) {
        guard let url = authURL ?? user?["url"] as? String, let token = resumeToken, !token.isEmpty else {
            completion(.success([:]))
            return
        }
        do {
            try authPost(url: url, action: "logout", bearer: token, timeout: 5) { result in
                completion(result.map { _ in [:] })
            }
        } catch {
            completion(.failure(error))
        }
    }

    private func encodePlatform(_ name: String, id: Int, input: [String: Any]) throws -> (String, Data) {
        let codec = try ensureCodec()
        codec.exception = nil
        guard let proto = codec.objectForKeyedSubscript("GatewayProtocol"),
            let app = proto.invokeMethod("ownerOf", withArguments: [name])?.toString(), !app.isEmpty,
            let packet = proto.invokeMethod(
                "encodePacket", withArguments: [name, id, input, app, Self.maxMessageBytes]),
            codec.exception == nil, packet.isString, let base64 = packet.toString(),
            let bytes = Data(base64Encoded: base64), bytes.count <= Self.maxMessageBytes
        else { throw failure("protocol", "无法编码网关请求") }
        return (app, bytes)
    }

    private func packAppFrame(id: Int, appId: String, bodyBase64: String) throws -> Data {
        let codec = try ensureCodec()
        codec.exception = nil
        guard let proto = codec.objectForKeyedSubscript("GatewayProtocol"),
            let packet = proto.invokeMethod(
                "packFrame", withArguments: [1, id, appId, bodyBase64, Self.maxMessageBytes]),
            codec.exception == nil, packet.isString, let base64 = packet.toString(),
            let bytes = Data(base64Encoded: base64), bytes.count <= Self.maxMessageBytes
        else { throw failure("protocol", "无法封装网关请求") }
        return bytes
    }

    private func pumpWrites(task: URLSessionWebSocketTask, tokenId: UUID) {
        guard !writing, socketToken == tokenId, activeTask === task, !writeQueue.isEmpty else { return }
        let entry = writeQueue[0]
        let frame = entry.frames[entry.index]
        writing = true
        task.send(.data(frame)) { [weak self] error in
            guard let self else { return }
            self.queue.async {
                guard self.socketToken == tokenId, self.activeTask === task else { return }
                self.writing = false
                if let error {
                    let hostError = (error as? HostError) ?? failure("gateway", error.localizedDescription)
                    self.pending.removeValue(forKey: entry.id)?.fail(hostError)
                    self.handleSocketDisconnected(task: task, closeCode: .goingAway, error: hostError)
                    return
                }
                if !self.writeQueue.isEmpty {
                    if self.writeQueue[0].index + 1 < self.writeQueue[0].frames.count {
                        self.writeQueue[0].index += 1
                    } else {
                        self.writeQueue.removeFirst()
                    }
                }
                self.pumpWrites(task: task, tokenId: tokenId)
            }
        }
    }

    private func sendBytes(
        _ bytes: Data, id: Int, timeout: TimeInterval?, tokenId: UUID, task: URLSessionWebSocketTask
    ) throws {
        let frames = try GatewayFragmentCodec.encode(bytes)
        writeQueue.append((id: id, frames: frames, index: 0))
        pumpWrites(task: task, tokenId: tokenId)
        if let timeout {
            queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                guard let self, self.socketToken == tokenId else { return }
                self.pending.removeValue(forKey: id)?.fail(failure("timeout", "网关请求超时"))
            }
        }
    }

    func request(_ name: String, input: [String: Any], completion: @escaping HostCore.Reply) {
        do {
            guard isOnline, let task = activeTask, let tokenId = socketToken,
                nextId <= Int(UInt32.max), pending.count < 64
            else {
                throw failure("gateway", "网关连接不可用")
            }
            let id = nextId
            nextId += 1
            let (app, bytes) = try encodePlatform(name, id: id, input: input)
            pending[id] = .platform(app: app, expected: String(name.dropLast(3)) + "Res", reply: completion)
            let managed = [
                "AppCenterSetReq", "AppCenterRemoveReq", "AppCenterRemoveTestReq",
                "AppCenterSettingsSetReq", "AppCenterTestSettingsSetReq",
            ].contains(name)
            let timeout: TimeInterval? =
                managed
                ? nil
                : (name == "AppCenterReviewReq"
                    ? 120
                    : (name == "AppCenterInfraTestReq" || name == "AppCenterInfraSaveGiteaReq" ? 60 : 15))
            try sendBytes(bytes, id: id, timeout: timeout, tokenId: tokenId, task: task)
        } catch { completion(.failure(error)) }
    }

    func sendAppRequest(appId: String, data: String, completion: @escaping HostCore.Reply) {
        do {
            guard isOnline, let task = activeTask, let tokenId = socketToken, pending.count < 64 else {
                throw failure("gateway", "网关连接不可用")
            }
            guard nextId <= Int(UInt32.max) else {
                handleSocketDisconnected(
                    task: task, closeCode: .goingAway, error: failure("gateway", "连接请求编号已耗尽"))
                throw failure("gateway", "连接请求编号已耗尽，正在重连")
            }
            let id = nextId
            nextId += 1
            let bytes = try packAppFrame(id: id, appId: appId, bodyBase64: data)
            pending[id] = .app(app: appId, reply: completion)
            try sendBytes(bytes, id: id, timeout: 15, tokenId: tokenId, task: task)
        } catch { completion(.failure(error)) }
    }

    /// Pages through the catalog within 45 s; the app's own wait for `app-center.list` is longer.
    func catalog(completion: @escaping HostCore.Reply) {
        var catalog: [[String: Any]] = []
        var services: [[String: Any]] = []
        var administrator: Bool?
        let deadline = Date().addingTimeInterval(45)
        func page(_ after: String) {
            guard Date() < deadline else {
                completion(.failure(failure("timeout", "应用中心目录读取超时，请重试")))
                return
            }
            request("AppCenterListReq", input: ["after_app_id": after]) { result in
                do {
                    let body = try result.get()
                    let allowed = body["administrator"] as? Bool ?? false
                    guard administrator == nil || administrator == allowed else {
                        throw failure("catalog", "应用中心权限已变更，请刷新")
                    }
                    administrator = allowed
                    catalog += body["catalog"] as? [[String: Any]] ?? []
                    services += body["services"] as? [[String: Any]] ?? []
                    let next = body["next_app_id"] as? String ?? ""
                    if next.isEmpty {
                        completion(
                            .success(["catalog": catalog, "services": services, "administrator": allowed]))
                    } else {
                        guard next > after && AppCatalog.validID(next) else {
                            throw failure("catalog", "应用中心目录游标无效")
                        }
                        page(next)
                    }
                } catch { completion(.failure(error)) }
            }
        }
        page("")
    }

    static func validateAppHttpPath(appId: String, rawPath: String) throws -> String {
        guard AppCatalog.validID(appId),
            rawPath.hasPrefix("/"),
            !rawPath.hasPrefix("//"),
            rawPath.utf8.count <= maxHttpPathBytes,
            !rawPath.contains("\\"),
            !rawPath.contains("#"),
            !rawPath.unicodeScalars.contains(where: { $0.value <= 0x1F || $0.value == 0x7F })
        else {
            throw failure("http", "应用 HTTP 路径无效")
        }
        let pathname: String
        if let queryIdx = rawPath.firstIndex(of: "?") {
            pathname = String(rawPath[..<queryIdx])
        } else {
            pathname = rawPath
        }
        for segment in pathname.split(separator: "/", omittingEmptySubsequences: false) {
            let rawSeg = String(segment)
            guard let decoded = rawSeg.removingPercentEncoding else {
                throw failure("http", "应用 HTTP 路径编码无效")
            }
            if rawSeg == ".." || decoded == ".."
                || decoded.contains("/") || decoded.contains("\\")
                || decoded.unicodeScalars.contains(where: { $0.value <= 0x1F || $0.value == 0x7F })
            {
                throw failure("http", "应用 HTTP 路径包含非法目录跳转")
            }
        }
        let scoped = "/apps/\(appId)\(rawPath)"
        guard let probe = URL(string: "http://skynet.invalid\(scoped)"),
            probe.host == "skynet.invalid",
            probe.path.hasPrefix("/apps/\(appId)/")
        else {
            throw failure("http", "应用 HTTP 路径越界")
        }
        return scoped
    }

    private func buildAppHttpRequest(
        appId: String, method: String, rawPath: String, headers: [String: Any]?
    ) throws -> URLRequest {
        guard isOnline, let origin = authURL, let token = resumeToken, !token.isEmpty else {
            throw failure("gateway", "网关连接不可用")
        }
        let upper = method.uppercased()
        guard Self.allowedHttpMethods.contains(upper) else {
            throw failure("http", "不支持的 HTTP 方法")
        }
        let scoped = try Self.validateAppHttpPath(appId: appId, rawPath: rawPath)
        guard let url = URL(string: "\(origin)\(scoped)") else {
            throw failure("http", "无法构造应用 HTTP 请求地址")
        }
        var request = URLRequest(url: url)
        request.httpMethod = upper
        request.timeoutInterval = httpRequestTimeout
        if let headers {
            for (rawKey, rawValue) in headers {
                guard let value = rawValue as? String else { continue }
                let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
                let lower = key.lowercased()
                let validKey =
                    !key.isEmpty
                    && key.unicodeScalars.allSatisfy {
                        ($0.value >= 0x41 && $0.value <= 0x5A)
                            || ($0.value >= 0x61 && $0.value <= 0x7A)
                            || ($0.value >= 0x30 && $0.value <= 0x39)
                            || $0.value == 0x2D
                    }
                if !validKey || Self.forbiddenHttpHeaders.contains(lower)
                    || lower.hasPrefix("sec-") || lower.hasPrefix("x-skynet-")
                    || value.contains("\r") || value.contains("\n")
                {
                    continue
                }
                request.setValue(value, forHTTPHeaderField: key)
            }
        }
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if upper == "POST" || upper == "PUT" || upper == "DELETE" {
            request.setValue("1", forHTTPHeaderField: "X-Skynet-Auth")
        }
        return request
    }

    func appHttpRequest(
        appId: String, method: String, path: String, body: String?, headers: [String: Any]?,
        completion: @escaping HostCore.Reply
    ) {
        do {
            var request = try buildAppHttpRequest(
                appId: appId, method: method, rawPath: path, headers: headers)
            if let body {
                let data = Data(body.utf8)
                guard data.count <= Self.maxHttpUploadBytes else {
                    throw failure("size", "上传数据超过 64 MiB 上限")
                }
                request.httpBody = data
            }
            let taskId = UUID()
            let task = httpSession.dataTask(with: request) { [weak self] data, response, error in
                guard let self else { return }
                self.queue.async {
                    self.httpTasks.removeValue(forKey: taskId)
                    if let error {
                        completion(.failure(failure("network", error.localizedDescription)))
                        return
                    }
                    guard let http = response as? HTTPURLResponse else {
                        completion(.failure(failure("network", "应用 HTTP 响应无效")))
                        return
                    }
                    let payload = data ?? Data()
                    guard payload.count <= Self.maxHttpTextResponseBytes else {
                        completion(.failure(failure("size", "应用响应体超过文本读取上限")))
                        return
                    }
                    let text = String(decoding: payload, as: UTF8.self)
                    let contentType = http.value(forHTTPHeaderField: "Content-Type") ?? ""
                    completion(
                        .success([
                            "status": http.statusCode,
                            "contentType": contentType,
                            "body": text,
                        ]))
                }
            }
            httpTasks[taskId] = task
            task.resume()
        } catch {
            completion(.failure(error))
        }
    }

    func appHttpUploadFile(
        appId: String, path: String, fileURL: URL, contentType: String?, headers: [String: Any]?,
        completion: @escaping HostCore.Reply
    ) {
        do {
            var request = try buildAppHttpRequest(
                appId: appId, method: "POST", rawPath: path, headers: headers)
            if request.value(forHTTPHeaderField: "Content-Type") == nil {
                request.setValue(
                    (contentType?.isEmpty == false ? contentType : nil) ?? "application/octet-stream",
                    forHTTPHeaderField: "Content-Type")
            }
            let taskId = UUID()
            let task = httpSession.uploadTask(with: request, fromFile: fileURL) {
                [weak self] data, response, error in
                guard let self else { return }
                self.queue.async {
                    self.httpTasks.removeValue(forKey: taskId)
                    if let error {
                        completion(.failure(failure("network", error.localizedDescription)))
                        return
                    }
                    guard let http = response as? HTTPURLResponse else {
                        completion(.failure(failure("network", "应用 HTTP 上传响应无效")))
                        return
                    }
                    let payload = data ?? Data()
                    guard payload.count <= Self.maxHttpTextResponseBytes else {
                        completion(.failure(failure("size", "应用响应体超过文本读取上限")))
                        return
                    }
                    let text = String(decoding: payload, as: UTF8.self)
                    let respType = http.value(forHTTPHeaderField: "Content-Type") ?? ""
                    completion(
                        .success([
                            "status": http.statusCode,
                            "contentType": respType,
                            "body": text,
                        ]))
                }
            }
            httpTasks[taskId] = task
            task.resume()
        } catch {
            completion(.failure(error))
        }
    }

    func appHttpDownload(
        appId: String, path: String, destination: URL,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        do {
            let request = try buildAppHttpRequest(
                appId: appId, method: "GET", rawPath: path, headers: nil)
            let taskId = UUID()
            let task = httpSession.downloadTask(with: request) { [weak self] tempURL, response, error in
                guard let self else { return }
                // URLSession 回调返回后即删除 tempURL，须在回调线程内同步移出。
                let moveResult: Result<Void, Error> = Result {
                    if let error {
                        throw failure("network", error.localizedDescription)
                    }
                    guard let http = response as? HTTPURLResponse, let tempURL else {
                        throw failure("network", "下载响应无效")
                    }
                    guard (200..<300).contains(http.statusCode) else {
                        let snippet = (try? Data(contentsOf: tempURL).prefix(4096))
                            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                        let msg = (snippet?["error"] as? String) ?? "下载失败（HTTP \(http.statusCode)）"
                        throw failure("http", msg)
                    }
                    let fm = FileManager.default
                    try fm.createDirectory(
                        at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                    if fm.fileExists(atPath: destination.path) {
                        try fm.removeItem(at: destination)
                    }
                    try fm.moveItem(at: tempURL, to: destination)
                }
                self.queue.async {
                    self.httpTasks.removeValue(forKey: taskId)
                    completion(moveResult)
                }
            }
            httpTasks[taskId] = task
            task.resume()
        } catch {
            completion(.failure(error))
        }
    }

    func appHttpAsset(
        appId: String, path: String,
        completion: @escaping (Result<(Data, String), Error>) -> Void
    ) {
        do {
            let request = try buildAppHttpRequest(
                appId: appId, method: "GET", rawPath: path, headers: nil)
            let taskId = UUID()
            let task = httpSession.dataTask(with: request) { [weak self] data, response, error in
                guard let self else { return }
                self.queue.async {
                    self.httpTasks.removeValue(forKey: taskId)
                    if let error {
                        completion(.failure(failure("network", error.localizedDescription)))
                        return
                    }
                    guard let http = response as? HTTPURLResponse else {
                        completion(.failure(failure("network", "资源响应无效")))
                        return
                    }
                    let payload = data ?? Data()
                    guard (200..<300).contains(http.statusCode) else {
                        let parsed = try? JSONSerialization.jsonObject(with: payload) as? [String: Any]
                        let msg = (parsed?["error"] as? String) ?? "资源加载失败（HTTP \(http.statusCode)）"
                        completion(.failure(failure("http", msg)))
                        return
                    }
                    guard payload.count <= Self.maxHttpAssetBytes else {
                        completion(.failure(failure("size", "预览资源超过 5 MiB 上限")))
                        return
                    }
                    let rawMime =
                        (http.value(forHTTPHeaderField: "Content-Type") ?? "")
                        .split(separator: ";", maxSplits: 1).first
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() } ?? ""
                    let safeMime =
                        Self.safeRasterImageMimes.contains(rawMime)
                        ? rawMime : "application/octet-stream"
                    completion(.success((payload, safeMime)))
                }
            }
            httpTasks[taskId] = task
            task.resume()
        } catch {
            completion(.failure(error))
        }
    }

    private func receive(task: URLSessionWebSocketTask, tokenId: UUID) {
        task.receive { [weak self] result in
            guard let self else { return }
            self.queue.async {
                guard self.socketToken == tokenId, self.activeTask === task else { return }
                switch result {
                case .success(.data(let frame)):
                    do {
                        if let packet = try self.fragmentCodec.receive(frame) {
                            guard self.handleIncoming(packet) else {
                                self.handleSocketDisconnected(
                                    task: task, closeCode: .invalidFramePayloadData,
                                    error: failure("protocol", "无效的网关二进制帧"))
                                return
                            }
                        }
                    } catch {
                        let code: URLSessionWebSocketTask.CloseCode =
                            (error as? HostError)?.code == "size"
                            ? .messageTooBig : .invalidFramePayloadData
                        self.handleSocketDisconnected(task: task, closeCode: code, error: error)
                        return
                    }
                    self.receive(task: task, tokenId: tokenId)
                case .success(.string):
                    self.handleSocketDisconnected(
                        task: task, closeCode: .unsupportedData, error: failure("protocol", "网关必须发送二进制消息"))
                case .success:
                    self.receive(task: task, tokenId: tokenId)
                case .failure(let error):
                    self.handleSocketDisconnected(task: task, closeCode: task.closeCode, error: error)
                }
            }
        }
    }

    private func handleIncoming(_ bytes: Data) -> Bool {
        guard let codec, let proto = codec.objectForKeyedSubscript("GatewayProtocol") else { return false }
        codec.exception = nil
        guard
            let frame = proto.invokeMethod(
                "unpackFrame", withArguments: [bytes.base64EncodedString(), Self.maxMessageBytes])?
                .toDictionary(),
            codec.exception == nil,
            let app = frame["app"] as? String,
            let kind = frame["kind"] as? Int,
            let id = frame["id"] as? Int,
            let body = frame["body"] as? String
        else { return false }
        if kind == 3 {
            if app == "user-management" || app == "app-center" {
                codec.exception = nil
                guard
                    let decoded = proto.invokeMethod(
                        "decodeBody", withArguments: [app, 3, body, Self.maxMessageBytes])?.toDictionary(),
                    codec.exception == nil,
                    let name = decoded["name"] as? String
                else { return false }
                event(.platform(name: name, app: app, data: body))
                return true
            }
            event(.notification(app: app, data: body))
            return true
        }
        guard let entry = pending[id] else { return true }
        switch entry {
        case .app(let expectedApp, let reply):
            guard expectedApp == app else { return true }
            pending.removeValue(forKey: id)
            reply(.success(["kind": kind, "data": body]))
            return true
        case .platform(let expectedApp, let expectedName, let reply):
            guard expectedApp == app else { return true }
            pending.removeValue(forKey: id)
            codec.exception = nil
            guard
                let decoded = proto.invokeMethod(
                    "decodeBody", withArguments: [app, kind, body, Self.maxMessageBytes])?.toDictionary(),
                codec.exception == nil,
                let name = decoded["name"] as? String,
                let payload = decoded["body"] as? [String: Any]
            else {
                reply(.failure(failure("protocol", "无法解码网关响应")))
                return true
            }
            guard expectedName == name, payload["ret"] as? Int == 1 else {
                let err = dictionary(payload["error"])
                let message = err["message"] as? String ?? "服务器拒绝请求"
                let code: String
                if name == "RoutingError" {
                    code = "unavailable"
                } else if name != expectedName {
                    code = "protocol"
                } else {
                    code = err["retryable"] as? Bool == true ? "unavailable" : "rejected"
                }
                reply(.failure(failure(code, message)))
                return true
            }
            reply(.success(payload))
            return true
        }
    }

    func close(preserveResume: Bool = false) {
        generation += 1
        reconnectTimer?.cancel()
        reconnectTimer = nil
        openTimer?.cancel()
        openTimer = nil
        paused = false
        reconnectAttempt = 0
        isOnline = false
        version = nil
        user = nil
        if !preserveResume {
            resumeToken = nil
            authURL = nil
        }
        for (taskId, entry) in authTasks where !entry.isLogout {
            authTasks.removeValue(forKey: taskId)
            entry.task.cancel()
        }
        let activeHttp = httpTasks
        httpTasks.removeAll()
        for (_, task) in activeHttp { task.cancel() }
        let task = activeTask
        activeTask = nil
        socketToken = nil
        fragmentCodec.reset()
        writeQueue.removeAll()
        writing = false
        let pendingOpen = openCompletion
        openCompletion = nil
        task?.cancel(with: .normalClosure, reason: nil)
        pendingOpen?(.failure(failure("gateway", "网关连接已关闭")))
        failPending(failure("gateway", "网关连接已关闭"))
    }

    func shutdown() {
        close()
        let remaining = authTasks
        authTasks.removeAll()
        for (_, entry) in remaining { entry.task.cancel() }
        authSession.invalidateAndCancel()
        httpSession.invalidateAndCancel()
        wsSession.invalidateAndCancel()
    }
}
