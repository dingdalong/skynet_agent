import Foundation
import JavaScriptCore

private final class AuthRedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

final class GatewaySession {
    static let maxMessageBytes = 256 * 1024

    private let codecURL: URL
    private let queue: DispatchQueue
    private let event: (String) -> Void
    private let authSession: URLSession
    private var codec: JSContext?
    private(set) var generation = 0
    private var nextId = 1
    private var connected = false
    private var pending: [Int: (String, HostCore.Reply)] = [:]
    private var authTasks: [UUID: (isLogout: Bool, task: URLSessionDataTask)] = [:]
    private lazy var broker = ResourceBroker(queue: queue) { [weak self] _, message in
        self?.receive(message)
    }
    private(set) var version: String?
    private(set) var user: [String: Any]?
    private var authURL: String?
    private var resumeToken: String?
    var currentResumeToken: String? { resumeToken }

    init(builtins: URL, queue: DispatchQueue, event: @escaping (String) -> Void) {
        self.codecURL = builtins.appendingPathComponent("gateway.js")
        self.queue = queue
        self.event = event
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 15
        self.authSession = URLSession(
            configuration: configuration, delegate: AuthRedirectPolicy(), delegateQueue: nil)
    }

    private func authEndpoint(url: String, action: String) throws -> URL {
        let origin = try ServerOrigin.parse(url)
        let httpOrigin: String
        if origin.hasPrefix("wss://") {
            httpOrigin = "https://" + origin.dropFirst("wss://".count)
        } else if origin.hasPrefix("ws://") {
            httpOrigin = "http://" + origin.dropFirst("ws://".count)
        } else {
            throw failure("network", "服务器地址无效")
        }
        guard let target = URL(string: "\(httpOrigin)/auth/\(action)") else {
            throw failure("network", "服务器地址无效")
        }
        return target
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

    private func open(url: String, completion: @escaping HostCore.Reply) throws {
        guard !connected else { throw failure("login", "登录连接已存在") }
        let origin = try ServerOrigin.parse(url)
        if codec == nil {
            let source = try String(contentsOf: codecURL, encoding: .utf8)
            guard let context = JSContext() else { throw failure("protocol", "网关协议初始化失败") }
            context.evaluateScript(source)
            guard context.exception == nil else { throw failure("protocol", "无法加载网关协议") }
            codec = context
        }
        nextId = 1
        let expectedGeneration = generation
        try broker.request(
            appId: "host", generation: expectedGeneration, kind: "socket.open",
            input: ["key": "gateway", "url": url], origins: [origin]
        ) { result in
            guard self.generation == expectedGeneration else {
                completion(.failure(failure("login", "登录已中断")))
                return
            }
            guard case .success = result else {
                completion(result)
                return
            }
            self.connected = true
            completion(.success([:]))
        }
    }

    private func authenticateSocket(
        url: String, username: String, ticket: String, token: String, expectedGeneration: Int,
        preserveResumeOnFailure: Bool, completion: @escaping HostCore.Reply
    ) {
        guard self.generation == expectedGeneration else {
            completion(.failure(failure("login", "登录已中断")))
            return
        }
        do {
            try open(url: url) { result in
                guard self.generation == expectedGeneration else {
                    completion(.failure(failure("login", "登录已中断")))
                    return
                }
                guard case .success = result else {
                    completion(result)
                    return
                }
                self.request("LoginReq", input: ["ticket": ticket]) { response in
                    guard self.generation == expectedGeneration else {
                        completion(.failure(failure("login", "登录已中断")))
                        return
                    }
                    do {
                        let body = try response.get()
                        guard let identity = body["identity"] as? [String: Any],
                            identity["username"] as? String == username,
                            let id = identity["user_id"] as? String, !id.isEmpty
                        else { throw failure("login", "服务器返回了无效的用户身份") }
                        self.version = body["gateway_version"] as? String
                        self.authURL = url
                        self.resumeToken = token
                        self.user = ["username": username, "userId": id, "url": url]
                        completion(.success(self.user!))
                    } catch {
                        if self.generation == expectedGeneration {
                            self.close(preserveResume: preserveResumeOnFailure)
                        }
                        completion(.failure(error))
                    }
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
        guard !connected else { throw failure("login", "登录连接已存在") }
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
                guard let ticket = payload["ticket"] as? String, !ticket.isEmpty,
                    let token = payload["token"] as? String, !token.isEmpty
                else { throw failure("login", "服务器没有返回有效会话") }
                self.authenticateSocket(
                    url: url, username: username, ticket: ticket, token: token,
                    expectedGeneration: current, preserveResumeOnFailure: false, completion: completion)
            } catch {
                completion(.failure(error))
            }
        }
    }

    func register(
        url: String, username: String, password: String, bootstrapKey: String, rememberMe: Bool,
        completion: @escaping HostCore.Reply
    ) throws {
        guard !connected else { throw failure("login", "登录连接已存在") }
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
                guard let ticket = payload["ticket"] as? String, !ticket.isEmpty,
                    let token = payload["token"] as? String, !token.isEmpty
                else { throw failure("login", "服务器没有返回有效会话") }
                self.authenticateSocket(
                    url: url, username: username, ticket: ticket, token: token,
                    expectedGeneration: current, preserveResumeOnFailure: false, completion: completion)
            } catch {
                completion(.failure(error))
            }
        }
    }

    func resume(
        url: String, username: String, token: String? = nil, completion: @escaping HostCore.Reply
    ) throws {
        guard !connected else { throw failure("login", "登录连接已存在") }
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
                guard let ticket = payload["ticket"] as? String, !ticket.isEmpty else {
                    throw failure("login", "服务器没有返回有效会话")
                }
                self.authenticateSocket(
                    url: url, username: username, ticket: ticket, token: activeToken,
                    expectedGeneration: current, preserveResumeOnFailure: true, completion: completion)
            } catch {
                completion(.failure(error))
            }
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

    func agentLoginPacket(id: Int, ticket: String) throws -> String {
        guard user != nil else { throw failure("login", "宿主尚未登录") }
        return try encode("LoginReq", id: id, input: ["ticket": ticket])
    }

    private func encode(_ name: String, id: Int, input: [String: Any]) throws -> String {
        guard let codec else { throw failure("protocol", "网关协议不可用") }
        codec.exception = nil
        guard
            let packet = codec.objectForKeyedSubscript("GatewayProtocol")?
                .invokeMethod("encodePacket", withArguments: [name, id, input]),
            codec.exception == nil, packet.isString, let data = packet.toString()
        else { throw failure("protocol", "无法编码网关请求") }
        return data
    }

    func request(_ name: String, input: [String: Any], completion: @escaping HostCore.Reply) {
        do {
            guard connected, nextId <= Int(UInt32.max), pending.count < 64 else {
                throw failure("gateway", "网关连接不可用")
            }
            let id = nextId
            nextId += 1
            let data = try encode(name, id: id, input: input)
            pending[id] = (String(name.dropLast(3)) + "Res", completion)
            let current = generation
            do {
                try broker.request(
                    appId: "host", generation: current, kind: "socket.send",
                    input: ["key": "gateway", "data": data], origins: []
                ) { result in
                    if case .failure = result, current == self.generation {
                        self.pending.removeValue(forKey: id)?.1(result)
                    }
                }
            } catch {
                pending.removeValue(forKey: id)
                throw error
            }
            guard !["AppCenterSetReq", "AppCenterRemoveReq"].contains(name) else { return }
            let timeout: TimeInterval = name == "AppCenterReviewReq" ? 120 : 15
            queue.asyncAfter(deadline: .now() + timeout) {
                guard self.generation == current else { return }
                self.pending.removeValue(forKey: id)?.1(.failure(failure("timeout", "网关请求超时")))
            }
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

    private func receive(_ message: [String: Any]) {
        guard let data = message["data"] as? String, let codec else {
            close()
            return
        }
        codec.exception = nil
        guard
            let packet = codec.objectForKeyedSubscript("GatewayProtocol")?
                .invokeMethod("decodePacket", withArguments: [data])?.toDictionary(),
            codec.exception == nil, let name = packet["name"] as? String, let id = packet["id"] as? Int,
            let body = packet["body"] as? [String: Any]
        else {
            close()
            return
        }
        if id == 0 {
            event(name)
            return
        }
        guard let (expected, reply) = pending[id], let appId = packet["app"] as? String,
            codec.objectForKeyedSubscript("GatewayProtocol")?
                .invokeMethod("ownerOf", withArguments: [expected])?.toString() == appId
        else { return }
        pending.removeValue(forKey: id)
        guard expected == name, body["ret"] as? Int == 1 else {
            let err = dictionary(body["error"])
            let message = err["message"] as? String ?? "服务器拒绝请求"
            let code: String
            if name == "RoutingError" {
                code = "unavailable"
            } else if name != expected {
                code = "protocol"
            } else {
                code = err["retryable"] as? Bool == true ? "unavailable" : "rejected"
            }
            reply(.failure(failure(code, message)))
            return
        }
        reply(.success(body))
    }

    func close(preserveResume: Bool = false) {
        let hadUser = user != nil
        generation += 1
        connected = false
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
        broker.close(appId: "host")
        let waiting = pending
        pending.removeAll()
        for (_, request) in waiting { request.1(.failure(failure("gateway", "网关连接已关闭"))) }
        if hadUser { event("logout") }
    }

    func shutdown() {
        close()
        let remaining = authTasks
        authTasks.removeAll()
        for (_, entry) in remaining { entry.task.cancel() }
        authSession.invalidateAndCancel()
        broker.shutdown()
    }
}
