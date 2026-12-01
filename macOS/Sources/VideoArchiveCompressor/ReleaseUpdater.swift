import Foundation
import CryptoKit

struct ReleaseAsset: Decodable {
    let id: Int64
    let name: String
    let size: Int64
    let digest: String?
    let state: String
}

struct ReleaseUpdate {
    let version: String
    let notes: String
    let asset: ReleaseAsset
}

enum UpdateFailure: LocalizedError {
    case invalid(String)
    var errorDescription: String? { if case .invalid(let message) = self { return message }; return nil }
}

enum ReleaseProtocol {
    static let project = "https://github.com/imstevelin/video-archive-compressor"
    static let api = "https://api.github.com/repos/imstevelin/video-archive-compressor"
    static let macAsset = "VideoArchiveCompressor-macOS-arm64.zip"

    static func version(_ text: String) throws -> [Int] {
        let value = text.hasPrefix("v") ? String(text.dropFirst()) : text
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy({ $0.isASCII && $0.isNumber }) }),
              let a = Int(parts[0]), let b = Int(parts[1]), let c = Int(parts[2]),
              [a,b,c].allSatisfy({ $0 <= Int32.max }) else {
            throw UpdateFailure.invalid("Release 版本格式不正確。")
        }
        return [a,b,c]
    }

    static func parse(_ data: Data, installed: String) throws -> ReleaseUpdate? {
        struct Release: Decodable {
            let tag_name: String
            let draft: Bool
            let prerelease: Bool
            let body: String?
            let assets: [ReleaseAsset]
        }
        let release = try JSONDecoder().decode(Release.self, from: data)
        guard !release.draft, !release.prerelease else { return nil }
        let remote = try version(release.tag_name)
        let current = try version(installed)
        guard current.lexicographicallyPrecedes(remote) else { return nil }
        let matches = release.assets.filter { $0.name == macAsset }
        guard matches.count == 1, let asset = matches.first else {
            throw UpdateFailure.invalid("新版本尚未提供 Mac 安裝檔，請稍後再試。")
        }
        guard asset.id > 0, asset.size > 0, asset.size <= 4 * 1024 * 1024 * 1024,
              asset.state == "uploaded", let digest = asset.digest,
              digest.range(of: "^sha256:[a-fA-F0-9]{64}$", options: .regularExpression) != nil else {
            throw UpdateFailure.invalid("安裝檔缺少有效的大小或 SHA-256，已停止更新。")
        }
        return ReleaseUpdate(version: remote.map(String.init).joined(separator: "."), notes: release.body ?? "", asset: asset)
    }

    static func verify(_ file: URL, asset: ReleaseAsset) throws {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        var total: Int64 = 0
        while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            total += Int64(chunk.count)
            guard total <= asset.size else { throw UpdateFailure.invalid("安裝檔大小不符。") }
            hash.update(data: chunk)
        }
        let digest = "sha256:" + hash.finalize().map { String(format: "%02x", $0) }.joined()
        guard total == asset.size, digest.lowercased() == asset.digest?.lowercased() else {
            throw UpdateFailure.invalid("安裝檔 SHA-256 或大小不符，已停止安裝。")
        }
    }
}

final class UpdateTransfer: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    var progress: (@Sendable (Double) -> Void)?
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if totalBytesExpectedToWrite > 0 { progress?(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)) }
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        let hosts = ["api.github.com", "github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com"]
        guard request.url?.scheme == "https", let host = request.url?.host, hosts.contains(host) else {
            completionHandler(nil); return
        }
        var safe = request
        // GitHub's signed download URLs do not need the API credential.
        safe.setValue(nil, forHTTPHeaderField: "Authorization")
        completionHandler(safe)
    }
}

final class ReleaseUpdater: @unchecked Sendable {
    private let transfer = UpdateTransfer()
    private let session: URLSession
    init(progress: (@Sendable (Double) -> Void)? = nil) {
        transfer.progress = progress
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 45
        configuration.timeoutIntervalForResource = 1800
        session = URLSession(configuration: configuration, delegate: transfer, delegateQueue: nil)
    }
    deinit { session.invalidateAndCancel() }

    private func request(_ url: String, token: String?, binary: Bool = false) -> URLRequest {
        var request = URLRequest(url: URL(string: url)!)
        request.setValue("VideoArchiveCompressor-Updater/1.0", forHTTPHeaderField: "User-Agent")
        request.setValue(binary ? "application/octet-stream" : "application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2026-03-10", forHTTPHeaderField: "X-GitHub-Api-Version")
        if let token, !token.isEmpty { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        return request
    }
    private func validate(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { throw UpdateFailure.invalid("無法連接 GitHub。") }
        switch http.statusCode {
        case 200: return
        case 401, 404: throw UpdateFailure.invalid("無法讀取 Release。私人專案請在「關於」設定具備此專案 Contents 唯讀權限的 GitHub 權杖，或確認已有正式版本。")
        case 403, 429: throw UpdateFailure.invalid("GitHub 拒絕存取或已達查詢上限，請確認權杖權限或稍後再試。")
        default: throw UpdateFailure.invalid("GitHub 連線失敗（HTTP \(http.statusCode)）。")
        }
    }
    func check(installed: String, token: String?) async throws -> ReleaseUpdate? {
        let (data, response) = try await session.data(for: request(ReleaseProtocol.api + "/releases/latest", token: token))
        try validate(response)
        return try ReleaseProtocol.parse(data, installed: installed)
    }
    func download(_ update: ReleaseUpdate, token: String?, to destination: URL) async throws {
        let (file, response) = try await session.download(for: request(ReleaseProtocol.api + "/releases/assets/\(update.asset.id)", token: token, binary: true))
        defer { try? FileManager.default.removeItem(at: file) }
        try validate(response)
        try Task.checkCancellation()
        try await Task.detached { try ReleaseProtocol.verify(file, asset: update.asset) }.value
        try FileManager.default.moveItem(at: file, to: destination)
    }
}
