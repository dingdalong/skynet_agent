import Foundation
import OSLog

#if os(macOS)
    import AppKit
#endif

enum ServerOrigin {
    static let socketPath = "/agent"
    private static let loopbackHosts: Set<String> = ["127.0.0.1", "localhost", "::1"]

    private static func bareHost(_ host: String) -> String {
        let lower = host.lowercased()
        if lower.hasPrefix("["), lower.hasSuffix("]") {
            return String(lower.dropFirst().dropLast())
        }
        return lower
    }

    static func isLoopback(_ host: String) -> Bool {
        loopbackHosts.contains(bareHost(host))
    }

    static func isLoopbackOrigin(_ origin: String) -> Bool {
        guard let host = URL(string: origin)?.host else { return false }
        let bare = bareHost(host)
        return loopbackHosts.contains(bare) || bare.hasSuffix(".localhost")
    }

    static func isSecure(_ origin: String) -> Bool {
        origin.hasPrefix("https://")
    }

    private static func hasEmptyPort(_ authority: Substring) -> Bool {
        if authority.hasPrefix("[") {
            guard let end = authority.firstIndex(of: "]") else { return false }
            return authority[authority.index(after: end)...] == ":"
        }
        return authority.hasSuffix(":")
    }

    /// Normalizes a user-supplied server address into its single canonical origin (`http://...` or `https://...`).
    /// Account storage, trusted servers, and app distributors all key on this canonical form.
    static func parse(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw failure("network", "请输入服务器地址")
        }
        guard trimmed.utf8.count <= 4096,
            !trimmed.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7f })
        else {
            throw failure("network", "请填写有效的服务器域名或 https:// 地址")
        }

        let explicitScheme: String?
        let authority: Substring
        let rawPath: Substring

        if let schemeRange = trimmed.range(of: "://") {
            let rawScheme = trimmed[..<schemeRange.lowerBound].lowercased()
            guard rawScheme == "http" || rawScheme == "https" else {
                throw failure("network", "请填写服务器域名或 https:// 地址（仅本机允许 http://）")
            }
            explicitScheme = rawScheme
            let rest = trimmed[schemeRange.upperBound...]
            guard !rest.contains("?"), !rest.contains("#") else {
                throw failure("network", "请填写有效的服务器域名或 https:// 地址")
            }
            if let slash = rest.firstIndex(of: "/") {
                authority = rest[..<slash]
                rawPath = rest[slash...]
            } else {
                authority = rest
                rawPath = ""
            }
        } else {
            guard !trimmed.contains("?"), !trimmed.contains("#"), !trimmed.contains("@") else {
                throw failure("network", "请填写有效的服务器域名或 https:// 地址")
            }
            explicitScheme = nil
            if let slash = trimmed.firstIndex(of: "/") {
                authority = trimmed[..<slash]
                rawPath = trimmed[slash...]
            } else {
                authority = trimmed[...]
                rawPath = ""
            }
        }

        guard rawPath.isEmpty || rawPath == "/" else {
            throw failure("network", "服务器地址无需填写路径，请填写域名或 https:// 地址")
        }
        guard !authority.isEmpty, !authority.contains("@"), !hasEmptyPort(authority) else {
            throw failure("network", "请填写有效的服务器域名或 https:// 地址")
        }

        let probeScheme = explicitScheme ?? "https"
        guard let parts = URLComponents(string: "\(probeScheme)://\(authority)"),
            let host = parts.host, !host.isEmpty,
            parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
            parts.percentEncodedPath.isEmpty || parts.percentEncodedPath == "/",
            parts.port == nil || (1...65535).contains(parts.port!)
        else {
            throw failure("network", "请填写有效的服务器域名或 https:// 地址")
        }

        let lowerHost = bareHost(host)
        guard !lowerHost.isEmpty, !lowerHost.contains("%") else {
            throw failure("network", "请填写有效的服务器域名或 https:// 地址")
        }
        let loopback = isLoopback(lowerHost)
        let scheme = explicitScheme ?? (loopback ? "http" : "https")
        guard scheme == "https" || loopback else {
            throw failure("network", "远程服务器请填写域名或 https:// 地址（仅本机允许 http://）")
        }

        let defaultPort = scheme == "https" ? 443 : 80
        let normalizedPort = parts.port == defaultPort ? nil : parts.port
        let formattedHost = lowerHost.contains(":") ? "[\(lowerHost)]" : lowerHost
        let portSuffix = normalizedPort.map { ":\($0)" } ?? ""
        let canonical = "\(scheme)://\(formattedHost)\(portSuffix)"
        guard let verified = URL(string: canonical), let verifiedHost = verified.host,
            bareHost(verifiedHost) == lowerHost
        else {
            throw failure("network", "请填写有效的服务器域名或 https:// 地址")
        }
        return canonical
    }

    static func authURL(_ raw: String, action: String) throws -> URL {
        let origin = try parse(raw)
        guard let target = URL(string: "\(origin)/auth/\(action)") else {
            throw failure("network", "服务器地址无效")
        }
        return target
    }

    static func socketURL(_ raw: String) throws -> URL {
        let origin = try parse(raw)
        let wsOrigin: String
        if origin.hasPrefix("https://") {
            wsOrigin = "wss://" + origin.dropFirst("https://".count)
        } else if origin.hasPrefix("http://") {
            wsOrigin = "ws://" + origin.dropFirst("http://".count)
        } else {
            throw failure("network", "服务器地址无效")
        }
        guard let target = URL(string: "\(wsOrigin)\(socketPath)") else {
            throw failure("network", "服务器地址无效")
        }
        return target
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
