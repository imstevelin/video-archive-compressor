import Foundation
import XCTest
@testable import VideoArchiveCompressor

final class BundledRuntimeTests: XCTestCase {
    func testBundledToolsTakePriorityWithoutInstalledPackages() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let bundled = root.appendingPathComponent("App Copy/Tools")
        let installed = root.appendingPathComponent("external")
        for directory in [bundled, installed] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for name in ["ffmpeg", "ffprobe"] {
                let url = directory.appendingPathComponent(name)
                try Data("#!/bin/sh\nexit 0\n".utf8).write(to: url)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            }
        }
        let service = FFmpegService(searchDirectories: [installed.path], bundledToolsDirectory: bundled)
        XCTAssertEqual(service.ffmpegURL, bundled.appendingPathComponent("ffmpeg"))
        XCTAssertEqual(service.ffprobeURL, bundled.appendingPathComponent("ffprobe"))
        try FileManager.default.removeItem(at: installed)
        let portable = FFmpegService(searchDirectories: [], bundledToolsDirectory: bundled)
        XCTAssertTrue(portable.isAvailable)
        try FileManager.default.removeItem(at: bundled.appendingPathComponent("ffprobe"))
        XCTAssertFalse(FFmpegService(searchDirectories: [], bundledToolsDirectory: bundled).isAvailable)
    }
}
