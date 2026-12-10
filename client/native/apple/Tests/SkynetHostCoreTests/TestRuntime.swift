import Foundation

/// Resolves the built `SkynetAppRuntime` helper across both SwiftPM backends
/// (classic `<triple>/debug` and Swift Build `out/Products/Debug`) via `.build/debug`,
/// returning the canonical path required by `sandbox-exec` literal rules.
func testRuntimeExecutable(native: URL) -> URL {
    let symlink = native.appendingPathComponent(".build/debug/SkynetAppRuntime")
    if FileManager.default.isExecutableFile(atPath: symlink.path) {
        return symlink.resolvingSymlinksInPath()
    }
    return native.appendingPathComponent(".build/out/Products/Debug/SkynetAppRuntime")
        .resolvingSymlinksInPath()
}
