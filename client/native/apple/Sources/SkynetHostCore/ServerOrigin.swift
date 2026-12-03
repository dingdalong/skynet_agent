import Foundation
import OSLog

#if os(macOS)
    import AppKit
#endif

enum ServerOrigin {
    static func parse(_ raw: String) throws -> String {
        guard raw.utf8.count <= 4096, let parts = URLComponents(string: raw),
            let scheme = parts.scheme, let host = parts.host, !host.isEmpty,
            parts.user == nil, parts.password == nil, parts.fragment == nil,
            scheme == "wss" || scheme == "ws" && ["127.0.0.1", "localhost", "::1"].contains(host),
            parts.port == nil || (1...65535).contains(parts.port!)
        else { throw failure("network", "请输入完整 wss 地址；仅本机回环允许 ws") }
        var origin = URLComponents()
        origin.scheme = scheme
        origin.host = host.lowercased()
        origin.port = parts.port
        guard let value = origin.string else { throw failure("network", "服务器地址无效") }
        return value
    }

    /// One spelling per gateway address: account storage and the app distributor both key on it,
    /// so letter case, the default port or a trailing slash must not split the same server.
    static func gateway(_ raw: String) throws -> String {
        _ = try parse(raw)
        guard var parts = URLComponents(string: raw), let scheme = parts.scheme, let host = parts.host
        else { throw failure("network", "服务器地址无效") }
        if host != host.lowercased() { parts.host = host.lowercased() }
        if parts.port == (scheme == "wss" ? 443 : 80) { parts.port = nil }
        if parts.percentEncodedPath.count > 1, parts.percentEncodedPath.hasSuffix("/") {
            parts.percentEncodedPath.removeLast()
        }
        guard let value = parts.string else { throw failure("network", "服务器地址无效") }
        return value
    }
}

final class ServerAuthorization {
    typealias Confirmation = (String, @escaping (Bool) -> Void) -> Void
    private struct Document: Codable {
        var origins: [String] = []
    }
    private let queue = DispatchQueue(label: "app.skynet.server.authorization", qos: .userInitiated)
    private let file: URL
    private var document: Document
    private var confirmation: Confirmation?
    private var authorizing = false
    private let logger = Logger(subsystem: "app.skynet.agent", category: "ServerAuthorization")

    init(root: URL) throws {
        file = root.appendingPathComponent("trusted-servers.json")
        document =
            FileManager.default.fileExists(atPath: file.path)
            ? try JSONDecoder().decode(Document.self, from: Data(contentsOf: file)) : Document()
        try JSONEncoder().encode(document).write(to: file, options: .atomic)
    }

    func setConfirmation(_ confirmation: @escaping Confirmation) {
        queue.async { self.confirmation = confirmation }
    }

    func authorize(_ raw: String, completion: @escaping HostCore.Reply) {
        queue.async {
            do {
                let origin = try ServerOrigin.parse(raw)
                if self.document.origins.contains(origin) {
                    completion(.success([:]))
                    return
                }
                guard !self.authorizing else {
                    throw failure("permission", "正在等待服务器授权确认")
                }
                guard self.document.origins.count < 32 else {
                    throw failure("permission", "服务器授权已达上限")
                }
                #if os(macOS)
                    let confirm: Confirmation = { target, reply in
                        let alert = NSAlert()
                        alert.messageText = "允许工作区连接此服务器？"
                        alert.informativeText = "\(target)\n\n对话和所选项目的任务信息会发送到该服务器。仅授权你信任的服务器。"
                        alert.addButton(withTitle: "允许连接")
                        alert.addButton(withTitle: "取消")
                        reply(alert.runModal() == .alertFirstButtonReturn)
                    }
                #else
                    guard let confirm = self.confirmation else {
                        throw failure("permission", "无法显示服务器授权，请回到前台后重试")
                    }
                #endif
                self.authorizing = true
                DispatchQueue.main.async {
                    confirm(origin) { allowed in
                        self.queue.async {
                            self.authorizing = false
                            do {
                                guard allowed else { throw failure("permission", "已取消服务器授权") }
                                var candidate = self.document
                                if !candidate.origins.contains(origin) {
                                    candidate.origins.append(origin)
                                }
                                try JSONEncoder().encode(candidate).write(to: self.file, options: .atomic)
                                self.document = candidate
                                completion(.success([:]))
                            } catch {
                                self.logger.error(
                                    "authorize error=\(String(describing: error), privacy: .public)")
                                completion(.failure(error))
                            }
                        }
                    }
                }
            } catch { completion(.failure(error)) }
        }
    }
}
