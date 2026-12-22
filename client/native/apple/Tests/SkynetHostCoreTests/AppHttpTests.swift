import CryptoKit
import Foundation
import XCTest

@testable import SkynetHostCore

final class AppHttpTests: XCTestCase {
    private var directory: URL!
    private var host: HostCore!
    private var agentLease: UUID!
    private var noPermLease: UUID!

    private let minimalRuntime = """
        globalThis.SkynetApp = {
          initialState(){return {}},
          reduce(state){return {state, result:null};}
        };
        """

    private func makeBuiltinPackage(id: String, permissions: [String]) throws -> URL {
        let root = directory.appendingPathComponent("builtins/\(id).skapp")
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("ui"), withIntermediateDirectories: true)
        let files = [
            "runtime.js": minimalRuntime,
            "ui/index.html": "<!doctype html><html><body>fixture</body></html>",
        ]
        var digests: [String: String] = [:]
        for (path, content) in files {
            let data = Data(content.utf8)
            try data.write(to: root.appendingPathComponent(path))
            digests[path] = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        let manifest: [String: Any] = [
            "schemaVersion": 1, "minimumHostVersion": 1, "stateVersion": 1,
            "id": id, "name": id, "version": "1.0.0",
            "permissions": permissions, "networkOrigins": [], "actions": [:],
            "files": digests,
        ]
        try jsonData(manifest).write(to: root.appendingPathComponent("manifest.json"))
        return root
    }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("skynet-http-\(UUID().uuidString)")
        let builtins = directory.appendingPathComponent("builtins")
        try FileManager.default.createDirectory(at: builtins, withIntermediateDirectories: true)
        let native = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let runtime = testRuntimeExecutable(native: native)
        let launcher = native.appendingPathComponent(".build/c-core/process_launcher")
        try FileManager.default.copyItem(
            at: native.deletingLastPathComponent().appendingPathComponent("dist/builtins/gateway.js"),
            to: builtins.appendingPathComponent("gateway.js"))
        _ = try makeBuiltinPackage(id: "agent", permissions: ["gateway"])
        _ = try makeBuiltinPackage(id: "plain", permissions: [])
        host = try HostCore(
            dataRoot: directory.appendingPathComponent("data"), builtins: builtins,
            launcher: launcher, executable: runtime, credentials: InMemoryCredentialStore())

        let url = try XCTUnwrap(ProcessInfo.processInfo.environment["SKYNET_TEST_GATEWAY"])
        let online = expectation(description: "宿主已登录")
        host.workspace(
            "login",
            input: ["url": url, "username": "native-http-user", "password": "native-fixture-password"]
        ) { result in
            if case .failure(let error) = result { XCTFail(String(describing: error)) }
            online.fulfill()
        }
        wait(for: [online], timeout: TestTimeouts.short)
        agentLease = host.attach(appId: "agent") { _ in }
        noPermLease = host.attach(appId: "plain") { _ in }
    }

    override func tearDownWithError() throws {
        let done = expectation(description: "shutdown")
        host.shutdown { done.fulfill() }
        wait(for: [done], timeout: TestTimeouts.short)
        host = nil
        try? FileManager.default.removeItem(at: directory)
    }

    private func callBridge(lease: UUID, kind: String, input: [String: Any]) throws -> [String: Any] {
        let done = expectation(description: kind)
        var outcome: Result<[String: Any], Error>?
        host.request(lease: lease, kind: kind, input: input) {
            outcome = $0
            done.fulfill()
        }
        wait(for: [done], timeout: TestTimeouts.standard)
        return try XCTUnwrap(outcome).get()
    }

    func testChunkedUploadCommitDownloadAndAbortCleanup() throws {
        let payload = Data(repeating: 0x5A, count: 600 * 1024)
        let expectedSha = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()

        let begin = try callBridge(
            lease: agentLease, kind: "http.uploadBegin",
            input: [
                "path": "/http-fixture/upload?key=swift-big",
                "totalBytes": payload.count,
                "contentType": "application/octet-stream",
                "headers": ["Authorization": "Bearer forged"],
            ])
        let uploadId = try XCTUnwrap(begin["uploadId"] as? String)
        let chunkBytes = try XCTUnwrap(begin["chunkBytes"] as? Int)
        XCTAssertEqual(chunkBytes, 256 * 1024)

        var seq = 0
        var offset = 0
        while offset < payload.count {
            let end = min(offset + chunkBytes, payload.count)
            let chunk = payload[offset..<end]
            _ = try callBridge(
                lease: agentLease, kind: "http.uploadChunk",
                input: [
                    "uploadId": uploadId,
                    "seq": seq,
                    "dataBase64": chunk.base64EncodedString(),
                ])
            seq += 1
            offset = end
        }
        let committed = try callBridge(
            lease: agentLease, kind: "http.uploadCommit",
            input: ["uploadId": uploadId])
        XCTAssertEqual(committed["status"] as? Int, 201)
        let bodyText = try XCTUnwrap(committed["body"] as? String)
        let parsed = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(bodyText.utf8)) as? [String: Any])
        XCTAssertEqual(parsed["size"] as? Int, payload.count)
        XCTAssertEqual(parsed["sha256"] as? String, expectedSha)

        // 流式下载至指定目标路径并逐字节核对 SHA-256。
        let destination = directory.appendingPathComponent("downloaded.bin")
        host.chooseDownloadDestination = { _, done in done(destination) }
        _ = try callBridge(
            lease: agentLease, kind: "http.download",
            input: ["path": "/http-fixture/download?key=swift-big", "filename": "swift-big.bin"])
        let downloaded = try Data(contentsOf: destination)
        XCTAssertEqual(downloaded, payload)

        // 中止上传清理暂存并阻止后续提交。
        let abortBegin = try callBridge(
            lease: agentLease, kind: "http.uploadBegin",
            input: ["path": "/http-fixture/upload?key=aborted", "totalBytes": 16])
        let abortId = try XCTUnwrap(abortBegin["uploadId"] as? String)
        _ = try callBridge(lease: agentLease, kind: "http.uploadAbort", input: ["uploadId": abortId])
        XCTAssertThrowsError(
            try callBridge(lease: agentLease, kind: "http.uploadCommit", input: ["uploadId": abortId]))
    }

    func testPerAppConcurrencyQueueCapsAtThreeAndRejectsTraversalOrMissingPermission() throws {
        // 并发发起 6 个慢请求，服务端峰值严格不超过 3 且 6 个全部成功。
        var expectations: [XCTestExpectation] = []
        var peaks: [Int] = []
        let lock = NSLock()
        for i in 0..<6 {
            let exp = expectation(description: "slow-\(i)")
            expectations.append(exp)
            host.request(
                lease: agentLease, kind: "http.request",
                input: ["method": "GET", "path": "/http-fixture/slow?ms=80&i=\(i)"]
            ) { result in
                defer { exp.fulfill() }
                switch result {
                case .failure(let error):
                    XCTFail("并发请求失败: \(error)")
                case .success(let value):
                    XCTAssertEqual(value["status"] as? Int, 200)
                    if let text = value["body"] as? String,
                        let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                        let peak = obj["peak"] as? Int
                    {
                        lock.lock()
                        peaks.append(peak)
                        lock.unlock()
                    }
                }
            }
        }
        wait(for: expectations, timeout: TestTimeouts.standard)
        XCTAssertEqual(peaks.count, 6)
        XCTAssertLessThanOrEqual(peaks.max() ?? 99, 3)

        // 路径越界拦截。
        XCTAssertThrowsError(try GatewaySession.validateAppHttpPath(appId: "agent", rawPath: "/../secret"))
        XCTAssertThrowsError(
            try GatewaySession.validateAppHttpPath(appId: "agent", rawPath: "/%2e%2e/secret"))
        XCTAssertThrowsError(try GatewaySession.validateAppHttpPath(appId: "agent", rawPath: "//evil.com/a"))

        // 无 gateway 权限的应用被拒绝。
        XCTAssertThrowsError(
            try callBridge(
                lease: noPermLease, kind: "http.request",
                input: ["method": "GET", "path": "/http-fixture/slow"]))

        // assetUrl 返回受控 skynet-app://_http 地址，fetchAsset 对 SVG 降级为 application/octet-stream。
        let asset = try callBridge(
            lease: agentLease, kind: "http.assetUrl",
            input: ["path": "/http-fixture/asset?kind=png"])
        XCTAssertEqual(asset["url"] as? String, "skynet-app://agent/_http/http-fixture/asset?kind=png")

        let pngDone = expectation(description: "png-asset")
        host.fetchAsset(appId: "agent", path: "/http-fixture/asset?kind=png") { result in
            if case .success(let (data, mime)) = result {
                XCTAssertFalse(data.isEmpty)
                XCTAssertEqual(mime, "image/png")
            } else {
                XCTFail("PNG 资产加载失败: \(result)")
            }
            pngDone.fulfill()
        }
        let svgDone = expectation(description: "svg-asset")
        host.fetchAsset(appId: "agent", path: "/http-fixture/asset?kind=svg") { result in
            if case .success(let (_, mime)) = result {
                XCTAssertEqual(mime, "application/octet-stream")
            } else {
                XCTFail("SVG 资产降级校验失败: \(result)")
            }
            svgDone.fulfill()
        }
        wait(for: [pngDone, svgDone], timeout: TestTimeouts.standard)
    }
}
