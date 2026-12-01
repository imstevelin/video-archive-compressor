import XCTest
import CryptoKit
@testable import VideoArchiveCompressor

final class ReleaseUpdateTests: XCTestCase {
    private func payload(tag: String = "v1.10.0", digest: String = "sha256:" + String(repeating: "a", count: 64),
                         name: String = ReleaseProtocol.macAsset, draft: Bool = false, prerelease: Bool = false) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["tag_name": tag, "draft": draft, "prerelease": prerelease,
            "body": "更新內容", "assets": [["id": 42, "name": name, "size": 3, "digest": digest, "state": "uploaded"]]])
    }
    func testStableVersionComparisonAndPlatformSelection() throws {
        XCTAssertEqual(try ReleaseProtocol.parse(payload(), installed: "1.9.9")?.version, "1.10.0")
        XCTAssertNil(try ReleaseProtocol.parse(payload(), installed: "1.10.0"))
        XCTAssertNil(try ReleaseProtocol.parse(payload(), installed: "2.0.0"))
        XCTAssertNil(try ReleaseProtocol.parse(payload(draft: true), installed: "1.0.0"))
        XCTAssertNil(try ReleaseProtocol.parse(payload(prerelease: true), installed: "1.0.0"))
        XCTAssertThrowsError(try ReleaseProtocol.parse(payload(tag: "v1.11.0-beta"), installed: "1.0.0"))
        XCTAssertThrowsError(try ReleaseProtocol.parse(payload(name: "Windows.msi"), installed: "1.0.0"))
        XCTAssertThrowsError(try ReleaseProtocol.parse(payload(digest: ""), installed: "1.0.0"))
        for bad in ["1.2", "1.2.3.4", "-1.2.3", "１.2.3", "1.2.2147483648"] {
            XCTAssertThrowsError(try ReleaseProtocol.version(bad))
        }
    }
    func testDownloadedContentMustMatchDigestAndSize() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("update.zip")
        let data = Data("abc".utf8)
        try data.write(to: file)
        let digest = "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let good = try XCTUnwrap(ReleaseProtocol.parse(payload(digest: digest), installed: "1.0.0"))
        XCTAssertNoThrow(try ReleaseProtocol.verify(file, asset: good.asset))
        try Data("abd".utf8).write(to: file)
        XCTAssertThrowsError(try ReleaseProtocol.verify(file, asset: good.asset))
        try Data("ab".utf8).write(to: file)
        XCTAssertThrowsError(try ReleaseProtocol.verify(file, asset: good.asset))
    }
    func testInstallerRejectsPathTraversalBeforeExtraction() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // Minimal zip with an invalid member produced by a fixture shared by both platforms.
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Tests/Updates/traversal.zip")
        XCTAssertThrowsError(try MacUpdateInstaller.prepare(archive: fixture, work: folder,
            target: folder.appendingPathComponent("Current.app"), version: "1.7.0"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("escaped.txt").path))
    }
    func testInstallerSwapsAndRollsBackWithoutTouchingUserData() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("Update ' quote 中文 " + UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        func makeApp(_ name: String, version: String) throws -> URL {
            let app = folder.appendingPathComponent(name + ".app")
            let macOS = app.appendingPathComponent("Contents/MacOS")
            try fm.createDirectory(at: macOS, withIntermediateDirectories: true)
            try fm.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: macOS.appendingPathComponent("App"))
            let info: [String: Any] = ["CFBundleIdentifier": "local.videotools.archive-compressor",
                "CFBundleExecutable": "App", "CFBundlePackageType": "APPL", "CFBundleShortVersionString": version]
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: app.appendingPathComponent("Contents/Info.plist"))
            _ = try MacUpdateInstaller.run("/usr/bin/codesign", ["--force", "--sign", "-", app.path])
            return app
        }
        let newApp = try makeApp("New", version: "1.7.0")
        let current = try makeApp("Current", version: "1.6.2")
        let userData = folder.appendingPathComponent("workspace.json")
        try Data("unchanged".utf8).write(to: userData)
        let zip = folder.appendingPathComponent("update.zip")
        _ = try MacUpdateInstaller.run("/usr/bin/ditto", ["-c", "-k", "--keepParent", newApp.path, zip.path])
        for fail in [true, false] {
            let work = folder.appendingPathComponent(UUID().uuidString)
            try fm.createDirectory(at: work, withIntermediateDirectories: true)
            let prepared = try MacUpdateInstaller.prepare(archive: zip, work: work, target: current, version: "1.7.0")
            var script = try String(contentsOf: prepared.script, encoding: .utf8)
            // Run the real transaction now; replace only process waiting and UI launch for the fixture.
            script = script.replacingOccurrences(of: "kill -0 \(ProcessInfo.processInfo.processIdentifier)", with: "kill -0 2147483647")
                .replacingOccurrences(of: "/usr/bin/open", with: "/usr/bin/true")
            try script.write(to: prepared.script, atomically: true, encoding: .utf8)
            _ = try MacUpdateInstaller.run("/bin/sh", ["-n", prepared.script.path])
            if fail {
                try fm.removeItem(at: prepared.staged)
                XCTAssertThrowsError(try MacUpdateInstaller.run("/bin/sh", [prepared.script.path]))
                let info = try NSDictionary(contentsOf: current.appendingPathComponent("Contents/Info.plist"), error: ())
                XCTAssertEqual(info["CFBundleShortVersionString"] as? String, "1.6.2")
            } else {
                _ = try MacUpdateInstaller.run("/bin/sh", [prepared.script.path])
                let info = try NSDictionary(contentsOf: current.appendingPathComponent("Contents/Info.plist"), error: ())
                XCTAssertEqual(info["CFBundleShortVersionString"] as? String, "1.7.0")
            }
            XCTAssertEqual(try Data(contentsOf: userData), Data("unchanged".utf8))
        }
    }
    func testInstallerShellQuoting() throws {
        let value = "a 'quote' $dollar `backtick` 中文\nnext"
        let result = try MacUpdateInstaller.run("/bin/sh", ["-c", "printf %s " + MacUpdateInstaller.shellQuote(value)])
        XCTAssertEqual(result, value)
    }
    func testLivePrivateGitHubReleaseDownload() async throws {
        guard ProcessInfo.processInfo.environment["RUN_UPDATE_NETWORK_TESTS"] == "1" else {
            throw XCTSkip("Set RUN_UPDATE_NETWORK_TESTS=1 to verify the real private GitHub API and asset download")
        }
        let token = ProcessInfo.processInfo.environment["UPDATE_TEST_GITHUB_TOKEN"]
        let updater = ReleaseUpdater()
        let update = try await updater.check(installed: "0.0.0", token: token)
        let release = try XCTUnwrap(update)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Update-network-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("update.zip")
        try await updater.download(release, token: token, to: file)
        XCTAssertEqual((try file.resourceValues(forKeys: [.fileSizeKey])).fileSize, Int(release.asset.size))
        try ReleaseProtocol.verify(file, asset: release.asset)
    }
    @MainActor func testAutoCheckPreferencePersistsIndependentlyOfArchiveSettings() {
        let suite = "update-tests-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppUpdates(defaults: defaults)
        XCTAssertTrue(model.automaticallyChecks)
        model.automaticallyChecks = false
        XCTAssertFalse(AppUpdates(defaults: defaults).automaticallyChecks)
        model.automaticCheck()
        XCTAssertFalse(model.busy)
    }
}
