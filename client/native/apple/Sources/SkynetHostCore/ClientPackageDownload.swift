import Foundation

/// A download stays in the host's serial queue and writes only to its private staging folder.
final class ClientPackageDownload {
    typealias Request = (_ input: [String: Any], _ reply: @escaping HostCore.Reply) -> Void

    private let id: String
    private let digest: String
    private let folder: URL
    private let chunk: Int
    private let request: Request
    private let active: () -> Bool
    private let progress: () -> Void
    private var total = 0

    init(
        id: String, digest: String, folder: URL, messageLimit: Int, request: @escaping Request,
        active: @escaping () -> Bool, progress: @escaping () -> Void
    ) {
        self.id = id
        self.digest = digest
        self.folder = folder
        // Frame header, message hash, protobuf tags, lengths and bounded integer fields.
        self.chunk = min(512 * 1024, messageLimit - 64)
        self.request = request
        self.active = active
        self.progress = progress
    }

    func run(permissions: [String], origins: [String], completion: @escaping (Result<Void, Error>) -> Void) {
        read("manifest.json", limit: 64 * 1024) { response in
            do {
                try response.get()
                let bytes = try Data(contentsOf: self.folder.appendingPathComponent("manifest.json"))
                let manifest = try JSONDecoder().decode(AppManifest.self, from: bytes)
                guard AppManifest.sha256(bytes) == self.digest, manifest.id == self.id,
                    Set(manifest.permissions) == Set(permissions),
                    Set(manifest.networkOrigins) == Set(origins),
                    manifest.files.count <= 256, manifest.files["manifest.json"] == nil,
                    manifest.files.keys.allSatisfy(AppCatalog.safePath)
                else { throw failure("package", "客户端包与确认内容不符，请刷新后重试") }
                self.readFiles(Array(manifest.files.keys.sorted())[...], completion)
            } catch { completion(.failure(error)) }
        }
    }

    private func readFiles(_ paths: ArraySlice<String>, _ completion: @escaping (Result<Void, Error>) -> Void)
    {
        guard let path = paths.first else {
            completion(.success(()))
            return
        }
        read(path, limit: 16 * 1024 * 1024) { result in
            switch result {
            case .success: self.readFiles(paths.dropFirst(), completion)
            case .failure: completion(result)
            }
        }
    }

    private func read(_ path: String, limit: Int, completion: @escaping (Result<Void, Error>) -> Void) {
        guard active(), AppCatalog.safePath(path), chunk >= 1024 else {
            completion(.failure(failure("package", "下载已取消或网关限制无效")))
            return
        }
        do {
            let target = folder.appendingPathComponent(path)
            let fm = FileManager.default
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard !fm.fileExists(atPath: target.path), fm.createFile(atPath: target.path, contents: nil)
            else {
                throw failure("package", "客户端包文件路径冲突")
            }
            let file = try FileHandle(forWritingTo: target)
            readBlock(path, into: file, limit: limit, size: nil, offset: 0, completion: completion)
        } catch { completion(.failure(error)) }
    }

    private func readBlock(
        _ path: String, into file: FileHandle, limit: Int, size: Int?, offset: Int,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        request(["app_id": id, "digest": digest, "path": path, "offset": offset, "max_bytes": chunk]) {
            response in
            do {
                guard self.active() else { throw failure("package", "下载已取消") }
                let reply = try response.get()
                guard let length = reply["size"] as? Int, length >= offset, length <= limit,
                    size == nil || length == size,
                    self.total + length - offset <= 64 * 1024 * 1024,
                    let encoded = reply["data"] as? String, encoded.utf8.count <= ((self.chunk + 2) / 3) * 4,
                    let data = Data(base64Encoded: encoded), data.count <= self.chunk,
                    data.count <= length - offset,
                    data.count > 0 || length == offset
                else { throw failure("package", "客户端包分块长度无效") }
                try file.write(contentsOf: data)
                self.total += data.count
                self.progress()
                let next = offset + data.count
                if next == length {
                    try file.close()
                    completion(.success(()))
                } else {
                    self.readBlock(
                        path, into: file, limit: limit, size: length, offset: next, completion: completion)
                }
            } catch {
                try? file.close()
                completion(.failure(error))
            }
        }
    }
}
