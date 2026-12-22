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
        runtime = testRuntimeExecutable(native: native)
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
        wait(for: [done], timeout: TestTimeouts.short)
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
        wait(for: [done], timeout: TestTimeouts.short)
        return snapshot
    }

    func testRememberedLoginAutoRestoresWithOpaqueToken() throws {
        let gatewayURL = try XCTUnwrap(ProcessInfo.processInfo.environment["SKYNET_TEST_GATEWAY"])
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
        wait(for: [stopped], timeout: TestTimeouts.short)

        // Fresh host simulates relaunching the app: restores automatically with the same opaque token.
        let second = try makeHost(credentials: store)
        defer {
            let done = expectation(description: "second host shutdown")
            second.shutdown { done.fulfill() }
            wait(for: [done], timeout: TestTimeouts.short)
        }
        let restored = expectation(description: "auto restore")
        second.restore { restored.fulfill() }
        wait(for: [restored], timeout: TestTimeouts.short)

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
        let gatewayURL = try XCTUnwrap(ProcessInfo.processInfo.environment["SKYNET_TEST_GATEWAY"])
        let store = InMemoryCredentialStore(
            saved: SavedLogin(url: gatewayURL, username: "old", token: String(repeating: "a", count: 64)))

        let host = try makeHost(credentials: store)
        defer {
            let done = expectation(description: "shutdown")
            host.shutdown { done.fulfill() }
            wait(for: [done], timeout: TestTimeouts.short)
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
        let gatewayURL = try XCTUnwrap(ProcessInfo.processInfo.environment["SKYNET_TEST_GATEWAY"])

        // 1. Definitive rejection clears dead token and returns pre-filled login hint.
        let rejectedStore = InMemoryCredentialStore(
            saved: SavedLogin(
                url: gatewayURL, username: "expired-user", token: String(repeating: "f", count: 64)))
        let rejectedHost = try makeHost(credentials: rejectedStore)
        let rejectedDone = expectation(description: "rejected restore")
        rejectedHost.restore { rejectedDone.fulfill() }
        wait(for: [rejectedDone], timeout: TestTimeouts.short)
        XCTAssertNil(rejectedStore.load())
        let rejectedAuth = try XCTUnwrap(latestSnapshot(rejectedHost)["auth"] as? [String: Any])
        XCTAssertEqual(rejectedAuth["status"] as? String, "idle")
        XCTAssertEqual(rejectedAuth["username"] as? String, "expired-user")
        XCTAssertEqual(rejectedAuth["url"] as? String, gatewayURL)
        let shutdownRejected = expectation(description: "shutdown rejected")
        rejectedHost.shutdown { shutdownRejected.fulfill() }
        wait(for: [shutdownRejected], timeout: TestTimeouts.short)

        // 2. Transient network failure preserves stored token and enters retry state until forgotten.
        let offlineURL = "http://127.0.0.1:1"
        let offlineStore = InMemoryCredentialStore(
            saved: SavedLogin(
                url: offlineURL, username: "offline-user", token: String(repeating: "e", count: 64)))
        let offlineHost = try makeHost(credentials: offlineStore)
        defer {
            let done = expectation(description: "shutdown offline")
            offlineHost.shutdown { done.fulfill() }
            wait(for: [done], timeout: TestTimeouts.short)
        }
        let offlineDone = expectation(description: "offline restore")
        offlineHost.restore { offlineDone.fulfill() }
        wait(for: [offlineDone], timeout: TestTimeouts.short)
        XCTAssertNotNil(offlineStore.load())
        let retryAuth = try XCTUnwrap(latestSnapshot(offlineHost)["auth"] as? [String: Any])
        XCTAssertEqual(retryAuth["status"] as? String, "retry")
        XCTAssertEqual(retryAuth["username"] as? String, "offline-user")

        let forgotten = try workspace(offlineHost, "auth.forget")
        XCTAssertNil(offlineStore.load())
        let idleAuth = try XCTUnwrap(forgotten["auth"] as? [String: Any])
        XCTAssertEqual(idleAuth["status"] as? String, "idle")
    }

    func testDoubleBackgroundingPreservesKeychainAndResumesCleanly() throws {
        let gatewayURL = try XCTUnwrap(ProcessInfo.processInfo.environment["SKYNET_TEST_GATEWAY"])
        let store = InMemoryCredentialStore()

        let host = try makeHost(credentials: store)
        defer {
            let done = expectation(description: "shutdown")
            host.shutdown { done.fulfill() }
            wait(for: [done], timeout: TestTimeouts.short)
        }
        _ = try workspace(
            host, "login",
            [
                "url": gatewayURL,
                "username": "bg-user",
                "password": "native-fixture-password",
                "rememberMe": true,
            ])
        let initial = try XCTUnwrap(store.load())

        let bg1 = expectation(description: "bg1")
        host.setBackgrounded(true) { bg1.fulfill() }
        wait(for: [bg1], timeout: TestTimeouts.short)

        // Rapid foreground immediately followed by a second background transition must not clear Keychain.
        let fg1 = expectation(description: "fg1")
        let bg2 = expectation(description: "bg2")
        host.setBackgrounded(false) { fg1.fulfill() }
        host.setBackgrounded(true) { bg2.fulfill() }
        wait(for: [fg1, bg2], timeout: TestTimeouts.short)
        XCTAssertEqual(store.load()?.token, initial.token)

        let fg2 = expectation(description: "fg2")
        host.setBackgrounded(false) { fg2.fulfill() }
        wait(for: [fg2], timeout: TestTimeouts.short)
        let snapshot = latestSnapshot(host)
        let user = try XCTUnwrap(snapshot["user"] as? [String: Any])
        XCTAssertEqual(user["username"] as? String, "bg-user")
        XCTAssertEqual(store.load()?.token, initial.token)
    }

    func testCaptivePortalRedirectAndNonJsonResponsesPreserveCredentials() throws {
        let cases: [(String, String)] = [
            (
                "302 redirect",
                "HTTP/1.1 302 Found\r\nLocation: http://portal.local/\r\nContent-Length: 0\r\n\r\n"
            ),
            (
                "non-json 200",
                "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: 13\r\n\r\n<html>login</html>"
            ),
            (
                "429 rate limit",
                "HTTP/1.1 429 Too Many Requests\r\nContent-Type: application/json\r\nContent-Length: 27\r\n\r\n{\"ok\":false,\"message\":\"slow\"}"
            ),
        ]
        for (label, rawResponse) in cases {
            let server = try StubHTTPServer(response: rawResponse)
            defer { server.stop() }
            let gatewayURL = "http://127.0.0.1:\(server.port)"
            let store = InMemoryCredentialStore(
                saved: SavedLogin(
                    url: gatewayURL, username: "portal-user", token: String(repeating: "c", count: 64)))
            let host = try makeHost(credentials: store)
            defer {
                let done = expectation(description: "shutdown \(label)")
                host.shutdown { done.fulfill() }
                wait(for: [done], timeout: TestTimeouts.short)
            }
            let restored = expectation(description: "restore \(label)")
            host.restore { restored.fulfill() }
            wait(for: [restored], timeout: TestTimeouts.short)
            XCTAssertNotNil(store.load(), "\(label) should preserve saved credentials")
            let auth = try XCTUnwrap(latestSnapshot(host)["auth"] as? [String: Any])
            XCTAssertEqual(auth["status"] as? String, "retry", "\(label) should enter retry state")
        }

        // Missing status field in /auth/status must fail as unavailable rather than silently returning "closed".
        let badStatusServer = try StubHTTPServer(
            response:
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 11\r\n\r\n{\"ok\":true}"
        )
        defer { badStatusServer.stop() }
        let host = try makeHost(credentials: InMemoryCredentialStore())
        defer {
            let done = expectation(description: "shutdown bad status")
            host.shutdown { done.fulfill() }
            wait(for: [done], timeout: TestTimeouts.short)
        }
        let done = expectation(description: "registration status fails")
        var failedCode: String?
        host.workspace("registration.status", input: ["url": "127.0.0.1:\(badStatusServer.port)"]) {
            result in
            if case .failure(let error) = result {
                failedCode = (error as? HostError)?.code
            }
            done.fulfill()
        }
        wait(for: [done], timeout: TestTimeouts.short)
        XCTAssertEqual(failedCode, "unavailable")
    }

    func testAuthForgetCancelsInFlightRestoreWithoutRewritingCredentials() throws {
        let body = "{\"ok\":true,\"username\":\"race-user\",\"user_id\":\"u1\",\"gateway_version\":\"1.4.0\"}"
        let server = try StubHTTPServer(
            response:
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n\r\n"
                + body,
            delayMs: 300)
        defer { server.stop() }
        let gatewayURL = "http://127.0.0.1:\(server.port)"
        let store = InMemoryCredentialStore(
            saved: SavedLogin(
                url: gatewayURL, username: "race-user", token: String(repeating: "d", count: 64)))
        let host = try makeHost(credentials: store)
        defer {
            let done = expectation(description: "shutdown race")
            host.shutdown { done.fulfill() }
            wait(for: [done], timeout: TestTimeouts.short)
        }
        let restoreDone = expectation(description: "restore done")
        host.restore { restoreDone.fulfill() }
        let forgotten = try workspace(host, "auth.forget")
        XCTAssertNil(store.load())
        let auth = try XCTUnwrap(forgotten["auth"] as? [String: Any])
        XCTAssertEqual(auth["status"] as? String, "idle")
        wait(for: [restoreDone], timeout: TestTimeouts.short)
        XCTAssertNil(store.load(), "in-flight restore must not rewrite forgotten credentials")
        XCTAssertNil(latestSnapshot(host)["user"] as? [String: Any])
    }

    func testInFlightRegistrationStatusDoesNotBlockLogin() throws {
        let gateway = try XCTUnwrap(ProcessInfo.processInfo.environment["SKYNET_TEST_GATEWAY"])
        let body = "{\"ok\":true,\"status\":\"open\"}"
        let slowStatusServer = try StubHTTPServer(
            response:
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n\r\n"
                + body,
            delayMs: 300)
        defer { slowStatusServer.stop() }
        let host = try makeHost(credentials: InMemoryCredentialStore())
        defer {
            let done = expectation(description: "shutdown status race")
            host.shutdown { done.fulfill() }
            wait(for: [done], timeout: TestTimeouts.short)
        }
        let statusDone = expectation(description: "registration status completed")
        var statusValue: String?
        host.workspace("registration.status", input: ["url": "127.0.0.1:\(slowStatusServer.port)"]) {
            result in
            if case .success(let payload) = result {
                statusValue = payload["status"] as? String
            }
            statusDone.fulfill()
        }
        let loggedIn = try workspace(
            host, "login",
            [
                "url": gateway, "username": "probe-race", "password": "native-fixture-password",
                "rememberMe": false,
            ])
        XCTAssertEqual((loggedIn["user"] as? [String: Any])?["username"] as? String, "probe-race")
        wait(for: [statusDone], timeout: TestTimeouts.short)
        XCTAssertEqual(statusValue, "open")
        XCTAssertEqual((latestSnapshot(host)["user"] as? [String: Any])?["username"] as? String, "probe-race")
    }

    func testGatewayFragmentCodecRoundTripAndValidation() throws {
        XCTAssertEqual(WireLimits.maxFrameBytes, 262_144)
        XCTAssertEqual(WireLimits.fragmentChunkBytes, 196_608)
        XCTAssertEqual(WireLimits.maxMessageBytes, 4_194_304)

        // 1. <= 192 KiB raw passthrough
        var rawPacket = Data(repeating: 0x41, count: WireLimits.fragmentChunkBytes)
        rawPacket[0] = 1
        let rawFrames = try GatewayFragmentCodec.encode(rawPacket)
        XCTAssertEqual(rawFrames.count, 1)
        XCTAssertEqual(rawFrames[0], rawPacket)
        var rx = GatewayFragmentCodec()
        XCTAssertEqual(try rx.receive(rawFrames[0]), rawPacket)

        // 2. > 192 KiB multi-chunk round-trip (512 KiB -> 3 chunks)
        var medium = Data(repeating: 0x42, count: 512 * 1024)
        medium[0] = 2
        let mediumFrames = try GatewayFragmentCodec.encode(medium)
        XCTAssertEqual(mediumFrames.count, 3)
        var assembled: Data?
        for frame in mediumFrames {
            XCTAssertLessThanOrEqual(frame.count, WireLimits.maxFrameBytes)
            XCTAssertEqual(frame[0], GatewayFragmentCodec.marker)
            if let packet = try rx.receive(frame) { assembled = packet }
        }
        XCTAssertEqual(assembled, medium)

        // 3. Exact 4 MiB round-trip (22 chunks) & > 4 MiB rejected
        var maxPacket = Data(repeating: 0x43, count: WireLimits.maxMessageBytes)
        maxPacket[0] = 3
        let maxFrames = try GatewayFragmentCodec.encode(maxPacket)
        XCTAssertEqual(maxFrames.count, 22)
        var maxAssembled: Data?
        for frame in maxFrames {
            if let packet = try rx.receive(frame) { maxAssembled = packet }
        }
        XCTAssertEqual(maxAssembled, maxPacket)
        XCTAssertThrowsError(
            try GatewayFragmentCodec.encode(Data(repeating: 0x44, count: WireLimits.maxMessageBytes + 1)))

        // 4. Reject oversized single frame, total > 4 MiB, and interleaved raw frame
        var badRx = GatewayFragmentCodec()
        XCTAssertThrowsError(
            try badRx.receive(Data(repeating: 1, count: WireLimits.maxFrameBytes + 1)))
        var overTotal = Data([5, 0x00, 0x40, 0x00, 0x01, 0, 0, 0, 0])
        overTotal.append(Data(repeating: 0x45, count: WireLimits.fragmentChunkBytes))
        XCTAssertThrowsError(try badRx.receive(overTotal))

        var interleaveRx = GatewayFragmentCodec()
        XCTAssertNil(try interleaveRx.receive(mediumFrames[0]))
        XCTAssertThrowsError(try interleaveRx.receive(Data([1, 0, 0, 0, 1, 5, 97, 103, 101, 110, 116])))
    }
}

private final class StubHTTPServer {
    let port: UInt16
    private let listenFD: Int32
    private var stopped = false

    init(response: String, delayMs: UInt32 = 0) throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, Darwin.listen(fd, 8) == 0 else {
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        var assigned = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &assigned) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &length)
            }
        }
        self.port = UInt16(bigEndian: assigned.sin_port)
        self.listenFD = fd
        let payload = Array(response.utf8)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            while let self, !self.stopped {
                let client = Darwin.accept(fd, nil, nil)
                if client < 0 { break }
                var buffer = [UInt8](repeating: 0, count: 4096)
                _ = Darwin.recv(client, &buffer, buffer.count, 0)
                if delayMs > 0 { usleep(delayMs * 1000) }
                payload.withUnsafeBufferPointer { ptr in
                    _ = Darwin.send(client, ptr.baseAddress, ptr.count, 0)
                }
                Darwin.close(client)
            }
        }
    }

    func stop() {
        stopped = true
        Darwin.shutdown(listenFD, SHUT_RDWR)
        Darwin.close(listenFD)
    }
}
