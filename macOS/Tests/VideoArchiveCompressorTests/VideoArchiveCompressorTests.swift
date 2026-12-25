import AVFoundation
import CoreVideo
import ImageIO
import UniformTypeIdentifiers
import XCTest

@testable import VideoArchiveCompressor

private final class ProgressRecorder: @unchecked Sendable {
  private let lock = NSLock()
  private(set) var values: [Double] = []

  func record(_ value: Double) {
    lock.lock()
    values.append(value)
    lock.unlock()
  }
}

final class VideoArchiveCompressorTests: XCTestCase {
  private let source = SourceFolder(url: URL(fileURLWithPath: "/Volumes/NAS/專案", isDirectory: true))

  func testDockProgressPresentationTracksCompressionLifecycle() {
    XCTAssertEqual(
      DockProgressPresentation.make(
        progress: 0.42,
        isRunning: true,
        isPaused: false,
        isStopping: false
      ),
      DockProgressPresentation(progress: 0.42, phase: .running)
    )
    XCTAssertEqual(
      DockProgressPresentation.make(
        progress: 0.42,
        isRunning: true,
        isPaused: true,
        isStopping: false
      ).phase,
      .paused
    )
    XCTAssertEqual(
      DockProgressPresentation.make(
        progress: 0.42,
        isRunning: true,
        isPaused: true,
        isStopping: true
      ).phase,
      .stopping
    )
    XCTAssertFalse(
      DockProgressPresentation.make(
        progress: 0.42,
        isRunning: false,
        isPaused: false,
        isStopping: false
      ).isVisible
    )
  }

  func testDockProgressPresentationClampsInvalidProgress() {
    XCTAssertEqual(
      DockProgressPresentation.make(
        progress: 1.8,
        isRunning: true,
        isPaused: false,
        isStopping: false
      ).progress,
      1
    )
    XCTAssertEqual(
      DockProgressPresentation.make(
        progress: -.infinity,
        isRunning: true,
        isPaused: false,
        isStopping: false
      ).progress,
      0
    )
  }

  func testSupportedVideoExtensionsAreCaseInsensitive() {
    XCTAssertTrue(VideoFileSupport.isSupported(URL(fileURLWithPath: "/tmp/CLIP.MOV")))
    XCTAssertTrue(VideoFileSupport.isSupported(URL(fileURLWithPath: "/tmp/clip.mxf")))
    XCTAssertFalse(VideoFileSupport.isSupported(URL(fileURLWithPath: "/tmp/notes.txt")))
  }

  func testDurationFormatting() {
    XCTAssertEqual(DurationFormatter.string(from: 65), "1:05")
    XCTAssertEqual(DurationFormatter.string(from: 3_661), "1:01:01")
  }

  func testRemainingTimeVideoBaselineAccountsForSourceFrameRate() {
    func estimate(frameRate: Double) -> TimeInterval {
      RemainingTimeEstimator.baseline(
        for: RemainingTimeBaselineInput(
          workload: .video(.hevcX265),
          duration: 600,
          frameRate: frameRate,
          targetPixelCount: 1_920 * 1_080,
          inputBytes: 8_000_000_000,
          estimatedOutputBytes: 800_000_000,
          sourceIsRemote: false,
          destinationIsRemote: false,
          stagesRemoteOutputLocally: false,
          encodingSpeed: .balanced,
          resourceUsageMode: .balanced
        )
      ).seconds
    }

    XCTAssertGreaterThan(estimate(frameRate: 60), estimate(frameRate: 30) * 1.9)
  }

  func testRemainingTimeCopyBaselineAccountsForNASBandwidth() {
    func estimate(sourceIsRemote: Bool, destinationIsRemote: Bool) -> TimeInterval {
      RemainingTimeEstimator.baseline(
        for: RemainingTimeBaselineInput(
          workload: .copy,
          duration: nil,
          frameRate: nil,
          targetPixelCount: nil,
          inputBytes: 20_000_000_000,
          estimatedOutputBytes: 20_000_000_000,
          sourceIsRemote: sourceIsRemote,
          destinationIsRemote: destinationIsRemote,
          stagesRemoteOutputLocally: false,
          encodingSpeed: .balanced,
          resourceUsageMode: .balanced
        )
      ).seconds
    }

    let local = estimate(sourceIsRemote: false, destinationIsRemote: false)
    XCTAssertGreaterThan(estimate(sourceIsRemote: true, destinationIsRemote: false), local)
    XCTAssertGreaterThan(estimate(sourceIsRemote: false, destinationIsRemote: true), local)
  }

  func testLegacyRemoteProgressAndBatchCalibration() {
    let status = RemoteStatus(phase: "封存中", message: "1%　·　預估剩餘 21 小時 57 分　·　1 個處理中",
      progress: 0.008, sources: [], jobs: [], hasMore: false, canScan: false, canStart: false, revision: "")
    XCTAssertEqual(status.progressDetails.activity, "1 個處理中")
    XCTAssertEqual(status.progressDetails.eta, "預估剩餘 21 小時 57 分")
    var samples = WorkloadCalibration()
    for _ in 0..<1000 { samples.add(expected: 1, elapsed: 0.2) }
    XCTAssertEqual(samples.multiplier, 0.2, accuracy: 0.01)
    samples.add(expected: 0.1, elapsed: 5)
    XCTAssertEqual(samples.multiplier, 0.2, accuracy: 0.01)
  }

  func testRemainingTimeCalibratesFromObservedProgress() throws {
    let observed = try XCTUnwrap(RemainingTimeEstimator.observedTotalSeconds(
      baselineSeconds: 100,
      progress: 0.25,
      activeElapsed: 50
    ))
    XCTAssertEqual(observed, 200, accuracy: 0.001)
    XCTAssertNil(
      RemainingTimeEstimator.observedTotalSeconds(
        baselineSeconds: 100,
        progress: 0.005,
        activeElapsed: 50
      )
    )
  }

  func testRemainingTimeQueueAccountsForParallelJobsAndLongestItem() throws {
    let remaining = try XCTUnwrap(
      RemainingTimeEstimator.queueRemainingSeconds(
        individualRemainingSeconds: [120, 60, 60],
        concurrency: 2
      )
    )
    XCTAssertEqual(
      remaining,
      120,
      accuracy: 0.001
    )
    XCTAssertEqual(RemainingTimeFormatter.string(from: 3_900), "約 1 小時 5 分鐘")
  }

  @MainActor
  func testSourceChangesWaitForManualScan() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("manual-source-scan-\(UUID().uuidString)", isDirectory: true)
    let first = root.appendingPathComponent("First", isDirectory: true)
    let second = root.appendingPathComponent("Second", isDirectory: true)
    let sessionURL = root.appendingPathComponent("session.json")
    try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let store = CompressorStore(sessionURL: sessionURL)
    XCTAssertTrue(store.addSourceFolders([first]))
    XCTAssertTrue(store.addSourceFolders([second]))
    XCTAssertEqual(store.sourceFolders.count, 2)
    XCTAssertTrue(store.jobs.isEmpty)
    XCTAssertFalse(store.isScanning)

    store.removeSourceFolder(store.sourceFolders[0])
    XCTAssertEqual(store.sourceFolders.count, 1)
    XCTAssertTrue(store.jobs.isEmpty)
    XCTAssertFalse(store.isScanning)
    XCTAssertTrue(store.scanProgressText.contains("開始掃描"))
  }

  func testCompressionSessionRoundTripRestoresInterruptedJobAsPaused() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("compression-session-\(UUID().uuidString)", isDirectory: true)
    let sessionURL = root.appendingPathComponent("session.json")
    defer { try? FileManager.default.removeItem(at: root) }

    var activeJob = VideoJob(
      sourceFolder: source,
      sourceURL: source.url.appendingPathComponent("active.mov"),
      relativePath: "active.mov",
      originalBytes: 1_000
    )
    activeJob.state = .compressing
    activeJob.progress = 0.42
    var completedJob = VideoJob(
      sourceFolder: source,
      sourceURL: source.url.appendingPathComponent("done.mov"),
      relativePath: "done.mov",
      originalBytes: 2_000
    )
    completedJob.state = .completed
    completedJob.progress = 1
    completedJob.outputURL = URL(fileURLWithPath: "/Volumes/NAS/完成/done.mp4")
    completedJob.outputBytes = 900

    let persistence = CompressionSessionPersistence(fileURL: sessionURL)
    try persistence.save(
      CompressionSession(
        sourceFolders: [source],
        outputStrategy: .centralized,
        centralizedOutputFolder: URL(fileURLWithPath: "/Volumes/NAS/完成", isDirectory: true),
        jobs: [activeJob, completedJob],
        settings: CompressionSettings()
      ))

    let restored = try XCTUnwrap(persistence.load())
    XCTAssertEqual(restored.sourceFolders, [source])
    XCTAssertEqual(restored.jobs[0].state, .paused)
    XCTAssertEqual(restored.jobs[0].progress, 0.42, accuracy: 0.001)
    XCTAssertTrue(restored.jobs[0].message?.contains("安全重新處理") == true)
    XCTAssertEqual(restored.jobs[1].state, .completed)
    XCTAssertEqual(restored.jobs[1].outputBytes, 900)
  }

  @MainActor
  func testCompletedHistorySurvivesClearingTheCurrentWorkspace() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("history-persistence-\(UUID().uuidString)", isDirectory: true)
    let sessionURL = root.appendingPathComponent("session.json")
    defer { try? FileManager.default.removeItem(at: root) }

    var completedJob = VideoJob(
      sourceFolder: source,
      sourceURL: source.url.appendingPathComponent("done.mov"),
      relativePath: "done.mov",
      originalBytes: 2_000
    )
    completedJob.state = .completed
    completedJob.progress = 1
    completedJob.outputURL = URL(fileURLWithPath: "/Volumes/NAS/完成/done.mp4")
    completedJob.outputBytes = 900

    let persistence = CompressionSessionPersistence(fileURL: sessionURL)
    try persistence.save(
      CompressionSession(
        version: 1,
        sourceFolders: [source],
        outputStrategy: .alongside,
        centralizedOutputFolder: nil,
        jobs: [completedJob],
        settings: CompressionSettings()
      ))

    let store = CompressorStore(sessionURL: sessionURL)
    XCTAssertEqual(store.historyEntries.map(\.id), [completedJob.id])
    XCTAssertEqual(store.historyEntries.first?.state, .completed)

    store.clearSourceFolders()
    store.saveSessionNow()

    let restored = try XCTUnwrap(persistence.load())
    XCTAssertTrue(restored.sourceFolders.isEmpty)
    XCTAssertTrue(restored.jobs.isEmpty)
    XCTAssertEqual(restored.history.map(\.id), [completedJob.id])
    XCTAssertEqual(restored.history.first?.outputBytes, 900)
  }

  func testLegacySessionWithoutHistoryDecodesWithAnEmptyHistory() throws {
    let session = CompressionSession(
      version: 1,
      sourceFolders: [source],
      outputStrategy: .alongside,
      centralizedOutputFolder: nil,
      jobs: [],
      settings: CompressionSettings()
    )
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    var object = try XCTUnwrap(
      JSONSerialization.jsonObject(with: encoder.encode(session)) as? [String: Any]
    )
    object.removeValue(forKey: "history")
    let legacyData = try JSONSerialization.data(withJSONObject: object)

    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let decoded = try decoder.decode(CompressionSession.self, from: legacyData)

    XCTAssertEqual(decoded.version, 1)
    XCTAssertTrue(decoded.history.isEmpty)
  }

  func testStoragePreflightBlocksDisconnectedSourceAndOutputUntilTheyReturn() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("storage-preflight-\(UUID().uuidString)", isDirectory: true)
    let sourceURL = root.appendingPathComponent("NAS/Project", isDirectory: true)
    let outputURL = root.appendingPathComponent("Archive", isDirectory: true)
    let source = SourceFolder(url: sourceURL)
    let job = VideoJob(
      sourceFolder: source,
      sourceURL: sourceURL.appendingPathComponent("clip.mov"),
      relativePath: "clip.mov",
      originalBytes: 3
    )
    defer { try? FileManager.default.removeItem(at: root) }

    let disconnected = StorageAvailabilityChecker.check(
      sources: [source],
      jobs: [job],
      jobIDs: [job.id],
      outputStrategy: .centralized,
      centralizedOutputFolder: outputURL
    )
    XCTAssertEqual(disconnected.missingSourceFolderIDs, [source.id])
    XCTAssertEqual(disconnected.missingOutputRoot, outputURL)
    XCTAssertFalse(disconnected.isAvailable)

    try FileManager.default.createDirectory(at: sourceURL, withIntermediateDirectories: true)
    try Data([0, 1, 2]).write(to: job.sourceURL)
    try FileManager.default.createDirectory(at: outputURL, withIntermediateDirectories: true)
    let reconnected = StorageAvailabilityChecker.check(
      sources: [source],
      jobs: [job],
      jobIDs: [job.id],
      outputStrategy: .centralized,
      centralizedOutputFolder: outputURL
    )
    XCTAssertTrue(reconnected.isAvailable)
  }

  @MainActor
  func testRelinkingSourceRebuildsPersistedJobURLsBeforeRetry() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("storage-relink-\(UUID().uuidString)", isDirectory: true)
    let oldSourceURL = root.appendingPathComponent("OldMount/Project", isDirectory: true)
    let newSourceURL = root.appendingPathComponent("NewMount/Project", isDirectory: true)
    let mediaURL = newSourceURL.appendingPathComponent("Day1/clip.mov")
    let sessionURL = root.appendingPathComponent("session.json")
    try FileManager.default.createDirectory(
      at: mediaURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data([0, 1, 2]).write(to: mediaURL)
    defer { try? FileManager.default.removeItem(at: root) }

    let relocatedSource = SourceFolder(url: oldSourceURL)
    var failed = VideoJob(
      sourceFolder: relocatedSource,
      sourceURL: oldSourceURL.appendingPathComponent("Day1/clip.mov"),
      relativePath: "Day1/clip.mov",
      originalBytes: 3
    )
    failed.state = .failed
    let store = CompressorStore(sessionURL: sessionURL)
    store.sourceFolders = [relocatedSource]
    store.jobs = [failed]

    XCTAssertTrue(
      store.replaceSourceFolderURL(
        id: relocatedSource.id,
        with: newSourceURL,
        requiredJobIDs: [failed.id]
      ))
    XCTAssertEqual(store.sourceFolders[0].url, newSourceURL.standardizedFileURL)
    XCTAssertEqual(store.jobs[0].sourceRootURL, newSourceURL.standardizedFileURL)
    XCTAssertEqual(store.jobs[0].sourceURL, mediaURL.standardizedFileURL)

    store.retryJob(id: failed.id)
    XCTAssertEqual(store.jobs[0].state, .ready)
  }

  @MainActor
  func testReconnectMovedPausedProjectPreservesCompletedWorkAndPersistsPaths() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("reconnect-paused-\(UUID())")
    defer { try? fm.removeItem(at: root) }
    let oldProject = root.appendingPathComponent("OldDisk/Project")
    let newProject = root.appendingPathComponent("NewDisk/Project")
    let pendingFile = newProject.appendingPathComponent("Media/pending.mov")
    let completedOutput = newProject.deletingLastPathComponent()
      .appendingPathComponent("Project_壓縮完成/Media/done.mov")
    try fm.createDirectory(at: pendingFile.deletingLastPathComponent(), withIntermediateDirectories: true)
    try fm.createDirectory(at: completedOutput.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data([1, 2, 3]).write(to: pendingFile)
    try Data([4, 5]).write(to: completedOutput)
    let source = SourceFolder(url: oldProject)
    var pending = VideoJob(sourceFolder: source, sourceURL: oldProject.appendingPathComponent("Media/pending.mov"),
      relativePath: "Media/pending.mov", originalBytes: 3)
    pending.state = .paused
    pending.progress = 0.5
    var done = VideoJob(sourceFolder: source, sourceURL: oldProject.appendingPathComponent("Media/done.mov"),
      relativePath: "Media/done.mov", originalBytes: 2)
    done.state = .completed
    done.outputURL = oldProject.deletingLastPathComponent()
      .appendingPathComponent("Project_壓縮完成/Media/done.mov")
    let session = root.appendingPathComponent("session.json")
    let store = CompressorStore(sessionURL: session)
    store.sourceFolders = [source]
    store.jobs = [pending, done]

    let reconnected = await store.reconnectProjectFolder(id: source.id, with: newProject)
    XCTAssertTrue(reconnected)
    XCTAssertEqual(store.jobs[0].sourceURL, pendingFile.standardizedFileURL)
    XCTAssertEqual(store.jobs[0].state, .paused)
    XCTAssertEqual(store.jobs[0].progress, 0)
    XCTAssertEqual(store.jobs[1].state, .completed)
    XCTAssertEqual(store.jobs[1].outputURL, completedOutput.standardizedFileURL)
    let restored = CompressorStore(sessionURL: session)
    XCTAssertEqual(restored.sourceFolders[0].url, newProject.standardizedFileURL)
    XCTAssertEqual(restored.jobs[0].sourceURL, pendingFile.standardizedFileURL)
    XCTAssertEqual(restored.jobs[1].state, .completed)
  }

  @MainActor
  func testReconnectRejectsWrongProjectWithoutChangingPausedQueue() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("reconnect-invalid-\(UUID())")
    defer { try? fm.removeItem(at: root) }
    let oldProject = root.appendingPathComponent("OldDisk/Project")
    let wrongProject = root.appendingPathComponent("OtherProject")
    try fm.createDirectory(at: wrongProject, withIntermediateDirectories: true)
    try Data([1, 2, 3, 4]).write(to: wrongProject.appendingPathComponent("clip.mov"))
    let source = SourceFolder(url: oldProject)
    var job = VideoJob(sourceFolder: source, sourceURL: oldProject.appendingPathComponent("clip.mov"),
      relativePath: "clip.mov", originalBytes: 3)
    job.state = .paused
    let store = CompressorStore(sessionURL: root.appendingPathComponent("session.json"))
    store.sourceFolders = [source]
    store.jobs = [job]

    let reconnected = await store.reconnectProjectFolder(id: source.id, with: wrongProject)
    XCTAssertFalse(reconnected)
    XCTAssertEqual(store.sourceFolders[0].url, oldProject.standardizedFileURL)
    XCTAssertEqual(store.jobs[0].sourceURL, job.sourceURL)
    XCTAssertEqual(store.jobs[0].state, .paused)
  }

  @MainActor
  func testReconnectDuringLivePauseDrainsQueueBeforeChangingPaths() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("reconnect-live-\(UUID())")
    defer { try? fm.removeItem(at: root) }
    let oldDisk = root.appendingPathComponent("OldDisk")
    let newDisk = root.appendingPathComponent("NewDisk")
    let oldProject = oldDisk.appendingPathComponent("Project")
    try fm.createDirectory(at: oldProject, withIntermediateDirectories: true)
    let source = SourceFolder(url: oldProject)
    let first = oldProject.appendingPathComponent("first.docx")
    let second = oldProject.appendingPathComponent("second.docx")
    try Data([1, 2, 3]).write(to: first)
    try Data([4, 5, 6]).write(to: second)
    var active = VideoJob(sourceFolder: source, sourceURL: first, relativePath: "first.docx", originalBytes: 3)
    active.mediaRole = .projectFile
    var paused = VideoJob(sourceFolder: source, sourceURL: second, relativePath: "second.docx", originalBytes: 3)
    paused.mediaRole = .projectFile
    paused.state = .paused
    let store = CompressorStore(sessionURL: root.appendingPathComponent("session.json"))
    store.sourceFolders = [source]
    store.jobs = [active, paused]
    store.start()
    XCTAssertTrue(store.isRunning)
    store.pause()
    try fm.moveItem(at: oldDisk, to: newDisk)

    let reconnected = await store.reconnectProjectFolder(id: source.id, with: newDisk.appendingPathComponent("Project"))
    XCTAssertTrue(reconnected)
    XCTAssertFalse(store.isRunning)
    XCTAssertFalse(store.isStopping)
    XCTAssertFalse(fm.fileExists(atPath: oldDisk.path))
    XCTAssertEqual(store.jobs[0].sourceURL, newDisk.appendingPathComponent("Project/first.docx"))
    XCTAssertEqual(store.jobs[1].sourceURL, newDisk.appendingPathComponent("Project/second.docx"))
    XCTAssertEqual(store.jobs[1].state, .paused)
  }

  func testHistoryGroupsBySourceFolderAndPreservesLegacyEntries() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("history-groups-\(UUID().uuidString)")
    let source = SourceFolder(url: root.appendingPathComponent("Project"))
    var completed = VideoJob(
      sourceFolder: source,
      sourceURL: source.url.appendingPathComponent("A.mov"),
      relativePath: "A.mov",
      originalBytes: 100
    )
    completed.state = .completed
    var failed = VideoJob(
      sourceFolder: source,
      sourceURL: source.url.appendingPathComponent("B.mov"),
      relativePath: "B.mov",
      originalBytes: 200
    )
    failed.state = .failed
    let first = TranscodeHistoryEntry(job: completed, recordedAt: Date(timeIntervalSince1970: 100))
    let second = TranscodeHistoryEntry(job: failed, recordedAt: Date(timeIntervalSince1970: 200))
    let groups = HistoryFolderGroup.grouped([first, second])
    XCTAssertEqual(groups.count, 1)
    XCTAssertEqual(groups[0].entries.map(\.id), [completed.id, failed.id])
    XCTAssertEqual(groups[0].completedCount, 1)
    XCTAssertEqual(groups[0].failedCount, 1)
    XCTAssertEqual(groups[0].latestActivityAt, second.recordedAt)
    XCTAssertEqual(groups[0].completedAt, first.recordedAt)

    var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(first)) as? [String: Any])
    legacy.removeValue(forKey: "sourceFolderID")
    let decoded = try JSONDecoder().decode(
      TranscodeHistoryEntry.self,
      from: JSONSerialization.data(withJSONObject: legacy)
    )
    XCTAssertNil(decoded.sourceFolderID)
    XCTAssertEqual(HistoryFolderGroup.grouped([decoded]).count, 1)

    let otherSource = SourceFolder(url: root.appendingPathComponent("Other/Project"))
    var otherJob = VideoJob(
      sourceFolder: otherSource,
      sourceURL: otherSource.url.appendingPathComponent("Nested/C.mov"),
      relativePath: "Nested/C.mov",
      originalBytes: 300
    )
    otherJob.state = .completed
    var otherLegacy = try XCTUnwrap(JSONSerialization.jsonObject(
      with: JSONEncoder().encode(TranscodeHistoryEntry(job: otherJob))
    ) as? [String: Any])
    otherLegacy.removeValue(forKey: "sourceFolderID")
    let decodedOther = try JSONDecoder().decode(
      TranscodeHistoryEntry.self,
      from: JSONSerialization.data(withJSONObject: otherLegacy)
    )
    XCTAssertEqual(HistoryFolderGroup.grouped([decoded, decodedOther]).count, 2)

    let reordered = HistoryFolderGroup.grouped([second, first])
    XCTAssertEqual(reordered[0].entries.map(\.id), [completed.id, failed.id])
  }

  func testResearchHistoryImportCombinesDistinctRecordsWithoutReimportingClearedOnes() {
    let source = SourceFolder(url: URL(fileURLWithPath: "/Volumes/Previous/Project"))
    var older = VideoJob(sourceFolder: source, sourceURL: source.url.appendingPathComponent("old.mov"),
      relativePath: "old.mov", originalBytes: 3)
    older.state = .completed
    var latest = VideoJob(sourceFolder: source, sourceURL: source.url.appendingPathComponent("latest.mov"),
      relativePath: "latest.mov", originalBytes: 4)
    latest.state = .failed
    let oldEntry = TranscodeHistoryEntry(job: older, recordedAt: Date(timeIntervalSince1970: 100))
    let newEntry = TranscodeHistoryEntry(job: latest, recordedAt: Date(timeIntervalSince1970: 200))
    let first = ResearchHistoryImporter.merge(current: [oldEntry], research: [newEntry, oldEntry], importedIDs: [])
    XCTAssertEqual(first.history.map(\.id), [newEntry.id, oldEntry.id])
    XCTAssertEqual(first.importedIDs, [newEntry.id, oldEntry.id])
    let afterClear = ResearchHistoryImporter.merge(current: [], research: [newEntry], importedIDs: first.importedIDs)
    XCTAssertTrue(afterClear.history.isEmpty)
  }

  @MainActor
  func testHistoryFailedFileCanReconnectAfterWorkspaceWasCleared() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("history-reconnect-\(UUID())")
    defer { try? fm.removeItem(at: root) }
    let oldProject = root.appendingPathComponent("OldDisk/Project")
    let newProject = root.appendingPathComponent("NewDisk/Project")
    let media = newProject.appendingPathComponent("Media/clip.mov")
    let wrong = root.appendingPathComponent("Wrong")
    try fm.createDirectory(at: media.deletingLastPathComponent(), withIntermediateDirectories: true)
    try fm.createDirectory(at: wrong, withIntermediateDirectories: true)
    try Data([1, 2, 3]).write(to: media)
    let source = SourceFolder(url: oldProject)
    var failed = VideoJob(sourceFolder: source, sourceURL: oldProject.appendingPathComponent("Media/clip.mov"),
      relativePath: "Media/clip.mov", originalBytes: 3)
    failed.state = .failed
    let entry = TranscodeHistoryEntry(job: failed)
    let session = root.appendingPathComponent("session.json")
    try CompressionSessionPersistence(fileURL: session).save(CompressionSession(
      sourceFolders: [], outputStrategy: .alongside, centralizedOutputFolder: nil,
      jobs: [], settings: CompressionSettings(), history: [entry]
    ))
    let store = CompressorStore(sessionURL: session)
    let wrongIDs = await store.reconnectHistoryEntries(ids: [entry.id], with: wrong)
    XCTAssertTrue(wrongIDs.isEmpty)
    XCTAssertTrue(store.jobs.isEmpty)
    XCTAssertEqual(store.historyEntries.count, 1)
    let queuedIDs = await store.reconnectHistoryEntries(ids: [entry.id], with: newProject)
    XCTAssertEqual(queuedIDs, [entry.id])
    XCTAssertEqual(store.jobs.count, 1)
    XCTAssertEqual(store.jobs[0].state, .ready)
    XCTAssertEqual(store.jobs[0].sourceURL, media.standardizedFileURL)
    XCTAssertTrue(store.jobs[0].isSelected)
    let restored = CompressorStore(sessionURL: session)
    XCTAssertEqual(restored.jobs[0].sourceURL, media.standardizedFileURL)
    XCTAssertEqual(restored.historyEntries[0].state, .failed)
  }

  @MainActor
  func testReconnectedFailureRendersIntoExistingPartialArchive() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("history-partial-\(UUID())")
    defer { try? fm.removeItem(at: root) }
    let oldProject = root.appendingPathComponent("OldDisk/Project")
    let newProject = root.appendingPathComponent("NewDisk/Project")
    let failedSource = newProject.appendingPathComponent("Media/failed.docx")
    let completedSource = newProject.appendingPathComponent("Media/done.docx")
    let outputName = "Project_已封存_2"
    let partialRoot = newProject.deletingLastPathComponent()
      .appendingPathComponent(outputName + "_壓縮失敗")
    let completedOutput = partialRoot.appendingPathComponent("Media/done.docx")
    try fm.createDirectory(at: failedSource.deletingLastPathComponent(), withIntermediateDirectories: true)
    try fm.createDirectory(at: completedOutput.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data([1, 2, 3]).write(to: failedSource)
    try Data([4, 5]).write(to: completedSource)
    try Data([4, 5]).write(to: completedOutput)
    let source = SourceFolder(url: oldProject, outputName: outputName)
    var failed = VideoJob(sourceFolder: source, sourceURL: oldProject.appendingPathComponent("Media/failed.docx"),
      relativePath: "Media/failed.docx", originalBytes: 3)
    failed.mediaRole = .projectFile
    failed.state = .failed
    var completed = VideoJob(sourceFolder: source, sourceURL: oldProject.appendingPathComponent("Media/done.docx"),
      relativePath: "Media/done.docx", originalBytes: 2)
    completed.mediaRole = .projectFile
    completed.state = .completed
    completed.outputURL = oldProject.deletingLastPathComponent()
      .appendingPathComponent(outputName + "_壓縮中/Media/done.docx")
    let session = root.appendingPathComponent("session.json")
    try CompressionSessionPersistence(fileURL: session).save(CompressionSession(
      sourceFolders: [], outputStrategy: .alongside, centralizedOutputFolder: nil,
      jobs: [], settings: CompressionSettings(), history: [
        TranscodeHistoryEntry(job: failed), TranscodeHistoryEntry(job: completed)
      ]
    ))
    let store = CompressorStore(sessionURL: session)
    let queued = await store.reconnectHistoryEntries(ids: [failed.id], with: newProject)
    XCTAssertEqual(queued, [failed.id])
    XCTAssertEqual(store.sourceFolders[0].outputName, outputName)
    XCTAssertEqual(store.historyEntries.first(where: { $0.id == completed.id })?.outputURL,
      completedOutput.standardizedFileURL)
    store.start()
    for _ in 0..<200 where store.isRunning { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertFalse(store.isRunning)
    XCTAssertEqual(store.jobs.first(where: { $0.id == failed.id })?.state, .completed)
    let finalRoot = newProject.deletingLastPathComponent()
      .appendingPathComponent(outputName + "_壓縮完成")
    XCTAssertTrue(fm.fileExists(atPath: finalRoot.appendingPathComponent("Media/done.docx").path))
    XCTAssertTrue(fm.fileExists(atPath: finalRoot.appendingPathComponent("Media/failed.docx").path))
    XCTAssertEqual(store.historyEntries.first(where: { $0.id == completed.id })?.outputURL,
      finalRoot.appendingPathComponent("Media/done.docx"))
    XCTAssertFalse(fm.fileExists(atPath: newProject.deletingLastPathComponent()
      .appendingPathComponent("Project_2_壓縮完成").path))
  }

  @MainActor
  func testReconnectedFailureUsesOriginalArchiveOnOldMountWhenSourceMoved() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("history-original-output-\(UUID())")
    defer { try? fm.removeItem(at: root) }
    let oldProject = root.appendingPathComponent("OldMount/Project")
    let newProject = root.appendingPathComponent("NewMount/Project")
    let failedInput = newProject.appendingPathComponent("Media/failed.docx")
    let originalArchive = oldProject.deletingLastPathComponent()
      .appendingPathComponent("Project_2_壓縮失敗")
    let existingOutput = originalArchive.appendingPathComponent("Media/done.docx")
    let duplicateArchive = newProject.deletingLastPathComponent()
      .appendingPathComponent("Project_3_壓縮完成")
    try fm.createDirectory(at: failedInput.deletingLastPathComponent(), withIntermediateDirectories: true)
    try fm.createDirectory(at: existingOutput.deletingLastPathComponent(), withIntermediateDirectories: true)
    try fm.createDirectory(at: duplicateArchive, withIntermediateDirectories: true)
    try Data([1, 2, 3]).write(to: failedInput)
    try Data([4, 5]).write(to: existingOutput)
    let source = SourceFolder(url: oldProject)
    var failed = VideoJob(sourceFolder: source, sourceURL: oldProject.appendingPathComponent("Media/failed.docx"),
      relativePath: "Media/failed.docx", originalBytes: 3)
    failed.mediaRole = .projectFile
    failed.state = .failed
    let session = root.appendingPathComponent("session.json")
    try CompressionSessionPersistence(fileURL: session).save(CompressionSession(
      sourceFolders: [], outputStrategy: .alongside, centralizedOutputFolder: nil,
      jobs: [], settings: CompressionSettings(), history: [TranscodeHistoryEntry(job: failed)]
    ))
    let store = CompressorStore(sessionURL: session)
    let queued = await store.reconnectHistoryEntries(ids: [failed.id], with: newProject)
    XCTAssertEqual(queued, [failed.id])
    XCTAssertEqual(store.sourceFolders[0].outputParentURL,
      oldProject.deletingLastPathComponent().standardizedFileURL)
    XCTAssertEqual(store.sourceFolders[0].outputName, "Project_2")
    store.start()
    for _ in 0..<200 where store.isRunning { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertEqual(store.jobs[0].state, .completed)
    let finalRoot = oldProject.deletingLastPathComponent().appendingPathComponent("Project_2_壓縮完成")
    XCTAssertTrue(fm.fileExists(atPath: finalRoot.appendingPathComponent("Media/done.docx").path))
    XCTAssertTrue(fm.fileExists(atPath: finalRoot.appendingPathComponent("Media/failed.docx").path))
    XCTAssertTrue(fm.fileExists(atPath: duplicateArchive.path))
    XCTAssertFalse(fm.fileExists(atPath: newProject.deletingLastPathComponent()
      .appendingPathComponent("Project_壓縮完成").path))
    let restored = CompressorStore(sessionURL: session)
    XCTAssertEqual(restored.sourceFolders[0].outputParentURL,
      oldProject.deletingLastPathComponent().standardizedFileURL)
  }

  func testReconnectedOutputParentMustBeAvailableBeforeStarting() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("output-parent-check-\(UUID())")
    defer { try? fm.removeItem(at: root) }
    let project = root.appendingPathComponent("NewMount/Project")
    let file = project.appendingPathComponent("clip.docx")
    try fm.createDirectory(at: project, withIntermediateDirectories: true)
    try Data([1]).write(to: file)
    let oldOutputParent = root.appendingPathComponent("DisconnectedMount")
    let source = SourceFolder(url: project, outputName: "Project_2", outputParentURL: oldOutputParent)
    let job = VideoJob(sourceFolder: source, sourceURL: file, relativePath: "clip.docx", originalBytes: 1)
    let result = StorageAvailabilityChecker.check(
      sources: [source], jobs: [job], jobIDs: [job.id],
      outputStrategy: .alongside, centralizedOutputFolder: nil
    )
    XCTAssertEqual(result.missingOutputRoot, oldOutputParent.standardizedFileURL)
  }

  @MainActor
  func testPartialHistoryRetryKeepsArchiveMarkedFailedUntilOtherFailuresResolve() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("partial-history-status-\(UUID())")
    defer { try? fm.removeItem(at: root) }
    let oldProject = root.appendingPathComponent("OldMount/Project")
    let newProject = root.appendingPathComponent("NewMount/Project")
    try fm.createDirectory(at: newProject, withIntermediateDirectories: true)
    try Data([1]).write(to: newProject.appendingPathComponent("first.docx"))
    let archive = oldProject.deletingLastPathComponent().appendingPathComponent("Project_壓縮失敗")
    try fm.createDirectory(at: archive, withIntermediateDirectories: true)
    let source = SourceFolder(url: oldProject)
    let entries = ["first.docx", "second.docx"].map { name -> TranscodeHistoryEntry in
      var job = VideoJob(sourceFolder: source, sourceURL: oldProject.appendingPathComponent(name),
        relativePath: name, originalBytes: 1)
      job.mediaRole = .projectFile
      job.state = .failed
      return TranscodeHistoryEntry(job: job)
    }
    let session = root.appendingPathComponent("session.json")
    try CompressionSessionPersistence(fileURL: session).save(CompressionSession(
      sourceFolders: [], outputStrategy: .alongside, centralizedOutputFolder: nil,
      jobs: [], settings: CompressionSettings(), history: entries
    ))
    let store = CompressorStore(sessionURL: session)
    let queued = await store.reconnectHistoryEntries(ids: [entries[0].id], with: newProject)
    XCTAssertEqual(queued, [entries[0].id])
    store.start()
    for _ in 0..<200 where store.isRunning { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertEqual(store.jobs[0].state, .completed)
    XCTAssertTrue(fm.fileExists(atPath: archive.appendingPathComponent("first.docx").path))
    XCTAssertFalse(fm.fileExists(atPath: oldProject.deletingLastPathComponent()
      .appendingPathComponent("Project_壓縮完成").path))
    XCTAssertEqual(store.historyEntries.first(where: { $0.id == entries[1].id })?.state, .failed)
  }

  @MainActor
  func testRelinkingFromRenamedSMBMountFindsProjectAndRejectsAmbiguousFiles() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("relink-mount-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let oldProject = root.appendingPathComponent("Share/Projects/Show", isDirectory: true)
    let newMount = root.appendingPathComponent("Share-1", isDirectory: true)
    let newProject = newMount.appendingPathComponent("Projects/Show", isDirectory: true)
    let first = newProject.appendingPathComponent("Camera/A.mov")
    let second = newProject.appendingPathComponent("Audio/B.wav")
    try FileManager.default.createDirectory(at: first.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: second.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data([1, 2, 3]).write(to: first)
    try Data([4, 5, 6, 7]).write(to: second)

    let source = SourceFolder(url: oldProject)
    let jobs = [
      VideoJob(sourceFolder: source, sourceURL: oldProject.appendingPathComponent("Camera/A.mov"), relativePath: "Camera/A.mov", originalBytes: 3),
      VideoJob(sourceFolder: source, sourceURL: oldProject.appendingPathComponent("Audio/B.wav"), relativePath: "Audio/B.wav", originalBytes: 4),
    ]
    let store = CompressorStore(sessionURL: root.appendingPathComponent("session.json"))
    store.sourceFolders = [source]
    store.jobs = jobs
    XCTAssertTrue(store.replaceSourceFolderURL(id: source.id, with: newMount))
    XCTAssertEqual(store.sourceFolders[0].url, newProject.standardizedFileURL)
    XCTAssertEqual(store.jobs.map(\.sourceURL), [first.standardizedFileURL, second.standardizedFileURL])

    let duplicate = newMount.appendingPathComponent("Other/Camera/A.mov")
    try FileManager.default.createDirectory(at: duplicate.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data([1, 2, 3]).write(to: duplicate)
    // A complete relative-path match still wins over an unrelated same-name file.
    let resolution = SourceRelinkResolver.resolve(selectedFolder: newMount, jobs: jobs, originalRoot: oldProject)
    guard case .matched(let match) = resolution else { return XCTFail("project should resolve") }
    XCTAssertEqual(match.root, newProject.standardizedFileURL)
  }

  func testRenamedMountRelinkUsesRecordedProjectSuffixBeforeScanning() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("relink-fast-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let oldProject = root.appendingPathComponent("Share-2/Parent/Project", isDirectory: true)
    let newMount = root.appendingPathComponent("Share-3", isDirectory: true)
    let newProject = newMount.appendingPathComponent("Parent/Project", isDirectory: true)
    let media = newProject.appendingPathComponent("Media/clip.mov")
    try FileManager.default.createDirectory(at: media.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data([1, 2, 3]).write(to: media)
    let source = SourceFolder(url: oldProject)
    let job = VideoJob(sourceFolder: source, sourceURL: oldProject.appendingPathComponent("Media/clip.mov"), relativePath: "Media/clip.mov", originalBytes: 3)
    guard case .matched(let match) = SourceRelinkResolver.resolve(
      selectedFolder: newMount, jobs: [job], originalRoot: oldProject
    ) else { return XCTFail("renamed share should preserve project path") }
    XCTAssertEqual(match.root, newProject.standardizedFileURL)
    XCTAssertEqual(match.fileURLs[job.id], media.standardizedFileURL)
  }

  func testRelinkingMovedMediaUsesProjectRootAndRejectsAmbiguity() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("relink-moved-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let selectedMount = root.appendingPathComponent("Share-2", isDirectory: true)
    let project = selectedMount.appendingPathComponent("Archive/Show", isDirectory: true)
    let video = project.appendingPathComponent("NewCamera/A.mov")
    let audio = project.appendingPathComponent("NewAudio/B.wav")
    try FileManager.default.createDirectory(at: video.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: audio.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data([1, 2, 3]).write(to: video)
    try Data([4, 5]).write(to: audio)
    let oldProject = root.appendingPathComponent("Share/Show")
    let source = SourceFolder(url: oldProject)
    let jobs = [
      VideoJob(sourceFolder: source, sourceURL: oldProject.appendingPathComponent("Camera/A.mov"), relativePath: "Camera/A.mov", originalBytes: 3),
      VideoJob(sourceFolder: source, sourceURL: oldProject.appendingPathComponent("Audio/B.wav"), relativePath: "Audio/B.wav", originalBytes: 2),
    ]
    guard case .matched(let match) = SourceRelinkResolver.resolve(selectedFolder: selectedMount, jobs: jobs) else {
      return XCTFail("moved files should be found")
    }
    XCTAssertEqual(match.root, project.standardizedFileURL)
    XCTAssertEqual(match.fileURLs[jobs[0].id], video.standardizedFileURL)
    XCTAssertEqual(match.fileURLs[jobs[1].id], audio.standardizedFileURL)

    let duplicate = selectedMount.appendingPathComponent("Other/A.mov")
    try FileManager.default.createDirectory(at: duplicate.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data([1, 2, 3]).write(to: duplicate)
    guard case .ambiguous = SourceRelinkResolver.resolve(selectedFolder: selectedMount, jobs: jobs) else {
      return XCTFail("same-name same-size candidates must not be relinked automatically")
    }
  }

  @MainActor
  func testFailedJobCanBeRetriedIndividually() {
    let sessionURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("retry-session-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: sessionURL) }
    let store = CompressorStore(sessionURL: sessionURL)
    var failed = VideoJob(
      sourceFolder: source,
      sourceURL: source.url.appendingPathComponent("failed.mov"),
      relativePath: "failed.mov",
      originalBytes: 1_000
    )
    failed.state = .failed
    failed.progress = 0.7
    failed.message = "encoder failed"
    failed.isSelected = false
    store.jobs = [failed]

    store.retryJob(id: failed.id)

    XCTAssertEqual(store.jobs[0].state, .ready)
    XCTAssertEqual(store.jobs[0].progress, 0)
    XCTAssertNil(store.jobs[0].message)
    XCTAssertTrue(store.jobs[0].isSelected)
  }

  @MainActor
  func testBatchRequeueOnlyChangesSelectedRetryableJobsAndDoesNotStart() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("batch-requeue-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = SourceFolder(url: root)
    let store = CompressorStore(sessionURL: root.appendingPathComponent("session.json"))
    store.sourceFolders = [source]
    let states: [JobState] = [.failed, .skipped, .cancelled, .completed, .ready, .failed]
    store.jobs = try states.enumerated().map { index, state in
      let path = "file-\(index).docx"
      try Data([1]).write(to: root.appendingPathComponent(path))
      var job = VideoJob(sourceFolder: source, sourceURL: root.appendingPathComponent(path), relativePath: path, originalBytes: 1)
      job.state = state
      job.progress = 0.7
      job.outputURL = root.appendingPathComponent("output-\(index).docx")
      job.outputBytes = 1
      job.isSelected = false
      return job
    }
    let ids = Set(store.jobs.prefix(5).map(\.id))
    XCTAssertTrue(store.requeueJobs(ids: ids))
    XCTAssertEqual(store.jobs.map(\.state), [.ready, .ready, .ready, .completed, .ready, .failed])
    for job in store.jobs.prefix(3) {
      XCTAssertTrue(job.isSelected)
      XCTAssertEqual(job.progress, 0)
      XCTAssertNil(job.outputURL)
      XCTAssertNil(job.outputBytes)
    }
    XCTAssertEqual(store.jobs[3].progress, 0.7)
    XCTAssertFalse(store.jobs[4].isSelected)
    XCTAssertFalse(store.isRunning)
    store.isRunning = true
    XCTAssertFalse(store.requeueJobs(ids: [store.jobs[5].id]))
    XCTAssertEqual(store.jobs[5].state, .failed)
    store.isRunning = false
    try FileManager.default.removeItem(at: store.jobs[5].sourceURL)
    XCTAssertFalse(store.requeueJobs(ids: [store.jobs[5].id]))
    XCTAssertEqual(store.jobs[5].state, .failed)
    XCTAssertNotNil(store.alertMessage)
  }

  @MainActor
  func testHistoricalSkippedTaskCanReturnToQueueAfterWorkspaceWasCleared() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("history-requeue-\(UUID().uuidString)")
    let sourceURL = root.appendingPathComponent("Project")
    let input = sourceURL.appendingPathComponent("Notes/file.docx")
    try FileManager.default.createDirectory(at: input.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data([1, 2, 3]).write(to: input)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = SourceFolder(url: sourceURL)
    var job = VideoJob(sourceFolder: source, sourceURL: input, relativePath: "Notes/file.docx", originalBytes: 3)
    job.state = .skipped
    let sessionURL = root.appendingPathComponent("session.json")
    try CompressionSessionPersistence(fileURL: sessionURL).save(CompressionSession(
      sourceFolders: [], outputStrategy: .alongside, centralizedOutputFolder: nil,
      jobs: [], settings: CompressionSettings(), history: [TranscodeHistoryEntry(job: job)]
    ))
    let store = CompressorStore(sessionURL: sessionURL)
    XCTAssertTrue(store.requeueHistoryEntries(ids: [job.id]))
    XCTAssertEqual(store.sourceFolders.map(\.id), [source.id])
    XCTAssertEqual(store.jobs.map(\.id), [job.id])
    XCTAssertEqual(store.jobs[0].relativePath, "Notes/file.docx")
    XCTAssertEqual(store.jobs[0].state, .ready)
    XCTAssertFalse(store.isRunning)
    XCTAssertFalse(store.requeueHistoryEntries(ids: [job.id])) // No duplicate queue entries.
    store.start()
    while store.isRunning { try await Task.sleep(for: .milliseconds(20)) }
    let output = try XCTUnwrap(store.jobs[0].outputURL)
    XCTAssertEqual(try Data(contentsOf: input), try Data(contentsOf: output))
    XCTAssertEqual(store.historyEntries.count, 1)
    XCTAssertEqual(store.historyEntries[0].state, .completed)
  }

  @MainActor
  func testClearingHistoryPersistsWithoutRemovingJobsOrFiles() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("clear-history-\(UUID().uuidString)")
    let sourceURL = root.appendingPathComponent("Project")
    let input = sourceURL.appendingPathComponent("clip.mov")
    let output = root.appendingPathComponent("archive.mp4")
    try FileManager.default.createDirectory(at: sourceURL, withIntermediateDirectories: true)
    try Data([1, 2, 3]).write(to: input)
    try Data([4, 5]).write(to: output)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = SourceFolder(url: sourceURL)
    var job = VideoJob(sourceFolder: source, sourceURL: input, relativePath: "clip.mov", originalBytes: 3)
    job.state = .completed
    job.outputURL = output
    job.outputBytes = 2
    let sessionURL = root.appendingPathComponent("session.json")
    try CompressionSessionPersistence(fileURL: sessionURL).save(CompressionSession(
      sourceFolders: [source], outputStrategy: .alongside, centralizedOutputFolder: nil,
      jobs: [job], settings: CompressionSettings(), history: [TranscodeHistoryEntry(job: job)]
    ))

    let store = CompressorStore(sessionURL: sessionURL)
    XCTAssertEqual(store.clearHistoryEntries(ids: [job.id]), 1)
    XCTAssertTrue(store.historyEntries.isEmpty)
    XCTAssertEqual(store.jobs.map(\.id), [job.id])
    XCTAssertTrue(FileManager.default.fileExists(atPath: input.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: output.path))
    XCTAssertTrue(CompressorStore(sessionURL: sessionURL).historyEntries.isEmpty)
  }

  @MainActor
  func testRequeueHistoryProjectCreatesFreshQueueAndDistinctOutputFolder() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("project-requeue-\(UUID().uuidString)")
    let sourceURL = root.appendingPathComponent("Project")
    let firstURL = sourceURL.appendingPathComponent("clip.mov")
    let secondURL = sourceURL.appendingPathComponent("Notes.txt")
    try FileManager.default.createDirectory(at: sourceURL, withIntermediateDirectories: true)
    try Data([1, 2, 3]).write(to: firstURL)
    try Data([4, 5]).write(to: secondURL)
    let oldOutput = root.appendingPathComponent("Project_壓縮完成/clip.mp4")
    try FileManager.default.createDirectory(at: oldOutput.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data([9]).write(to: oldOutput)
    try FileManager.default.createDirectory(at: root.appendingPathComponent("Project_2_壓縮完成"), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = SourceFolder(url: sourceURL)
    var first = VideoJob(sourceFolder: source, sourceURL: firstURL, relativePath: "clip.mov", originalBytes: 3)
    first.state = .completed
    first.outputURL = oldOutput
    first.outputBytes = 1
    var second = VideoJob(sourceFolder: source, sourceURL: secondURL, relativePath: "Notes.txt", originalBytes: 2)
    second.state = .failed
    let sessionURL = root.appendingPathComponent("session.json")
    try CompressionSessionPersistence(fileURL: sessionURL).save(CompressionSession(
      sourceFolders: [], outputStrategy: .alongside, centralizedOutputFolder: nil,
      jobs: [], settings: CompressionSettings(),
      history: [TranscodeHistoryEntry(job: first), TranscodeHistoryEntry(job: second)]
    ))

    let store = CompressorStore(sessionURL: sessionURL)
    let group = try XCTUnwrap(HistoryFolderGroup.grouped(store.historyEntries).first)
    let newIDs = store.requeueHistoryProject(group.entries)
    XCTAssertEqual(newIDs.count, 2)
    XCTAssertEqual(store.jobs.map(\.relativePath).sorted(), ["Notes.txt", "clip.mov"])
    XCTAssertTrue(store.jobs.allSatisfy { $0.state == .ready && $0.isSelected })
    XCTAssertTrue(store.jobs.allSatisfy { $0.message?.contains("Project_3") == true })
    XCTAssertEqual(store.sourceFolders.map(\.outputName), ["Project_3"])
    XCTAssertEqual(store.historyEntries.count, 2)
    XCTAssertEqual(try Data(contentsOf: oldOutput), Data([9]))
  }

  func testWindowFrameIsClampedAboveDockAndInsideVisibleScreen() {
    let visible = NSRect(x: 0, y: 80, width: 1_000, height: 700)
    let oversized = NSRect(x: -100, y: 0, width: 1_200, height: 900)
    let result = ArchiveWindowSizing.fittedFrame(oversized, inside: visible)
    XCTAssertEqual(result, visible)
    XCTAssertEqual(ArchiveWindowSizing.minimumFrameSize, NSSize(width: 840, height: 500))
  }

  func testBalancedResourceModeRunsAtNormalPriorityWithBoundedQueue() {
    XCTAssertEqual(CompressionSettings().resourceUsageMode, .balanced)
    XCTAssertFalse(ResourceUsageMode.balanced.usesLowPriorityGPU)
    XCTAssertEqual(ResourceUsageMode.responsive.maximumInFlightFrames, 3)
    XCTAssertEqual(ResourceUsageMode.balanced.maximumInFlightFrames, 4)
    XCTAssertEqual(ResourceUsageMode.maximum.maximumInFlightFrames, 8)
    XCTAssertEqual(
      ParallelJobOption.automatic.resolvedCount(
        recommendedLimit: 1,
        resourceUsageMode: .balanced
      ),
      1
    )
    XCTAssertEqual(
      ParallelJobOption.automatic.resolvedCount(
        recommendedLimit: 1,
        resourceUsageMode: .maximum
      ),
      1
    )
  }

  func testCoreVideoAllocationThresholdPreventsUnboundedFrameBuffers() throws {
    let pixelAttributes =
      [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: 64,
        kCVPixelBufferHeightKey as String: 64,
        kCVPixelBufferIOSurfacePropertiesKey as String: [:],
      ] as CFDictionary
    var pool: CVPixelBufferPool?
    XCTAssertEqual(CVPixelBufferPoolCreate(nil, nil, pixelAttributes, &pool), kCVReturnSuccess)
    let unwrappedPool = try XCTUnwrap(pool)
    let threshold = [kCVPixelBufferPoolAllocationThresholdKey as String: 2] as CFDictionary
    var first: CVPixelBuffer?
    var second: CVPixelBuffer?
    var blocked: CVPixelBuffer?

    XCTAssertEqual(
      CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, unwrappedPool, threshold, &first),
      kCVReturnSuccess
    )
    XCTAssertEqual(
      CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, unwrappedPool, threshold, &second),
      kCVReturnSuccess
    )
    let blockedStatus = withExtendedLifetime((first, second)) {
      CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, unwrappedPool, threshold, &blocked)
    }
    XCTAssertEqual(blockedStatus, kCVReturnWouldExceedAllocationThreshold)
  }

  func testEstimateUsesExplicitBitrateWhenDurationIsKnown() {
    let job = VideoJob(
      sourceFolder: source,
      sourceURL: URL(fileURLWithPath: "/Volumes/NAS/專案/a.mov"),
      relativePath: "a.mov",
      originalBytes: 10_000_000_000,
      metadata: VideoMetadata(duration: 60, width: 3_840, height: 2_160, codec: "h264")
    )
    var settings = CompressionSettings()
    settings.rateControl = .averageBitrate
    settings.targetVideoBitrateMbps = 4.5
    settings.audioBitrateKbps = 192
    let output = ArchiveEstimator.estimatedOutputBytes(for: job, settings: settings)
    XCTAssertEqual(output, 35_190_000)
  }

  func testCRFEstimateUsesEachEncodersOwnQualityScale() {
    let job = VideoJob(
      sourceFolder: source,
      sourceURL: URL(fileURLWithPath: "/Volumes/NAS/專案/source.mov"),
      relativePath: "source.mov",
      originalBytes: 1_000_000_000,
      metadata: VideoMetadata(duration: 60, width: 1_920, height: 1_080)
    )

    for encoder in [VideoEncoder.h264X264, .hevcX265, .av1SVT] {
      let estimates = EncodingRecipe.allCases.map { recipe -> Int64 in
        var settings = CompressionSettings()
        settings.videoEncoder = encoder
        settings.apply(recipe)
        return ArchiveEstimator.estimatedOutputBytes(for: job, settings: settings)
      }
      XCTAssertGreaterThan(estimates[0], estimates[1])
      XCTAssertGreaterThan(estimates[1], estimates[2])
    }

    var x264 = CompressionSettings()
    x264.videoEncoder = .h264X264
    x264.apply(.balanced)
    var x265 = CompressionSettings()
    x265.apply(.balanced)
    var av1 = CompressionSettings()
    av1.videoEncoder = .av1SVT
    av1.apply(.balanced)
    XCTAssertGreaterThan(
      ArchiveEstimator.estimatedOutputBytes(for: job, settings: x264),
      ArchiveEstimator.estimatedOutputBytes(for: job, settings: x265))
    XCTAssertGreaterThan(
      ArchiveEstimator.estimatedOutputBytes(for: job, settings: x265),
      ArchiveEstimator.estimatedOutputBytes(for: job, settings: av1))
  }

  func testHDRIsSelectedForAutomaticMain10Output() {
    let metadata = VideoMetadata(
      duration: 10,
      width: 3_840,
      height: 2_160,
      codec: "hevc",
      pixelFormat: "yuv420p10le",
      colorTransfer: "smpte2084",
      colorPrimaries: "bt2020"
    )
    let job = VideoJob(
      sourceFolder: source,
      sourceURL: URL(fileURLWithPath: "/Volumes/NAS/專案/hdr.mov"),
      relativePath: "hdr.mov",
      originalBytes: 1_000,
      metadata: metadata
    )
    XCTAssertTrue(metadata.isHDR)
    XCTAssertTrue(job.isSelected)
    XCTAssertTrue(job.message?.contains("Main10") == true)
  }

  func testNestedOutputPathStaysUnderOutputRoot() {
    let job = VideoJob(
      sourceFolder: source,
      sourceURL: URL(fileURLWithPath: "/Volumes/NAS/專案/第一天/clip.mov"),
      relativePath: "第一天/clip.mov",
      originalBytes: 1_000
    )
    let root = URL(fileURLWithPath: "/Volumes/NAS-Output/專案", isDirectory: true)
    let output = OutputPathBuilder.finalURL(for: job, root: root, settings: CompressionSettings())
    XCTAssertEqual(output.path, "/Volumes/NAS-Output/專案/第一天/clip_mov_1920x1080max_h265_crf22.mp4")
    XCTAssertTrue(
      OutputPathBuilder.partialURL(for: output).lastPathComponent.contains(
        "videocompressor-partial"))
  }

  func testCentralizedSourcesGetIndependentRoots() {
    let centralized = URL(fileURLWithPath: "/Volumes/Archive", isDirectory: true)
    let first = SourceFolder(
      url: URL(fileURLWithPath: "/Volumes/A/Project", isDirectory: true), outputName: "Project")
    let second = SourceFolder(
      url: URL(fileURLWithPath: "/Volumes/B/Project", isDirectory: true), outputName: "Project_2")
    XCTAssertEqual(
      OutputPathBuilder.destinationRoot(
        for: first, strategy: .centralized, centralizedRoot: centralized)?.path,
      "/Volumes/Archive/Project_壓縮完成"
    )
    XCTAssertEqual(
      OutputPathBuilder.destinationRoot(
        for: second, strategy: .centralized, centralizedRoot: centralized)?.path,
      "/Volumes/Archive/Project_2_壓縮完成"
    )
  }

  func testProjectOutputRootsDescribeEveryCompressionState() {
    let source = SourceFolder(
      url: URL(fileURLWithPath: "/Volumes/Source/Project", isDirectory: true),
      outputName: "Project"
    )
    let root = URL(fileURLWithPath: "/Volumes/Archive", isDirectory: true)

    XCTAssertEqual(
      OutputPathBuilder.destinationRoot(
        for: source, strategy: .centralized, centralizedRoot: root, state: .compressing)?.path,
      "/Volumes/Archive/Project_壓縮中"
    )
    XCTAssertEqual(
      OutputPathBuilder.destinationRoot(
        for: source, strategy: .centralized, centralizedRoot: root, state: .paused)?.path,
      "/Volumes/Archive/Project_壓縮暫停"
    )
    XCTAssertEqual(
      OutputPathBuilder.destinationRoot(
        for: source, strategy: .centralized, centralizedRoot: root, state: .failed)?.path,
      "/Volumes/Archive/Project_壓縮失敗"
    )
    XCTAssertEqual(
      OutputPathBuilder.destinationRoot(
        for: source, strategy: .centralized, centralizedRoot: root, state: .completed)?.path,
      "/Volumes/Archive/Project_壓縮完成"
    )
  }

  func testOutputStrategyDescriptionsExplainCompleteProjectPlacement() {
    XCTAssertEqual(OutputStrategy.alongside.displayName, "原專案旁")
    XCTAssertEqual(
      OutputStrategy.alongside.detail,
      "在原專案的母資料夾，新增資料夾儲存完整專案檔案（包含壓縮後內容與無法壓縮內容）"
    )
    XCTAssertTrue(OutputStrategy.centralized.detail.contains("為每個原專案新增獨立資料夾"))
    XCTAssertTrue(OutputStrategy.centralized.detail.contains("壓縮後內容與無法壓縮內容"))
  }

  @MainActor
  func testCancelRunningPausedQueueDrainsBeforeFinishing() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("cancel-running-\(UUID())")
    let input = root.appendingPathComponent("Project")
    try fm.createDirectory(at: input, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let source = SourceFolder(url: input)
    let file = input.appendingPathComponent("notes.docx")
    try Data([1, 2, 3]).write(to: file)
    var job = VideoJob(sourceFolder: source, sourceURL: file, relativePath: "notes.docx", originalBytes: 3)
    job.mediaRole = .projectFile
    let store = CompressorStore(sessionURL: root.appendingPathComponent("session.json"))
    let second = SourceFolder(url: root.appendingPathComponent("Second"))
    try fm.createDirectory(at: second.url, withIntermediateDirectories: true)
    let secondFile = second.url.appendingPathComponent("notes.docx")
    try Data([4, 5, 6]).write(to: secondFile)
    var secondJob = VideoJob(sourceFolder: second, sourceURL: secondFile, relativePath: "notes.docx", originalBytes: 3)
    secondJob.mediaRole = .projectFile
    store.sourceFolders = [source, second]
    store.jobs = [job, secondJob]
    store.start()
    XCTAssertTrue(store.isRunning)
    let outputs = store.sourceFolders.flatMap {
      OutputPathBuilder.stateRoots(for: $0, strategy: .alongside, centralizedRoot: nil).values
    }
    XCTAssertEqual(outputs.filter { fm.fileExists(atPath: $0.path) }.count, 2)
    store.pause()
    store.cancelArchive(.deleteGenerated)
    XCTAssertTrue(store.isStopping)
    XCTAssertFalse(store.canResume)
    for _ in 0..<200 where store.isRunning { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertTrue(fm.fileExists(atPath: secondFile.path))
    XCTAssertFalse(outputs.contains { fm.fileExists(atPath: $0.path) })
    XCTAssertFalse(store.isRunning)
    XCTAssertFalse(store.isStopping)
    XCTAssertFalse(store.isPaused)
    XCTAssertEqual(store.jobs[0].state, .cancelled)
    XCTAssertTrue(fm.fileExists(atPath: file.path))
    XCTAssertNil(store.jobs[0].outputURL)
  }

  @MainActor
  func testCancelArchiveRefusesToDeleteSourceOrUnrelatedOutput() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("cancel-safety-\(UUID())")
    let input = root.appendingPathComponent("Project")
    try fm.createDirectory(at: input, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let source = SourceFolder(url: input)
    let file = input.appendingPathComponent("source.docx")
    try Data([1, 2, 3]).write(to: file)
    var job = VideoJob(sourceFolder: source, sourceURL: file, relativePath: "source.docx", originalBytes: 3)
    job.state = .paused
    job.outputURL = file
    let store = CompressorStore(sessionURL: root.appendingPathComponent("session.json"))
    store.sourceFolders = [source]
    store.jobs = [job]
    store.cancelArchive(.deleteGenerated)
    XCTAssertTrue(fm.fileExists(atPath: file.path))
    XCTAssertNotNil(store.alertMessage)
    XCTAssertEqual(store.jobs[0].outputURL, file)
  }

  @MainActor
  func testCancelPausedArchiveDeletesOnlyOwnedOutputsAndPersistsCancellation() throws {
    try verifyPausedArchiveCancellation(.deleteGenerated)
  }

  @MainActor
  func testCancelPausedArchiveKeepsCompletedFilesAndRemovesPartialFiles() throws {
    try verifyPausedArchiveCancellation(.keepCompleted)
  }

  @MainActor
  private func verifyPausedArchiveCancellation(_ choice: ArchiveCancellationChoice) throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("cancel-\(UUID())", isDirectory: true)
    let input = root.appendingPathComponent("Project", isDirectory: true)
    let session = root.appendingPathComponent("session.json")
    try fm.createDirectory(at: input, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let source = SourceFolder(url: input)
    let output = try XCTUnwrap(OutputPathBuilder.destinationRoot(for: source, strategy: .alongside, centralizedRoot: nil, state: .paused))
    try fm.createDirectory(at: output, withIntermediateDirectories: true)
    var completed = VideoJob(sourceFolder: source, sourceURL: input.appendingPathComponent("done.docx"), relativePath: "done.docx", originalBytes: 3)
    completed.state = .completed
    completed.outputURL = output.appendingPathComponent("done.docx")
    completed.outputBytes = 3
    var paused = VideoJob(sourceFolder: source, sourceURL: input.appendingPathComponent("pending.docx"), relativePath: "pending.docx", originalBytes: 3)
    paused.state = .paused
    paused.mediaRole = .projectFile
    let partial = OutputPathBuilder.partialURL(for: output.appendingPathComponent("pending.docx"))
    let unrelated = output.appendingPathComponent("user-notes.txt")
    let report = output.appendingPathComponent("媒體專案壓縮報告.json")
    for url in [completed.sourceURL, paused.sourceURL, completed.outputURL!, partial, unrelated, report] {
      try Data([1, 2, 3]).write(to: url)
    }
    try CompressionSessionPersistence(fileURL: session).save(CompressionSession(sourceFolders: [source], outputStrategy: .alongside, centralizedOutputFolder: nil, jobs: [completed, paused], settings: CompressionSettings(), generatedReportURLs: [report]))
    let store = CompressorStore(sessionURL: session)
    store.cancelArchive(choice)
    XCTAssertFalse(store.isRunning)
    XCTAssertFalse(store.hasPausedJobs)
    XCTAssertFalse(store.isPaused)
    XCTAssertNil(store.alertMessage)
    XCTAssertEqual(store.jobs[1].state, .cancelled)
    XCTAssertTrue(fm.fileExists(atPath: completed.sourceURL.path))
    XCTAssertTrue(fm.fileExists(atPath: paused.sourceURL.path))
    let currentRoot = try XCTUnwrap(OutputPathBuilder.destinationRoot(for: source, strategy: .alongside, centralizedRoot: nil, state: choice == .keepCompleted ? .failed : .paused))
    XCTAssertTrue(fm.fileExists(atPath: currentRoot.appendingPathComponent("user-notes.txt").path))
    XCTAssertFalse(fm.fileExists(atPath: OutputPathBuilder.partialURL(for: currentRoot.appendingPathComponent("pending.docx")).path))
    XCTAssertEqual(fm.fileExists(atPath: currentRoot.appendingPathComponent("done.docx").path), choice == .keepCompleted)
    XCTAssertEqual(fm.fileExists(atPath: currentRoot.appendingPathComponent("媒體專案壓縮報告.json").path), choice == .keepCompleted)
    let restored = CompressorStore(sessionURL: session)
    XCTAssertFalse(restored.hasPausedJobs)
    XCTAssertEqual(restored.jobs[1].state, .cancelled)
    XCTAssertEqual(restored.jobs[0].state, choice == .keepCompleted ? .completed : .cancelled)
  }

  @MainActor
  func testOutputFolderStateTransitionRenamesFolderAndPersistedOutputURL() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("output-state-\(UUID().uuidString)", isDirectory: true)
    let sourceURL = root.appendingPathComponent("Project", isDirectory: true)
    let sessionURL = root.appendingPathComponent("session.json")
    try FileManager.default.createDirectory(at: sourceURL, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let source = SourceFolder(url: sourceURL)
    let completedRoot = try XCTUnwrap(
      OutputPathBuilder.destinationRoot(
        for: source, strategy: .alongside, centralizedRoot: nil, state: .completed)
    )
    let outputURL = completedRoot.appendingPathComponent("clip.mp4")
    try FileManager.default.createDirectory(at: completedRoot, withIntermediateDirectories: true)
    try Data([1, 2, 3]).write(to: outputURL)

    var job = VideoJob(
      sourceFolder: source,
      sourceURL: sourceURL.appendingPathComponent("clip.mov"),
      relativePath: "clip.mov",
      originalBytes: 10
    )
    job.state = .completed
    job.outputURL = outputURL

    let store = CompressorStore(sessionURL: sessionURL)
    store.sourceFolders = [source]
    store.jobs = [job]
    try store.transitionOutputFolders(
      for: Set([source.id]),
      to: .paused,
      createIfMissing: false
    )

    let pausedRoot = try XCTUnwrap(
      OutputPathBuilder.destinationRoot(
        for: source, strategy: .alongside, centralizedRoot: nil, state: .paused)
    )
    XCTAssertFalse(FileManager.default.fileExists(atPath: completedRoot.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: pausedRoot.path))
    XCTAssertEqual(store.jobs[0].outputURL, pausedRoot.appendingPathComponent("clip.mp4"))
  }

  func testScannerDeduplicatesOverlappingBatchSourcesAndExcludesOutputs() async throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("video-scanner-\(UUID().uuidString)", isDirectory: true)
    let project = root.appendingPathComponent("Project", isDirectory: true)
    let dayOne = project.appendingPathComponent("Day1", isDirectory: true)
    let output = root.appendingPathComponent("Project_壓縮完成", isDirectory: true)
    try FileManager.default.createDirectory(at: dayOne, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    try Data([0, 1, 2]).write(to: dayOne.appendingPathComponent("clip.mov"))
    try Data([0, 1, 2]).write(to: output.appendingPathComponent("old.mp4"))
    defer { try? FileManager.default.removeItem(at: root) }

    let sources = [SourceFolder(url: project), SourceFolder(url: dayOne)]
    let discovered = try await VideoScanner.discover(sources: sources, excluding: [output])
    XCTAssertEqual(discovered.count, 1)
    XCTAssertEqual(discovered.first?.url.lastPathComponent, "clip.mov")
  }

  func testAdvancedSettingsProduceExpectedFFmpegArguments() {
    var settings = CompressionSettings()
    settings.resolution = .qhd
    settings.videoEncoder = .hevcX265
    settings.rateControl = .constantQuality
    settings.crf = 22
    settings.speed = .quality
    settings.pixelFormat = .yuv420p10
    settings.container = .mkv
    settings.audioCodec = .opus
    settings.audioBitrateKbps = 192
    settings.frameRate = .fps23976
    settings.deinterlace = .bwdif

    let arguments = FFmpegService().transcodeArguments(
      input: URL(fileURLWithPath: "/tmp/in.mov"),
      output: URL(fileURLWithPath: "/tmp/out.mkv"),
      settings: settings,
      inputMetadata: VideoMetadata(
        pixelFormat: "yuv420p10le",
        colorTransfer: "bt709",
        colorPrimaries: "bt709",
        colorMatrix: "bt709",
        colorRange: "pc",
        audioStreamCount: 2,
        subtitleStreamCount: 1)
    )

    XCTAssertTrue(arguments.contains("libx265"))
    XCTAssertTrue(arguments.contains("22"))
    XCTAssertTrue(arguments.contains("slow"))
    XCTAssertTrue(arguments.contains("yuv420p10le"))
    XCTAssertTrue(arguments.contains("libopus"))
    XCTAssertTrue(arguments.contains("24000/1001"))
    XCTAssertTrue(arguments.contains(where: { $0.contains("bwdif") && $0.contains("2560") }))
    XCTAssertTrue(arguments.contains(where: { $0.contains("lanczos") }))
    XCTAssertTrue(arguments.contains("-color_range"))
    XCTAssertTrue(arguments.contains("pc"))
    XCTAssertTrue(arguments.contains("-color_trc"))
    XCTAssertTrue(arguments.contains("0:s?"))
  }

  func testCPUFrameRateInterpolatesAndPreservesSourceVFRByDefault() {
    var settings = CompressionSettings()
    settings.resolution = .source
    let source = VideoMetadata(width: 1920, height: 1080, pixelFormat: "yuv420p10le", frameRate: 29.97, fieldOrder: "progressive")
    let input = URL(fileURLWithPath: "/tmp/input.mp4"), output = URL(fileURLWithPath: "/tmp/output.mkv")
    let service = FFmpegService()
    let original = service.transcodeArguments(input: input, output: output, settings: settings, inputMetadata: source)
    XCTAssertTrue(original.contains("passthrough"))
    XCTAssertFalse(original.contains("-r"))
    settings.frameRate = .fps5994
    let converted = service.transcodeArguments(input: input, output: output, settings: settings, inputMetadata: source)
    XCTAssertTrue(converted.contains("framerate=fps=60000/1001"))
    XCTAssertTrue(converted.contains("passthrough"))
    XCTAssertFalse(converted.contains("-r"))
  }

  func testCPUFrameRateRequiresDeinterlacingInterlacedSources() {
    var settings = CompressionSettings()
    settings.resolution = .source
    settings.frameRate = .fps60
    let source = VideoMetadata(width: 1920, height: 1080, pixelFormat: "yuv420p", fieldOrder: "tt")
    XCTAssertTrue(source.isInterlaced)
    XCTAssertFalse(FFmpegService.canUseCPUFrameRate(settings: settings, input: source))
    settings.deinterlace = .bwdif
    let args = FFmpegService().transcodeArguments(input: URL(fileURLWithPath: "/tmp/input.mp4"), output: URL(fileURLWithPath: "/tmp/output.mkv"), settings: settings, inputMetadata: source)
    XCTAssertTrue(args.contains("bwdif=mode=send_frame:parity=auto:deint=all,framerate=fps=60"))
  }

  func testFrameEffectsNeutralAndDisabledSettingsDoNotProcessFrames() {
    var settings = CompressionSettings()
    settings.resolution = .source
    var effects = VideoFrameEffects(); effects.enabled = true; settings.frameEffects = effects
    let source = VideoMetadata(width: 1920, height: 1080, pixelFormat: "yuv420p")
    XCTAssertFalse(FFmpegService.canUseCPUEffects(settings: settings, input: source))
    effects.exposure = 1; effects.enabled = false; settings.frameEffects = effects
    XCTAssertFalse(FFmpegService.canUseCPUEffects(settings: settings, input: source))
    effects.enabled = true; settings.frameEffects = effects
    XCTAssertTrue(settings.validationErrors.isEmpty)
    let tagged = VideoMetadata(width: 1920, height: 1080, pixelFormat: "yuv420p",
      colorTransfer: "bt709", colorPrimaries: "bt709", colorMatrix: "bt709", colorRange: "tv")
    XCTAssertTrue(FFmpegService.canUseCPUEffects(settings: settings, input: tagged))
    let args = FFmpegService().transcodeArguments(input: URL(fileURLWithPath: "/tmp/input.mp4"),
      output: URL(fileURLWithPath: "/tmp/output.mp4"), settings: settings, inputMetadata: tagged)
    XCTAssertTrue(args.contains(where: { $0.contains("geq=lum=") }))
    XCTAssertTrue(args.contains("libx265"))
    XCTAssertFalse(FFmpegService.canUseCPUEffects(settings: settings, input: source))
    effects.exposure = .nan; settings.frameEffects = effects
    XCTAssertFalse(effects.valuesAreValid)
    XCTAssertTrue(settings.validationErrors.contains("畫面調整數值超出支援範圍。"))
  }

  func testFrameEffectsLegacySettingsAndRoundTrip() throws {
    var settings = CompressionSettings()
    let json = try JSONEncoder().encode(settings)
    var object = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
    object.removeValue(forKey: "frameEffects")
    let legacy = try JSONDecoder().decode(CompressionSettings.self, from: JSONSerialization.data(withJSONObject: object))
    XCTAssertNil(legacy.frameEffects)
    var effects = VideoFrameEffects(); effects.enabled = true; effects.blur = 0.7; effects.sharpen = 1.2
    settings.frameEffects = effects
    let decoded = try JSONDecoder().decode(CompressionSettings.self, from: JSONEncoder().encode(settings))
    XCTAssertEqual(decoded.frameEffects, effects)
  }

  func testArchiveRecipeUsesSoftwareEncodingAndAutoDeinterlaces() throws {
    var settings = CompressionSettings()
    settings.apply(.balanced)

    let sony = VideoMetadata(width: 3840, height: 2160, codec: "hevc", pixelFormat: "yuv422p10le")
    let sonyJob = VideoJob(sourceFolder: source, sourceURL: URL(fileURLWithPath: "/tmp/sony.mp4"),
      relativePath: "sony.mp4", originalBytes: 1_000_000, metadata: sony,
      mediaRole: .cameraOriginal, classificationReason: "camera")
    let sonyPlan = try XCTUnwrap(SmartCompressionPlanner.plan(for: sonyJob, baseSettings: settings).videoSettings)
    XCTAssertEqual(sonyPlan.videoEncoder, .hevcX265)
    XCTAssertEqual(sonyPlan.crf, 20)

    let ordinary = VideoMetadata(width: 3840, height: 2160, codec: "hevc", pixelFormat: "yuv420p",
      fieldOrder: "progressive")
    let ordinaryJob = VideoJob(sourceFolder: source, sourceURL: URL(fileURLWithPath: "/tmp/ordinary.mp4"),
      relativePath: "ordinary.mp4", originalBytes: 1_000_000, metadata: ordinary,
      mediaRole: .cameraOriginal, classificationReason: "camera")
    let ordinaryPlan = try XCTUnwrap(SmartCompressionPlanner.plan(for: ordinaryJob, baseSettings: settings).videoSettings)
    XCTAssertEqual(ordinaryPlan.crf, 20)

    var interlaced = ordinary
    interlaced.fieldOrder = "tt"
    let interlacedJob = VideoJob(sourceFolder: source, sourceURL: URL(fileURLWithPath: "/tmp/interlaced.mp4"),
      relativePath: "interlaced.mp4", originalBytes: 1_000_000, metadata: interlaced,
      mediaRole: .cameraOriginal, classificationReason: "camera")
    let interlacedPlan = try XCTUnwrap(SmartCompressionPlanner.plan(for: interlacedJob, baseSettings: settings).videoSettings)
    XCTAssertEqual(interlacedPlan.deinterlace, .bwdif)
  }

  func testLegacyResearchSettingsStillDecode() throws {
    var settings = CompressionSettings()
    settings.apply(.highQuality)
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    let encoded = try encoder.encode(settings)
    var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    legacy["enableMetalSoftwareScaling"] = true
    let decoded = try JSONDecoder().decode(CompressionSettings.self, from: JSONSerialization.data(withJSONObject: legacy))
    XCTAssertEqual(try encoder.encode(decoded), encoded)
  }

  func testFFmpegFastStartIsOptInForFasterArchiveFinalization() {
    var settings = CompressionSettings()
    settings.videoEncoder = .hevcX265
    settings.container = .mp4
    let service = FFmpegService()
    let input = URL(fileURLWithPath: "/tmp/in.mov")
    let output = URL(fileURLWithPath: "/tmp/out.mp4")

    let archiveArguments = service.transcodeArguments(
      input: input,
      output: output,
      settings: settings,
      inputMetadata: VideoMetadata()
    )
    XCTAssertFalse(archiveArguments.contains("+faststart"))

    settings.optimizeForNetworkUse = true
    let streamingArguments = service.transcodeArguments(
      input: input,
      output: output,
      settings: settings,
      inputMetadata: VideoMetadata()
    )
    XCTAssertTrue(streamingArguments.contains("+faststart"))
  }

  func testNetworkOutputStagingOnlyTargetsKnownRemoteVolumes() async throws {
    XCTAssertTrue(
      NetworkOutputStaging.shouldStage(enabled: true, destinationIsLocal: false)
    )
    XCTAssertFalse(
      NetworkOutputStaging.shouldStage(enabled: true, destinationIsLocal: true)
    )
    XCTAssertFalse(
      NetworkOutputStaging.shouldStage(enabled: true, destinationIsLocal: nil)
    )
    XCTAssertFalse(
      NetworkOutputStaging.shouldStage(enabled: false, destinationIsLocal: false)
    )

    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("network-stage-copy-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("source.mp4")
    let destination = root.appendingPathComponent("destination.partial")
    let payload = Data(repeating: 0xA5, count: 16_384)
    let progress = ProgressRecorder()
    try payload.write(to: source)

    try await NetworkOutputStaging.copyAndVerify(
      from: source,
      to: destination,
      expectedBytes: Int64(payload.count),
      progress: { progress.record($0) }
    )
    XCTAssertEqual(try Data(contentsOf: destination), payload)
    XCTAssertEqual(progress.values.last, 1)
  }

  func testNetworkStagingStreamsLargeCopyAndDetectsChangedSource() async throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("network-stage-large-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("source.mov")
    let destination = root.appendingPathComponent("destination.partial")
    let payload = Data(repeating: 0x6D, count: 9 * 1_024 * 1_024 + 17)
    try payload.write(to: source)
    try await NetworkOutputStaging.copyAndVerify(
      from: source, to: destination, expectedBytes: Int64(payload.count)
    )
    XCTAssertEqual(try Data(contentsOf: destination), payload)
    do {
      try await NetworkOutputStaging.copyAndVerify(
        from: source,
        to: root.appendingPathComponent("unexpected.partial"),
        expectedBytes: Int64(payload.count - 1)
      )
      XCTFail("changed source size must be rejected")
    } catch NetworkOutputStagingError.sourceSizeChanged(let expected, let actual) {
      XCTAssertEqual(expected, Int64(payload.count - 1))
      XCTAssertEqual(actual, Int64(payload.count))
    }
  }

  func testDefaultProfileUsesX265CPUQualityPipeline() {
    let settings = CompressionSettings()
    XCTAssertEqual(settings.videoEncoder, .hevcX265)
    XCTAssertEqual(settings.qualityRecipe, .balanced)
    XCTAssertEqual(settings.crf, 22)
    XCTAssertEqual(settings.speed, .balanced)
    XCTAssertFalse(settings.enableHardwareDecodeAndFilters)
    XCTAssertEqual(settings.pixelFormat, .automatic)
    XCTAssertTrue(settings.hardwarePipelineSummary.contains("純 CPU"))

    let arguments = FFmpegService().transcodeArguments(
      input: URL(fileURLWithPath: "/tmp/in.mov"),
      output: URL(fileURLWithPath: "/tmp/out.mp4"),
      settings: settings,
      inputMetadata: VideoMetadata()
    )
    XCTAssertTrue(arguments.contains("libx265"))
    XCTAssertTrue(arguments.contains("22"))
    XCTAssertTrue(arguments.contains("medium"))
    XCTAssertFalse(arguments.contains("hevc_videotoolbox"))
    XCTAssertFalse(arguments.contains("-allow_sw"))
  }

  func testBuiltInHardwareEncoderRemainsAvailableAsManualFallback() {
    let native = NativeMediaService()
    XCTAssertNotNil(native.metalDevice)
    XCTAssertTrue(
      native.hardwareEncoderVerified, "VideoToolbox must report an actual hardware HEVC encoder")
    XCTAssertTrue(
      native.hardwareMain10EncoderVerified,
      "VideoToolbox must report an actual hardware HEVC Main10 encoder")
    XCTAssertTrue((1...4).contains(native.recommendedParallelEncoderSessions))
  }

  func testQuickRecipesUseCodecAwareCRFAndSafePresets() {
    let expectedCRF: [VideoEncoder: [Int]] = [
      .h264X264: [18, 21, 24],
      .hevcX265: [18, 22, 26],
      .av1SVT: [25, 30, 35],
    ]
    let recipes: [EncodingRecipe] = [.highQuality, .balanced, .spaceSaver]

    for encoder in [VideoEncoder.h264X264, .hevcX265, .av1SVT] {
      for (index, recipe) in recipes.enumerated() {
        var settings = CompressionSettings()
        settings.videoEncoder = encoder
        settings.apply(recipe)
        XCTAssertEqual(settings.videoEncoder, encoder)
        XCTAssertEqual(settings.qualityRecipe, recipe)
        XCTAssertEqual(settings.crf, expectedCRF[encoder]?[index])
        XCTAssertEqual(settings.speed, .balanced)
        XCTAssertFalse(settings.enableHardwareDecodeAndFilters)
        XCTAssertEqual(settings.pixelFormat, .automatic)
      }
    }

    XCTAssertEqual(EncodingSpeed.fastest.ffmpegPreset(for: .av1SVT), "9")
    XCTAssertEqual(EncodingSpeed.fast.ffmpegPreset(for: .av1SVT), "8")
    XCTAssertEqual(EncodingSpeed.balanced.ffmpegPreset(for: .av1SVT), "6")
    XCTAssertEqual(EncodingSpeed.quality.ffmpegPreset(for: .av1SVT), "4")
    XCTAssertEqual(EncodingSpeed.maximumQuality.ffmpegPreset(for: .av1SVT), "2")
  }

  func testSwitchingEncoderKeepsSelectedQualityTier() async {
    await MainActor.run {
      let sessionURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("encoder-choice-\(UUID()).json")
      defer { try? FileManager.default.removeItem(at: sessionURL) }
      let store = CompressorStore(sessionURL: sessionURL)
      store.applyRecipe(.spaceSaver)
      store.selectVideoEncoder(.h264X264)
      XCTAssertEqual(store.settings.qualityRecipe, .spaceSaver)
      XCTAssertEqual(store.settings.crf, 24)

      store.selectVideoEncoder(.av1SVT)
      XCTAssertEqual(store.settings.crf, 35)

      var effects = VideoFrameEffects()
      effects.enabled = true
      effects.exposure = 0.5
      store.settings.frameEffects = effects
      store.settings.frameRate = .fps60
      store.settings.resourceUsageMode = .maximum
      store.settings.parallelJobs = .four
      store.applyRecipe(.highQuality)
      XCTAssertEqual(store.settings.videoEncoder, .hevcX265)
      XCTAssertEqual(store.settings.crf, 18)
      XCTAssertEqual(store.settings.speed, .balanced)
      XCTAssertEqual(store.settings.frameRate, .source)
      XCTAssertNil(store.settings.frameEffects)
      XCTAssertEqual(store.settings.resourceUsageMode, .maximum)
      XCTAssertEqual(store.settings.parallelJobs, .four)
    }
  }

  func testSVTAV1UsesSubjectiveTune() {
    var settings = CompressionSettings()
    settings.videoEncoder = .av1SVT
    settings.apply(.balanced)
    settings.container = .mkv
    let arguments = FFmpegService().transcodeArguments(
      input: URL(fileURLWithPath: "/tmp/in.mov"),
      output: URL(fileURLWithPath: "/tmp/out.mkv"),
      settings: settings,
      inputMetadata: VideoMetadata()
    )
    XCTAssertTrue(arguments.contains("libsvtav1"))
    XCTAssertTrue(arguments.contains("tune=0"))
    XCTAssertTrue(arguments.contains("30"))
    XCTAssertTrue(arguments.contains("6"))
  }

  func testTenBitSourceIsSelectedForAutomaticMain10Archive() {
    let metadata = VideoMetadata(codec: "hevc", pixelFormat: "native-10-bit")
    let job = VideoJob(
      sourceFolder: source,
      sourceURL: URL(fileURLWithPath: "/Volumes/NAS/專案/ten-bit.mov"),
      relativePath: "ten-bit.mov",
      originalBytes: 1_000,
      metadata: metadata
    )
    XCTAssertTrue(metadata.isHigherThanEightBit)
    XCTAssertTrue(job.isSelected)
    XCTAssertTrue(job.message?.contains("Main10") == true)
  }

  func testCPUDefaultNeverSilentlyFallsBackWithoutFFmpeg() async {
    await MainActor.run {
      let sessionURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("cpu-default-session-\(UUID().uuidString).json")
      defer { try? FileManager.default.removeItem(at: sessionURL) }
      let store = CompressorStore(
        ffmpeg: FFmpegService(searchDirectories: []),
        sessionURL: sessionURL
      )
      XCTAssertFalse(store.ffmpeg.isAvailable)
      XCTAssertTrue(store.nativeMedia.isAvailable)
      XCTAssertEqual(store.settings.videoEncoder, .hevcX265)
      XCTAssertEqual(store.availableVideoEncoders, VideoEncoder.allCases)
      XCTAssertFalse(store.canUseSelectedEncoder)
      store.selectVideoEncoder(.hevcVideoToolbox)
      XCTAssertTrue(store.canUseSelectedEncoder)
    }
  }

  func testNativeApplePipelineIntegration() async throws {
    guard ProcessInfo.processInfo.environment["RUN_NATIVE_INTEGRATION"] == "1" else {
      throw XCTSkip("Set RUN_NATIVE_INTEGRATION=1 to run the native Apple pipeline test")
    }
    let fixtureBuilder = FFmpegService()
    guard let ffmpegURL = fixtureBuilder.ffmpegURL else {
      throw XCTSkip("FFmpeg is used only to create the synthetic test fixture")
    }
    let native = NativeMediaService()
    XCTAssertTrue(native.isAvailable)

    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("native-video-integration-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let input = root.appendingPathComponent("source.mp4")
    let output = root.appendingPathComponent("output.mp4")

    let generator = Process()
    generator.executableURL = ffmpegURL
    generator.arguments = [
      "-hide_banner", "-loglevel", "error", "-y",
      "-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=30",
      "-f", "lavfi", "-i", "sine=frequency=1000:sample_rate=48000",
      "-t", "2", "-c:v", "libx264", "-preset", "ultrafast",
      "-pix_fmt", "yuv420p", "-c:a", "aac", input.path,
    ]
    try generator.run()
    generator.waitUntilExit()
    XCTAssertEqual(generator.terminationStatus, 0)

    let metadata = try await native.probe(input)
    let sourceFolder = SourceFolder(url: root)
    let job = VideoJob(
      sourceFolder: sourceFolder,
      sourceURL: input,
      relativePath: input.lastPathComponent,
      originalBytes: 100_000_000,
      metadata: metadata
    )
    var settings = CompressionSettings()
    settings.videoEncoder = .hevcVideoToolbox
    settings.resolution = .custom
    settings.customLongEdge = 640
    settings.customShortEdge = 360
    settings.hardwareQuality = 60
    try await native.transcode(
      input: input,
      output: output,
      settings: settings,
      inputMetadata: metadata,
      duration: metadata.duration,
      progress: { _ in }
    )
    let result = try await native.validate(output: output, against: job, settings: settings)
    XCTAssertEqual(result.codec, "hevc")
    XCTAssertEqual(result.width, 640)
    XCTAssertEqual(result.height, 360)
    XCTAssertEqual(result.audioStreamCount, 1)

    let rotatedInput = root.appendingPathComponent("source-rotated.mp4")
    let rotatedOutput = root.appendingPathComponent("output-rotated.mp4")
    let rotator = Process()
    rotator.executableURL = ffmpegURL
    rotator.arguments = [
      "-hide_banner", "-loglevel", "error", "-y",
      "-display_rotation:v:0", "90", "-i", input.path,
      "-c", "copy", rotatedInput.path,
    ]
    try rotator.run()
    rotator.waitUntilExit()
    XCTAssertEqual(rotator.terminationStatus, 0)

    let rotatedMetadata = try await native.probe(rotatedInput)
    XCTAssertEqual(abs(rotatedMetadata.rotationDegrees ?? 0), 90)
    var rotatedSettings = settings
    rotatedSettings.customLongEdge = 320
    rotatedSettings.customShortEdge = 180
    try await native.transcode(
      input: rotatedInput,
      output: rotatedOutput,
      settings: rotatedSettings,
      inputMetadata: rotatedMetadata,
      duration: rotatedMetadata.duration,
      progress: { _ in }
    )
    let rotatedResult = try await native.probe(rotatedOutput)
    XCTAssertEqual(rotatedResult.width, 180)
    XCTAssertEqual(rotatedResult.height, 320)
    XCTAssertNil(rotatedResult.rotationDegrees)
  }

  func testNativeAppleMain10HDRPipelineIntegration() async throws {
    guard ProcessInfo.processInfo.environment["RUN_NATIVE_INTEGRATION"] == "1" else {
      throw XCTSkip("Set RUN_NATIVE_INTEGRATION=1 to run the native Apple pipeline test")
    }
    guard let ffmpegURL = FFmpegService().ffmpegURL else {
      throw XCTSkip("FFmpeg is used only to create the synthetic test fixture")
    }
    let native = NativeMediaService()
    XCTAssertTrue(native.hardwareMain10EncoderVerified)

    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("native-main10-integration-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let input = root.appendingPathComponent("source-hdr10.mp4")
    let output = root.appendingPathComponent("output-hdr10.mp4")

    let generator = Process()
    generator.executableURL = ffmpegURL
    generator.arguments = [
      "-hide_banner", "-loglevel", "error", "-y",
      "-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=30",
      "-t", "1", "-vf", "format=yuv420p10le",
      "-c:v", "libx265", "-preset", "ultrafast",
      "-x265-params", "log-level=error:colorprim=9:transfer=16:colormatrix=9",
      "-pix_fmt", "yuv420p10le",
      "-color_primaries", "bt2020", "-color_trc", "smpte2084",
      "-colorspace", "bt2020nc", "-tag:v", "hvc1", input.path,
    ]
    try generator.run()
    generator.waitUntilExit()
    XCTAssertEqual(generator.terminationStatus, 0)

    let metadata = try await native.probe(input)
    XCTAssertTrue(metadata.isHigherThanEightBit)
    XCTAssertTrue(metadata.isHDR)
    let job = VideoJob(
      sourceFolder: SourceFolder(url: root),
      sourceURL: input,
      relativePath: input.lastPathComponent,
      originalBytes: 100_000_000,
      metadata: metadata
    )
    var settings = CompressionSettings()
    settings.videoEncoder = .hevcVideoToolbox
    settings.resolution = .custom
    settings.customLongEdge = 640
    settings.customShortEdge = 360
    settings.pixelFormat = .automatic
    try await native.transcode(
      input: input,
      output: output,
      settings: settings,
      inputMetadata: metadata,
      duration: metadata.duration,
      progress: { _ in }
    )
    let result = try await native.validate(output: output, against: job, settings: settings)
    XCTAssertEqual(result.codec, "hevc")
    XCTAssertEqual(result.width, 640)
    XCTAssertEqual(result.height, 360)
    XCTAssertTrue(result.isHigherThanEightBit)
    XCTAssertTrue(result.isHDR)
  }

  func testNativeRec709Main10ColorFidelityIntegration() async throws {
    guard ProcessInfo.processInfo.environment["RUN_NATIVE_COLOR_INTEGRATION"] == "1" else {
      throw XCTSkip("Set RUN_NATIVE_COLOR_INTEGRATION=1 to run the Rec.709 color fidelity test")
    }
    guard let ffmpegURL = FFmpegService().ffmpegURL else {
      throw XCTSkip("FFmpeg is used only to create or trim the test fixture")
    }

    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("native-rec709-color-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let input = root.appendingPathComponent("source-rec709-main10.mp4")

    let generator = Process()
    generator.executableURL = ffmpegURL
    if let sourcePath = ProcessInfo.processInfo.environment["NATIVE_COLOR_SOURCE"],
      FileManager.default.fileExists(atPath: sourcePath)
    {
      generator.arguments = [
        "-hide_banner", "-loglevel", "error", "-y",
        "-ss", "600", "-i", sourcePath, "-t", "2",
        "-map", "0:v:0", "-an", "-c:v", "copy", input.path,
      ]
    } else {
      generator.arguments = [
        "-hide_banner", "-loglevel", "error", "-y",
        "-f", "lavfi", "-i", "testsrc2=size=1920x1080:rate=30000/1001",
        "-t", "2", "-vf", "format=yuv420p10le",
        "-c:v", "libx265", "-preset", "ultrafast",
        "-x265-params", "log-level=error:colorprim=1:transfer=1:colormatrix=1",
        "-pix_fmt", "yuv420p10le", "-color_range", "tv",
        "-color_primaries", "bt709", "-color_trc", "bt709",
        "-colorspace", "bt709", "-tag:v", "hvc1", input.path,
      ]
    }
    try generator.run()
    generator.waitUntilExit()
    XCTAssertEqual(generator.terminationStatus, 0)

    let native = NativeMediaService()
    let metadata = try await native.probe(input)
    XCTAssertTrue(metadata.isHigherThanEightBit)
    XCTAssertTrue(metadata.colorTransfer?.lowercased().contains("709") == true)
    XCTAssertTrue(metadata.colorPrimaries?.lowercased().contains("709") == true)
    XCTAssertTrue(metadata.colorMatrix?.lowercased().contains("709") == true)
    let sourceStats = try await averageVideoComponents(input)

    for (name, resolution) in [("direct", ResolutionPreset.source), ("scaled", .hd)] {
      let output = root.appendingPathComponent("\(name)-rec709-main10.mp4")
      var settings = CompressionSettings()
      settings.videoEncoder = .hevcVideoToolbox
      settings.resolution = resolution
      settings.pixelFormat = .automatic
      settings.hardwareQuality = 100
      try await native.transcode(
        input: input,
        output: output,
        settings: settings,
        inputMetadata: metadata,
        duration: metadata.duration,
        progress: { _ in }
      )
      let outputMetadata = try await native.probe(output)
      XCTAssertTrue(outputMetadata.isHigherThanEightBit)
      XCTAssertTrue(outputMetadata.colorTransfer?.lowercased().contains("709") == true)
      XCTAssertTrue(outputMetadata.colorPrimaries?.lowercased().contains("709") == true)
      XCTAssertTrue(outputMetadata.colorMatrix?.lowercased().contains("709") == true)

      let outputStats = try await averageVideoComponents(output)
      print("\(name) source color stats: \(sourceStats); output: \(outputStats)")
      XCTAssertLessThan(abs(sourceStats.luma - outputStats.luma), 0.015)
      XCTAssertLessThan(abs(sourceStats.cb - outputStats.cb), 0.015)
      XCTAssertLessThan(abs(sourceStats.cr - outputStats.cr), 0.015)
    }
  }

  func testNative4KBalancedModeStressIntegration() async throws {
    guard ProcessInfo.processInfo.environment["RUN_NATIVE_STRESS"] == "1" else {
      throw XCTSkip("Set RUN_NATIVE_STRESS=1 to run the 4K resource-management stress test")
    }
    guard let ffmpegURL = FFmpegService().ffmpegURL else {
      throw XCTSkip("FFmpeg is used only to create the synthetic test fixture")
    }

    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("native-4k-stress-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let input = root.appendingPathComponent("source-4k60.mp4")
    let output = root.appendingPathComponent("output-4k-main10.mp4")

    let generator = Process()
    generator.executableURL = ffmpegURL
    generator.arguments = [
      "-hide_banner", "-loglevel", "error", "-y",
      "-f", "lavfi", "-i", "testsrc2=size=3840x2160:rate=60",
      "-t", "5", "-c:v", "libx264", "-preset", "ultrafast",
      "-pix_fmt", "yuv420p", input.path,
    ]
    try generator.run()
    generator.waitUntilExit()
    XCTAssertEqual(generator.terminationStatus, 0)

    let native = NativeMediaService()
    let metadata = try await native.probe(input)
    var settings = CompressionSettings()
    settings.videoEncoder = .hevcVideoToolbox
    settings.resolution = .source
    settings.pixelFormat = .yuv420p10
    settings.resourceUsageMode = .balanced
    let recorder = ProgressRecorder()

    try await native.transcode(
      input: input,
      output: output,
      settings: settings,
      inputMetadata: metadata,
      duration: metadata.duration,
      progress: recorder.record
    )

    let result = try await native.probe(output)
    XCTAssertEqual(result.codec, "hevc")
    XCTAssertEqual(result.width, 3_840)
    XCTAssertEqual(result.height, 2_160)
    XCTAssertTrue(result.isHigherThanEightBit)
    XCTAssertEqual(recorder.values.last, 1)
    XCTAssertLessThan(
      recorder.values.count, 60, "Progress must be coalesced instead of publishing every frame")
  }

  func testNative4KTo1080pPreprocessingBenchmark() async throws {
    guard ProcessInfo.processInfo.environment["RUN_NATIVE_BENCHMARK"] == "1" else {
      throw XCTSkip("Set RUN_NATIVE_BENCHMARK=1 to benchmark VideoToolbox preprocessing")
    }
    guard let ffmpegURL = FFmpegService().ffmpegURL else {
      throw XCTSkip("FFmpeg is used only to create the synthetic test fixture")
    }

    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("native-preprocessing-benchmark-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let input = root.appendingPathComponent("source-4k60.mp4")

    let generator = Process()
    generator.executableURL = ffmpegURL
    generator.arguments = [
      "-hide_banner", "-loglevel", "error", "-y",
      "-f", "lavfi", "-i", "testsrc2=size=3840x2160:rate=60",
      "-t", "3", "-c:v", "libx264", "-preset", "ultrafast",
      "-pix_fmt", "yuv420p", input.path,
    ]
    try generator.run()
    generator.waitUntilExit()
    XCTAssertEqual(generator.terminationStatus, 0)

    let baseline = NativeMediaService(useVideoToolboxPreprocessing: false)
    let optimized = NativeMediaService()
    let metadata = try await optimized.probe(input)
    var settings = CompressionSettings()
    settings.videoEncoder = .hevcVideoToolbox
    settings.resolution = .fullHD
    settings.pixelFormat = .automatic
    settings.resourceUsageMode = .balanced

    let baselineOutput = root.appendingPathComponent("baseline-core-image.mp4")
    let baselineStart = ContinuousClock.now
    try await baseline.transcode(
      input: input, output: baselineOutput, settings: settings,
      inputMetadata: metadata, duration: metadata.duration, progress: { _ in }
    )
    let baselineDuration = baselineStart.duration(to: .now)

    let optimizedOutput = root.appendingPathComponent("optimized-videotoolbox.mp4")
    let optimizedStart = ContinuousClock.now
    try await optimized.transcode(
      input: input, output: optimizedOutput, settings: settings,
      inputMetadata: metadata, duration: metadata.duration, progress: { _ in }
    )
    let optimizedDuration = optimizedStart.duration(to: .now)

    let baselineSeconds = Self.seconds(baselineDuration)
    let optimizedSeconds = Self.seconds(optimizedDuration)
    print(
      String(
        format: "4K60→1080p baseline %.3fs, optimized %.3fs, speedup %.2fx",
        baselineSeconds, optimizedSeconds, baselineSeconds / optimizedSeconds
      ))

    var fastSettings = settings
    fastSettings.speed = .fast
    let legacyFast = NativeMediaService(useHighSpeedTuning: false)
    let legacyFastStart = ContinuousClock.now
    try await legacyFast.transcode(
      input: input,
      output: root.appendingPathComponent("legacy-fast-with-reordering.mp4"),
      settings: fastSettings,
      inputMetadata: metadata,
      duration: metadata.duration,
      progress: { _ in }
    )
    let legacyFastDuration = legacyFastStart.duration(to: .now)

    let tunedFast = NativeMediaService()
    let tunedFastStart = ContinuousClock.now
    try await tunedFast.transcode(
      input: input,
      output: root.appendingPathComponent("tuned-high-speed.mp4"),
      settings: fastSettings,
      inputMetadata: metadata,
      duration: metadata.duration,
      progress: { _ in }
    )
    let tunedFastDuration = tunedFastStart.duration(to: .now)
    let legacyFastSeconds = Self.seconds(legacyFastDuration)
    let tunedFastSeconds = Self.seconds(tunedFastDuration)
    print(
      String(
        format: "High-speed tuning legacy %.3fs, tuned %.3fs, speedup %.2fx",
        legacyFastSeconds, tunedFastSeconds, legacyFastSeconds / tunedFastSeconds
      ))
    let result = try await optimized.probe(optimizedOutput)
    XCTAssertEqual(result.codec, "hevc")
    XCTAssertEqual(result.width, 1_920)
    XCTAssertEqual(result.height, 1_080)
  }

  func testNativeParallelHardwareSessionsIntegration() async throws {
    guard ProcessInfo.processInfo.environment["RUN_NATIVE_PARALLEL"] == "1" else {
      throw XCTSkip("Set RUN_NATIVE_PARALLEL=1 to benchmark parallel hardware sessions")
    }
    guard let ffmpegURL = FFmpegService().ffmpegURL else {
      throw XCTSkip("FFmpeg is used only to create the synthetic test fixture")
    }

    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("native-parallel-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let input = root.appendingPathComponent("source-4k60.mp4")
    let generator = Process()
    generator.executableURL = ffmpegURL
    generator.arguments = [
      "-hide_banner", "-loglevel", "error", "-y",
      "-f", "lavfi", "-i", "testsrc2=size=3840x2160:rate=60",
      "-t", "3", "-c:v", "libx264", "-preset", "ultrafast",
      "-pix_fmt", "yuv420p", input.path,
    ]
    try generator.run()
    generator.waitUntilExit()
    XCTAssertEqual(generator.terminationStatus, 0)

    let native = NativeMediaService()
    let metadata = try await native.probe(input)
    var settings = CompressionSettings()
    settings.videoEncoder = .hevcVideoToolbox
    settings.resolution = .source
    settings.pixelFormat = .yuv420p10
    settings.resourceUsageMode = .maximum
    settings.speed = .fastest
    let runSettings = settings

    let sequentialOne = root.appendingPathComponent("sequential-1.mp4")
    let sequentialTwo = root.appendingPathComponent("sequential-2.mp4")
    let sequentialStart = ContinuousClock.now
    try await native.transcode(
      input: input, output: sequentialOne, settings: runSettings,
      inputMetadata: metadata, duration: metadata.duration, progress: { _ in }
    )
    try await native.transcode(
      input: input, output: sequentialTwo, settings: runSettings,
      inputMetadata: metadata, duration: metadata.duration, progress: { _ in }
    )
    let sequentialDuration = sequentialStart.duration(to: .now)

    let parallelOne = root.appendingPathComponent("parallel-1.mp4")
    let parallelTwo = root.appendingPathComponent("parallel-2.mp4")
    native.prepareForBatch()
    let parallelStart = ContinuousClock.now
    async let first: Void = native.transcode(
      input: input, output: parallelOne, settings: runSettings,
      inputMetadata: metadata, duration: metadata.duration, progress: { _ in }
    )
    async let second: Void = native.transcode(
      input: input, output: parallelTwo, settings: runSettings,
      inputMetadata: metadata, duration: metadata.duration, progress: { _ in }
    )
    _ = try await (first, second)
    let parallelDuration = parallelStart.duration(to: .now)

    print("Sequential two-session duration: \(sequentialDuration)")
    print("Parallel two-session duration: \(parallelDuration)")
    XCTAssertTrue(FileManager.default.fileExists(atPath: parallelOne.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: parallelTwo.path))
  }

  func testNativeParallel1080pHardwareSessionsBenchmark() async throws {
    guard ProcessInfo.processInfo.environment["RUN_NATIVE_PARALLEL_1080P"] == "1" else {
      throw XCTSkip("Set RUN_NATIVE_PARALLEL_1080P=1 to benchmark parallel 1080p sessions")
    }
    guard let ffmpegURL = FFmpegService().ffmpegURL else {
      throw XCTSkip("FFmpeg is used only to create the synthetic test fixture")
    }

    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("native-parallel-1080p-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let input = root.appendingPathComponent("source-1080p60.mp4")
    let generator = Process()
    generator.executableURL = ffmpegURL
    generator.arguments = [
      "-hide_banner", "-loglevel", "error", "-y",
      "-f", "lavfi", "-i", "testsrc2=size=1920x1080:rate=60",
      "-t", "5", "-c:v", "libx264", "-preset", "ultrafast",
      "-pix_fmt", "yuv420p", input.path,
    ]
    try generator.run()
    generator.waitUntilExit()
    XCTAssertEqual(generator.terminationStatus, 0)

    let native = NativeMediaService()
    let metadata = try await native.probe(input)
    var settings = CompressionSettings()
    settings.videoEncoder = .hevcVideoToolbox
    settings.resolution = .source
    settings.pixelFormat = .automatic
    settings.resourceUsageMode = .balanced
    let runSettings = settings

    let sequentialStart = ContinuousClock.now
    for number in 1...2 {
      try await native.transcode(
        input: input,
        output: root.appendingPathComponent("sequential-\(number).mp4"),
        settings: runSettings,
        inputMetadata: metadata,
        duration: metadata.duration,
        progress: { _ in }
      )
    }
    let sequentialDuration = sequentialStart.duration(to: .now)

    native.prepareForBatch()
    let parallelStart = ContinuousClock.now
    async let first: Void = native.transcode(
      input: input, output: root.appendingPathComponent("parallel-1.mp4"),
      settings: runSettings, inputMetadata: metadata, duration: metadata.duration,
      progress: { _ in }
    )
    async let second: Void = native.transcode(
      input: input, output: root.appendingPathComponent("parallel-2.mp4"),
      settings: runSettings, inputMetadata: metadata, duration: metadata.duration,
      progress: { _ in }
    )
    _ = try await (first, second)
    let parallelDuration = parallelStart.duration(to: .now)

    let sequentialSeconds = Self.seconds(sequentialDuration)
    let parallelSeconds = Self.seconds(parallelDuration)
    print(
      String(
        format: "Two 1080p60 jobs sequential %.3fs, parallel %.3fs, speedup %.2fx",
        sequentialSeconds, parallelSeconds, sequentialSeconds / parallelSeconds
      ))
  }

  func testIncompatibleProfessionalSettingsAreRejected() {
    var settings = CompressionSettings()
    settings.container = .mp4
    settings.audioCodec = .opus
    XCTAssertFalse(settings.validationErrors.isEmpty)
  }

  func testFFmpegIntegrationAcrossAllVideoEncoders() async throws {
    guard ProcessInfo.processInfo.environment["RUN_FFMPEG_INTEGRATION"] == "1" else {
      throw XCTSkip("Set RUN_FFMPEG_INTEGRATION=1 to run real encoder tests")
    }
    let service = FFmpegService()
    guard let ffmpegURL = service.ffmpegURL else { throw XCTSkip("FFmpeg is unavailable") }

    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("video-encoder-integration-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let input = root.appendingPathComponent("source.mp4")

    let generator = Process()
    generator.executableURL = ffmpegURL
    generator.arguments = [
      "-hide_banner", "-loglevel", "error", "-y",
      "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=24",
      "-f", "lavfi", "-i", "sine=frequency=1000:sample_rate=48000",
      "-t", "1", "-c:v", "libx264", "-preset", "ultrafast", "-crf", "0",
      "-pix_fmt", "yuv420p", "-c:a", "aac", input.path,
    ]
    try generator.run()
    generator.waitUntilExit()
    XCTAssertEqual(generator.terminationStatus, 0)

    let metadata = try await service.probe(input)
    let sourceFolder = SourceFolder(url: root)
    let job = VideoJob(
      sourceFolder: sourceFolder,
      sourceURL: input,
      relativePath: input.lastPathComponent,
      originalBytes: 10_000_000,
      metadata: metadata
    )

    for encoder in VideoEncoder.allCases {
      var settings = CompressionSettings()
      settings.resolution = .hd
      settings.videoEncoder = encoder
      settings.crf = encoder.defaultCRF
      settings.speed = .fastest
      settings.container = encoder == .av1SVT ? .mkv : .mp4
      settings.copySubtitlesWhenSupported = false
      let output = root.appendingPathComponent(
        "\(encoder.fileToken).\(settings.container.fileExtension)")
      try await service.transcode(
        input: input,
        output: output,
        settings: settings,
        inputMetadata: metadata,
        duration: metadata.duration,
        progress: { _ in }
      )
      let result = try await service.validate(output: output, against: job, settings: settings)
      XCTAssertEqual(result.codec, encoder.expectedCodec)
      XCTAssertEqual(result.audioStreamCount, 1)
      XCTAssertEqual(result.width, 640)
      XCTAssertEqual(result.height, 360)
    }

    let rotatedInput = root.appendingPathComponent("source-rotated.mp4")
    let rotator = Process()
    rotator.executableURL = ffmpegURL
    rotator.arguments = [
      "-hide_banner", "-loglevel", "error", "-y",
      "-display_rotation:v:0", "90", "-i", input.path,
      "-c", "copy", rotatedInput.path,
    ]
    try rotator.run()
    rotator.waitUntilExit()
    XCTAssertEqual(rotator.terminationStatus, 0)

    let rotatedMetadata = try await service.probe(rotatedInput)
    XCTAssertEqual(rotatedMetadata.rotationDegrees, 90)
    var rotatedSettings = CompressionSettings()
    rotatedSettings.resolution = .custom
    rotatedSettings.customLongEdge = 320
    rotatedSettings.customShortEdge = 180
    rotatedSettings.copySubtitlesWhenSupported = false
    let rotatedOutput = root.appendingPathComponent("rotated-hardware.mp4")
    let rotatedJob = VideoJob(
      sourceFolder: sourceFolder,
      sourceURL: rotatedInput,
      relativePath: rotatedInput.lastPathComponent,
      originalBytes: 10_000_000,
      metadata: rotatedMetadata
    )
    try await service.transcode(
      input: rotatedInput,
      output: rotatedOutput,
      settings: rotatedSettings,
      inputMetadata: rotatedMetadata,
      duration: rotatedMetadata.duration,
      progress: { _ in }
    )
    let rotatedResult = try await service.validate(
      output: rotatedOutput,
      against: rotatedJob,
      settings: rotatedSettings
    )
    XCTAssertEqual(rotatedResult.width, 180)
    XCTAssertEqual(rotatedResult.height, 320)
  }

  func testSmartClassifierRecognizesRepresentativeXAVCCameraMasterWithoutLogTag() {
    let metadata = VideoMetadata(
      duration: 8_422.9,
      width: 3_840,
      height: 2_160,
      codec: "hevc",
      pixelFormat: "yuv420p10le",
      colorRange: "pc",
      frameRate: 59.94,
      formatName: "mov,mp4,m4a,3gp,3g2,mj2",
      formatBrand: "XAVC",
      videoBitrate: 44_998_995,
      dataStreamCount: 1,
      audioStreamCount: 1,
      audioCodec: "pcm_s24be"
    )
    let classification = SmartMediaClassifier.classify(
      url: URL(fileURLWithPath: "/Project/畫面/C9696.MP4"),
      relativePath: "畫面/C9696.MP4",
      metadata: metadata
    )
    XCTAssertEqual(classification.role, .cameraOriginal)
    XCTAssertTrue(classification.reason.contains("可能 Log"))
  }

  func testSmartClassifierUsesProjectRoleAndAvoidsReencodingCompressedAudio() {
    let finished = SmartMediaClassifier.classify(
      url: URL(fileURLWithPath: "/Project/輸出/final.mp4"),
      relativePath: "輸出/final.mp4",
      metadata: VideoMetadata(codec: "hevc", pixelFormat: "yuv420p10le")
    )
    XCTAssertEqual(finished.role, .finishedVideo)

    let wav = SmartMediaClassifier.classify(
      url: URL(fileURLWithPath: "/Project/聲音/Track.wav"),
      relativePath: "聲音/Track.wav",
      metadata: VideoMetadata(audioStreamCount: 1, audioCodec: "pcm_f32le", audioSampleFormat: "flt")
    )
    XCTAssertEqual(wav.role, .audioMaster)

    let mp3 = SmartMediaClassifier.classify(
      url: URL(fileURLWithPath: "/Project/輸出/final.mp3"),
      relativePath: "輸出/final.mp3",
      metadata: VideoMetadata(audioStreamCount: 1, audioCodec: "mp3")
    )
    XCTAssertEqual(mp3.role, .compressedAudio)
  }

  func testThreeSmartRecipesAdaptCameraAndAudioIndependently() throws {
    let camera = VideoJob(
      sourceFolder: source,
      sourceURL: URL(fileURLWithPath: "/Volumes/NAS/專案/畫面/C9696.MP4"),
      relativePath: "畫面/C9696.MP4",
      originalBytes: 55_505_460_308,
      metadata: VideoMetadata(
        duration: 8_422.9,
        width: 3_840,
        height: 2_160,
        codec: "hevc",
        pixelFormat: "yuv420p10le",
        formatBrand: "XAVC",
        dataStreamCount: 1,
        audioStreamCount: 1,
        audioCodec: "pcm_s24be"
      )
    )
    let audio = VideoJob(
      sourceFolder: source,
      sourceURL: URL(fileURLWithPath: "/Volumes/NAS/專案/聲音/Track.wav"),
      relativePath: "聲音/Track.wav",
      originalBytes: 2_155_610_728,
      metadata: VideoMetadata(
        duration: 8_420.3,
        audioStreamCount: 1,
        audioCodec: "pcm_f32le",
        audioSampleRate: 64_000,
        audioChannels: 1,
        audioSampleFormat: "flt",
        audioBitsPerRawSample: 32
      )
    )

    var settings = CompressionSettings()
    settings.apply(.highQuality)
    var plan = SmartCompressionPlanner.plan(for: camera, baseSettings: settings)
    XCTAssertEqual(plan.videoSettings?.resolution, .source)
    XCTAssertEqual(plan.videoSettings?.crf, 18)
    XCTAssertEqual(plan.videoSettings?.speed, .balanced)
    XCTAssertTrue(plan.videoSettings?.preserveCameraGrain == true)
    XCTAssertEqual(
      SmartCompressionPlanner.plan(for: audio, baseSettings: settings).audioSettings?.codec,
      .wavPack
    )

    settings.apply(.balanced)
    plan = SmartCompressionPlanner.plan(for: camera, baseSettings: settings)
    XCTAssertEqual(plan.videoSettings?.resolution, .fullHD)
    XCTAssertEqual(plan.videoSettings?.crf, 20)
    XCTAssertEqual(plan.videoSettings?.speed, .balanced)
    XCTAssertFalse(plan.videoSettings?.preserveCameraGrain == true)
    let balancedCameraArguments = FFmpegService().transcodeArguments(
      input: camera.sourceURL,
      output: URL(fileURLWithPath: "/tmp/balanced-camera.mp4"),
      settings: try XCTUnwrap(plan.videoSettings),
      inputMetadata: camera.metadata
    )
    XCTAssertTrue(balancedCameraArguments.contains("medium"))
    XCTAssertTrue(balancedCameraArguments.contains("20"))
    XCTAssertFalse(balancedCameraArguments.contains("grain"))
    XCTAssertTrue(balancedCameraArguments.contains(where: { $0.contains("1920") }))
    XCTAssertTrue(balancedCameraArguments.contains(where: { $0.contains("lanczos") }))
    XCTAssertEqual(
      SmartCompressionPlanner.plan(for: audio, baseSettings: settings).audioSettings,
      StandaloneAudioSettings(codec: .opus, bitrateKbps: 96)
    )

    settings.apply(.spaceSaver)
    plan = SmartCompressionPlanner.plan(for: camera, baseSettings: settings)
    XCTAssertEqual(plan.videoSettings?.resolution, .fullHD)
    XCTAssertEqual(plan.videoSettings?.crf, 24)
    XCTAssertEqual(plan.videoSettings?.speed, .balanced)
    XCTAssertFalse(plan.videoSettings?.preserveCameraGrain == true)
    XCTAssertEqual(
      SmartCompressionPlanner.plan(for: audio, baseSettings: settings).audioSettings,
      StandaloneAudioSettings(codec: .opus, bitrateKbps: 64)
    )
  }

  func testSmartCRFTiersAreMonotonicForCameraAndFinishedVideo() {
    let camera = VideoJob(
      sourceFolder: source,
      sourceURL: URL(fileURLWithPath: "/Project/畫面/C0001.MP4"),
      relativePath: "畫面/C0001.MP4",
      originalBytes: 1_000_000,
      metadata: VideoMetadata(width: 3_840, height: 2_160, codec: "hevc"),
      mediaRole: .cameraOriginal,
      classificationReason: "test"
    )
    let finished = VideoJob(
      sourceFolder: source,
      sourceURL: URL(fileURLWithPath: "/Project/輸出/final.mp4"),
      relativePath: "輸出/final.mp4",
      originalBytes: 1_000_000,
      metadata: VideoMetadata(width: 1_920, height: 1_080, codec: "hevc"),
      mediaRole: .finishedVideo,
      classificationReason: "test"
    )

    let recipes: [EncodingRecipe] = [.highQuality, .balanced, .spaceSaver]
    let cameraCRFs = recipes.compactMap { recipe -> Int? in
      var settings = CompressionSettings()
      settings.apply(recipe)
      return SmartCompressionPlanner.plan(for: camera, baseSettings: settings).videoSettings?.crf
    }
    let finishedCRFs = recipes.compactMap { recipe -> Int? in
      var settings = CompressionSettings()
      settings.apply(recipe)
      return SmartCompressionPlanner.plan(for: finished, baseSettings: settings).videoSettings?.crf
    }

    XCTAssertEqual(cameraCRFs, [18, 20, 24])
    XCTAssertEqual(finishedCRFs, [18, 22, 26])
  }

  func testSonySidecarConfirmsLogAndIsPreserved() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("sony-log-sidecar-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let video = root.appendingPathComponent("C9465.MP4")
    let sidecar = root.appendingPathComponent("C9465M01.XML")
    try Data([0]).write(to: video)
    try """
      <NonRealTimeMeta>
        <Item name="CaptureGammaEquation" value="s-log3-cine"/>
        <Item name="CaptureColorPrimaries" value="s-gamut3-cine"/>
      </NonRealTimeMeta>
      """.write(to: sidecar, atomically: true, encoding: .utf8)

    let info = try XCTUnwrap(CameraLogSidecarInspector.inspect(videoURL: video))
    XCTAssertEqual(info.gamma, "s-log3-cine")
    XCTAssertEqual(info.gamut, "s-gamut3-cine")
    XCTAssertTrue(info.confirmsLog)

    let classification = SmartMediaClassifier.classify(
      url: video,
      relativePath: "畫面/C9465.MP4",
      metadata: .unknown
    )
    XCTAssertEqual(classification.role, .cameraOriginal)
    XCTAssertTrue(classification.reason.contains("確認為 Log"))

    let sidecarJob = VideoJob(
      sourceFolder: SourceFolder(url: root),
      sourceURL: sidecar,
      relativePath: "畫面/C9465M01.XML",
      originalBytes: 100
    )
    XCTAssertEqual(sidecarJob.mediaRole, .metadataSidecar)
    XCTAssertTrue(sidecarJob.mediaRole.protectsOriginalFromAutomaticDeletion)
    XCTAssertEqual(
      SmartCompressionPlanner.plan(
        for: sidecarJob,
        baseSettings: CompressionSettings()
      ).actionKind,
      .copy
    )
  }

  func testSmartFFmpegArgumentsProtectCameraGrainAndArchiveAudio() {
    var settings = CompressionSettings()
    settings.preserveCameraGrain = true
    let service = FFmpegService()
    let videoArguments = service.transcodeArguments(
      input: URL(fileURLWithPath: "/tmp/in.mp4"),
      output: URL(fileURLWithPath: "/tmp/out.mp4"),
      settings: settings,
      inputMetadata: VideoMetadata(pixelFormat: "yuv420p10le")
    )
    XCTAssertTrue(videoArguments.contains("-tune"))
    XCTAssertTrue(videoArguments.contains("grain"))

    let wavPack = service.audioTranscodeArguments(
      input: URL(fileURLWithPath: "/tmp/in.wav"),
      output: URL(fileURLWithPath: "/tmp/out.wv"),
      settings: StandaloneAudioSettings(codec: .wavPack, bitrateKbps: nil)
    )
    XCTAssertTrue(wavPack.contains("wavpack"))
    XCTAssertFalse(wavPack.contains("libopus"))

    let opus = service.audioTranscodeArguments(
      input: URL(fileURLWithPath: "/tmp/in.wav"),
      output: URL(fileURLWithPath: "/tmp/out.opus"),
      settings: StandaloneAudioSettings(codec: .opus, bitrateKbps: 96)
    )
    XCTAssertTrue(opus.contains("libopus"))
    XCTAssertTrue(opus.contains("96k"))
    XCTAssertTrue(opus.contains("audio"))
  }

  func testWorkspaceSummaryUsesChineseAndOmitsZeroCategories() {
    let folder = SourceFolder(url: URL(fileURLWithPath: "/tmp/Project"))
    let roles: [MediaRole] = [.cameraOriginal, .generalVideo, .audioMaster, .compressedAudio, .metadataSidecar, .projectFile]
    let jobs = roles.enumerated().map { index, role in
      VideoJob(sourceFolder: folder, sourceURL: folder.url.appendingPathComponent("file-\(index)"), relativePath: "file-\(index)", originalBytes: 1, mediaRole: role)
    }
    XCTAssertEqual(WorkspaceSummary.roles(jobs), "1 個相機母檔、1 個一般影片、2 個音訊、2 個附件")
    XCTAssertEqual(WorkspaceSummary.roles([]), "")
  }

  func testWorkspaceGroupsSameNameProjectsSeparatelyAndKeepsAllFiles() {
    let first = SourceFolder(url: URL(fileURLWithPath: "/tmp/First/Project"))
    let second = SourceFolder(url: URL(fileURLWithPath: "/tmp/Second/Project"))
    let jobs = [
      VideoJob(sourceFolder: first, sourceURL: first.url.appendingPathComponent("Nested/notes.docx"), relativePath: "Nested/notes.docx", originalBytes: 20),
      VideoJob(sourceFolder: second, sourceURL: second.url.appendingPathComponent("notes.docx"), relativePath: "notes.docx", originalBytes: 30),
      VideoJob(sourceFolder: first, sourceURL: first.url.appendingPathComponent("clip.mov"), relativePath: "clip.mov", originalBytes: 40)
    ]
    let groups = WorkspaceFileItem.grouped(jobs)
    XCTAssertEqual(groups.count, 2)
    XCTAssertEqual(Set(groups.map(\.sourceID)), [first.id, second.id])
    XCTAssertEqual(Set(groups.flatMap { $0.files.map(\.id) }), Set(jobs.map(\.id)))
    XCTAssertEqual(groups.first { $0.sourceID == first.id }?.bytes, 60)
    XCTAssertEqual(groups.first { $0.sourceID == first.id }?.kind, "2 個檔案")
    XCTAssertEqual(groups.first { $0.sourceID == first.id }?.status, "等待處理")
  }

  func testLatestCompletedProjectSortsFirstRegardlessOfStartTime() {
    func entry(_ project: String, _ time: Double) -> TranscodeHistoryEntry {
      let folder = SourceFolder(url: URL(fileURLWithPath: "/tmp/" + project))
      var job = VideoJob(sourceFolder: folder, sourceURL: folder.url.appendingPathComponent("notes.docx"), relativePath: "notes.docx", originalBytes: 10)
      job.state = .completed
      return TranscodeHistoryEntry(job: job, recordedAt: Date(timeIntervalSince1970: time))
    }
    let older = entry("Older", 100)
    let newer = entry("Newer", 200)
    XCTAssertEqual(HistoryFolderGroup.grouped([older, newer]).map(\.name), ["Newer", "Older"])
    XCTAssertEqual(HistoryFolderGroup.grouped([newer, older]).map(\.name), ["Newer", "Older"])
  }

  @MainActor
  func testWholeProjectArchivesAttachmentsImagesHiddenAndPackageFiles() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("whole-project-\(UUID().uuidString)")
    let source = root.appendingPathComponent("Project")
    try FileManager.default.createDirectory(at: source.appendingPathComponent("Edit.bundle"), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let files = ["notes.docx", ".project-config", "Edit.bundle/data.bin", "drawing.svg", "animation.gif", "picture.webp", "zero.txt", "broken.mov", "媒體專案壓縮報告.json"]
    for path in files {
      try Data(path == "zero.txt" ? [] : Array("original \(path)".utf8)).write(to: source.appendingPathComponent(path))
    }
    let store = CompressorStore(sessionURL: root.appendingPathComponent("session.json"))
    store.addSourceFolders([source])
    store.scan()
    while store.isScanning { try await Task.sleep(for: .milliseconds(20)) }
    XCTAssertEqual(Set(store.jobs.map(\.relativePath)), Set(files))
    XCTAssertTrue(store.jobs.allSatisfy(\.isSelected))
    if store.ffmpeg.isAvailable, let index = store.jobs.firstIndex(where: { $0.relativePath == "broken.mov" }) {
      store.jobs[index].mediaRole = .generalVideo // Exercise a real encoder failure and original-file fallback.
    }
    XCTAssertTrue(store.canStartSelectedJobs)
    store.start()
    XCTAssertTrue(store.isRunning, store.alertMessage ?? "")
    while store.isRunning { try await Task.sleep(for: .milliseconds(20)) }
    XCTAssertTrue(store.jobs.allSatisfy { $0.state == .completed }, "\(store.jobs.map { $0.message ?? "" })")
    for job in store.jobs {
      let output = try XCTUnwrap(job.outputURL)
      XCTAssertEqual(output.lastPathComponent, job.sourceURL.lastPathComponent)
      XCTAssertTrue(FileManager.default.fileExists(atPath: output.path))
      XCTAssertEqual(try Data(contentsOf: job.sourceURL), try Data(contentsOf: output))
      XCTAssertTrue(output.path.contains("壓縮完成"))
    }
  }

  @MainActor
  func testImageCompressionKeepsFormatDimensionsAlphaAndArchivesLargerResult() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("image-archive-\(UUID().uuidString)")
    let source = root.appendingPathComponent("Images")
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let pixels = [UInt8](repeating: 128, count: 64 * 64 * 4)
    let provider = try XCTUnwrap(CGDataProvider(data: Data(pixels) as CFData))
    let image = try XCTUnwrap(CGImage(width: 64, height: 64, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 256, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue), provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    let formats: [(String, UTType?)] = [("png", .png), ("jpg", .jpeg), ("tiff", .tiff), ("bmp", .bmp), ("heic", .heic), ("avif", UTType("public.avif")), ("gif", .gif), ("jp2", UTType("public.jpeg-2000"))]
    for (ext, optionalType) in formats {
      // Optional codecs are not registered on every supported macOS installation.
      guard let type = optionalType else { continue }
      // A failed system encoder may leave its own temporary files. Create the
      // fixture outside the scanned source and publish only completed images.
      let staging = root.appendingPathComponent("image." + ext)
      let input = source.appendingPathComponent("image." + ext)
      guard let destination = CGImageDestinationCreateWithURL(staging as CFURL, type.identifier as CFString, 1, nil) else { continue }
      CGImageDestinationAddImage(destination, image, nil)
      guard CGImageDestinationFinalize(destination) else { continue }
      try FileManager.default.moveItem(at: staging, to: input)
      let output = root.appendingPathComponent("reencoded." + ext)
      try ImageCompressionService.compress(input: input, output: output, recipe: .balanced)
      try ImageCompressionService.validate(input: input, output: output)
    }
    if FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/cwebp") {
      let webp = source.appendingPathComponent("image.webp")
      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/cwebp")
      process.arguments = ["-quiet", "-lossless", source.appendingPathComponent("image.png").path, "-o", webp.path]
      try process.run()
      process.waitUntilExit()
      XCTAssertEqual(process.terminationStatus, 0)
      let output = root.appendingPathComponent("reencoded.webp")
      try ImageCompressionService.compress(input: webp, output: output, recipe: .balanced)
      try ImageCompressionService.validate(input: webp, output: output)
    }
    let animated = source.appendingPathComponent("animated.gif")
    let animatedDestination = try XCTUnwrap(CGImageDestinationCreateWithURL(animated as CFURL, UTType.gif.identifier as CFString, 2, nil))
    for _ in 0..<2 { CGImageDestinationAddImage(animatedDestination, image, nil) }
    XCTAssertTrue(CGImageDestinationFinalize(animatedDestination))
    let animatedOutput = root.appendingPathComponent("animated-copy.gif")
    try ImageCompressionService.compress(input: animated, output: animatedOutput, recipe: .balanced)
    XCTAssertEqual(try Data(contentsOf: animated), try Data(contentsOf: animatedOutput))
    let store = CompressorStore(sessionURL: root.appendingPathComponent("session.json"))
    store.addSourceFolders([source])
    store.scan()
    while store.isScanning { try await Task.sleep(for: .milliseconds(20)) }
    XCTAssertFalse(store.jobs.isEmpty)
    XCTAssertTrue(store.jobs.allSatisfy { $0.mediaRole == .image }, "Unexpected roles: \(store.jobs.filter { $0.mediaRole != .image }.map { $0.sourceURL.lastPathComponent })")
    store.start()
    while store.isRunning { try await Task.sleep(for: .milliseconds(20)) }
    XCTAssertTrue(store.jobs.allSatisfy { $0.state == .completed })
    XCTAssertTrue(store.jobs.contains { ($0.outputBytes ?? $0.originalBytes) < $0.originalBytes }, "至少有一張圖片確實縮小")
    for job in store.jobs {
      let output = try XCTUnwrap(job.outputURL)
      try ImageCompressionService.validate(input: job.sourceURL, output: output)
      XCTAssertLessThanOrEqual(try XCTUnwrap(job.outputBytes), job.originalBytes)
    }
  }

  func testScannerIncludesAudioAndProjectPeakFiles() async throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("smart-media-scanner-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try Data([1]).write(to: root.appendingPathComponent("clip.mp4"))
    try Data([2]).write(to: root.appendingPathComponent("track.wav"))
    try Data([3]).write(to: root.appendingPathComponent("delivery.mp3"))
    try Data([4]).write(to: root.appendingPathComponent("track.pkf"))
    try Data([5]).write(to: root.appendingPathComponent("C0001M01.XML"))
    try Data([6]).write(to: root.appendingPathComponent(".DS_Store"))
    try Data([7]).write(to: root.appendingPathComponent(".project-config"))

    let discovered = try await VideoScanner.discover(
      sources: [SourceFolder(url: root)],
      excluding: []
    )
    XCTAssertEqual(
      Set(discovered.map { $0.url.pathExtension.lowercased() }),
      ["mp4", "wav", "mp3", "xml", "pkf", ""]
    )
    XCTAssertFalse(discovered.contains { $0.url.lastPathComponent == ".DS_Store" })
    XCTAssertTrue(discovered.contains { $0.url.lastPathComponent == ".project-config" })
  }

  func testSmartAudioFFmpegIntegrationAndWavPackExactRoundTrip() async throws {
    guard ProcessInfo.processInfo.environment["RUN_AUDIO_INTEGRATION"] == "1" else {
      throw XCTSkip("Set RUN_AUDIO_INTEGRATION=1 to run real smart-audio tests")
    }
    let service = FFmpegService()
    let ffmpegURL = try XCTUnwrap(service.ffmpegURL)
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("smart-audio-integration-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let input = root.appendingPathComponent("float-master.wav")
    let generator = Process()
    generator.executableURL = ffmpegURL
    generator.arguments = [
      "-hide_banner", "-loglevel", "error", "-y",
      "-f", "lavfi", "-i", "sine=frequency=997:sample_rate=64000",
      "-t", "1", "-c:a", "pcm_f32le", input.path,
    ]
    try generator.run()
    generator.waitUntilExit()
    XCTAssertEqual(generator.terminationStatus, 0)

    let metadata = try await service.probe(input)
    XCTAssertEqual(metadata.audioCodec, "pcm_f32le")
    XCTAssertEqual(metadata.audioSampleRate, 64_000)
    let job = VideoJob(
      sourceFolder: SourceFolder(url: root),
      sourceURL: input,
      relativePath: "float-master.wav",
      originalBytes: Int64((try input.resourceValues(forKeys: [.fileSizeKey])).fileSize ?? 0),
      metadata: metadata
    )

    let wavPackSettings = StandaloneAudioSettings(codec: .wavPack, bitrateKbps: nil)
    let wavPack = root.appendingPathComponent("archive.wv")
    try await service.transcodeAudio(
      input: input,
      output: wavPack,
      settings: wavPackSettings,
      preserveMetadata: true,
      duration: metadata.duration,
      resourceUsageMode: .balanced,
      progress: { _ in }
    )
    _ = try await service.validateAudio(output: wavPack, against: job, settings: wavPackSettings)

    func decodedPCM(_ url: URL) throws -> Data {
      let process = Process()
      let output = Pipe()
      process.executableURL = ffmpegURL
      process.arguments = [
        "-hide_banner", "-loglevel", "error", "-i", url.path,
        "-map", "0:a:0", "-f", "f32le", "-c:a", "pcm_f32le", "pipe:1",
      ]
      process.standardOutput = output
      try process.run()
      let data = output.fileHandleForReading.readDataToEndOfFile()
      process.waitUntilExit()
      XCTAssertEqual(process.terminationStatus, 0)
      return data
    }
    XCTAssertEqual(try decodedPCM(input), try decodedPCM(wavPack))

    let opusSettings = StandaloneAudioSettings(codec: .opus, bitrateKbps: 96)
    let opus = root.appendingPathComponent("archive.opus")
    try await service.transcodeAudio(
      input: input,
      output: opus,
      settings: opusSettings,
      preserveMetadata: true,
      duration: metadata.duration,
      resourceUsageMode: .balanced,
      progress: { _ in }
    )
    let opusMetadata = try await service.validateAudio(
      output: opus,
      against: job,
      settings: opusSettings
    )
    XCTAssertEqual(opusMetadata.audioCodec, "opus")
  }

  func testRepresentativeProjectEstimatesMeetBalancedAndArchiveTargets() {
    let camera = VideoJob(
      sourceFolder: source,
      sourceURL: URL(fileURLWithPath: "/Project/畫面/C9696.MP4"),
      relativePath: "畫面/C9696.MP4",
      originalBytes: 55_505_460_308,
      metadata: VideoMetadata(duration: 8_422.9, width: 3_840, height: 2_160, codec: "hevc"),
      mediaRole: .cameraOriginal,
      classificationReason: "test"
    )
    let finished = VideoJob(
      sourceFolder: source,
      sourceURL: URL(fileURLWithPath: "/Project/輸出/final.mp4"),
      relativePath: "輸出/final.mp4",
      originalBytes: 3_597_547_552,
      metadata: VideoMetadata(duration: 3_896.9, width: 1_920, height: 1_080, codec: "hevc"),
      mediaRole: .finishedVideo,
      classificationReason: "test"
    )
    let audio = (0..<3).map { index in
      VideoJob(
        sourceFolder: source,
        sourceURL: URL(fileURLWithPath: "/Project/聲音/Track\(index).wav"),
        relativePath: "聲音/Track\(index).wav",
        originalBytes: 2_155_610_728,
        metadata: VideoMetadata(duration: 8_420.3, audioStreamCount: 1, audioCodec: "pcm_f32le"),
        mediaRole: .audioMaster,
        classificationReason: "test"
      )
    }
    let mp3 = VideoJob(
      sourceFolder: source,
      sourceURL: URL(fileURLWithPath: "/Project/輸出/final.mp3"),
      relativePath: "輸出/final.mp3",
      originalBytes: 155_743_680,
      metadata: VideoMetadata(duration: 3_893.6, audioStreamCount: 1, audioCodec: "mp3"),
      mediaRole: .compressedAudio,
      classificationReason: "test"
    )
    let jobs = [camera, finished] + audio + [mp3]
    let inputBytes = jobs.reduce(Int64(0)) { $0 + $1.originalBytes }

    var settings = CompressionSettings()
    settings.apply(.balanced)
    let balancedBytes = jobs.reduce(Int64(0)) {
      $0 + SmartCompressionPlanner.estimatedOutputBytes(for: $1, baseSettings: settings)
    }
    let balancedSavings = 1 - Double(balancedBytes) / Double(inputBytes)
    XCTAssertGreaterThan(balancedSavings, 0.93)
    XCTAssertLessThan(balancedSavings, 0.95)

    settings.apply(.spaceSaver)
    let archiveBytes = jobs.reduce(Int64(0)) {
      $0 + SmartCompressionPlanner.estimatedOutputBytes(for: $1, baseSettings: settings)
    }
    let archiveSavings = 1 - Double(archiveBytes) / Double(inputBytes)
    XCTAssertGreaterThan(archiveSavings, 0.95)
    XCTAssertLessThan(archiveSavings, 0.98)
  }

  private struct VideoComponentStats: CustomStringConvertible {
    let luma: Double
    let cb: Double
    let cr: Double

    var description: String {
      String(format: "Y %.5f, Cb %.5f, Cr %.5f", luma, cb, cr)
    }
  }

  private func averageVideoComponents(_ url: URL) async throws -> VideoComponentStats {
    let asset = AVURLAsset(url: url)
    let tracks = try await asset.loadTracks(withMediaType: .video)
    let track = try XCTUnwrap(tracks.first)
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(
      track: track,
      outputSettings: [
        kCVPixelBufferPixelFormatTypeKey as String:
          kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
      ]
    )
    output.alwaysCopiesSampleData = false
    XCTAssertTrue(reader.canAdd(output))
    reader.add(output)
    XCTAssertTrue(reader.startReading())

    var lumaSum = 0.0
    var lumaCount = 0
    var cbSum = 0.0
    var crSum = 0.0
    var chromaCount = 0
    var frameCount = 0
    while frameCount < 30, let sample = output.copyNextSampleBuffer() {
      guard let buffer = CMSampleBufferGetImageBuffer(sample) else { continue }
      CVPixelBufferLockBaseAddress(buffer, .readOnly)
      defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }

      if let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) {
        let width = CVPixelBufferGetWidthOfPlane(buffer, 0)
        let height = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) / MemoryLayout<UInt16>.stride
        let values = base.assumingMemoryBound(to: UInt16.self)
        for y in Swift.stride(from: 0, to: height, by: 8) {
          for x in Swift.stride(from: 0, to: width, by: 8) {
            lumaSum += Double(values[y * stride + x]) / Double(UInt16.max)
            lumaCount += 1
          }
        }
      }

      if let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) {
        let width = CVPixelBufferGetWidthOfPlane(buffer, 1)
        let height = CVPixelBufferGetHeightOfPlane(buffer, 1)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) / MemoryLayout<UInt16>.stride
        let values = base.assumingMemoryBound(to: UInt16.self)
        for y in Swift.stride(from: 0, to: height, by: 4) {
          for x in Swift.stride(from: 0, to: width, by: 4) {
            cbSum += Double(values[y * stride + x * 2]) / Double(UInt16.max)
            crSum += Double(values[y * stride + x * 2 + 1]) / Double(UInt16.max)
            chromaCount += 1
          }
        }
      }
      frameCount += 1
    }
    XCTAssertGreaterThan(frameCount, 0)
    if reader.status == .reading {
      reader.cancelReading()
    }
    XCTAssertNotEqual(reader.status, .failed)
    return VideoComponentStats(
      luma: lumaSum / Double(lumaCount),
      cb: cbSum / Double(chromaCount),
      cr: crSum / Double(chromaCount)
    )
  }

  private static func seconds(_ duration: Duration) -> Double {
    let components = duration.components
    return Double(components.seconds) + Double(components.attoseconds) / 1_000_000_000_000_000_000
  }
}
