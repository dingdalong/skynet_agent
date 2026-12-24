import CryptoKit
import Foundation
import XCTest

@testable import SkynetHostCore

final class StoreAssetsTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("skynet-store-assets-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func makePNG(width: UInt32, height: UInt32) -> Data {
        var bytes: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        var len = UInt32(13).bigEndian
        bytes.append(contentsOf: withUnsafeBytes(of: &len) { Array($0) })
        bytes.append(contentsOf: Array("IHDR".utf8))
        var w = width.bigEndian
        var h = height.bigEndian
        bytes.append(contentsOf: withUnsafeBytes(of: &w) { Array($0) })
        bytes.append(contentsOf: withUnsafeBytes(of: &h) { Array($0) })
        bytes.append(contentsOf: [8, 6, 0, 0, 0])
        return Data(bytes)
    }

    private func writePackage(
        name: String, store: Any? = nil, extraFiles: [String: Data] = [:]
    ) throws -> URL {
        let folder = directory.appendingPathComponent("\(name).skapp")
        try FileManager.default.createDirectory(
            at: folder.appendingPathComponent("ui"), withIntermediateDirectories: true)
        var allFiles: [String: Data] = [
            "ui/index.html": Data("<!doctype html><html><body>ok</body></html>".utf8),
            "runtime.js": Data("globalThis.SkynetApp = {};".utf8),
        ]
        for (rel, data) in extraFiles {
            allFiles[rel] = data
        }
        var hashes: [String: String] = [:]
        for (rel, data) in allFiles {
            let target = folder.appendingPathComponent(rel)
            try FileManager.default.createDirectory(
                at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: target)
            hashes[rel] = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        var manifest: [String: Any] = [
            "schemaVersion": 1,
            "minimumHostVersion": 1,
            "stateVersion": 1,
            "id": "notes",
            "name": "云笔记",
            "version": "1.0.0",
            "description": "随手记录想法与任务",
            "permissions": ["storage"],
            "networkOrigins": [],
            "actions": [:],
            "files": hashes,
        ]
        if let store {
            manifest["store"] = store
        }
        try jsonData(manifest).write(to: folder.appendingPathComponent("manifest.json"))
        return folder
    }

    func testDetectSafeRasterMimeAndStorePaths() {
        XCTAssertEqual(AppCatalog.detectSafeRasterMime(makePNG(width: 512, height: 512)), "image/png")

        var jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0])
        jpeg.append(Data(repeating: 0, count: 16))
        XCTAssertEqual(AppCatalog.detectSafeRasterMime(jpeg), "image/jpeg")

        var staticWebP = Data("RIFF\u{10}\u{00}\u{00}\u{00}WEBPVP8 ".utf8)
        staticWebP.append(Data(repeating: 0, count: 16))
        XCTAssertEqual(AppCatalog.detectSafeRasterMime(staticWebP), "image/webp")

        var animatedWebP = Data("RIFF\u{10}\u{00}\u{00}\u{00}WEBPVP8X".utf8)
        animatedWebP.append(contentsOf: [0, 0, 0, 0, 0x02, 0, 0, 0, 0, 0, 0, 0, 0, 0])
        XCTAssertNil(AppCatalog.detectSafeRasterMime(animatedWebP))

        XCTAssertNil(AppCatalog.detectSafeRasterMime(Data("<svg xmlns='http://www.w3.org/2000/svg'/>".utf8)))
        XCTAssertNil(AppCatalog.detectSafeRasterMime(Data("short".utf8)))

        XCTAssertTrue(AppCatalog.safeStoreAssetPath("store/icon.png"))
        XCTAssertTrue(AppCatalog.safeStoreAssetPath("store/screenshots/01.webp"))
        XCTAssertFalse(AppCatalog.safeStoreAssetPath("ui/index.html"))
        XCTAssertFalse(AppCatalog.safeStoreAssetPath("store/../runtime.js"))
        XCTAssertFalse(AppCatalog.safeStoreAssetPath("store/"))
    }

    func testVerifyStoreMetadataAndRejectInvalidAssets() throws {
        let builtins = directory.appendingPathComponent("builtins")
        try FileManager.default.createDirectory(at: builtins, withIntermediateDirectories: true)
        let catalog = try AppCatalog(
            root: directory.appendingPathComponent("apps"), builtins: builtins)

        let validFolder = try writePackage(
            name: "valid",
            store: [
                "category": "productivity",
                "introduction": "轻量多端同步笔记，支持快速搜索。",
                "releaseNotes": "首个版本发布。",
                "icon": "store/icon.png",
                "screenshots": ["store/screenshots/01.png"],
            ],
            extraFiles: [
                "store/icon.png": makePNG(width: 512, height: 512),
                "store/screenshots/01.png": makePNG(width: 1280, height: 800),
            ])
        let manifest = try catalog.verify(validFolder)
        XCTAssertEqual(manifest.store?.category, "productivity")
        XCTAssertEqual(manifest.store?.icon, "store/icon.png")
        XCTAssertEqual(manifest.store?.screenshots, ["store/screenshots/01.png"])
        let summary = manifest.summary
        XCTAssertEqual(summary["category"] as? String, "productivity")
        XCTAssertEqual(summary["icon"] as? String, "store/icon.png")
        XCTAssertEqual(summary["screenshots"] as? [String], ["store/screenshots/01.png"])

        // 伪装 SVG 图标被拒绝
        let svgFolder = try writePackage(
            name: "bad-svg",
            store: ["icon": "store/icon.png"],
            extraFiles: ["store/icon.png": Data("<svg/>".utf8)])
        XCTAssertThrowsError(try catalog.verify(svgFolder))

        // 非法分类被拒绝
        let badCatFolder = try writePackage(
            name: "bad-cat",
            store: ["category": "unknown-cat"])
        XCTAssertThrowsError(try catalog.verify(badCatFolder))

        // 未知 store 字段被拒绝
        let unknownKeyFolder = try writePackage(
            name: "bad-key",
            store: ["extraKey": "nope"])
        XCTAssertThrowsError(try catalog.verify(unknownKeyFolder))
    }
}
