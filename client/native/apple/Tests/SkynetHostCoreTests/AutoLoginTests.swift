import XCTest

@testable import SkynetHostCore

final class AutoLoginTests: XCTestCase {
    var directory: URL!
    var builtins: URL!
    var launcher: URL!
    var runtime: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "skynet-autologin-\(UUID().uuidString)")
        builtins = directory.appendingPathComponent("builtins")
        try FileManager.default.createDirectory(at: builtins, withIntermediateDirectories: true)
        let native = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        runtime = native.appendingPathComponent(".build/out/Products/Debug/SkynetAppRuntime")
        launcher = native.appendingPathComponent(".build/c-core/process_launcher")
        try FileManager.default.copyItem(
            at: native.deletingLastPathComponent().appendingPathComponent("dist/builtins/gateway.js"),
            to: builtins.appendingPathComponent("gateway.js"))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeHost(credentials: CredentialStore) throws -> HostCore {
        try HostCore(
            dataRoot: directory.appendingPathComponent("data"),
            builtins: builtins,
            launcher: launcher,
            executable: runtime,
            credentials: credentials)
    }

    private func workspace(_ host: HostCore, _ name: String, _ input: [String: Any] = [:]) throws -> [String:
        Any]
    {
        let done = expectation(description: "workspace \(name)")
        var outcome: Result<[String: Any], Error>?
        host.workspace(name, input: input) { result in
            outcome = result
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
        return try XCTUnwrap(outcome).get()
    }

    private func latestSnapshot(_ host: HostCore) -> [String: Any] {
        let done = expectation(description: "snapshot")
        var snapshot: [String: Any] = [:]
        var token: UUID?
        token = host.observe { value in
            snapshot = value
            if let token { host.unobserve(token) }
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
        return snapshot
    }

    func testRememberedLoginAutoRestoresWithOpaqueToken() throws {
        let endpoint = try XCTUnwrap(ProcessInfo.processInfo.environment["SKYNET_TEST_SOCKET"])
        let gatewayURL = "\(endpoint)/agent"
        let store = InMemoryCredentialStore()

        let first = try makeHost(credentials: store)
        _ = try workspace(
            first, "login",
            [
                "url": gatewayURL,
                "username": "auto-login-user",
                "password": "native-fixture-password",
                "rememberMe": true,
            ])
        let savedFirst = try XCTUnwrap(store.load())
        XCTAssertEqual(savedFirst.url, gatewayURL)
        XCTAssertEqual(savedFirst.username, "auto-login-user")
        XCTAssertFalse(savedFirst.token.isEmpty)

        let stopped = expectation(description: "first host shutdown")
        first.shutdown { stopped.fulfill() }
        wait(for: [stopped], timeout: 5)

        // Fresh host simulates relaunching the app: restores automatically with the same opaque token.
        let second = try makeHost(credentials: store)
        defer {
            let done = expectation(description: "second host shutdown")
            second.shutdown { done.fulfill() }
            wait(for: [done], timeout: 5)
        }
        let restored = expectation(description: "auto restore")
        second.restore { restored.fulfill() }
        wait(for: [restored], timeout: 5)

        let snapshot = latestSnapshot(second)
        let user = try XCTUnwrap(snapshot["user"] as? [String: Any])
        XCTAssertEqual(user["username"] as? String, "auto-login-user")
        let savedSecond = try XCTUnwrap(store.load())
        XCTAssertEqual(savedFirst.token, savedSecond.token)

        // Explicit logout clears stored credentials.
        _ = try workspace(second, "logout")
        XCTAssertNil(store.load())
    }

    func testUncheckedRememberMeClearsStoredCredentials() throws {
        let endpoint = try XCTUnwrap(ProcessInfo.processInfo.environment["SKYNET_TEST_SOCKET"])
        let gatewayURL = "\(endpoint)/agent"
        let store = InMemoryCredentialStore(
            saved: SavedLogin(url: gatewayURL, username: "old", token: String(repeating: "a", count: 64)))

        let host = try makeHost(credentials: store)
        defer {
            let done = expectation(description: "shutdown")
            host.shutdown { done.fulfill() }
            wait(for: [done], timeout: 5)
        }
        _ = try workspace(
            host, "login",
            [
                "url": gatewayURL,
                "username": "ephemeral-user",
                "password": "native-fixture-password",
                "rememberMe": false,
            ])
        XCTAssertNil(store.load())
    }

    func testDefinitiveRejectionClearsStoreWhileTransientFailurePreservesIt() throws {
        let endpoint = try XCTUnwrap(ProcessInfo.processInfo.environment["SKYNET_TEST_SOCKET"])
        let gatewayURL = "\(endpoint)/agent"

        // 1. Definitive rejection clears dead token and returns pre-filled login hint.
        let rejectedStore = InMemoryCredentialStore(
            saved: SavedLogin(
                url: gatewayURL, username: "expired-user", token: String(repeating: "f", count: 64)))
        let rejectedHost = try makeHost(credentials: rejectedStore)
        let rejectedDone = expectation(description: "rejected restore")
        rejectedHost.restore { rejectedDone.fulfill() }
        wait(for: [rejectedDone], timeout: 5)
        XCTAssertNil(rejectedStore.load())
        let rejectedAuth = try XCTUnwrap(latestSnapshot(rejectedHost)["auth"] as? [String: Any])
        XCTAssertEqual(rejectedAuth["status"] as? String, "idle")
        XCTAssertEqual(rejectedAuth["username"] as? String, "expired-user")
        XCTAssertEqual(rejectedAuth["url"] as? String, gatewayURL)
        let shutdownRejected = expectation(description: "shutdown rejected")
        rejectedHost.shutdown { shutdownRejected.fulfill() }
        wait(for: [shutdownRejected], timeout: 5)

        // 2. Transient network failure preserves stored token and enters retry state until forgotten.
        let offlineURL = "ws://127.0.0.1:1/agent"
        let offlineStore = InMemoryCredentialStore(
            saved: SavedLogin(
                url: offlineURL, username: "offline-user", token: String(repeating: "e", count: 64)))
        let offlineHost = try makeHost(credentials: offlineStore)
        defer {
            let done = expectation(description: "shutdown offline")
            offlineHost.shutdown { done.fulfill() }
            wait(for: [done], timeout: 5)
        }
        let offlineDone = expectation(description: "offline restore")
        offlineHost.restore { offlineDone.fulfill() }
        wait(for: [offlineDone], timeout: 5)
        XCTAssertNotNil(offlineStore.load())
        let retryAuth = try XCTUnwrap(latestSnapshot(offlineHost)["auth"] as? [String: Any])
        XCTAssertEqual(retryAuth["status"] as? String, "retry")
        XCTAssertEqual(retryAuth["username"] as? String, "offline-user")

        let forgotten = try workspace(offlineHost, "auth.forget")
        XCTAssertNil(offlineStore.load())
        let idleAuth = try XCTUnwrap(forgotten["auth"] as? [String: Any])
        XCTAssertEqual(idleAuth["status"] as? String, "idle")
    }
}
