import Foundation
import JavaScriptCore

final class GatewaySession {
    private let codecURL: URL
    private let queue: DispatchQueue
    private let event: (String) -> Void
    private var codec: JSContext?
    private(set) var generation = 0
    private var nextId = 1
    private var connected = false
    private var pending: [Int: (String, HostCore.Reply)] = [:]
    private lazy var broker = ResourceBroker(queue: queue) { [weak self] _, message in
        self?.receive(message)
    }
    private(set) var version: String?
    private(set) var maximum = GatewayTransport.chunk
    private(set) var user: [String: Any]?
    private var resumeToken: String?
    var currentResumeToken: String? { resumeToken }

    init(builtins: URL, queue: DispatchQueue, event: @escaping (String) -> Void) {
        self.codecURL = builtins.appendingPathComponent("gateway.js")
        self.queue = queue
        self.event = event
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
        try broker.request(
            appId: "host", generation: generation, kind: "socket.open",
            input: ["key": "gateway", "url": url], origins: [origin], loginLimit: loginLimit
        ) { result in
            guard case .success = result else {
                completion(result)
                return
            }
            self.connected = true
            completion(.success([:]))
        }
    }

    func registrationStatus(url: String, completion: @escaping HostCore.Reply) throws {
        try open(url: url) { result in
            guard case .success = result else {
                completion(result)
                return
            }
            self.request("LoginRegistrationStatusReq", input: [:]) { response in
                self.close()
                completion(response)
            }
        }
    }

    func login(
        url: String, username: String, credential: [String: Any]? = nil, rememberMe: Bool? = nil,
        completion: @escaping HostCore.Reply
    )
        throws
    {
        guard let input = credential ?? resumeToken.map({ ["resume_token": $0] }) else {
            throw failure("rejected", "登录已过期，请重新输入密码")
        }
        try open(url: url) { result in
            guard case .success = result else {
                completion(result)
                return
            }
            var payload = input.merging(["username": username]) { _, trusted in trusted }
            if let rememberMe { payload["remember_me"] = rememberMe }
            self.request("LoginReq", input: payload) {
                response in
                do {
                    let body = try response.get()
                    guard let identity = body["identity"] as? [String: Any],
                        identity["username"] as? String == username, let id = identity["user_id"] as? String,
                        !id.isEmpty
                    else { throw failure("login", "服务器返回了无效的用户身份") }
                    self.version = body["gateway_version"] as? String
                    self.maximum = body["max_message_bytes"] as? Int ?? GatewayTransport.chunk
                    if let token = body["resume_token"] as? String, !token.isEmpty {
                        self.resumeToken = token
                    }
                    guard self.resumeToken != nil else { throw failure("login", "服务器没有返回有效会话") }
                    self.user = ["username": username, "userId": id, "url": url]
                    completion(.success(self.user!))
                } catch {
                    self.close()
                    completion(.failure(error))
                }
            }
        }
    }

    func agentLoginPacket(id: Int, ticket: String) throws -> String {
        guard let username = user?["username"] as? String else { throw failure("login", "宿主尚未登录") }
        return try encode("LoginReq", id: id, input: ["username": username, "agent_ticket": ticket])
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
            queue.asyncAfter(deadline: .now() + (name == "LoginLogoutReq" ? 2 : 15)) {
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

    func loginLimit(_ data: String) throws -> Int? {
        guard let codec else { throw failure("protocol", "尚未加载登录协议") }
        codec.exception = nil
        guard
            let packet = codec.objectForKeyedSubscript("GatewayProtocol")?
                .invokeMethod("decodePacket", withArguments: [data])?.toDictionary(),
            codec.exception == nil
        else { throw failure("protocol", "登录前收到无效的网关消息") }
        guard packet["name"] as? String == "LoginRes", let body = packet["body"] as? [String: Any],
            body["ret"] as? Int == 1
        else { return nil }
        return body["max_message_bytes"] as? Int ?? 0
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
            let code = err["retryable"] as? Bool == true ? "unavailable" : "rejected"
            reply(.failure(failure(code, message)))
            return
        }
        reply(.success(body))
    }

    func close(preserveResume: Bool = false) {
        let hadUser = user != nil
        generation += 1
        connected = false
        maximum = GatewayTransport.chunk
        version = nil
        user = nil
        if !preserveResume { resumeToken = nil }
        broker.close(appId: "host")
        let waiting = pending
        pending.removeAll()
        for (_, request) in waiting { request.1(.failure(failure("gateway", "网关连接已关闭"))) }
        if hadUser { event("logout") }
    }
}
