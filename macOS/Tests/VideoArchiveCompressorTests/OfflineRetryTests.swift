import Foundation
import XCTest
@testable import VideoArchiveCompressor

final class OfflineRetryTests: XCTestCase {
    @MainActor
    func testRestartRetriesFailedFilesAndPausesWhenASourceDisappears() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("offline-retry-\(UUID())")
        let input = root.appendingPathComponent("合成專案")
        try FileManager.default.createDirectory(at: input, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = SourceFolder(url: input)
        let sessionURL = root.appendingPathComponent("session.json")
        let data = Data([1, 2, 3])
        func job(_ name: String, state: JobState) throws -> VideoJob {
            let url = input.appendingPathComponent(name)
            try data.write(to: url)
            var file = VideoJob(sourceFolder: source, sourceURL: url, relativePath: name, originalBytes: 3)
            file.state = state
            return file
        }
        let retry = try job("retry.txt", state: .failed)
        let unplugged = try job("disconnected.txt", state: .ready)
        let skipped = try job("skipped.txt", state: .skipped)
        let cancelled = try job("cancelled.txt", state: .cancelled)
        let store = CompressorStore(sessionURL: sessionURL)
        store.sourceFolders = [source]
        store.jobs = [retry, unplugged, skipped, cancelled]

        store.start()
        XCTAssertTrue(store.isRunning)
        try FileManager.default.removeItem(at: unplugged.sourceURL)
        try await waitForRun(store)
        XCTAssertEqual(store.jobs.map(\.state), [.completed, .paused, .skipped, .cancelled])
        XCTAssertTrue(store.alertMessage?.contains("封存已暫停") == true)
        XCTAssertTrue(store.canResume)

        let restored = CompressorStore(sessionURL: sessionURL)
        XCTAssertTrue(restored.canResume)
        try data.write(to: unplugged.sourceURL)
        restored.resume()
        try await waitForRun(restored)
        XCTAssertEqual(restored.jobs.map(\.state), [.completed, .completed, .skipped, .cancelled])
        for completed in restored.jobs.prefix(2) {
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(completed.outputURL)), data)
        }
    }

    @MainActor
    func testMissingSourceBeforeStartingLeavesTheFilePaused() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("offline-start-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = SourceFolder(url: root)
        let store = CompressorStore(sessionURL: root.appendingPathComponent("session.json"))
        store.sourceFolders = [source]
        store.jobs = [VideoJob(sourceFolder: source, sourceURL: root.appendingPathComponent("missing.txt"),
            relativePath: "missing.txt", originalBytes: 1)]

        store.start()

        XCTAssertFalse(store.isRunning)
        XCTAssertTrue(store.canResume)
        XCTAssertEqual(store.jobs.first?.state, .paused)
        XCTAssertTrue(store.alertMessage?.contains("missing.txt") == true)
    }

    @MainActor
    private func waitForRun(_ store: CompressorStore) async throws {
        for _ in 0..<300 {
            if !store.isRunning { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Archive queue did not settle")
    }
}
