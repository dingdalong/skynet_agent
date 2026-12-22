import Foundation
import XCTest

enum TestTimeouts {
    static let scale: Double = {
        let raw = ProcessInfo.processInfo.environment["SKYNET_TEST_TIMEOUT_SCALE"]
        let resolved: Double
        if let raw {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                resolved = 1
            } else if let parsed = Double(trimmed), parsed.isFinite, parsed >= 1, parsed <= 5 {
                resolved = parsed
            } else {
                fputs("无效的 SKYNET_TEST_TIMEOUT_SCALE=\(raw)（需为 1 到 5 之间的数字）\n", stderr)
                fflush(stderr)
                fatalError("无效的 SKYNET_TEST_TIMEOUT_SCALE=\(raw)（需为 1 到 5 之间的数字）")
            }
        } else {
            resolved = 1
        }
        let formatted =
            resolved.rounded() == resolved ? String(Int(resolved)) : String(resolved)
        print("[test-timeout] scale=\(formatted)")
        fflush(stdout)
        return resolved
    }()

    static func ensureInitialized() {
        _ = scale
    }

    static var short: TimeInterval { 5 * scale }
    static var standard: TimeInterval { 15 * scale }
    static var slow: TimeInterval { 30 * scale }
    static var extended: TimeInterval { 90 * scale }
}

func waitUntil(
    timeout: TimeInterval = TestTimeouts.standard,
    pollInterval: Duration = .milliseconds(100),
    description: String,
    diagnostics: (() async -> String)? = nil,
    file: StaticString = #filePath,
    line: UInt = #line,
    condition: () async throws -> Bool
) async throws {
    let deadline = ContinuousClock.now + .seconds(timeout)
    while true {
        if try await condition() {
            return
        }
        if ContinuousClock.now >= deadline {
            let detail = await diagnostics?() ?? ""
            let suffix = detail.isEmpty ? "" : "\n\(detail)"
            XCTFail(
                "Timed out after \(String(format: "%.1f", timeout))s: \(description)\(suffix)", file: file,
                line: line)
            throw NSError(domain: "TestWaiters", code: 1, userInfo: [NSLocalizedDescriptionKey: description])
        }
        try await Task.sleep(for: pollInterval)
    }
}
