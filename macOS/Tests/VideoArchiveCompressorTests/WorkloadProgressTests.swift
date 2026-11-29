import Foundation
import XCTest

@testable import VideoArchiveCompressor

final class WorkloadProgressTests: XCTestCase {
    private func job(_ name: String, state: JobState = .ready, progress: Double = 0) -> VideoJob {
        let source = SourceFolder(url: URL(fileURLWithPath: "/tmp/progress-source"))
        var job = VideoJob(
            sourceFolder: source, sourceURL: source.url.appendingPathComponent(name),
            relativePath: name, originalBytes: 1_000
        )
        job.state = state
        job.progress = progress
        return job
    }

    func testSmallFilesCannotDominateOneLargeWorkload() {
        let small = (0..<100).map { job("small-\($0)", state: .completed, progress: 1) }
        let large = job("large", state: .compressing, progress: 0.5)
        let result = WorkloadProgress.fraction(for: small + [large]) {
            $0.id == large.id ? 10_000 : 1
        }
        XCTAssertEqual(result, 5_100.0 / 10_100, accuracy: 0.000001)
    }

    func testConcurrentAndPausedJobsContributeTheirActualWeightedProgress() {
        let first = job("first", state: .compressing, progress: 0.25)
        let second = job("second", state: .paused, progress: 0.75)
        let weights = [first.id: 900.0, second.id: 100.0]
        XCTAssertEqual(WorkloadProgress.fraction(for: [first, second]) { weights[$0.id]! }, 0.3, accuracy: 0.000001)
    }

    func testSkippedAndCompletedJobsFinishRegardlessOfStoredProgress() {
        let jobs = [job("completed", state: .completed), job("skipped", state: .skipped)]
        XCTAssertEqual(WorkloadProgress.fraction(for: jobs) { _ in 100 }, 1)
    }

    func testFailedCancelledAndPendingJobsPreventCompletion() {
        for state in [JobState.failed, .cancelled, .ready, .paused, .compressing] {
            let jobs = [job("done", state: .completed), job("unfinished", state: state, progress: 1)]
            XCTAssertLessThan(WorkloadProgress.fraction(for: jobs) { _ in 100 }, 1)
        }
        let jobs = [job("done", state: .completed), job("failed", state: .failed, progress: 0.8)]
        XCTAssertEqual(WorkloadProgress.fraction(for: jobs) { _ in 100 }, 0.5)
    }

    func testEmptyAndDeselectedJobs() {
        XCTAssertEqual(WorkloadProgress.fraction(for: []) { _ in 1 }, 0)
        var deselected = job("ignored")
        deselected.isSelected = false
        XCTAssertEqual(WorkloadProgress.fraction(for: [deselected]) { _ in 1 }, 0)
        XCTAssertEqual(WorkloadProgress.fraction(for: [deselected, job("done", state: .completed)]) { _ in 1 }, 1)
    }

    func testInvalidProgressWeightsAndLargeWeightsRemainFinite() {
        let jobs = [job("nan", state: .compressing, progress: .nan), job("done", state: .completed)]
        for weight in [Double.nan, .infinity, 0, -1, .greatestFiniteMagnitude] {
            XCTAssertEqual(WorkloadProgress.fraction(for: jobs) { _ in weight }, 0.5)
        }
        let invalid = [job("negative", state: .compressing, progress: -1), job("overflow", state: .compressing, progress: 2)]
        XCTAssertEqual(WorkloadProgress.fraction(for: invalid) { _ in 1 }, 0.5)
    }

    @MainActor
    func testStoreWeightsVideoByDurationAndFrameWorkRatherThanFileCount() {
        let sessionURL = FileManager.default.temporaryDirectory.appendingPathComponent("progress-\(UUID().uuidString)/session.json")
        defer { try? FileManager.default.removeItem(at: sessionURL.deletingLastPathComponent()) }
        let store = CompressorStore(sessionURL: sessionURL)
        var short = job("short.mp4", state: .completed)
        short.mediaRole = .generalVideo
        short.metadata = VideoMetadata(duration: 60, width: 1920, height: 1080, frameRate: 30)
        var long = job("long.mp4", state: .compressing, progress: 0.5)
        long.mediaRole = short.mediaRole
        long.metadata = VideoMetadata(duration: 600, width: 1920, height: 1080, frameRate: 30)
        store.jobs = [short, long]
        XCTAssertEqual(store.overallProgress, 6.0 / 11, accuracy: 0.000001)
        long.metadata.frameRate = 60
        store.jobs = [short, long]
        XCTAssertEqual(store.overallProgress, 11.0 / 21, accuracy: 0.000001)
        long.state = .paused
        store.jobs = [short, long]
        XCTAssertEqual(store.overallProgress, 11.0 / 21, accuracy: 0.000001)
        long.state = .completed
        store.jobs = [short, long]
        XCTAssertEqual(store.overallProgress, 1)
    }

    @MainActor
    func testStoreWeightsCopiesByBytesWhenDurationIsUnknown() {
        let sessionURL = FileManager.default.temporaryDirectory.appendingPathComponent("progress-\(UUID().uuidString)/session.json")
        defer { try? FileManager.default.removeItem(at: sessionURL.deletingLastPathComponent()) }
        let source = SourceFolder(url: URL(fileURLWithPath: "/tmp/progress-source"))
        func copy(_ name: String, bytes: Int64, state: JobState, progress: Double) -> VideoJob {
            var result = VideoJob(sourceFolder: source, sourceURL: source.url.appendingPathComponent(name), relativePath: name, originalBytes: bytes, mediaRole: .projectFile)
            result.state = state
            result.progress = progress
            return result
        }
        let store = CompressorStore(sessionURL: sessionURL)
        store.jobs = [
            copy("small.bin", bytes: 300_000_000, state: .completed, progress: 1),
            copy("large.bin", bytes: 2_700_000_000, state: .compressing, progress: 0.5)
        ]
        XCTAssertEqual(store.overallProgress, 0.55, accuracy: 0.000001)
    }
}
