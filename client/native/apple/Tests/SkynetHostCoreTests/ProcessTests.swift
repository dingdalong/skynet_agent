import CryptoKit
import Darwin
import XCTest

@testable import SkynetHostCore

final class ProcessTests: XCTestCase {
    var directory: URL!
    var host: HostCore!
    var managerLease: UUID!
    var builtins: URL!
    var launcher: URL!
    var runtime: URL!

    override func setUpWithError() throws {
        TestTimeouts.ensureInitialized()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "skynet-\(UUID().uuidString)")
        builtins = directory.appendingPathComponent("builtins")
        try FileManager.default.createDirectory(at: builtins, withIntermediateDirectories: true)
        let native = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        runtime = testRuntimeExecutable(native: native)
        launcher = native.appendingPathComponent(".build/c-core/process_launcher")
        try FileManager.default.copyItem(
            at: native.deletingLastPathComponent().appendingPathComponent("dist/builtins/gateway.js"),
            to: builtins.appendingPathComponent("gateway.js"))
        let manager = try package("app-center", code: counter, permissions: ["host.apps"])
        try FileManager.default.moveItem(at: manager, to: builtins.appendingPathComponent("app-center.skapp"))
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: runtime.path))
        host = try HostCore(
            dataRoot: directory.appendingPathComponent("data"), builtins: builtins,
            launcher: launcher, executable: runtime, credentials: InMemoryCredentialStore())
        let online = expectation(description: "宿主已登录")
        let url = try XCTUnwrap(ProcessInfo.processInfo.environment["SKYNET_TEST_GATEWAY"])
        host.workspace(
            "login",
            input: ["url": url, "username": "native-agent", "password": "native-fixture-password"]
        ) { result in
            if case .failure(let error) = result { XCTFail(String(describing: error)) }
            online.fulfill()
        }
        wait(for: [online], timeout: TestTimeouts.short)
        managerLease = host.attach(appId: "app-center") { _ in }
    }

    override func tearDownWithError() throws {
        let done = expectation(description: "shutdown")
        host.shutdown { done.fulfill() }
        wait(for: [done], timeout: TestTimeouts.short)
        host = nil
        try FileManager.default.removeItem(at: directory)
    }

    func package(
        _ id: String, code: String, version: String = "1.0.0", permissions: [String] = [],
        actions: [String: Any] = [:], origins: [String] = []
    ) throws -> URL {
        let root = directory.appendingPathComponent("\(UUID().uuidString).skapp")
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("ui"), withIntermediateDirectories: true)
        let files = ["runtime.js": code, "ui/index.html": "<!doctype html><html><body>fixture</body></html>"]
        var digests: [String: String] = [:]
        for (path, value) in files {
            let data = Data(value.utf8)
            try data.write(to: root.appendingPathComponent(path))
            digests[path] = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        let manifest: [String: Any] = [
            "schemaVersion": 1, "minimumHostVersion": 1, "stateVersion": 1, "id": id, "name": id,
            "version": version, "permissions": permissions, "networkOrigins": origins, "actions": actions,
            "files": digests,
        ]
        try jsonData(manifest).write(to: root.appendingPathComponent("manifest.json"))
        return root
    }

    @discardableResult
    func install(_ root: URL, permissions: [String] = [], succeeds: Bool = true) -> [String: Any] {
        let done = expectation(description: "install")
        var response: [String: Any] = [:]
        func complete(_ result: Result<[String: Any], Error>) {
            switch result {
            case .success(let value):
                XCTAssertTrue(succeeds)
                response = value
            case .failure(let error): XCTAssertFalse(succeeds, "\(error)")
            }
            done.fulfill()
        }
        host.installPreparedCatalog(
            root, lease: managerLease, expectedPermissions: permissions, completion: complete)
        wait(for: [done], timeout: TestTimeouts.standard)
        return response
    }

    let counter = """
        globalThis.SkynetApp = {
          initialState(){return {count:0}},
          reduce(state, command){
            if(command.type === 'hang') { while(true){} }
            if(command.type === 'crash') throw Error('fixture error');
            return {state:{count:state.count+1}, result:state.count+1};
          }
        };
        """

    func testCatalogInstallUpdateAndReinstallOnMinimumGatewayLimit() throws {
        func call(_ command: (@escaping HostCore.Reply) -> Void) throws -> [String: Any] {
            let done = expectation(description: "host reply")
            var response: Result<[String: Any], Error>?
            command {
                response = $0
                done.fulfill()
            }
            wait(for: [done], timeout: TestTimeouts.standard)
            return try XCTUnwrap(response).get()
        }
        _ = try call { host.workspace("logout", completion: $0) }
        let url = try XCTUnwrap(ProcessInfo.processInfo.environment["SKYNET_TEST_GATEWAY"])
        _ = try call {
            host.workspace(
                "login",
                input: ["url": url, "username": "catalog-fixture", "password": "native-fixture-password"],
                completion: $0)
        }
        managerLease = host.attach(appId: "app-center") { _ in }
        func request(_ kind: String, _ input: [String: Any] = [:]) throws -> [String: Any] {
            try call { host.request(lease: managerLease, kind: kind, input: input, completion: $0) }
        }
        func package(_ id: String) throws -> [String: Any] {
            let catalog = try XCTUnwrap(try request("app-center.list")["catalog"] as? [[String: Any]])
            return try XCTUnwrap(catalog.first { $0["app_id"] as? String == id }?["client"] as? [String: Any])
        }
        func install(_ id: String, _ value: [String: Any], _ base: String = "", origins: [String]? = nil)
            throws -> [String: Any]
        {
            try request(
                "apps.install",
                [
                    "appId": id, "digest": try XCTUnwrap(value["digest"] as? String),
                    "baseDigest": base, "permissions": try XCTUnwrap(value["permissions"] as? [String]),
                    "networkOrigins": origins ?? (value["network_origins"] as? [String] ?? []),
                ])
        }
        func nextCount() throws -> Int {
            _ = try request("apps.open", ["appId": "calendar"])
            let lease = host.attach(appId: "calendar") { _ in }
            defer { host.detach(lease) }
            return try XCTUnwrap(
                try call {
                    host.request(lease: lease, kind: "command", input: ["name": "increment"], completion: $0)
                }["result"] as? Int)
        }
        let first = try package("calendar")
        XCTAssertEqual(try install("calendar", first)["source"] as? String, "catalog")
        XCTAssertEqual(try nextCount(), 1)
        _ = try request(
            "app-center.review", ["app_id": "calendar", "request_id": "calendar-next", "approve": true])
        let second = try package("calendar")
        let base = try XCTUnwrap(first["digest"] as? String)
        XCTAssertThrowsError(try install("calendar", second)) {
            XCTAssertEqual(($0 as? HostError)?.code, "stale")
        }
        XCTAssertThrowsError(
            try install("calendar", second, base, origins: first["network_origins"] as? [String]))
        XCTAssertEqual(try nextCount(), 2)
        XCTAssertEqual(try install("calendar", second, base)["version"] as? String, "1.0.1")
        XCTAssertEqual(try nextCount(), 3)
        XCTAssertThrowsError(try install("broken", package("broken")))
        _ = try request("apps.remove", ["appId": "calendar"])
        XCTAssertThrowsError(try install("calendar", second, base))
        _ = try install("calendar", second)
        XCTAssertEqual(try nextCount(), 4)
    }

    func testPackageLibraryLoadsOnlyCommittedReferenceAndKeepsSourceBoundState() throws {
        let root = directory.appendingPathComponent("package-probe")
        let builtins = directory.appendingPathComponent("builtins")
        let catalog = try AppCatalog(root: root, builtins: builtins)
        try catalog.loadInstalled([:])
        let id = "test-reference"
        func prepare(_ library: AppCatalog, _ version: String, _ origins: [String]) throws -> (
            InstalledApp, URL
        ) {
            let input = try package(
                id, code: counter, version: version, permissions: ["network"], origins: origins)
            let (manifest, stage) = try library.stage(input)
            let record = InstalledApp(
                digest: try XCTUnwrap(manifest.digest), permissions: manifest.permissions,
                networkOrigins: origins, source: .catalog, distributor: "https://a.example.test")
            return (record, try library.prepare(manifest, staging: stage, record: record).root)
        }
        let old = try prepare(catalog, "1.0.0", ["wss://old.example.test"])
        let uncommitted = try prepare(catalog, "1.0.1", ["wss://new.example.test"])
        let restarted = try AppCatalog(root: root, builtins: builtins)
        try restarted.loadInstalled([id: old.0])
        XCTAssertEqual(restarted.entries[id]?.installation, old.0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: uncommitted.1.path))
        let committed = try prepare(restarted, "1.0.1", ["wss://new.example.test"])
        let recovered = try AppCatalog(root: root, builtins: builtins)
        try recovered.loadInstalled([id: committed.0])
        XCTAssertEqual(recovered.entries[id]?.installation, committed.0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.1.path))
        XCTAssertEqual(old.0.stateKey(id), committed.0.stateKey(id))
        let other = InstalledApp(
            digest: committed.0.digest, permissions: [], networkOrigins: [], source: .catalog,
            distributor: "https://b.example.test")
        XCTAssertNotEqual(other.stateKey(id), committed.0.stateKey(id))
        // A damaged package drops its record, so it neither pins a distributor nor lingers unremovable.
        try FileManager.default.removeItem(at: committed.1.appendingPathComponent("runtime.js"))
        let damaged = try AppCatalog(root: root, builtins: builtins)
        XCTAssertEqual(try damaged.loadInstalled([id: committed.0]), [:])
        XCTAssertNil(damaged.entries[id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: committed.1.path))
    }

    func testGatewayAddressHasOneSpelling() throws {
        XCTAssertEqual(try ServerOrigin.parse("127.0.0.1:18787"), "http://127.0.0.1:18787")
        XCTAssertEqual(try ServerOrigin.parse("localhost:80/"), "http://localhost")
        XCTAssertEqual(try ServerOrigin.parse("127.0.0.1:443"), "http://127.0.0.1:443")
        XCTAssertEqual(try ServerOrigin.parse("[::1]:18787"), "http://[::1]:18787")
        XCTAssertEqual(try ServerOrigin.parse("https://127.0.0.1:18787"), "https://127.0.0.1:18787")
        XCTAssertEqual(try ServerOrigin.parse("Example.TEST:443/"), "https://example.test")
        XCTAssertEqual(try ServerOrigin.parse("example.test:8443"), "https://example.test:8443")
        XCTAssertEqual(try ServerOrigin.parse("example.test:80"), "https://example.test:80")
        XCTAssertEqual(
            try ServerOrigin.authURL("127.0.0.1:18787", action: "login").absoluteString,
            "http://127.0.0.1:18787/auth/login")
        XCTAssertEqual(
            try ServerOrigin.socketURL("127.0.0.1:18787").absoluteString,
            "ws://127.0.0.1:18787/agent")
        XCTAssertEqual(
            try ServerOrigin.socketURL("example.test").absoluteString,
            "wss://example.test/agent")
        for invalid in [
            "http://example.test",
            "ws://127.0.0.1:18787/agent",
            "wss://example.test/agent",
            "127.0.0.1:18787/agent",
            "https://example.test/agent",
            "127.0.0.1:",
            "127.0.0.1:0",
            "https://user@example.test",
            "https://example.test?a=1",
            "https://example.test#x",
        ] {
            XCTAssertThrowsError(try ServerOrigin.parse(invalid), "Expected \(invalid) to fail")
        }
    }

    /// The fixture stalls file chunks of the second calendar version for catalog-slow.
    func testCatalogTransactionsNeverCommitAfterFailureOrAcrossDistributors() throws {
        let stopped = expectation(description: "默认宿主已关闭")
        host.shutdown { stopped.fulfill() }
        wait(for: [stopped], timeout: TestTimeouts.short)
        host = try HostCore(
            dataRoot: directory.appendingPathComponent("transactions"), builtins: builtins,
            launcher: launcher, executable: runtime,
            installTimeouts: .init(idle: .milliseconds(400), total: .seconds(60)),
            credentials: InMemoryCredentialStore())
        let primary = try XCTUnwrap(ProcessInfo.processInfo.environment["SKYNET_TEST_GATEWAY"])
        // A second loopback fixture gateway port represents a distinct distributor.
        let other = try XCTUnwrap(ProcessInfo.processInfo.environment["SKYNET_TEST_GATEWAY_ALT"])

        func call(_ command: (@escaping HostCore.Reply) -> Void) -> Result<[String: Any], Error> {
            let done = expectation(description: "宿主回复")
            var response: Result<[String: Any], Error>?
            command {
                response = $0
                done.fulfill()
            }
            wait(for: [done], timeout: TestTimeouts.standard)
            return response ?? .failure(failure("test", "宿主没有回复"))
        }
        func code(_ result: Result<[String: Any], Error>) -> String? {
            guard case .failure(let error) = result else { return nil }
            return (error as? HostError)?.code
        }
        func login(_ url: String) throws {
            _ = try call {
                self.host.workspace(
                    "login",
                    input: ["url": url, "username": "catalog-slow", "password": "native-fixture-password"],
                    completion: $0)
            }.get()
            managerLease = host.attach(appId: "app-center") { _ in }
        }
        func logout() throws {
            _ = try call { self.host.workspace("logout", completion: $0) }.get()
        }
        func request(_ kind: String, _ input: [String: Any] = [:]) -> Result<[String: Any], Error> {
            call { self.host.request(lease: self.managerLease, kind: kind, input: input, completion: $0) }
        }
        func client() throws -> [String: Any] {
            let catalog = try XCTUnwrap(try request("app-center.list").get()["catalog"] as? [[String: Any]])
            let entry = catalog.first { $0["app_id"] as? String == "calendar" }
            return try XCTUnwrap(entry?["client"] as? [String: Any])
        }
        func install(_ value: [String: Any], base: String) throws -> [String: Any] {
            [
                "appId": "calendar", "digest": try XCTUnwrap(value["digest"] as? String), "baseDigest": base,
                "permissions": try XCTUnwrap(value["permissions"] as? [String]),
                "networkOrigins": try XCTUnwrap(value["network_origins"] as? [String]),
            ]
        }
        func installed() throws -> [String: Any]? {
            let apps = try XCTUnwrap(try request("snapshot").get()["apps"] as? [[String: Any]])
            return apps.first { $0["id"] as? String == "calendar" }
        }
        func increment() throws -> Int {
            _ = try request("apps.open", ["appId": "calendar"]).get()
            let lease = host.attach(appId: "calendar") { _ in }
            defer { host.detach(lease) }
            let reply = try call {
                self.host.request(lease: lease, kind: "command", input: ["name": "increment"], completion: $0)
            }.get()
            return try XCTUnwrap(reply["result"] as? Int)
        }
        func downloads() throws -> [String] {
            try FileManager.default.contentsOfDirectory(
                atPath: directory.appendingPathComponent("transactions/apps").path
            ).filter { $0.hasPrefix(".download-") }
        }

        try login(primary)
        let first = try client()
        let base = try XCTUnwrap(first["digest"] as? String)
        _ = try request("apps.install", install(first, base: "")).get()
        XCTAssertEqual(try increment(), 1)
        _ = try request(
            "app-center.review", ["app_id": "calendar", "request_id": "calendar-next", "approve": true]
        ).get()
        let second = try client()

        // No chunk arrives within the idle timeout: the update fails and late chunks never commit it.
        XCTAssertEqual(code(request("apps.install", try install(second, base: base))), "timeout")
        // 负向观测窗口：等待超过 800ms 迟到分块到达，验证已失败更新绝不会补提交。
        Thread.sleep(forTimeInterval: 1)
        XCTAssertEqual(try installed()?["digest"] as? String, base)
        XCTAssertEqual(try downloads(), [])

        // Operations on one app share a lock; logging out ends the download without replacing the package.
        let interrupted = expectation(description: "下载中途退出登录")
        var outcome: Result<[String: Any], Error>?
        host.request(lease: managerLease, kind: "apps.install", input: try install(second, base: base)) {
            outcome = $0
            interrupted.fulfill()
        }
        XCTAssertEqual(code(request("apps.remove", ["appId": "calendar"])), "busy")
        XCTAssertEqual(code(request("apps.install", try install(second, base: base))), "busy")
        try logout()
        wait(for: [interrupted], timeout: TestTimeouts.short)
        let interruptedOutcome = try XCTUnwrap(outcome)
        XCTAssertNotNil(code(interruptedOutcome), "Expected HostError, got \(interruptedOutcome)")
        // 负向观测窗口：等待迟到分块到达，验证退出登录中断的下载绝不替换旧包。
        Thread.sleep(forTimeInterval: 1)
        try login(primary)
        XCTAssertEqual(try installed()?["digest"] as? String, base)
        XCTAssertEqual(try increment(), 2)
        XCTAssertEqual(try downloads(), [])

        // Another gateway address is another distributor: it can neither replace nor update the install.
        XCTAssertNotEqual(try ServerOrigin.parse(primary), try ServerOrigin.parse(other))
        try logout()
        try login(other)
        XCTAssertEqual(code(request("apps.install", try install(client(), base: base))), "source")
        XCTAssertEqual(try installed()?["distributor"] as? String, primary)
        XCTAssertEqual(try increment(), 1)
        _ = try request("apps.remove", ["appId": "calendar"]).get()
        XCTAssertNil(try installed())
        _ = try request("apps.install", install(client(), base: "")).get()
        XCTAssertEqual(try installed()?["distributor"] as? String, other)
        // Same account, new distributor: the earlier distributor's state is not inherited.
        XCTAssertEqual(try increment(), 1)
    }

    func testLiveEchoCatalogLifecycle() throws {
        let env = ProcessInfo.processInfo.environment
        guard let credential = env["SKYNET_LIVE_ECHO_CREDENTIAL"],
            let checkpoint = env["SKYNET_LIVE_ECHO_CHECKPOINT"]
        else { throw XCTSkip("真实 Gateway 验收需要显式启动") }
        let gateway = try XCTUnwrap(env["SKYNET_LIVE_ECHO_GATEWAY"])
        let username = try XCTUnwrap(env["SKYNET_LIVE_ECHO_USERNAME"])
        let password = try String(contentsOfFile: credential, encoding: .utf8).trimmingCharacters(
            in: .newlines)
        let firstImage = try XCTUnwrap(env["SKYNET_LIVE_ECHO_FIRST_IMAGE"])
        let secondImage = try XCTUnwrap(env["SKYNET_LIVE_ECHO_SECOND_IMAGE"])

        func call(_ action: (@escaping HostCore.Reply) -> Void) throws -> [String: Any] {
            let done = expectation(description: "宿主请求完成")
            var result: Result<[String: Any], Error>?
            action {
                result = $0
                done.fulfill()
            }
            wait(for: [done], timeout: TestTimeouts.standard)
            return try XCTUnwrap(result).get()
        }
        _ = try call { host.workspace("logout", completion: $0) }
        _ = try call {
            host.workspace(
                "login", input: ["url": gateway, "username": username, "password": password], completion: $0)
        }
        managerLease = host.attach(appId: "app-center") { _ in }
        func request(_ kind: String, _ input: [String: Any] = [:]) throws -> [String: Any] {
            try call { host.request(lease: managerLease, kind: kind, input: input, completion: $0) }
        }
        func approve(_ image: String, version: String) throws -> [String: Any] {
            let deadline = Date().addingTimeInterval(TestTimeouts.extended)
            repeat {
                let list = try request("app-center.list")
                XCTAssertEqual(list["administrator"] as? Bool, true)
                let service = (list["services"] as? [[String: Any]])?.first {
                    $0["app_id"] as? String == "echo"
                }
                let pending = service?["pending"] as? [String: Any]
                if let pending, pending["image"] as? String == image {
                    let client = try XCTUnwrap(pending["client"] as? [String: Any])
                    XCTAssertEqual(client["version"] as? String, version)
                    _ = try request(
                        "app-center.review",
                        [
                            "app_id": "echo",
                            "request_id": try XCTUnwrap(pending["request_id"] as? String), "approve": true,
                        ])
                    print("已审批 Echo \(version)，构建 \(client["build"] as? String ?? "")")
                    return client
                }
                // 轮询待审发布申请间隔，总等待上限由 TestTimeouts.extended 约束。
                Thread.sleep(forTimeInterval: 0.3)
            } while Date() < deadline
            throw failure("fixture", "未找到预期的 Echo 待审镜像")
        }
        func install(_ client: [String: Any], base: String = "", origins: [String]? = nil) throws -> [String:
            Any]
        {
            try request(
                "apps.install",
                [
                    "appId": "echo", "digest": try XCTUnwrap(client["digest"] as? String),
                    "baseDigest": base, "permissions": try XCTUnwrap(client["permissions"] as? [String]),
                    "networkOrigins": origins ?? (client["network_origins"] as? [String] ?? []),
                ])
        }
        func changeCount() throws -> Int {
            _ = try request("apps.open", ["appId": "echo"])
            let lease = host.attach(appId: "echo") { _ in }
            defer { host.detach(lease) }
            _ = try call {
                host.request(lease: lease, kind: "command", input: ["name": "increment"], completion: $0)
            }
            let reply = try call { host.request(lease: lease, kind: "snapshot", input: [:], completion: $0) }
            return try XCTUnwrap(dictionary(reply["state"])["count"] as? Int)
        }

        let first = try approve(firstImage, version: "1.0.0")
        XCTAssertEqual(try install(first)["version"] as? String, "1.0.0")
        XCTAssertEqual(try changeCount(), 1)
        try Data("v1-verified\n".utf8).write(to: URL(fileURLWithPath: checkpoint), options: .atomic)
        let second = try approve(secondImage, version: "1.0.1")
        let base = try XCTUnwrap(first["digest"] as? String)
        XCTAssertThrowsError(try install(second)) { XCTAssertEqual(($0 as? HostError)?.code, "stale") }
        XCTAssertThrowsError(try install(second, base: base, origins: first["network_origins"] as? [String]))
        XCTAssertEqual(try changeCount(), 2)
        XCTAssertEqual(try install(second, base: base)["version"] as? String, "1.0.1")
        XCTAssertEqual(try changeCount(), 3)
        _ = try request("apps.remove", ["appId": "echo"])
        let apps = try XCTUnwrap(try request("snapshot")["apps"] as? [[String: Any]])
        XCTAssertFalse(apps.contains { $0["id"] as? String == "echo" })
        _ = try install(second)
        XCTAssertEqual(try changeCount(), 4)
        _ = try request("apps.remove", ["appId": "echo"])
        print("真实 Gateway：获取、更新授权差异、保留状态、卸载和重装均已验证")
    }

    func testActualHelperSerialMailboxAndViewReload() throws {
        install(try package("test-counter", code: counter))
        let started = expectation(description: "runtime ready")
        var fulfilled = false
        let first = host.attach(appId: "test-counter") { value in
            if value["revision"] as? Int ?? 0 > 0, !fulfilled {
                fulfilled = true
                started.fulfill()
            }
        }
        wait(for: [started], timeout: TestTimeouts.short)
        let completed = expectation(description: "commands committed")
        completed.expectedFulfillmentCount = 32
        var results: [Int] = []
        var workspaceUpdates = 0
        let observation = host.observe { _ in workspaceUpdates += 1 }
        for _ in 0..<32 {
            host.request(lease: first, kind: "command", input: ["name": "increment"]) { result in
                do { results.append(try result.get()["result"] as? Int ?? -1) } catch { XCTFail("\(error)") }
                completed.fulfill()
            }
        }
        wait(for: [completed], timeout: TestTimeouts.standard)
        XCTAssertEqual(results, Array(1...32))
        host.unobserve(observation)
        XCTAssertEqual(
            workspaceUpdates, 1, "Only the initial workspace snapshot is needed for app-local commits")
        host.detach(first)
        let reloaded = expectation(description: "new view has durable state")
        var reloadFulfilled = false
        let second = host.attach(appId: "test-counter") { value in
            if dictionary(value["state"])["count"] as? Int == 32, !reloadFulfilled {
                reloadFulfilled = true
                reloaded.fulfill()
            }
        }
        wait(for: [reloaded], timeout: TestTimeouts.short)
        host.detach(second)
    }

    func testCollapsedAppRetainsItsProcessAndCommittedState() throws {
        install(try package("test-left", code: counter))
        install(try package("test-right", code: counter))
        func apply(_ command: String, _ input: [String: Any]) -> [String: Any] {
            let done = expectation(description: command)
            var snapshot: [String: Any] = [:]
            host.workspace(command, input: input) { result in
                do { snapshot = try result.get() } catch { XCTFail("\(error)") }
                done.fulfill()
            }
            wait(for: [done], timeout: TestTimeouts.short)
            return snapshot
        }
        _ = apply("open", ["appId": "test-left"])
        _ = apply("split", ["appId": "test-left", "edge": "left"])
        _ = apply("open", ["appId": "test-right"])
        let lease = host.attach(appId: "test-left") { _ in }
        let incremented = expectation(description: "left app commits state")
        host.request(lease: lease, kind: "command", input: ["name": "increment"]) { result in
            XCTAssertEqual((try? result.get())?["result"] as? Int, 1)
            incremented.fulfill()
        }
        wait(for: [incremented], timeout: TestTimeouts.short)
        let before = apply("resize", ["ratio": 1.0 / 3])
        let collapsed = apply("collapse", ["edge": "left"])
        XCTAssertEqual(dictionary(collapsed["workspace"])["panes"] as? [String], ["test-right"])
        let beforeApps = before["apps"] as? [[String: Any]] ?? []
        let afterApps = collapsed["apps"] as? [[String: Any]] ?? []
        let beforePid = beforeApps.first { $0["id"] as? String == "test-left" }?["pid"] as? Int
        let afterPid = afterApps.first { $0["id"] as? String == "test-left" }?["pid"] as? Int
        XCTAssertGreaterThan(beforePid ?? 0, 0)
        XCTAssertEqual(afterPid, beforePid)
        host.detach(lease)
        let background = host.attach(appId: "test-left") { _ in }
        let resumed = expectation(description: "collapsed app continues in the same process")
        host.request(lease: background, kind: "command", input: ["name": "increment"]) { result in
            XCTAssertEqual((try? result.get())?["result"] as? Int, 2)
            resumed.fulfill()
        }
        wait(for: [resumed], timeout: TestTimeouts.short)
        host.detach(background)
    }

    func testHungAppDoesNotBlockAnotherAppAndIsTerminated() throws {
        install(try package("test-hang", code: counter))
        install(try package("test-healthy", code: counter))
        let failed = expectation(description: "deadline kills hung helper")
        let healthy = expectation(description: "other app responds while first is hung")
        let first = host.attach(appId: "test-hang") { _ in }
        let second = host.attach(appId: "test-healthy") { _ in }
        host.request(lease: first, kind: "command", input: ["name": "hang"]) { result in
            switch result {
            case .success:
                XCTFail("Hung app should time out")
            case .failure(let error):
                XCTAssertEqual((error as? HostError)?.code, "timeout")
            }
            failed.fulfill()
        }
        host.request(lease: second, kind: "command", input: ["name": "increment"]) { result in
            XCTAssertEqual((try? result.get())?["result"] as? Int, 1)
            healthy.fulfill()
        }
        // 顺序断言：健康应用必须在卡死应用触发超时终止前先完成，不依赖短超时猜测。
        wait(for: [healthy, failed], timeout: TestTimeouts.short, enforceOrder: true)
        host.detach(first)
        host.detach(second)
    }

    func testFailedUpdateRetainsOldVersionAndData() throws {
        install(try package("test-update", code: counter))
        let lease = host.attach(appId: "test-update") { _ in }
        let incremented = expectation(description: "old version committed")
        host.request(lease: lease, kind: "command", input: ["name": "increment"]) { _ in incremented.fulfill()
        }
        wait(for: [incremented], timeout: TestTimeouts.short)
        install(
            try package("test-update", code: "throw Error('broken update')", version: "2.0.0"),
            succeeds: false)
        let checked = expectation(description: "old app remains usable")
        host.request(lease: lease, kind: "command", input: ["name": "increment"]) { result in
            XCTAssertEqual((try? result.get())?["result"] as? Int, 2)
            checked.fulfill()
        }
        wait(for: [checked], timeout: TestTimeouts.short)
        host.detach(lease)
    }

    func testPermissionDenialAndManifestIntegrity() throws {
        let root = try package("test-denied", code: counter, permissions: ["network"])
        install(root, succeeds: false)
        try Data("tampered".utf8).write(to: root.appendingPathComponent("runtime.js"))
        install(root, permissions: ["network"], succeeds: false)
        let valid = try package("test-lease", code: counter)
        install(valid)
        let lease = host.attach(appId: "test-lease") { _ in }
        let denied = expectation(description: "unprivileged view cannot mutate host")
        host.request(lease: lease, kind: "preferences.set", input: ["appearance": "dark"]) { result in
            if case .success = result { XCTFail("Missing permission accepted") }
            denied.fulfill()
        }
        wait(for: [denied], timeout: TestTimeouts.short)
        let deniedGlass = expectation(description: "unprivileged view cannot mutate glassIntensity")
        host.request(lease: lease, kind: "preferences.set", input: ["glassIntensity": 80]) { result in
            if case .success = result { XCTFail("Missing permission accepted for glassIntensity") }
            deniedGlass.fulfill()
        }
        wait(for: [deniedGlass], timeout: TestTimeouts.short)
        host.detach(lease)
        let stale = expectation(description: "expired lease rejected")
        host.request(lease: lease, kind: "command", input: ["name": "increment"]) { result in
            if case .success = result { XCTFail("Expired lease accepted") }
            stale.fulfill()
        }
        wait(for: [stale], timeout: TestTimeouts.short)
    }

    func testMediatedActionChecksBothSchemasAndPermission() throws {
        let input: [String: Any] = [
            "type": "object", "properties": ["amount": ["type": "integer"]],
            "required": ["amount"], "additionalProperties": false,
        ]
        let output: [String: Any] = ["type": "integer"]
        let actions: [String: Any] = [
            "add": ["title": "Add", "input": input, "output": output],
            "bad": ["title": "Bad", "input": input, "output": output],
        ]
        let target = """
            globalThis.SkynetApp = {
              initialState(){ return {count:0} }, reduce(state){return {state}},
              actions:{
                add(state,input){return {state:{count:state.count+input.amount},result:state.count+input.amount}},
                bad(state,input){return {state:{count:999},result:"invalid"}}
              }
            };
            """
        install(try package("test-target", code: target, actions: actions))
        let permissions = ["apps.call:test-target:add", "apps.call:test-target:bad"]
        install(try package("test-caller", code: counter, permissions: permissions), permissions: permissions)
        let lease = host.attach(appId: "test-caller") { _ in }
        let called = expectation(description: "brokered action")
        host.request(
            lease: lease, kind: "action",
            input: ["target": "test-target", "name": "add", "input": ["amount": 3]]
        ) { result in
            XCTAssertEqual((try? result.get())?["result"] as? Int, 3)
            called.fulfill()
        }
        wait(for: [called], timeout: TestTimeouts.short)
        let denied = expectation(description: "invalid inputs and undeclared grants are rejected")
        denied.expectedFulfillmentCount = 2
        host.request(
            lease: lease, kind: "action",
            input: ["target": "test-target", "name": "add", "input": ["amount": "invalid"]]
        ) { result in
            if case .success = result { XCTFail("Invalid action input accepted") }
            denied.fulfill()
        }
        host.request(
            lease: lease, kind: "action",
            input: ["target": "test-target", "name": "undeclared", "input": [:]]
        ) { result in
            if case .success = result { XCTFail("Undeclared action accepted") }
            denied.fulfill()
        }
        wait(for: [denied], timeout: TestTimeouts.short)
        let invalid = expectation(description: "invalid output not committed")
        host.request(
            lease: lease, kind: "action",
            input: ["target": "test-target", "name": "bad", "input": ["amount": 1]]
        ) { result in
            if case .success = result { XCTFail("Bad action result accepted") }
            invalid.fulfill()
        }
        wait(for: [invalid], timeout: TestTimeouts.short)
        let unchanged = expectation(description: "state only changed by valid action")
        var fulfilled = false
        let targetLease = host.attach(appId: "test-target") { snapshot in
            if dictionary(snapshot["state"])["count"] as? Int == 3, !fulfilled {
                fulfilled = true
                unchanged.fulfill()
            }
        }
        wait(for: [unchanged], timeout: TestTimeouts.short)
        host.detach(lease)
        host.detach(targetLease)
    }

    func testActualWebSocketSurvivesViewReload() throws {
        guard let url = ProcessInfo.processInfo.environment["SKYNET_TEST_SOCKET"] else {
            throw failure("fixture", "Run native tests with make client-test")
        }
        let code = """
            globalThis.SkynetApp = {
              initialState(){return {connectionId:"",messages:[],sent:0}},
              reduce(state,command){
                if(command.type==="connect") return {state,effects:[{id:"connect",kind:"socket.open",input:{key:"main",url:"\(url)"}}]};
                if(command.type==="ping") return {state:{...state,sent:state.sent+1},effects:[{id:"ping"+state.sent,kind:"socket.send",input:{key:"main",text:"ping"}}]};
                if(command.type==="$effect" && command.payload.id==="connect")
                  return {state:{...state,connectionId:command.payload.value.connectionId}};
                if(command.type==="$resource" && command.payload.text)
                  return {state:{...state,messages:[...state.messages,command.payload.text]}};
                return {state};
              }
            };
            """
        install(
            try package("test-socket", code: code, permissions: ["network"], origins: [url]),
            permissions: ["network"])
        var nativeConnection = ""
        let connected = expectation(description: "native socket owned by host")
        var connectedOnce = false
        let first = host.attach(appId: "test-socket") { value in
            if let id = dictionary(value["state"])["connectionId"] as? String, !id.isEmpty, !connectedOnce {
                connectedOnce = true
                nativeConnection = id
                connected.fulfill()
            }
        }
        host.request(lease: first, kind: "command", input: ["name": "connect"]) { _ in }
        wait(for: [connected], timeout: TestTimeouts.short)
        host.detach(first)
        let received = expectation(description: "same native and server connection after reload")
        var receivedOnce = false
        let second = host.attach(appId: "test-socket") { value in
            let state = dictionary(value["state"])
            if let messages = state["messages"] as? [String], messages.count == 2, !receivedOnce {
                receivedOnce = true
                XCTAssertEqual(state["connectionId"] as? String, nativeConnection)
                XCTAssertEqual(messages[0], messages[1], "Fixture identifies the physical server connection")
                received.fulfill()
            }
        }
        host.request(lease: second, kind: "command", input: ["name": "ping"]) { _ in }
        host.request(lease: second, kind: "command", input: ["name": "ping"]) { _ in }
        wait(for: [received], timeout: TestTimeouts.standard)
        host.detach(second)
    }

    func testRepeatedBoundedStateTransitionsDoNotRetainOldFrames() throws {
        let code = """
            globalThis.SkynetApp = {
              initialState(){return {text:"x".repeat(65536), count:0}},
              reduce(state){return {state:{...state,count:state.count+1},result:state.count+1}}
            };
            """
        install(try package("test-frames", code: code))
        let lease = host.attach(appId: "test-frames") { _ in }
        defer { host.detach(lease) }
        for index in 1...512 {
            let done = expectation(description: "bounded transition \(index)")
            var response: Result<[String: Any], Error>?
            host.request(lease: lease, kind: "command", input: ["name": "increment"]) {
                response = $0
                done.fulfill()
            }
            wait(for: [done], timeout: TestTimeouts.short)
            let value = try XCTUnwrap(response).get()
            XCTAssertEqual(value["result"] as? Int, index)
        }
    }

    func testMemoryGrowthIsTerminated() throws {
        let code = """
            globalThis.SkynetApp = {
              initialState(){return {}},
              reduce(state,command){
                const allocations=[];
                while(true){ const data=new Uint8Array(8*1024*1024); data.fill(42); allocations.push(data); }
              }
            };
            """
        install(try package("test-memory", code: code))
        let lease = host.attach(appId: "test-memory") { _ in }
        let failed = expectation(description: "supervisor terminates memory growth")
        host.request(lease: lease, kind: "command", input: ["name": "allocate"]) { result in
            if case .success = result { XCTFail("Unbounded allocation accepted") }
            if case .failure(let error) = result { XCTAssertEqual((error as? HostError)?.code, "memory") }
            failed.fulfill()
        }
        wait(for: [failed], timeout: TestTimeouts.short)
        host.detach(lease)
    }

    func testBinarySocketAndNativeTimerSurviveViewDetach() throws {
        let url = try XCTUnwrap(ProcessInfo.processInfo.environment["SKYNET_TEST_SOCKET"])
        let code = """
            globalThis.SkynetApp = {
              initialState(){return {events:[],connectionId:"",data:"",timer:false}},
              start(state){return {state,effects:[{id:"open",kind:"socket.open",input:{key:"binary",url:"\(url)"}}]}},
              reduce(state,command){
                if(command.type==="$effect"){
                  const event=command.payload;
                  if(event.id==="open") return {state:{...state,connectionId:event.value.connectionId}};
                  if(event.id==="timer") return {state:{...state,timer:true}};
                  return {state:{...state,events:[...state.events,event]}};
                }
                if(command.type==="$resource") return {state:{...state,data:command.payload.data ?? ""}};
                if(command.type==="send") return {state,effects:[
                  {id:"send",kind:"socket.send",input:{key:"binary",connectionId:state.connectionId,data:"AP9/gA=="}},
                  {id:"timer",kind:"timer.wait",input:{key:"clock",milliseconds:200}}
                ]};
                if(command.type==="invalid") return {state,effects:[
                  {id:"mixed",kind:"socket.send",input:{key:"binary",text:"text",data:"AA=="}},
                  {id:"stale",kind:"socket.send",input:{key:"binary",connectionId:"expired",data:"AA=="}},
                  {id:"oversize",kind:"socket.send",input:{key:"binary",data:"A".repeat(349532)}},
                  {id:"delay",kind:"timer.wait",input:{key:"bad",milliseconds:true}}
                ]};
                if(command.type==="closeDuringSend") return {state,effects:[
                  {id:"closed-send",kind:"socket.send",input:{key:"binary",data:"AA=="}},
                  {id:"close",kind:"socket.close",input:{key:"binary"}}
                ]};
                return {state};
              }
            };
            """
        install(
            try package("test-binary", code: code, permissions: ["network"], origins: [url]),
            permissions: ["network"])
        let connected = expectation(description: "startup owns binary socket")
        var once = false
        let lease = host.attach(appId: "test-binary") { snapshot in
            if let id = dictionary(snapshot["state"])["connectionId"] as? String, !id.isEmpty, !once {
                once = true
                connected.fulfill()
            }
        }
        wait(for: [connected], timeout: TestTimeouts.short)
        let sent = expectation(description: "binary and timer effects committed")
        host.request(lease: lease, kind: "command", input: ["name": "send"]) { _ in sent.fulfill() }
        wait(for: [sent], timeout: TestTimeouts.short)
        host.detach(lease)
        let received = expectation(description: "native resources outlive presentation")
        var receivedOnce = false
        let second = host.attach(appId: "test-binary") { snapshot in
            let state = dictionary(snapshot["state"])
            if state["data"] as? String == "AP9/gA==", state["timer"] as? Bool == true, !receivedOnce {
                receivedOnce = true
                received.fulfill()
            }
        }
        wait(for: [received], timeout: TestTimeouts.short)
        let rejected = expectation(description: "malformed resource operations rejected independently")
        var rejectedOnce = false
        let third = host.attach(appId: "test-binary") { snapshot in
            let events = dictionary(snapshot["state"])["events"] as? [[String: Any]] ?? []
            let errors = events.filter { $0["error"] is String }
            if errors.count == 4, !rejectedOnce {
                rejectedOnce = true
                rejected.fulfill()
            }
        }
        host.request(lease: second, kind: "command", input: ["name": "invalid"]) { _ in }
        wait(for: [rejected], timeout: TestTimeouts.short)
        let settled = expectation(description: "closing a socket also settles its pending sends")
        var settledOnce = false
        let closing = host.attach(appId: "test-binary") { snapshot in
            let events = dictionary(snapshot["state"])["events"] as? [[String: Any]] ?? []
            if events.contains(where: { $0["id"] as? String == "closed-send" }), !settledOnce {
                settledOnce = true
                settled.fulfill()
            }
        }
        host.request(lease: second, kind: "command", input: ["name": "closeDuringSend"]) { _ in }
        wait(for: [settled], timeout: TestTimeouts.short)
        host.detach(second)
        host.detach(third)
        host.detach(closing)
    }

    func testRealAgentRuntimeBinaryProtocolAndPresentationReload() throws {
        let native = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let host = try HostCore(
            dataRoot: directory.appendingPathComponent("packaged-agent"),
            builtins: native.deletingLastPathComponent().appendingPathComponent("dist/builtins"),
            launcher: native.appendingPathComponent(".build/c-core/process_launcher"),
            executable: testRuntimeExecutable(native: native),
            credentials: InMemoryCredentialStore())
        defer {
            let shutdown = expectation(description: "packaged Agent host shutdown")
            host.shutdown { shutdown.fulfill() }
            wait(for: [shutdown], timeout: TestTimeouts.short)
        }
        let connected = expectation(description: "packaged Agent host login")
        let url = try XCTUnwrap(ProcessInfo.processInfo.environment["SKYNET_TEST_GATEWAY"])
        host.workspace(
            "login",
            input: [
                "url": url, "username": "native-agent", "password": "native-fixture-password",
            ]
        ) { result in
            if case .failure(let error) = result { XCTFail(String(describing: error)) }
            connected.fulfill()
        }
        wait(for: [connected], timeout: TestTimeouts.short)
        let ready = expectation(description: "Agent receives initial data in actual JavaScriptCore")
        var once = false
        let first = host.attach(appId: "agent") { snapshot in
            if dictionary(snapshot["state"])["version"] as? Int == 1, !once {
                once = true
                ready.fulfill()
            }
        }
        wait(for: [ready], timeout: TestTimeouts.short)
        let online = expectation(description: "Agent logs in over binary socket")
        var onlineOnce = false
        var connectionEpoch = 0
        let observer = host.attach(appId: "agent") { snapshot in
            let connection = dictionary(dictionary(snapshot["state"])["connection"])
            if connection["status"] as? String == "online", !onlineOnce {
                onlineOnce = true
                connectionEpoch = connection["epoch"] as? Int ?? 0
                online.fulfill()
            }
        }
        wait(for: [online], timeout: TestTimeouts.standard)
        let accepted = expectation(description: "chat acknowledged before detaching view")
        var acceptedOnce = false
        let progress = host.attach(appId: "agent") { snapshot in
            let state = dictionary(snapshot["state"])
            if state["selectedId"] as? String == "session", !acceptedOnce {
                acceptedOnce = true
                accepted.fulfill()
            }
        }
        host.request(
            lease: first, kind: "command",
            input: ["name": "project.select", "payload": ["id": "原生验收项目"]]
        ) { _ in }
        host.request(
            lease: first, kind: "command",
            input: [
                "name": "chat.send", "payload": ["target": "", "text": "native integration"],
            ]
        ) { _ in }
        wait(for: [accepted], timeout: TestTimeouts.standard)
        host.detach(first)
        host.detach(observer)
        host.detach(progress)
        let completed = expectation(
            description: "same Agent connection receives final state after presentation reload")
        var completedOnce = false
        let reloaded = host.attach(appId: "agent") { snapshot in
            let state = dictionary(snapshot["state"])
            let session = dictionary(dictionary(dictionary(state["sessions"])["session"])["session"])
            let messages = session["messages"] as? [[String: Any]] ?? []
            let tools = messages.first?["tool_calls"] as? [[String: Any]] ?? []
            if messages.first?["status"] as? Int == 2, tools.first?["output"] as? String == "background✓",
                !completedOnce
            {
                completedOnce = true
                XCTAssertEqual(messages.first?["content"] as? String, "binary✓")
                XCTAssertEqual(dictionary(state["connection"])["epoch"] as? Int, connectionEpoch)
                XCTAssertEqual(dictionary(state["connection"])["gatewayOnline"] as? Bool, true)
                XCTAssertEqual(state["selectedId"] as? String, "session")
                XCTAssertEqual(state["syncing"] as? Bool, false)
                XCTAssertGreaterThanOrEqual(state["sequence"] as? Int ?? 0, 3)
                completed.fulfill()
            }
        }
        wait(for: [completed], timeout: TestTimeouts.standard)
        host.detach(reloaded)
    }

    func testInstalledAppCannotAccessBuiltinToolsOrRegistry() throws {
        install(try package("test-untrusted", code: counter))
        let lease = host.attach(appId: "test-untrusted") { _ in }
        let denied = expectation(description: "native Agent capabilities remain builtin-only")
        let operations = [
            "app-center.list",
            "app-center.set",
            "app-center.review", "app-center.remove",
            "app-center.createApp", "app-center.reviewCreate",
            "app-center.removeTest", "apps.openTest",
        ]
        denied.expectedFulfillmentCount = operations.count
        for kind in operations {
            host.request(
                lease: lease, kind: kind,
                input: ["url": "wss://example.com", "enabled": true, "appId": "notes"]
            ) {
                result in
                switch result {
                case .success: XCTFail("Installed application acquired \(kind)")
                case .failure(let error): XCTAssertEqual((error as? HostError)?.code, "permission")
                }
                denied.fulfill()
            }
        }
        wait(for: [denied], timeout: TestTimeouts.short)
        host.detach(lease)
    }

    func testOpenTestValidatesSubdomainAndOpensExternalBrowserWithoutLeakingTicket() throws {
        var openedURLs: [URL] = []
        host.openExternalURL = { url in
            openedURLs.append(url)
            return true
        }
        func call(_ input: [String: Any]) -> Result<[String: Any], Error> {
            let done = expectation(description: "apps.openTest reply")
            var outcome: Result<[String: Any], Error>?
            host.request(lease: managerLease, kind: "apps.openTest", input: input) {
                outcome = $0
                done.fulfill()
            }
            wait(for: [done], timeout: TestTimeouts.short)
            return outcome ?? .failure(failure("test", "未收到回复"))
        }

        let adminReply = try call(["appId": "notes", "asAdmin": true]).get()
        XCTAssertTrue(adminReply.isEmpty, "票据与测试链接不应回传给子应用")
        let userReply = try call(["appId": "notes", "asAdmin": false]).get()
        XCTAssertTrue(userReply.isEmpty)
        XCTAssertEqual(openedURLs.count, 2)
        XCTAssertTrue(openedURLs[0].absoluteString.contains(".localhost:18788/#test-ticket=fixture-admin"))
        XCTAssertTrue(openedURLs[1].absoluteString.contains(".localhost:18788/#test-ticket=fixture-user"))

        switch call(["appId": "invalid-url", "asAdmin": true]) {
        case .success:
            XCTFail("非法域名的测试链接必须被拒绝")
        case .failure(let error):
            XCTAssertEqual((error as? HostError)?.code, "app")
        }
        XCTAssertEqual(openedURLs.count, 2)

        // 外网单域名连接拒绝打开独立测试版，本机回环与 *.localhost 均放行。
        XCTAssertTrue(ServerOrigin.isLoopbackOrigin("http://127.0.0.1:18787"))
        XCTAssertTrue(ServerOrigin.isLoopbackOrigin("http://localhost:18788"))
        XCTAssertTrue(ServerOrigin.isLoopbackOrigin("http://[::1]:18787"))
        XCTAssertTrue(ServerOrigin.isLoopbackOrigin("http://skynet-18788.localhost:18788"))
        XCTAssertFalse(ServerOrigin.isLoopbackOrigin("https://skynet.example.com"))
        XCTAssertFalse(ServerOrigin.isLoopbackOrigin("https://skynet.example.com:8443"))
        XCTAssertNoThrow(try HostCore.ensureOpenTestOriginAllowed("http://127.0.0.1:18787"))
        XCTAssertNoThrow(try HostCore.ensureOpenTestOriginAllowed("http://skynet-18788.localhost:18788"))
        XCTAssertThrowsError(try HostCore.ensureOpenTestOriginAllowed("https://skynet.example.com")) {
            error in
            XCTAssertEqual((error as? HostError)?.code, "capability")
            XCTAssertTrue(String(describing: error).contains("外网单域名部署"))
        }
    }

    func testLogoutRevokesAppAccessAndRequiresNewGatewayIdentity() throws {
        install(
            try package("test-account", code: counter, permissions: ["user.identity"]),
            permissions: ["user.identity"])
        let first = expectation(description: "first user")
        var received = false
        let oldLease = host.attach(appId: "test-account") { value in
            if !received, dictionary(value["user"])["username"] as? String == "native-agent" {
                received = true
                first.fulfill()
            }
        }
        wait(for: [first], timeout: TestTimeouts.short)
        let logout = expectation(description: "revoked")
        host.workspace("logout") { response in
            XCTAssertTrue((try? response.get()["user"]) is NSNull)
            logout.fulfill()
        }
        wait(for: [logout], timeout: TestTimeouts.short)
        let denied = expectation(description: "login gate")
        denied.expectedFulfillmentCount = 2
        let reject: HostCore.Reply = { response in
            if case .success = response { XCTFail("access remained after logout") }
            denied.fulfill()
        }
        host.workspace("open", input: ["appId": "test-account"], completion: reject)
        host.request(lease: oldLease, kind: "snapshot", input: [:], completion: reject)
        wait(for: [denied], timeout: TestTimeouts.short)
        let login = expectation(description: "second user")
        let url = try XCTUnwrap(ProcessInfo.processInfo.environment["SKYNET_TEST_GATEWAY"])
        host.workspace(
            "login",
            input: ["url": url, "username": "another-user", "password": "native-fixture-password"]
        ) { response in
            XCTAssertEqual(dictionary(try? response.get()["user"])["username"] as? String, "another-user")
            login.fulfill()
        }
        wait(for: [login], timeout: TestTimeouts.short)
    }

    func testLoginSessionOwnsWorkspacePagesAndPrivateAppData() throws {
        let url = try XCTUnwrap(ProcessInfo.processInfo.environment["SKYNET_TEST_GATEWAY"])
        let appId = "test-personal"
        let source = try package(
            appId,
            code: """
                globalThis.SkynetApp = {
                    initialState(){ return {page:"home", draft:""} },
                    reduce(state, command){return {state:command.payload ?? state, result:state}}
                };
                """)
        let manifestURL = source.appendingPathComponent("manifest.json")
        var manifest = try jsonObject(Data(contentsOf: manifestURL))
        manifest["sessionDefaults"] = ["page": "home"]
        try jsonData(manifest).write(to: manifestURL)
        install(source)
        func response(_ operation: (@escaping HostCore.Reply) -> Void) throws -> [String: Any] {
            let done = expectation(description: "host response")
            var answer: Result<[String: Any], Error>?
            operation {
                answer = $0
                done.fulfill()
            }
            wait(for: [done], timeout: TestTimeouts.standard)
            return try XCTUnwrap(answer).get()
        }
        func command(_ name: String, _ input: [String: Any] = [:]) throws -> [String: Any] {
            try response { host.workspace(name, input: input, completion: $0) }
        }
        func previousState(_ input: [String: Any]? = nil) throws -> [String: Any] {
            let lease = host.attach(appId: appId) { _ in }
            defer { host.detach(lease) }
            var message: [String: Any] = ["name": "edit"]
            message["payload"] = input
            return dictionary(
                try response {
                    host.request(lease: lease, kind: "command", input: message, completion: $0)
                }["result"])
        }
        _ = try command("dock", ["appId": appId, "tier": "wide"])
        _ = try command("open", ["appId": appId])
        _ = try previousState(["page": "detail", "draft": "account A"])
        let key = AccountSession.key(gateway: url, identity: "native")
        let stateKey = InstalledApp(
            digest: "", permissions: [], networkOrigins: [], source: .catalog, distributor: url
        ).stateKey(appId)
        let file = directory.appendingPathComponent("data/accounts/\(key)/state/\(stateKey).json")
        let saved = dictionary(try jsonObject(Data(contentsOf: file))["state"])
        XCTAssertEqual(saved as? [String: String], ["draft": "account A"])
        for background in [true, false] {
            let ready = expectation(description: "suspension transition")
            host.setBackgrounded(background) { ready.fulfill() }
            wait(for: [ready], timeout: TestTimeouts.short)
        }
        XCTAssertEqual(try previousState()["page"] as? String, "detail")
        let expired = host.attach(appId: appId) { _ in }
        _ = try command("logout")
        XCTAssertThrowsError(
            try command("login", ["url": url, "username": " ", "password": "native-fixture-password"]))
        let second = try command(
            "login", ["url": url, "username": "another-user", "password": "native-fixture-password"])
        XCTAssertThrowsError(
            try response {
                host.installPreparedCatalog(source, lease: expired, expectedPermissions: [], completion: $0)
            }
        ) { XCTAssertEqual(($0 as? HostError)?.code, "lease") }
        XCTAssertEqual(dictionary(second["workspace"])["mode"] as? String, "desktop")
        XCTAssertEqual(dictionary(second["workspace"])["recent"] as? [String], [])
        XCTAssertEqual(try previousState(["page": "other", "draft": "account B"])["draft"] as? String, "")
        _ = try command("logout")
        let first = try command(
            "login", ["url": url, "username": "native-agent", "password": "native-fixture-password"])
        XCTAssertEqual(
            dictionary(dictionary(dictionary(first["workspace"])["layouts"])["wide"])["dock"] as? [String],
            ["app-center", appId])
        XCTAssertEqual(dictionary(first["workspace"])["panes"] as? [String], [])
        XCTAssertEqual(try previousState() as? [String: String], ["page": "home", "draft": "account A"])
    }

    func testProcessCrashAndRestartPreserveCommittedState() throws {
        install(try package("test-crash", code: counter))
        let ready = expectation(description: "committed before crash")
        var processId: Int32 = 0
        var readyOnce = false
        let lease = host.attach(appId: "test-crash") { snapshot in
            if dictionary(snapshot["state"])["count"] as? Int == 1, !readyOnce {
                readyOnce = true
                let apps = snapshot["apps"] as? [[String: Any]] ?? []
                processId = Int32(apps.first { $0["id"] as? String == "test-crash" }?["pid"] as? Int ?? 0)
                ready.fulfill()
            }
        }
        host.request(lease: lease, kind: "command", input: ["name": "increment"]) { _ in }
        wait(for: [ready], timeout: TestTimeouts.short)
        XCTAssertGreaterThan(processId, 0)
        XCTAssertEqual(Darwin.kill(processId, SIGKILL), 0)
        let stopped = expectation(description: "native supervisor reports crash")
        var stoppedOnce = false
        let crashedView = host.attach(appId: "test-crash") { snapshot in
            if snapshot["error"] is String, !stoppedOnce {
                stoppedOnce = true
                stopped.fulfill()
            }
        }
        wait(for: [stopped], timeout: TestTimeouts.short)
        let restarted = expectation(description: "restart")
        host.workspace("close", input: ["appId": "test-crash"])
        host.workspace("open", input: ["appId": "test-crash"]) { result in
            if case .failure(let error) = result { XCTFail("\(error)") }
            restarted.fulfill()
        }
        wait(for: [restarted], timeout: TestTimeouts.short)
        let recovered = expectation(description: "committed state survives process crash")
        host.request(lease: lease, kind: "command", input: ["name": "increment"]) { result in
            XCTAssertEqual((try? result.get())?["result"] as? Int, 2)
            recovered.fulfill()
        }
        wait(for: [recovered], timeout: TestTimeouts.short)
        host.detach(lease)
        host.detach(crashedView)
    }

    func testSuccessfulUpdateRestartsRuntimeWithoutLosingState() throws {
        install(try package("test-upgrade", code: counter))
        let lease = host.attach(appId: "test-upgrade") { _ in }
        let initial = expectation(description: "old app state")
        host.request(lease: lease, kind: "command", input: ["name": "increment"]) { _ in initial.fulfill() }
        wait(for: [initial], timeout: TestTimeouts.short)
        let upgraded = counter.replacingOccurrences(of: "state.count+1", with: "state.count+10")
        install(try package("test-upgrade", code: upgraded, version: "2.0.0"))
        let checked = expectation(description: "updated app uses saved state")
        host.request(lease: lease, kind: "command", input: ["name": "increment"]) { result in
            XCTAssertEqual((try? result.get())?["result"] as? Int, 11)
            checked.fulfill()
        }
        wait(for: [checked], timeout: TestTimeouts.short)
        host.detach(lease)
    }

    func testFailedStorageDoesNotPublishUncommittedState() throws {
        install(try package("test-storage", code: counter))
        let ready = expectation(description: "initial state persisted")
        var fulfilled = false
        let lease = host.attach(appId: "test-storage") { snapshot in
            // Both load and start commit state. Inject the write failure after startup finishes.
            if dictionary(snapshot["state"])["count"] as? Int == 0, (snapshot["revision"] as? Int ?? 0) >= 2,
                !fulfilled
            {
                fulfilled = true
                ready.fulfill()
            }
        }
        wait(for: [ready], timeout: TestTimeouts.short)
        let gateway = try XCTUnwrap(ProcessInfo.processInfo.environment["SKYNET_TEST_GATEWAY"])
        let account = AccountSession.key(gateway: gateway, identity: "native")
        let key = InstalledApp(
            digest: "", permissions: [], networkOrigins: [], source: .catalog, distributor: gateway
        ).stateKey("test-storage")
        let file = directory.appendingPathComponent("data/accounts/\(account)/state/\(key).json")
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        let rejected = expectation(description: "failed state write rejects command")
        host.request(lease: lease, kind: "command", input: ["name": "increment"]) { result in
            if case .success = result { XCTFail("Uncommitted state reported as successful") }
            rejected.fulfill()
        }
        wait(for: [rejected], timeout: TestTimeouts.short)
        let unchanged = expectation(description: "snapshot remains committed state")
        host.request(lease: lease, kind: "snapshot", input: [:]) { result in
            XCTAssertEqual(dictionary((try? result.get())?["state"])["count"] as? Int, 0)
            unchanged.fulfill()
        }
        wait(for: [unchanged], timeout: TestTimeouts.short)
        host.detach(lease)
    }

    func testCancelledTaskIgnoresLateCompletion() throws {
        let schema: [String: Any] = ["type": "object", "properties": [:], "additionalProperties": false]
        let slow = """
            globalThis.SkynetApp = {
              initialState(){return {}}, reduce(state){return {state}},
              actions:{run(state){const end=Date.now()+500; while(Date.now()<end){}; return {state,result:42}}}
            };
            """
        let caller = """
            globalThis.SkynetApp = {
              initialState(){return {events:[]}},
              reduce(state,command){
                if(command.type==="start") return {state,effects:[{id:"work",kind:"apps.call",input:{target:"test-slow",name:"run",input:{}}}]};
                if(command.type==="$effect") return {state:{events:[...state.events,command.payload]}};
                return {state};
              }
            };
            """
        install(
            try package(
                "test-slow", code: slow,
                actions: ["run": ["title": "Run", "input": schema, "output": ["type": "integer"]]]))
        let permissions = ["apps.call:test-slow:run"]
        install(try package("test-tasks", code: caller, permissions: permissions), permissions: permissions)
        let lease = host.attach(appId: "test-tasks") { _ in }
        let started = expectation(description: "task started")
        host.request(lease: lease, kind: "command", input: ["name": "start"]) { _ in started.fulfill() }
        wait(for: [started], timeout: TestTimeouts.short)
        let cancelled = expectation(description: "task cancelled")
        host.request(lease: lease, kind: "task.cancel", input: ["taskId": "work"]) { result in
            if case .failure(let error) = result { XCTFail("\(error)") }
            cancelled.fulfill()
        }
        wait(for: [cancelled], timeout: TestTimeouts.short)
        let drained = expectation(description: "target finished its prior action")
        let target = host.attach(appId: "test-slow") { _ in }
        host.request(lease: target, kind: "command", input: ["name": "barrier"]) { _ in drained.fulfill() }
        wait(for: [drained], timeout: TestTimeouts.short)
        let checked = expectation(description: "late success cannot overwrite cancellation")
        host.request(lease: lease, kind: "snapshot", input: [:]) { result in
            let events = dictionary((try? result.get())?["state"])["events"] as? [[String: Any]] ?? []
            XCTAssertEqual(events.count, 1)
            XCTAssertEqual(events.first?["error"] as? String, "cancelled")
            checked.fulfill()
        }
        wait(for: [checked], timeout: TestTimeouts.short)
        host.detach(lease)
        host.detach(target)
    }

    func testFailedRemovalRestoresPackageAndRuntime() throws {
        install(try package("test-remove", code: counter))
        let file = directory.appendingPathComponent("data/host.json")
        let backup = directory.appendingPathComponent("data/host.backup")
        try FileManager.default.moveItem(at: file, to: backup)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        defer {
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.moveItem(at: backup, to: file)
        }
        let denied = expectation(description: "metadata failure retains the active app")
        host.request(lease: managerLease, kind: "apps.remove", input: ["appId": "test-remove"]) { result in
            if case .success = result { XCTFail("Removal committed without a writable host.json") }
            denied.fulfill()
        }
        wait(for: [denied], timeout: TestTimeouts.short)
        let lease = host.attach(appId: "test-remove") { _ in }
        let usable = expectation(description: "rolled-back application remains usable")
        host.request(lease: lease, kind: "command", input: ["name": "increment"]) { result in
            XCTAssertEqual((try? result.get())?["result"] as? Int, 1)
            usable.fulfill()
        }
        wait(for: [usable], timeout: TestTimeouts.short)
        host.detach(lease)
    }

    func testSharedHostCommitVector() throws {
        struct State: Decodable, Equatable {
            let count: Int
            let events: [String]
        }
        struct Vector: Decodable {
            struct Input: Decodable {
                let id: String
                let milliseconds: Int
            }
            let command: String
            let input: Input
            let initial: State
            let committed: State
            let pendingAfterCommit: [String]
            let restored: State
        }
        let root = (0..<5).reduce(URL(fileURLWithPath: #filePath)) { path, _ in
            path.deletingLastPathComponent()
        }.appendingPathComponent("tooling/host-behavior")
        let vector = try JSONDecoder().decode(
            Vector.self, from: Data(contentsOf: root.appendingPathComponent("commit.json")))
        let source = try String(contentsOf: root.appendingPathComponent("runtime.js"), encoding: .utf8)
        let id = "test-commit-vector"
        install(try package(id, code: source))
        func state(_ snapshot: [String: Any]) -> State? {
            guard let data = try? jsonData(snapshot["state"] ?? NSNull()) else { return nil }
            return try? JSONDecoder().decode(State.self, from: data)
        }
        let ready = expectation(description: "vector initial state committed")
        var available = false
        let lease = host.attach(appId: id) { snapshot in
            if !available, (snapshot["revision"] as? Int ?? 0) >= 2, state(snapshot) == vector.initial {
                available = true
                ready.fulfill()
            }
        }
        wait(for: [ready], timeout: TestTimeouts.short)
        let gateway = try XCTUnwrap(ProcessInfo.processInfo.environment["SKYNET_TEST_GATEWAY"])
        let account = AccountSession.key(gateway: gateway, identity: "native")
        let key = InstalledApp(
            digest: "", permissions: [], networkOrigins: [], source: .catalog, distributor: gateway
        ).stateKey(id)
        let file = directory.appendingPathComponent("data/accounts/\(account)/state/\(key).json")
        let backup = file.appendingPathExtension("saved")
        try FileManager.default.moveItem(at: file, to: backup)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        let input: [String: Any] = [
            "name": vector.command,
            "payload": ["id": vector.input.id, "milliseconds": vector.input.milliseconds],
        ]
        let rejected = expectation(description: "failed commit rejects and keeps original state")
        host.request(lease: lease, kind: "command", input: input) { result in
            if case .success = result { XCTFail("Uncommitted state accepted") }
            self.host.request(lease: lease, kind: "snapshot", input: [:]) { result in
                XCTAssertEqual((try? result.get()).flatMap(state), vector.initial)
                rejected.fulfill()
            }
        }
        wait(for: [rejected], timeout: TestTimeouts.short)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: backup, to: file)
        let committed = expectation(description: "effects persisted with committed state")
        host.request(lease: lease, kind: "command", input: input) { result in
            if case .failure(let error) = result { XCTFail("\(error)") }
            committed.fulfill()
        }
        wait(for: [committed], timeout: TestTimeouts.short)
        let saved = try jsonObject(Data(contentsOf: file))
        XCTAssertEqual(state(saved), vector.committed)
        XCTAssertEqual(saved["pendingTasks"] as? [String], vector.pendingAfterCommit)
        let restored = expectation(description: "old timer is interrupted without replay")
        var delivered = false
        let reloaded = host.attach(appId: id) { snapshot in
            if !delivered, state(snapshot) == vector.restored {
                delivered = true
                restored.fulfill()
            }
        }
        host.workspace("close", input: ["appId": id])
        host.workspace("open", input: ["appId": id])
        wait(for: [restored], timeout: TestTimeouts.short)
        host.detach(lease)
        host.detach(reloaded)
    }

    func testCloseAndOpenReportsInterruptedTaskWithoutReplay() throws {
        let schema: [String: Any] = ["type": "object", "properties": [:], "additionalProperties": false]
        let slow = """
            globalThis.SkynetApp = {
              initialState(){return {count:0}}, reduce(state){return {state,result:state.count}},
              actions:{run(state){const end=Date.now()+500; while(Date.now()<end){}; return {state:{count:state.count+1},result:42}}}
            };
            """
        let caller = """
            globalThis.SkynetApp = {
              initialState(){return {events:[]}},
              reduce(state,command){
                if(command.type==="start") return {state,effects:[{id:"work",kind:"apps.call",input:{target:"test-interrupted-target",name:"run",input:{}}}]};
                if(command.type==="$interrupted") return {state:{events:[...state.events,"interrupted"]}};
                if(command.type==="$effect") return {state:{events:[...state.events,"completed"]}};
                return {state};
              }
            };
            """
        install(
            try package(
                "test-interrupted-target", code: slow,
                actions: ["run": ["title": "Run", "input": schema, "output": ["type": "integer"]]]))
        let permissions = ["apps.call:test-interrupted-target:run"]
        install(
            try package("test-interrupted", code: caller, permissions: permissions), permissions: permissions)
        let lease = host.attach(appId: "test-interrupted") { _ in }
        let started = expectation(description: "durable pending task")
        host.request(lease: lease, kind: "command", input: ["name": "start"]) { _ in started.fulfill() }
        wait(for: [started], timeout: TestTimeouts.short)
        let interrupted = expectation(description: "new runtime receives interruption")
        var fulfilled = false
        let reloaded = host.attach(appId: "test-interrupted") { snapshot in
            if dictionary(snapshot["state"])["events"] as? [String] == ["interrupted"], !fulfilled {
                fulfilled = true
                interrupted.fulfill()
            }
        }
        host.workspace("close", input: ["appId": "test-interrupted"])
        host.workspace("open", input: ["appId": "test-interrupted"])
        wait(for: [interrupted], timeout: TestTimeouts.short)
        let target = host.attach(appId: "test-interrupted-target") { _ in }
        let finished = expectation(description: "only the original action executes")
        host.request(lease: target, kind: "command", input: ["name": "read"]) { result in
            XCTAssertEqual((try? result.get())?["result"] as? Int, 1)
            finished.fulfill()
        }
        wait(for: [finished], timeout: TestTimeouts.short)
        let checked = expectation(description: "old completion cannot affect new generation")
        host.request(lease: lease, kind: "snapshot", input: [:]) { result in
            XCTAssertEqual(dictionary((try? result.get())?["state"])["events"] as? [String], ["interrupted"])
            checked.fulfill()
        }
        wait(for: [checked], timeout: TestTimeouts.short)
        host.detach(lease)
        host.detach(reloaded)
        host.detach(target)
    }

    func testHttpSessionUsesNoProgressTimeoutWithoutTotal300sCap() throws {
        let session = GatewaySession(builtins: builtins, queue: DispatchQueue(label: "test.http.timeout")) {
            _ in
        }
        defer { session.shutdown() }
        XCTAssertEqual(session.httpSession.configuration.timeoutIntervalForRequest, 35)
        XCTAssertGreaterThanOrEqual(session.httpSession.configuration.timeoutIntervalForResource, 86400)

        // 用本地限速 TCP 服务端验证：URLSession.uploadTask 在持续发送数据跨过 timeoutIntervalForRequest 时不会误断，
        // 而在服务端完全停滞无进展时按 timeoutIntervalForRequest 正常超时。
        func startServer(mode: String, expectedBodyBytes: Int) throws -> (port: UInt16, close: () -> Void) {
            let listenFd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            XCTAssertGreaterThanOrEqual(listenFd, 0)
            var yes: Int32 = 1
            setsockopt(listenFd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            var rcvBuf: Int32 = 16384
            setsockopt(listenFd, SOL_SOCKET, SO_RCVBUF, &rcvBuf, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = 0
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            let bound = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(listenFd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            XCTAssertEqual(bound, 0)
            XCTAssertEqual(Darwin.listen(listenFd, 4), 0)
            var boundAddr = sockaddr_in()
            var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &boundAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.getsockname(listenFd, $0, &boundLen)
                }
            }
            let port = UInt16(bigEndian: boundAddr.sin_port)
            let stopped = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInitiated).async {
                let clientFd = Darwin.accept(listenFd, nil, nil)
                guard clientFd >= 0 else { return }
                defer { Darwin.close(clientFd) }
                if mode == "stall" {
                    _ = stopped.wait(timeout: .now() + 10)
                    return
                }
                var headerBuf = Data()
                var tmp = [UInt8](repeating: 0, count: 65536)
                var bodyReceived = 0
                let separator = Data("\r\n\r\n".utf8)
                var headersDone = false
                var bodyStartedAt: CFAbsoluteTime?
                // 按墙钟字节速率（2 MiB/s）限速读取前 6 MiB（约 3.0s，远超 timeoutIntervalForRequest=2s，
                // 且剩余 5 MiB 超过 macOS loopback autosndbufmax 4 MiB，保证整个限速阶段客户端持续写入）；
                // 超过 6 MiB 后立即全速排空尾部并回包，避免受 recv 分片尺寸或内核发送缓冲影响触发尾部等头超时。
                let throttledBytes = 6 * 1024 * 1024
                let targetBytesPerSecond = 2.0 * 1024.0 * 1024.0
                while !headersDone || bodyReceived < expectedBodyBytes {
                    let n = Darwin.recv(clientFd, &tmp, tmp.count, 0)
                    if n <= 0 { break }
                    if !headersDone {
                        headerBuf.append(contentsOf: tmp[0..<n])
                        if let range = headerBuf.range(of: separator) {
                            headersDone = true
                            bodyStartedAt = CFAbsoluteTimeGetCurrent()
                            bodyReceived += headerBuf.count - range.upperBound
                        }
                    } else {
                        bodyReceived += n
                    }
                    if headersDone, let started = bodyStartedAt, bodyReceived < throttledBytes {
                        let expectedElapsed = Double(bodyReceived) / targetBytesPerSecond
                        let ahead = expectedElapsed - (CFAbsoluteTimeGetCurrent() - started)
                        if ahead >= 0.01 {
                            Thread.sleep(forTimeInterval: min(ahead, 0.05))
                        }
                    }
                }
                let json = "{\"received\":\(bodyReceived)}"
                let resp =
                    "HTTP/1.1 201 Created\r\nContent-Type: application/json\r\nContent-Length: \(json.utf8.count)\r\nConnection: close\r\n\r\n\(json)"
                _ = resp.withCString { Darwin.send(clientFd, $0, strlen($0), 0) }
            }
            return (
                port,
                {
                    stopped.signal()
                    Darwin.close(listenFd)
                }
            )
        }

        let shortSession = GatewaySession(
            builtins: builtins, queue: DispatchQueue(label: "test.http.short"),
            httpRequestTimeout: 2, httpResourceTimeout: 86400
        ) { _ in }
        defer { shortSession.shutdown() }

        let payloadBytes = 11 * 1024 * 1024
        let uploadFile = directory.appendingPathComponent("throttled.bin")
        try Data(repeating: 0x5A, count: payloadBytes).write(to: uploadFile)

        let slowServer = try startServer(mode: "slow", expectedBodyBytes: payloadBytes)
        defer { slowServer.close() }
        var slowReq = URLRequest(url: URL(string: "http://127.0.0.1:\(slowServer.port)/upload")!)
        slowReq.httpMethod = "POST"
        slowReq.timeoutInterval = 2
        let slowDone = expectation(description: "slow upload crosses request timeout without aborting")
        let startedAt = Date()
        var slowStatus: Int?
        var slowError: Error?
        shortSession.httpSession.uploadTask(with: slowReq, fromFile: uploadFile) { _, response, error in
            slowStatus = (response as? HTTPURLResponse)?.statusCode
            slowError = error
            slowDone.fulfill()
        }.resume()
        wait(for: [slowDone], timeout: TestTimeouts.standard)
        XCTAssertNil(slowError)
        XCTAssertEqual(slowStatus, 201)
        XCTAssertGreaterThan(Date().timeIntervalSince(startedAt), 2.5)

        let stallServer = try startServer(mode: "stall", expectedBodyBytes: payloadBytes)
        defer { stallServer.close() }
        var stallReq = URLRequest(url: URL(string: "http://127.0.0.1:\(stallServer.port)/stall")!)
        stallReq.httpMethod = "GET"
        stallReq.timeoutInterval = 2
        let stallDone = expectation(description: "stalled request times out at request timeout")
        var stallError: Error?
        shortSession.httpSession.dataTask(with: stallReq) { _, _, error in
            stallError = error
            stallDone.fulfill()
        }.resume()
        wait(for: [stallDone], timeout: TestTimeouts.standard)
        XCTAssertEqual((stallError as? URLError)?.code, .timedOut)
    }

    func testLargeUploadEarly413DrainReturnsJsonWithoutResetOnAppleURLSession() throws {
        // 验证与网关一致的排空策略下，Apple URLSession.uploadTask 上传 20 MiB 临时文件触发提前 413 拒收时
        // 稳定读到 HTTP 413 与 JSON 错误体，而不报 NSURLErrorNetworkConnectionLost。
        let payloadBytes = 20 * 1024 * 1024
        let uploadFile = directory.appendingPathComponent("reject-20m.bin")
        try Data(repeating: 0x41, count: payloadBytes).write(to: uploadFile)

        let listenFd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(listenFd, 0)
        defer { Darwin.close(listenFd) }
        var yes: Int32 = 1
        setsockopt(listenFd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listenFd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(Darwin.listen(listenFd, 2), 0)
        var boundAddr = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(listenFd, $0, &boundLen)
            }
        }
        let port = UInt16(bigEndian: boundAddr.sin_port)

        DispatchQueue.global(qos: .userInitiated).async {
            let clientFd = Darwin.accept(listenFd, nil, nil)
            guard clientFd >= 0 else { return }
            defer { Darwin.close(clientFd) }
            var headerBuf = Data()
            var tmp = [UInt8](repeating: 0, count: 65536)
            let sep = Data("\r\n\r\n".utf8)
            var bufferedBody = 0
            while true {
                let n = Darwin.recv(clientFd, &tmp, tmp.count, 0)
                if n <= 0 { return }
                headerBuf.append(contentsOf: tmp[0..<n])
                if let range = headerBuf.range(of: sep) {
                    bufferedBody = headerBuf.count - range.upperBound
                    break
                }
            }
            let json = "{\"error\":\"上传后将超出个人云端存储上限\"}"
            let resp =
                "HTTP/1.1 413 Payload Too Large\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: \(json.utf8.count)\r\nConnection: close\r\n\r\n\(json)"
            _ = resp.withCString { Darwin.send(clientFd, $0, strlen($0), 0) }
            var left = max(0, payloadBytes - bufferedBody)
            while left > 0 {
                let n = Darwin.recv(clientFd, &tmp, tmp.count, 0)
                if n <= 0 { break }
                left -= n
            }
        }

        let session = GatewaySession(builtins: builtins, queue: DispatchQueue(label: "test.http.413")) { _ in
        }
        defer { session.shutdown() }
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/apps/agent/files/upload")!)
        req.httpMethod = "POST"
        req.setValue("1", forHTTPHeaderField: "X-Skynet-Auth")
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let done = expectation(description: "20 MiB upload early 413 returns JSON cleanly")
        var status = 0
        var bodyData = Data()
        var errOut: Error?
        session.httpSession.uploadTask(with: req, fromFile: uploadFile) { data, response, error in
            status = (response as? HTTPURLResponse)?.statusCode ?? 0
            bodyData = data ?? Data()
            errOut = error
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: TestTimeouts.standard)
        XCTAssertNil(errOut)
        XCTAssertEqual(status, 413)
        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
        XCTAssertEqual(parsed["error"] as? String, "上传后将超出个人云端存储上限")
    }

    func testTaskCancelFailsWithoutDroppingTaskWhenMailboxFull() throws {
        let code = """
            globalThis.SkynetApp = {
              initialState(){return {events:[]}},
              reduce(state,command){
                if(command.type==="start") return {state,effects:[{id:"work",kind:"timer.wait",input:{key:"work",milliseconds:60000}}]};
                if(command.type==="busy"){
                  const until=Date.now()+400;
                  while(Date.now()<until){}
                  return {state};
                }
                if(command.type==="$effect") return {state:{...state,events:[...state.events,command.payload]}};
                return {state};
              }
            };
            """
        install(try package("test-cancel-full", code: code))
        let lease = host.attach(appId: "test-cancel-full") { _ in }
        defer { host.detach(lease) }

        let started = expectation(description: "pending task created")
        host.request(lease: lease, kind: "command", input: ["name": "start"]) { result in
            if case .failure(let error) = result { XCTFail("\(error)") }
            started.fulfill()
        }
        wait(for: [started], timeout: TestTimeouts.short)

        // Occupy runtime with a busy turn, fill mailbox with 64 commands, then attempt task.cancel.
        let busyDone = expectation(description: "busy finished")
        host.request(lease: lease, kind: "command", input: ["name": "busy"]) { _ in busyDone.fulfill() }
        var noopExpectations: [XCTestExpectation] = []
        for idx in 0..<64 {
            let exp = expectation(description: "noop-\(idx)")
            noopExpectations.append(exp)
            host.request(lease: lease, kind: "command", input: ["name": "noop"]) { _ in exp.fulfill() }
        }
        let rejected = expectation(description: "task.cancel rejected when mailbox is full")
        host.request(lease: lease, kind: "task.cancel", input: ["taskId": "work"]) { result in
            switch result {
            case .success:
                XCTFail("Expected task.cancel to fail when mailbox is full")
            case .failure(let error):
                XCTAssertEqual((error as? HostError)?.code, "unavailable")
            }
            rejected.fulfill()
        }
        wait(for: [rejected, busyDone] + noopExpectations, timeout: TestTimeouts.standard)

        // Task must still exist on disk/memory after the rejected cancel, so retrying now succeeds.
        let retried = expectation(description: "task.cancel succeeds once mailbox drains")
        host.request(lease: lease, kind: "task.cancel", input: ["taskId": "work"]) { result in
            if case .failure(let error) = result { XCTFail("Task was dropped prematurely: \(error)") }
            retried.fulfill()
        }
        wait(for: [retried], timeout: TestTimeouts.short)
    }

    func testRemoveOnlyOpenAppTransitionsWorkspaceToDesktopAndPersistsLayout() throws {
        install(try package("test-remove-pane", code: counter))
        let opened = expectation(description: "open installed app")
        host.workspace("open", input: ["appId": "test-remove-pane"]) { result in
            switch result {
            case .failure(let error): XCTFail("\(error)")
            case .success(let snap):
                let ws = dictionary(snap["workspace"])
                XCTAssertEqual(ws["mode"] as? String, "apps")
                XCTAssertEqual(ws["panes"] as? [String], ["test-remove-pane"])
            }
            opened.fulfill()
        }
        wait(for: [opened], timeout: TestTimeouts.short)

        // Removing the sole open app must transition mode back to desktop and persist preferences.json.
        let removed = expectation(description: "remove open app")
        host.request(lease: managerLease, kind: "apps.remove", input: ["appId": "test-remove-pane"]) {
            result in
            if case .failure(let error) = result { XCTFail("\(error)") }
            removed.fulfill()
        }
        wait(for: [removed], timeout: TestTimeouts.short)

        let checked = expectation(description: "workspace returned to desktop")
        var checkedOnce = false
        let obs = host.observe { snap in
            guard !checkedOnce else { return }
            checkedOnce = true
            let ws = dictionary(snap["workspace"])
            XCTAssertEqual(ws["mode"] as? String, "desktop")
            XCTAssertEqual((ws["panes"] as? [Any])?.count, 0)
            let wide = dictionary(dictionary(ws["layouts"])["wide"])
            XCTAssertFalse((wide["desktop"] as? [String] ?? []).contains("test-remove-pane"))
            checked.fulfill()
        }
        wait(for: [checked], timeout: TestTimeouts.short)
        host.unobserve(obs)

        // Verify persisted preferences.json on disk no longer contains the removed app.
        let accountsRoot = directory.appendingPathComponent("data/accounts")
        let accountDirs = try FileManager.default.contentsOfDirectory(
            at: accountsRoot, includingPropertiesForKeys: nil)
        let prefURL = try XCTUnwrap(accountDirs.first).appendingPathComponent("preferences.json")
        let prefs = try JSONDecoder().decode(AccountPreferences.self, from: Data(contentsOf: prefURL))
        XCTAssertFalse(prefs.workspace.layouts.wide.desktop.contains("test-remove-pane"))
        XCTAssertFalse(prefs.workspace.layouts.narrow.desktop.contains("test-remove-pane"))
    }

    func testSocketCloseValidatesConnectionIdAndRejectsNonBooleanAsAdmin() throws {
        let url = try XCTUnwrap(ProcessInfo.processInfo.environment["SKYNET_TEST_SOCKET"])
        let code = """
            globalThis.SkynetApp = {
              initialState(){return {firstId:"",secondId:"",events:[],messages:[]}},
              reduce(state,command){
                if(command.type==="open1") return {state,effects:[{id:"open1",kind:"socket.open",input:{key:"main",url:"\(url)"}}]};
                if(command.type==="close1") return {state,effects:[{id:"close1",kind:"socket.close",input:{key:"main",connectionId:state.firstId}}]};
                if(command.type==="open2") return {state,effects:[{id:"open2",kind:"socket.open",input:{key:"main",url:"\(url)"}}]};
                if(command.type==="staleClose") return {state,effects:[
                  {id:"staleClose",kind:"socket.close",input:{key:"main",connectionId:state.firstId}},
                  {id:"badClose",kind:"socket.close",input:{key:"main",connectionId:123}}
                ]};
                if(command.type==="ping2") return {state,effects:[{id:"ping2",kind:"socket.send",input:{key:"main",connectionId:state.secondId,text:"still-alive"}}]};
                if(command.type==="$effect"){
                  const ev=command.payload;
                  if(ev.id==="open1" && ev.value) return {state:{...state,firstId:ev.value.connectionId}};
                  if(ev.id==="open2" && ev.value) return {state:{...state,secondId:ev.value.connectionId}};
                  return {state:{...state,events:[...state.events,ev]}};
                }
                if(command.type==="$resource" && command.payload.text)
                  return {state:{...state,messages:[...state.messages,command.payload.text]}};
                return {state};
              }
            };
            """
        install(
            try package("test-close-cid", code: code, permissions: ["network"], origins: [url]),
            permissions: ["network"])
        let lease = host.attach(appId: "test-close-cid") { _ in }
        defer { host.detach(lease) }

        func sendCmd(_ name: String) {
            let exp = expectation(description: name)
            host.request(lease: lease, kind: "command", input: ["name": name]) { _ in exp.fulfill() }
            wait(for: [exp], timeout: TestTimeouts.short)
        }
        sendCmd("open1")
        let wait1 = expectation(description: "first open")
        var got1 = false
        let obs1 = host.attach(appId: "test-close-cid") { snap in
            if !(dictionary(snap["state"])["firstId"] as? String ?? "").isEmpty, !got1 {
                got1 = true
                wait1.fulfill()
            }
        }
        wait(for: [wait1], timeout: TestTimeouts.short)
        host.detach(obs1)

        sendCmd("close1")
        sendCmd("open2")
        let wait2 = expectation(description: "second open")
        var got2 = false
        let obs2 = host.attach(appId: "test-close-cid") { snap in
            if !(dictionary(snap["state"])["secondId"] as? String ?? "").isEmpty, !got2 {
                got2 = true
                wait2.fulfill()
            }
        }
        wait(for: [wait2], timeout: TestTimeouts.short)
        host.detach(obs2)

        // Closing with firstId must NOT close secondId; non-string connectionId must return error.
        sendCmd("staleClose")
        sendCmd("ping2")
        let alive = expectation(description: "second socket still receives ping")
        var aliveOnce = false
        let obs3 = host.attach(appId: "test-close-cid") { snap in
            let st = dictionary(snap["state"])
            let events = st["events"] as? [[String: Any]] ?? []
            let hasBadCloseErr = events.contains {
                $0["id"] as? String == "badClose" && ($0["error"] as? String) != nil
            }
            let msgs = st["messages"] as? [String] ?? []
            if hasBadCloseErr, !msgs.isEmpty, !aliveOnce {
                aliveOnce = true
                alive.fulfill()
            }
        }
        wait(for: [alive], timeout: TestTimeouts.standard)
        host.detach(obs3)

        // Reject non-boolean asAdmin on apps.openTest.
        let badAsAdmin = expectation(description: "non-boolean asAdmin rejected")
        host.request(
            lease: managerLease, kind: "apps.openTest",
            input: ["appId": "demo-app", "asAdmin": "false"]
        ) { result in
            switch result {
            case .success: XCTFail("Expected non-boolean asAdmin to be rejected")
            case .failure(let error): XCTAssertEqual((error as? HostError)?.code, "app")
            }
            badAsAdmin.fulfill()
        }
        wait(for: [badAsAdmin], timeout: TestTimeouts.short)
    }
}
