import Foundation
import Security

public struct SavedLogin: Codable, Equatable {
    public let url: String
    public let username: String
    public let token: String

    public init(url: String, username: String, token: String) {
        self.url = url
        self.username = username
        self.token = token
    }
}

public protocol CredentialStore: AnyObject {
    func load() -> SavedLogin?
    func save(_ login: SavedLogin) throws
    func clear()
}

/// Persists the single remembered gateway session in Apple's Data Protection Keychain.
/// Credentials stay on this device only and are unreadable while the device is locked.
public final class KeychainCredentialStore: CredentialStore {
    private let service: String
    private let account = "session"

    public init(service: String? = nil) {
        let bundle = Bundle.main.bundleIdentifier ?? "app.skynet.agent"
        self.service = service ?? "\(bundle).session"
    }

    private func baseQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true,
        ]
    }

    public func load() -> SavedLogin? {
        var query = baseQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data,
            let saved = try? JSONDecoder().decode(SavedLogin.self, from: data),
            let normalized = try? ServerOrigin.gateway(saved.url),
            normalized == saved.url,
            !saved.username.isEmpty,
            !saved.token.isEmpty
        else { return nil }
        return saved
    }

    public func save(_ login: SavedLogin) throws {
        let normalized = try ServerOrigin.gateway(login.url)
        let canonical = SavedLogin(url: normalized, username: login.username, token: login.token)
        let data = try JSONEncoder().encode(canonical)
        let query = baseQuery()
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        let updated = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updated == errSecSuccess { return }
        if updated == errSecItemNotFound {
            var adding = query
            for (key, value) in attributes { adding[key] = value }
            let added = SecItemAdd(adding as CFDictionary, nil)
            guard added == errSecSuccess else {
                throw failure("keychain", "无法保存登录凭据 (OSStatus \(added))")
            }
            return
        }
        throw failure("keychain", "无法更新登录凭据 (OSStatus \(updated))")
    }

    public func clear() {
        SecItemDelete(baseQuery() as CFDictionary)
    }
}

public final class InMemoryCredentialStore: CredentialStore {
    public var saved: SavedLogin?

    public init(saved: SavedLogin? = nil) {
        self.saved = saved
    }

    public func load() -> SavedLogin? {
        saved
    }

    public func save(_ login: SavedLogin) throws {
        let normalized = try ServerOrigin.gateway(login.url)
        saved = SavedLogin(url: normalized, username: login.username, token: login.token)
    }

    public func clear() {
        saved = nil
    }
}
