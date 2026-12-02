import Foundation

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
