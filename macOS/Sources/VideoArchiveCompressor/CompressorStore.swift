import AppKit
import Combine
import Foundation

enum NetworkOutputStaging {
  static func shouldStage(enabled: Bool, destinationIsLocal: Bool?) -> Bool {
    enabled && destinationIsLocal == false
  }

  static func copyAndVerify(
    from source: URL,
    to destination: URL,
    expectedBytes: Int64,
    progress: (@Sendable (Double) -> Void)? = nil
  ) async throws {
    let worker = Task.detached(priority: .utility) {
      let input = try FileHandle(forReadingFrom: source)
      defer { try? input.close() }
      let sourceBytes = Int64(try input.seekToEnd())
      guard sourceBytes == expectedBytes else {
        throw NetworkOutputStagingError.sourceSizeChanged(expected: expectedBytes, actual: sourceBytes)
      }
      try input.seek(toOffset: 0)

      guard !FileManager.default.fileExists(atPath: destination.path),
        FileManager.default.createFile(atPath: destination.path, contents: nil)
      else {
        throw CocoaError(.fileWriteUnknown)
      }
      let output = try FileHandle(forWritingTo: destination)
      defer { try? output.close() }
      var copied: Int64 = 0
      while true {
        try Task.checkCancellation()
        let chunk = try input.read(upToCount: 4 * 1_024 * 1_024) ?? Data()
        if chunk.isEmpty { break }
        try output.write(contentsOf: chunk)
        copied += Int64(chunk.count)
        if expectedBytes > 0 {
          progress?(min(0.99, Double(copied) / Double(expectedBytes)))
        }
      }
      try output.synchronize()
      try output.close()
      guard copied == expectedBytes else {
        throw NetworkOutputStagingError.copiedSizeMismatch(expected: expectedBytes, actual: copied)
      }
      // Reopen the destination: SMB can report a stale resourceValues(.fileSizeKey)
      // immediately after a large copy finishes.
      let firstVerification = try FileHandle(forReadingFrom: destination)
      var received = Int64(try firstVerification.seekToEnd())
      try firstVerification.close()
      for _ in 0..<5 where received != expectedBytes {
        try Task.checkCancellation()
        try await Task.sleep(for: .milliseconds(400))
        let verification = try FileHandle(forReadingFrom: destination)
        received = Int64(try verification.seekToEnd())
        try verification.close()
      }
      guard received == expectedBytes else {
        throw NetworkOutputStagingError.copiedSizeMismatch(expected: expectedBytes, actual: received)
      }
      progress?(1)
    }
    try await withTaskCancellationHandler {
      try await worker.value
    } onCancel: {
      worker.cancel()
    }
  }
}

enum NetworkOutputStagingError: LocalizedError {
  case copiedSizeMismatch(expected: Int64, actual: Int64)
  case sourceSizeChanged(expected: Int64, actual: Int64)

  var errorDescription: String? {
    switch self {
    case .copiedSizeMismatch(let expected, let actual):
      return "NAS 寫回不完整（預期 \(expected) 位元組，實際 \(actual) 位元組）；原檔已保留，請檢查連線與 NAS 可用空間後重試。"
    case .sourceSizeChanged(let expected, let actual):
      return "來源檔案容量已變更（掃描時 \(expected) 位元組，目前 \(actual) 位元組）；請重新掃描後再處理。"
    }
  }
}

private enum OutputFolderStateError: LocalizedError {
  case conflictingFolders(String)

  var errorDescription: String? {
    switch self {
    case .conflictingFolders(let projectName):
      return "\(projectName) 同時存在多個狀態資料夾，為避免覆寫內容，本次沒有自動合併。請先確認並整理這些資料夾。"
    }
  }
}

private struct JobTimeTracking {
  let startedAt: TimeInterval
  var pausedAt: TimeInterval?
  var pausedDuration: TimeInterval = 0

  func activeElapsed(at now: TimeInterval) -> TimeInterval {
    let currentPause = pausedAt.map { max(0, now - $0) } ?? 0
    return max(0, now - startedAt - pausedDuration - currentPause)
  }
}

@MainActor
final class CompressorStore: ObservableObject {
  @Published var sourceFolders: [SourceFolder] = []
  @Published var outputStrategy: OutputStrategy = .alongside
  @Published var centralizedOutputFolder: URL?
  @Published var jobs: [VideoJob] = []
  @Published private(set) var historyEntries: [TranscodeHistoryEntry] = []
  private var hiddenHistoryJobIDs: Set<UUID> = []
  var remoteScannedSourceIDs: Set<UUID> = []
  @Published var settings = CompressionSettings()
  @Published var isScanning = false
  @Published private(set) var isRelinking = false
  @Published var isRunning = false
  private(set) var archiveRunID = UUID()
  @Published var isStopping = false
  @Published var isPaused = false
  private var createdOutputDirectories: Set<URL> = []
  private(set) var scanFraction = 0.0
  @Published var scanProgressText = ""
  @Published var currentJobName = ""
  @Published var alertMessage: String?
  @Published private(set) var estimatedRemainingSeconds: TimeInterval?
  @Published private(set) var remainingTimeIsCalibrating = false

  lazy var workspaceRows = $jobs
    .throttle(for: .milliseconds(150), scheduler: RunLoop.main, latest: true)
    .eraseToAnyPublisher()

  let nativeMedia: NativeMediaService
  let ffmpeg: FFmpegService
  private let sessionPersistence: CompressionSessionPersistence
  private var cancellationChoice: ArchiveCancellationChoice?
  private var isStoppingForRelink = false
  private var offlinePauseMessage: String?
  private var queueTask: Task<Void, Never>?
  private var activeSourceURLs: [Int: URL] = [:]
  private var generatedReportURLs: [URL] = []
  private var importedResearchHistoryIDs: Set<UUID> = []
  private var sessionSaveTask: Task<Void, Never>?
  private var cancellables: Set<AnyCancellable> = []
  private var remainingTimeBaselines: [UUID: RemainingTimeBaseline] = [:]
  private var jobTimeTracking: [UUID: JobTimeTracking] = [:]
  private var workloadMultipliers: [EstimatedWorkload: [Double]] = [:]
  private var estimateConcurrency = 1
  private var liveProgress: [UUID: ArchiveJobProgress] = [:]
  private var lastProgressEstimate: TimeInterval = 0
  private var overallProgressWeights: [UUID: Double] = [:]

  init(
    nativeMedia: NativeMediaService = NativeMediaService(),
    ffmpeg: FFmpegService = FFmpegService(),
    sessionURL: URL = CompressionSessionPersistence.defaultFileURL()
  ) {
    self.nativeMedia = nativeMedia
    self.ffmpeg = ffmpeg
    self.sessionPersistence = CompressionSessionPersistence(fileURL: sessionURL)
    if let restored = try? sessionPersistence.load() {
      generatedReportURLs = restored.generatedReportURLs
      sourceFolders = restored.sourceFolders
      outputStrategy = restored.outputStrategy
      centralizedOutputFolder = restored.centralizedOutputFolder
      jobs = restored.jobs
      settings = restored.settings
      settings.migrateLegacyFormatSettings()
      historyEntries = restored.history
      hiddenHistoryJobIDs = restored.hiddenHistoryJobIDs
      importedResearchHistoryIDs = restored.importedResearchHistoryIDs
      synchronizeRestoredOutputFolders()
      recordProcessedJobsInHistory()
      scanProgressText = jobs.isEmpty ? "" : "已恢復上次的壓縮工作"
    }
    observeSessionChanges()
    if sessionURL.standardizedFileURL == CompressionSessionPersistence.defaultFileURL().standardizedFileURL,
      Bundle.main.bundleIdentifier == "local.videotools.archive-compressor",
      let research = try? CompressionSessionPersistence(
        fileURL: CompressionSessionPersistence.researchFileURL()
      ).load() {
      let merged = ResearchHistoryImporter.merge(
        current: historyEntries,
        research: research.history,
        importedIDs: importedResearchHistoryIDs
      )
      if merged.importedIDs != importedResearchHistoryIDs {
        historyEntries = merged.history
        importedResearchHistoryIDs = merged.importedIDs
        saveSessionNow()
      }
    }
  }

  var availableVideoEncoders: [VideoEncoder] {
    VideoEncoder.allCases
  }
  var canUseSelectedEncoder: Bool {
    let selected = selectedJobs
    if selected.isEmpty {
      return settings.videoEncoder == .hevcVideoToolbox ? nativeMedia.isAvailable : ffmpeg.isAvailable
    }
    return selected.allSatisfy { job in
      let plan = SmartCompressionPlanner.plan(for: job, baseSettings: settings)
      if plan.actionKind == .audioTranscode { return ffmpeg.isAvailable }
      guard let video = plan.videoSettings else { return true }
      guard video.videoEncoder == .hevcVideoToolbox else { return ffmpeg.isAvailable }
      let needsMain10 = video.pixelFormat == .yuv420p10 ||
        (video.pixelFormat == .automatic && job.metadata.isHigherThanEightBit)
      return nativeMedia.isAvailable && (!needsMain10 || nativeMedia.hardwareMain10EncoderVerified)
    }
  }

  var selectedSettingsErrors: [String] {
    var checked = Set<String>()
    return selectedJobs.flatMap { job -> [String] in
      let plan = SmartCompressionPlanner.plan(for: job, baseSettings: settings)
      let ext = job.sourceURL.pathExtension.lowercased()
      let errors = plan.videoSettings?.validationErrors ?? []
      return errors.compactMap { error in
        let message = "\(ext.uppercased()) · \(error)"
        return checked.insert(message).inserted ? message : nil
      }
    }
  }

  var selectedJobs: [VideoJob] {
    jobs.filter { $0.isSelected && ($0.state == .ready || $0.state == .failed) }
  }
  var totalInputBytes: Int64 { jobs.filter(\.isSelected).reduce(0) { $0 + $1.originalBytes } }
  var estimatedOutputBytes: Int64 {
    jobs.filter(\.isSelected).reduce(0) {
      $0 + SmartCompressionPlanner.estimatedOutputBytes(for: $1, baseSettings: settings)
    }
  }
  var estimatedSavingsBytes: Int64 { max(0, totalInputBytes - estimatedOutputBytes) }
  var remainingTimeText: String? {
    guard let estimatedRemainingSeconds else { return nil }
    let prefix = remainingTimeIsCalibrating ? "初步估算剩餘" : "預估剩餘"
    return "\(prefix) \(RemainingTimeFormatter.string(from: estimatedRemainingSeconds))"
  }
  var completedSavingsBytes: Int64 {
    jobs.reduce(0) { result, job in
      guard job.state == .completed, let outputBytes = job.outputBytes else { return result }
      return result + max(0, job.originalBytes - outputBytes)
    }
  }
  var overallProgress: Double {
    WorkloadProgress.fraction(for: jobs, progress: progressValue(for:)) { job in
      overallProgressWeights[job.id]
        ?? remainingTimeBaseline(for: job, settings: settings, includeStorageCosts: false).seconds
    }
  }

  var hasValidOutputDestination: Bool {
    outputStrategy == .alongside || centralizedOutputFolder != nil
  }
  var hasPausedJobs: Bool { jobs.contains { $0.state == .paused } }
  var isCancelling: Bool { cancellationChoice != nil }
  var canResume: Bool { (isRunning ? isPaused : hasPausedJobs) && !isStopping && !isScanning && !isRelinking }
  var hasConflictingOutputDestination: Bool {
    guard outputStrategy == .centralized, let centralizedOutputFolder else { return false }
    return sourceFolders.contains { $0.url == centralizedOutputFolder }
  }
  var canStartSelectedJobs: Bool {
    !isRunning
      && !isScanning
      && !selectedJobs.isEmpty
      && hasValidOutputDestination
      && !hasConflictingOutputDestination
      && canUseSelectedEncoder
      && selectedSettingsErrors.isEmpty
  }

  func chooseSourceFolders() {
    guard !isRunning && !isScanning else { return }
    let panel = NSOpenPanel()
    panel.title = "選擇一個或多個專案資料夾"
    panel.prompt = "加入來源"
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = true
    guard panel.runModal() == .OK else { return }

    addSourceFolders(panel.urls)
  }

  @discardableResult
  func addSourceFolders(_ urls: [URL]) -> Bool {
    guard !isRunning && !isScanning else { return false }
    var changed = false
    for url in urls.map(\.standardizedFileURL) {
      var isDirectory: ObjCBool = false
      guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
        isDirectory.boolValue
      else { continue }
      guard !sourceFolders.contains(where: { $0.url == url }) else { continue }
      let outputName = uniqueOutputName(for: url.lastPathComponent)
      sourceFolders.append(SourceFolder(url: url, outputName: outputName))
      changed = true
    }
    sourceFolders.sort { $0.url.path.localizedStandardCompare($1.url.path) == .orderedAscending }
    if changed {
      jobs = []
      scanProgressText = "來源已加入，準備完成後請按「開始掃描」"
    }
    return changed
  }

  func removeSourceFolder(_ source: SourceFolder) {
    guard !isRunning && !isScanning else { return }
    sourceFolders.removeAll { $0.id == source.id }
    jobs = []
    scanProgressText = sourceFolders.isEmpty ? "" : "來源已更新，準備完成後請按「開始掃描」"
  }

  func clearSourceFolders() {
    guard !isRunning && !isScanning else { return }
    sourceFolders = []
    jobs = []
    scanProgressText = ""
  }

  func chooseCentralizedOutputFolder() {
    guard !isRunning && !isScanning else { return }
    let panel = NSOpenPanel()
    panel.title = "選擇集中輸出的根資料夾"
    panel.prompt = "選擇輸出根目錄"
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.canCreateDirectories = true
    panel.allowsMultipleSelection = false
    if let centralizedOutputFolder { panel.directoryURL = centralizedOutputFolder }
    guard panel.runModal() == .OK, let url = panel.url else { return }
    centralizedOutputFolder = url.standardizedFileURL
  }

  func applyRecipe(_ recipe: EncodingRecipe) {
    guard !isRunning, !hasPausedJobs else { return }
    settings.activateRecipe(recipe)
  }

  func selectVideoEncoder(_ encoder: VideoEncoder) {
    guard !isRunning else { return }
    settings.videoEncoder = encoder
    settings.crf = encoder.recommendedCRF(for: settings.qualityRecipe)
    if encoder == .hevcVideoToolbox {
      if settings.container == .mkv { settings.container = .mp4 }
      if settings.audioCodec == .opus { settings.audioCodec = .aac }
      settings.frameRate = .source
      settings.deinterlace = .off
      settings.pixelFormat = .automatic
    }
    if encoder == .av1SVT && settings.container == .mov {
      settings.container = .mkv
    }
  }

  func scan() {
    guard !sourceFolders.isEmpty else {
      alertMessage = "請先加入至少一個來源資料夾。"
      return
    }
    scanFraction = 0
    isScanning = true
    jobs = []
    scanProgressText = "正在掃描 \(sourceFolders.count) 個專案資料夾…"
    let sources = sourceFolders
    let exclusions = destinationRoots(for: sources)

    Task {
      do {
        let discovered = try await VideoScanner.discover(sources: sources, excluding: exclusions)
        var scanned = Array<VideoJob?>(repeating: nil, count: discovered.count)
        let nativeMedia = nativeMedia
        let ffmpeg = ffmpeg
        let probeConcurrency = min(4, discovered.count)
        var nextIndex = 0
        var completedCount = 0

        await withTaskGroup(of: (Int, VideoJob).self) { group in
          func enqueue(_ index: Int) {
            let item = discovered[index]
            group.addTask {
              let metadata: VideoMetadata
              let needsNoMediaProbe = SidecarFileSupport.isSupported(item.url) || ImageFileSupport.isSupported(item.url) || !MediaFileSupport.isSupported(item.url)
              if needsNoMediaProbe {
                metadata = .unknown
              } else if ffmpeg.isAvailable {
                if let probed = try? await ffmpeg.probe(item.url) {
                  metadata = probed
                } else if let probed = try? await nativeMedia.probe(item.url) {
                  metadata = probed
                } else {
                  metadata = .unknown
                }
              } else if VideoFileSupport.isSupported(item.url) {
                metadata = (try? await nativeMedia.probe(item.url)) ?? .unknown
              } else {
                metadata = .unknown
              }
              var job = VideoJob(
                sourceFolder: item.sourceFolder,
                sourceURL: item.url,
                relativePath: item.relativePath,
                originalBytes: item.bytes,
                metadata: metadata
              )
              if metadata == .unknown && !needsNoMediaProbe {
                job.mediaRole = .projectFile
                job.classificationReason = "無法轉碼此媒體，完整複製原檔"
                job.message = job.classificationReason
              }
              return (index, job)
            }
          }

          for _ in 0..<probeConcurrency {
            enqueue(nextIndex)
            nextIndex += 1
          }
          while let (index, job) = await group.next() {
            scanned[index] = job
            completedCount += 1
            scanFraction = Double(completedCount) / Double(discovered.count)
            scanProgressText =
              "並行讀取影音資訊 \(completedCount) / \(discovered.count)・\(job.sourceDisplayName)"
            if completedCount % 10 == 0 || completedCount == discovered.count {
              jobs = scanned.compactMap { $0 }
            }
            if nextIndex < discovered.count {
              enqueue(nextIndex)
              nextIndex += 1
            }
          }
        }

        jobs = scanned.compactMap { $0 }
        if discovered.isEmpty {
          scanProgressText = "在 \(sources.count) 個來源中找不到專案檔案"
        } else {
          let cameraCount = jobs.filter { $0.mediaRole == .cameraOriginal }.count
          let audioCount = jobs.filter { $0.mediaRole == .audioMaster || $0.mediaRole == .compressedAudio }.count
          scanProgressText = "掃描完成：\(sources.count) 個專案、\(jobs.count) 個檔案（相機母檔 \(cameraCount)、音訊 \(audioCount)）"
        }
      } catch {
        alertMessage = error.localizedDescription
        scanProgressText = "掃描失敗"
      }
      isScanning = false
    }
  }

  func selectAll(_ selected: Bool) {
    guard !isRunning else { return }
    for index in jobs.indices where jobs[index].state == .ready {
      jobs[index].isSelected = selected
    }
  }

  func prepareFailedJobsForRetry() {
    requeueJobs(ids: Set(jobs.filter { $0.state.canRequeue }.map(\.id)))
  }

  @discardableResult
  func requeueJobs(ids: Set<UUID>) -> Bool {
    guard !isRunning, !isScanning, !isRelinking else { return false }
    let eligible = Set(jobs.filter { ids.contains($0.id) && $0.state.canRequeue }.map(\.id))
    guard !eligible.isEmpty else { return false }
    let availability = storageAvailability(for: eligible)
    guard availability.isAvailable else {
      alertMessage = storageUnavailableMessage(availability)
      return false
    }
    for index in jobs.indices where eligible.contains(jobs[index].id) {
      resetForRetry(at: index)
    }
    hiddenHistoryJobIDs.subtract(eligible)
    saveSessionNow()
    return true
  }

  @discardableResult
  func requeueHistoryEntries(ids: Set<UUID>) -> Bool {
    guard !isRunning, !isScanning, !isRelinking else { return false }
    let entries = historyEntries.filter { ids.contains($0.id) && $0.state.canRequeue }
    guard !entries.isEmpty else { return false }
    // Stage the entire selection and validate storage before changing the workspace.
    var stagedSources = sourceFolders
    var stagedJobs = jobs
    var eligible = Set<UUID>()
    for entry in entries {
      if let index = stagedJobs.firstIndex(where: { $0.id == entry.id }) {
        guard stagedJobs[index].state.canRequeue else { continue }
        eligible.insert(entry.id)
        continue
      }
      let components = entry.sourceURL.standardizedFileURL.pathComponents
      guard let rootIndex = components.lastIndex(of: entry.sourceDisplayName),
        rootIndex < components.count - 1
      else {
        alertMessage = "無法辨識「\(entry.displayName)」的專案根目錄，請重新加入來源並掃描。"
        return false
      }
      let oldRoot = URL(fileURLWithPath: NSString.path(withComponents: Array(components[...rootIndex])))
      let relativePath = NSString.path(withComponents: Array(components[(rootIndex + 1)...]))
      let source: SourceFolder
      if let existing = stagedSources.first(where: { $0.id == entry.sourceFolderID || $0.url == oldRoot }) {
        source = existing
      } else {
        var outputName = oldRoot.lastPathComponent
        var suffix = 2
        while stagedSources.contains(where: { $0.outputName.localizedCaseInsensitiveCompare(outputName) == .orderedSame }) {
          outputName = "\(oldRoot.lastPathComponent)_\(suffix)"
          suffix += 1
        }
        source = SourceFolder(id: entry.sourceFolderID ?? UUID(), url: oldRoot, outputName: outputName)
        stagedSources.append(source)
      }
      stagedJobs.append(VideoJob(
        id: entry.id, sourceFolder: source,
        sourceURL: source.url.appendingPathComponent(relativePath),
        relativePath: relativePath, originalBytes: entry.originalBytes, mediaRole: entry.mediaRole
      ))
      eligible.insert(entry.id)
    }
    guard !eligible.isEmpty else { return false }
    let availability = StorageAvailabilityChecker.check(
      sources: stagedSources, jobs: stagedJobs, jobIDs: eligible,
      outputStrategy: outputStrategy, centralizedOutputFolder: centralizedOutputFolder
    )
    guard availability.isAvailable else {
      alertMessage = storageUnavailableMessage(availability)
      return false
    }
    for index in stagedJobs.indices where eligible.contains(stagedJobs[index].id) {
      stagedJobs[index].state = .ready
      stagedJobs[index].progress = 0
      stagedJobs[index].message = "已從轉碼紀錄重新加入隊列；開始處理時會沿用目前設定"
      stagedJobs[index].outputURL = nil
      stagedJobs[index].outputBytes = nil
      stagedJobs[index].isSelected = true
    }
    sourceFolders = stagedSources
    jobs = stagedJobs
    hiddenHistoryJobIDs.subtract(eligible)
    saveSessionNow()
    return true
  }

  @discardableResult
  func reconnectHistoryEntries(ids: Set<UUID>, with selectedURL: URL) async -> Set<UUID> {
    guard !isRunning, !isScanning, !isRelinking else { return [] }
    let entries = historyEntries.filter { entry in
      ids.contains(entry.id) && entry.state.canRequeue
        && !jobs.contains(where: { $0.id == entry.id && $0.state == .completed })
    }
    guard !entries.isEmpty else { return [] }
    var oldRoot: URL?
    var candidates: [VideoJob] = []
    for entry in entries {
      let components = entry.sourceURL.standardizedFileURL.pathComponents
      guard let index = components.lastIndex(of: entry.sourceDisplayName), index < components.count - 1 else {
        alertMessage = "無法辨識「\(entry.displayName)」的專案根目錄。"
        return []
      }
      let root = URL(fileURLWithPath: NSString.path(withComponents: Array(components[...index])), isDirectory: true)
      guard oldRoot == nil || oldRoot == root else {
        alertMessage = "所選檔案來自不同專案，請分別重新連接。"
        return []
      }
      oldRoot = root
      let relativePath = NSString.path(withComponents: Array(components[(index + 1)...]))
      candidates.append(VideoJob(
        id: entry.id, sourceFolder: SourceFolder(url: root), sourceURL: entry.sourceURL,
        relativePath: relativePath, originalBytes: entry.originalBytes, mediaRole: entry.mediaRole
      ))
    }
    guard let oldRoot else { return [] }
    let selected = selectedURL.standardizedFileURL
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: selected.path, isDirectory: &isDirectory), isDirectory.boolValue else {
      alertMessage = "選取的位置不是可讀取的專案資料夾。"
      return []
    }
    isRelinking = true
    defer { isRelinking = false }
    let resolution = await Task.detached(priority: .utility) {
      SourceRelinkResolver.resolve(selectedFolder: selected, jobs: candidates, originalRoot: oldRoot)
    }.value
    guard case .matched(let match) = resolution else {
      alertMessage = relinkErrorMessage(resolution)
      return []
    }
    let relatedHistory = historyEntries.filter { entry in
      entry.sourceFolderID == entries[0].sourceFolderID
        && entry.sourceURL.standardizedFileURL.path.hasPrefix(oldRoot.standardizedFileURL.path + "/")
    }
    let recordedOutputNames = Set(relatedHistory.compactMap { entry in
      entry.outputURL.flatMap { historicalOutputFolder(for: $0)?.name }
    })
    guard recordedOutputNames.count <= 1 else {
      alertMessage = "找到多個可能的封存資料夾，請先確認原專案的輸出位置，避免寫入錯誤資料夾。"
      return []
    }
    let oldOutputParent = outputStrategy == .alongside
      ? oldRoot.deletingLastPathComponent() : centralizedOutputFolder
    let newOutputParent = outputStrategy == .alongside
      ? match.root.deletingLastPathComponent() : centralizedOutputFolder
    let recordedName = recordedOutputNames.first
    let oldCandidates = oldOutputParent.map {
      existingArchiveFolders(in: $0, projectName: oldRoot.lastPathComponent, outputName: recordedName)
    } ?? []
    let newCandidates = oldOutputParent == newOutputParent ? [] : (newOutputParent.map {
      existingArchiveFolders(in: $0, projectName: oldRoot.lastPathComponent, outputName: recordedName)
    } ?? [])
    let possibleFolders: [(name: String, root: URL, state: ProjectOutputState)]
    if recordedName != nil {
      let scored = (oldCandidates + newCandidates).map { candidate in
        let matches = relatedHistory.filter { entry in
          guard let output = entry.outputURL,
            let recorded = historicalOutputFolder(for: output),
            recorded.name == candidate.name
          else { return false }
          let prefix = recorded.root.standardizedFileURL.path + "/"
          let path = output.standardizedFileURL.path
          guard path.hasPrefix(prefix) else { return false }
          return FileManager.default.fileExists(atPath: candidate.root
            .appendingPathComponent(String(path.dropFirst(prefix.count))).path)
        }.count
        return (candidate, matches)
      }
      let best = scored.map(\.1).max() ?? 0
      possibleFolders = best > 0 ? scored.filter { $0.1 == best }.map(\.0) : []
    } else {
      let preferredCandidates = oldCandidates.isEmpty ? newCandidates : oldCandidates
      let unfinishedCandidates = preferredCandidates.filter { $0.state != .completed }
      possibleFolders = unfinishedCandidates.isEmpty ? preferredCandidates : unfinishedCandidates
    }
    guard possibleFolders.count <= 1 else {
      alertMessage = "找到多個可能的舊封存資料夾，為避免寫入錯誤位置，請先確認或整理這些資料夾。"
      return []
    }
    if recordedName != nil && possibleFolders.isEmpty {
      alertMessage = "找不到這批工作先前已有完成檔案的封存資料夾。請確認原封存資料夾仍已連線，或將它搬到新專案旁；隊列尚未變更。"
      return []
    }
    let existingFolder = possibleFolders.first
    let outputName = existingFolder?.name ?? recordedName
      ?? sourceFolders.first(where: { $0.id == entries[0].sourceFolderID })?.outputName
      ?? oldRoot.lastPathComponent
    let outputParent = existingFolder?.root.deletingLastPathComponent() ?? newOutputParent
    let outputParentOverride = outputStrategy == .alongside && outputParent != match.root.deletingLastPathComponent()
      ? outputParent : nil
    let candidateSource = SourceFolder(url: match.root, outputName: outputName,
      outputParentURL: outputParentOverride)
    let source = sourceFolders.first(where: {
      $0.url.standardizedFileURL == match.root && $0.outputName == outputName
        && OutputPathBuilder.destinationRoot(for: $0, strategy: outputStrategy,
          centralizedRoot: centralizedOutputFolder)
          == OutputPathBuilder.destinationRoot(for: candidateSource, strategy: outputStrategy,
            centralizedRoot: centralizedOutputFolder)
    }) ?? SourceFolder(
      id: entries[0].sourceFolderID.flatMap { id in
        sourceFolders.contains(where: { $0.id == id }) ? nil : id
      } ?? UUID(),
      url: match.root, outputName: outputName, outputParentURL: outputParentOverride
    )
    let stateRoots = OutputPathBuilder.stateRoots(
      for: source, strategy: outputStrategy, centralizedRoot: centralizedOutputFolder
    )
    let existingRoots = stateRoots.values.filter { FileManager.default.fileExists(atPath: $0.path) }
    guard existingRoots.count <= 1 else {
      alertMessage = "同一專案有多個狀態資料夾，請先整理後再重新加入隊列。"
      return []
    }
    let destination = OutputPathBuilder.destinationRoot(
      for: source, strategy: outputStrategy, centralizedRoot: centralizedOutputFolder
    )
    if let destination, let conflictingSource = sourceFolders.first(where: {
      $0.id != source.id && OutputPathBuilder.destinationRoot(
        for: $0, strategy: outputStrategy, centralizedRoot: centralizedOutputFolder
      ) == destination
    }) {
      alertMessage = "輸出位置已由「\(conflictingSource.displayName)」使用，請先確認專案來源。"
      return []
    }
    let newJobs = zip(entries, candidates).compactMap { entry, candidate -> VideoJob? in
      guard let file = match.fileURLs[entry.id] else { return nil }
      var job = VideoJob(
        id: entry.id, sourceFolder: source, sourceURL: file,
        relativePath: candidate.relativePath, originalBytes: entry.originalBytes, mediaRole: entry.mediaRole,
        classificationReason: "從轉碼紀錄重新連接"
      )
      job.message = "已重新連接並加入隊列；開始處理時會沿用目前設定"
      return job
    }
    guard newJobs.count == entries.count else { return [] }
    let newIDs = Set(newJobs.map(\.id))
    let availability = StorageAvailabilityChecker.check(
      sources: [source], jobs: newJobs, jobIDs: newIDs,
      outputStrategy: outputStrategy, centralizedOutputFolder: centralizedOutputFolder
    )
    guard availability.isAvailable else {
      alertMessage = storageUnavailableMessage(availability)
      return []
    }
    jobs.removeAll { newIDs.contains($0.id) }
    if !sourceFolders.contains(where: { $0.id == source.id }) { sourceFolders.append(source) }
    jobs.append(contentsOf: newJobs)
    if let existingRoot = existingRoots.first {
      for index in historyEntries.indices where
        historyEntries[index].sourceFolderID == entries[0].sourceFolderID
          && historyEntries[index].sourceURL.standardizedFileURL.path.hasPrefix(oldRoot.standardizedFileURL.path + "/") {
        guard let oldOutput = historyEntries[index].outputURL,
          let recorded = historicalOutputFolder(for: oldOutput), recorded.name == outputName
        else { continue }
        let prefix = recorded.root.standardizedFileURL.path + "/"
        let path = oldOutput.standardizedFileURL.path
        guard path.hasPrefix(prefix) else { continue }
        let relocated = existingRoot.appendingPathComponent(String(path.dropFirst(prefix.count)))
        if FileManager.default.fileExists(atPath: relocated.path) {
          historyEntries[index].outputURL = relocated
        }
      }
    }
    hiddenHistoryJobIDs.subtract(newIDs)
    saveSessionNow()
    return newIDs
  }

  private func historicalOutputFolder(for url: URL) -> (name: String, root: URL)? {
    let components = url.standardizedFileURL.pathComponents
    for index in components.indices.reversed() {
      for state in ProjectOutputState.allCases {
        let suffix = "_" + state.rawValue
        guard components[index].hasSuffix(suffix) else { continue }
        let name = String(components[index].dropLast(suffix.count))
        guard !name.isEmpty else { continue }
        let root = URL(fileURLWithPath: NSString.path(withComponents: Array(components[...index])), isDirectory: true)
        return (name, root)
      }
    }
    return nil
  }

  private func existingArchiveFolders(
    in parent: URL,
    projectName: String,
    outputName: String?
  ) -> [(name: String, root: URL, state: ProjectOutputState)] {
    guard let folders = try? FileManager.default.contentsOfDirectory(
      at: parent, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
    ) else { return [] }
    return folders.compactMap { folder in
      guard (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return nil }
      for state in ProjectOutputState.allCases {
        let suffix = "_" + state.rawValue
        guard folder.lastPathComponent.hasSuffix(suffix) else { continue }
        let name = String(folder.lastPathComponent.dropLast(suffix.count))
        let matches = outputName.map { name == $0 }
          ?? (name == projectName || name.hasPrefix(projectName + "_"))
        if matches { return (name, folder.standardizedFileURL, state) }
      }
      return nil
    }
    .sorted { $0.root.path < $1.root.path }
  }

  @discardableResult
  func requeueHistoryProject(_ entries: [TranscodeHistoryEntry]) -> Set<UUID> {
    guard !isRunning, !isScanning, !isRelinking, !entries.isEmpty else { return [] }
    var rootURL: URL?
    var relativePaths: [String] = []
    for entry in entries {
      let components = entry.sourceURL.standardizedFileURL.pathComponents
      guard let rootIndex = components.lastIndex(of: entry.sourceDisplayName),
        rootIndex < components.count - 1
      else {
        alertMessage = "無法辨識「\(entry.displayName)」的專案根目錄，請重新加入來源並掃描。"
        return []
      }
      let entryRoot = URL(fileURLWithPath: NSString.path(withComponents: Array(components[...rootIndex])))
      guard rootURL == nil || rootURL == entryRoot else {
        alertMessage = "這批紀錄的來源路徑不一致，請分別重新加入專案。"
        return []
      }
      rootURL = entryRoot
      relativePaths.append(NSString.path(withComponents: Array(components[(rootIndex + 1)...])))
    }
    guard let rootURL else { return [] }

    var suffix = 2
    var source: SourceFolder
    repeat {
      source = SourceFolder(url: rootURL, outputName: "\(rootURL.lastPathComponent)_\(suffix)")
      suffix += 1
    } while sourceFolders.contains(where: { $0.outputName.localizedCaseInsensitiveCompare(source.outputName) == .orderedSame }) ||
        OutputPathBuilder.stateRoots(for: source, strategy: outputStrategy, centralizedRoot: centralizedOutputFolder)
          .values.contains(where: { FileManager.default.fileExists(atPath: $0.path) })

    let newJobs = zip(entries, relativePaths).map { entry, relativePath in
      var job = VideoJob(sourceFolder: source, sourceURL: source.url.appendingPathComponent(relativePath),
        relativePath: relativePath, originalBytes: entry.originalBytes, mediaRole: entry.mediaRole,
        classificationReason: "從轉碼紀錄重新加入")
      job.message = "已從轉碼紀錄重新加入；將另存至「\(source.outputName)」的新封存資料夾"
      return job
    }
    let newIDs = Set(newJobs.map(\.id))
    let availability = StorageAvailabilityChecker.check(
      sources: [source], jobs: newJobs, jobIDs: newIDs,
      outputStrategy: outputStrategy, centralizedOutputFolder: centralizedOutputFolder
    )
    guard availability.isAvailable else {
      alertMessage = storageUnavailableMessage(availability)
      return []
    }
    sourceFolders.append(source)
    jobs.append(contentsOf: newJobs)
    saveSessionNow()
    return newIDs
  }

  @discardableResult
  func clearHistoryEntries(ids: Set<UUID>) -> Int {
    guard !isRunning, !isScanning, !isRelinking else { return 0 }
    let removing = Set(historyEntries.filter { ids.contains($0.id) }.map(\.id))
    guard !removing.isEmpty else { return 0 }
    hiddenHistoryJobIDs.formUnion(removing.intersection(Set(jobs.map(\.id))))
    historyEntries.removeAll { removing.contains($0.id) }
    saveSessionNow()
    return removing.count
  }

  func retryJob(id: UUID, startImmediately: Bool = false) {
    guard !isRunning && !isScanning && !isRelinking,
      let index = jobs.firstIndex(where: { $0.id == id }),
      jobs[index].state.canRequeue
    else { return }
    if startImmediately,
      !ensureStorageAvailable(for: [id], offersRelinking: true, onRelinked: { [weak self] in
        self?.retryJob(id: id, startImmediately: true)
      })
    {
      return
    }
    resetForRetry(at: index)
    if startImmediately {
      start()
    }
  }

  private func resetForRetry(at index: Int) {
    hiddenHistoryJobIDs.remove(jobs[index].id)
    jobs[index].state = .ready
    jobs[index].progress = 0
    jobs[index].message = nil
    jobs[index].outputURL = nil
    jobs[index].outputBytes = nil
    jobs[index].isSelected = true
  }

  func start() {
    guard !isRunning, !isScanning, !isRelinking else { return }
    guard !selectedJobs.isEmpty else {
      alertMessage = "請至少選擇一個等待中的檔案。"
      return
    }
    guard hasValidOutputDestination else {
      alertMessage = "輸出位置尚未設定。"
      return
    }
    if hasConflictingOutputDestination {
      alertMessage = "集中輸出資料夾不可與來源資料夾相同，否則可能在下次掃描時重複加入輸出影片。"
      return
    }
    archiveRunID = UUID()
    let startingJobIDs = Set(selectedJobs.map(\.id))
    let availability = storageAvailability(for: startingJobIDs)
    guard availability.isAvailable else {
      pauseForOfflineStorage(storageUnavailableMessage(availability, includesRecovery: false))
      return
    }
    let errors = selectedSettingsErrors
    guard errors.isEmpty else {
      alertMessage = errors.joined(separator: "\n")
      return
    }
    guard canUseSelectedEncoder else {
      alertMessage = "所選格式需要的編碼器無法使用。請在「封存設定」檢查對應格式的編碼器。"
      return
    }

    if settings.deleteOriginalAfterVerification {
      let alert = NSAlert()
      alert.alertStyle = .critical
      alert.messageText = "確定要在驗證後永久刪除可刪除的原始影音？"
      alert.informativeText =
        "SMB / NAS 通常無法移到 macOS 垃圾桶。只有通過編碼、解析度、音訊、字幕、時長與容量驗證的檔案才會刪除；相機母檔／可能 Log 會強制保留。其他刪除仍無法復原。"
      alert.addButton(withTitle: "保留原檔")
      alert.addButton(withTitle: "確認永久刪除")
      guard alert.runModal() == .alertSecondButtonReturn else {
        settings.deleteOriginalAfterVerification = false
        return
      }
    }

    createdOutputDirectories.removeAll()
    let startingSourceIDs = Set(selectedJobs.map(\.sourceFolderID))
    do {
      try transitionOutputFolders(for: startingSourceIDs, to: .compressing, createIfMissing: true)
    } catch {
      alertMessage = error.localizedDescription
      return
    }

    for index in jobs.indices where startingJobIDs.contains(jobs[index].id) && jobs[index].state == .failed {
      resetForRetry(at: index)
    }
    isRunning = true
    isStopping = false
    isPaused = false
    offlinePauseMessage = nil
    let runSettings = settings
    prepareRemainingTimeEstimate(settings: runSettings)
    nativeMedia.prepareForBatch()
    let isBackgroundMode = runSettings.resourceUsageMode == .responsive
    let activityOptions: ProcessInfo.ActivityOptions =
      isBackgroundMode
      ? [.background, .idleSystemSleepDisabled, .suddenTerminationDisabled]
      : [.userInitiated, .idleSystemSleepDisabled, .suddenTerminationDisabled]
    let activity = ProcessInfo.processInfo.beginActivity(
      options: activityOptions,
      reason: "正在批次智慧壓縮多個影音專案"
    )

    Task(priority: isBackgroundMode ? .utility : .userInitiated) {
      let monitor = Task { await monitorActiveSources() }
      let queue = Task { await runQueue(settings: runSettings) }
      queueTask = queue
      await queue.value
      queueTask = nil
      monitor.cancel()
      if let choice = cancellationChoice {
        finishCancellation(choice)
        if choice == .keepCompleted {
          await writeReports(settings: runSettings)
        }
      } else {
        if !isStoppingForRelink {
          do {
            try transitionOutputFoldersToCurrentStates(for: startingSourceIDs)
          } catch {
            if offlinePauseMessage == nil { alertMessage = error.localizedDescription }
          }
          recordProcessedJobsInHistory()
        }
        if !isStopping {
          await writeReports(settings: runSettings)
        }
      }
      cancellationChoice = nil
      ProcessInfo.processInfo.endActivity(activity)
      isRunning = false
      isStopping = false
      isPaused = false
      currentJobName = ""
      estimatedRemainingSeconds = nil
      remainingTimeIsCalibrating = false
      saveSessionNow()
      isStoppingForRelink = false
    }
  }

  private func monitorActiveSources() async {
    while !Task.isCancelled {
      do { try await Task.sleep(for: .seconds(1)) }
      catch { return }
      let sources = activeSourceURLs
      let offline = await Task.detached(priority: .utility) {
        sources.first { StorageAvailabilityChecker.sourceIsOffline($0.value) }
      }.value
      guard !Task.isCancelled else { return }
      if let (index, url) = offline, activeSourceURLs[index] == url {
        pauseForOfflineStorage(StorageAccessError.sourceUnavailable(url).localizedDescription)
        return
      }
    }
  }

  private func pauseForOfflineStorage(_ reason: String) {
    guard !isStopping else { return }
    let message = "封存已暫停。\n\(reason)\n請重新連線、將雲端素材下載到本機，或重新連結來源位置，再按「繼續」。"
    offlinePauseMessage = message
    if isRunning {
      isStopping = true
      isPaused = true
      pauseRemainingTimeTracking()
      queueTask?.cancel()
      nativeMedia.cancelActiveProcess()
      ffmpeg.cancelActiveProcess()
    }
    jobs = jobs.map { job in
      guard job.isSelected, [.ready, .compressing, .failed, .paused].contains(job.state) else { return job }
      var paused = job
      paused.state = .paused
      paused.progress = 0
      paused.message = message
      return paused
    }
    alertMessage = message
    saveSessionNow()
  }

  func pause() {
    guard isRunning, !isPaused, !isStopping else { return }
    isPaused = true
    pauseRemainingTimeTracking()
    nativeMedia.pauseActiveProcesses()
    ffmpeg.pauseActiveProcess()
    for index in jobs.indices where jobs[index].state == .compressing {
      jobs[index].state = .paused
      jobs[index].message = "已暫停；按「繼續壓縮」可從目前進度繼續"
    }
    do {
      try transitionOutputFolders(
        for: Set(jobs.filter { $0.state == .paused }.map(\.sourceFolderID)),
        to: .paused,
        createIfMissing: false
      )
    } catch {
      alertMessage = error.localizedDescription
    }
    saveSessionNow()
  }

  func cancelArchive(_ choice: ArchiveCancellationChoice) {
    guard (isPaused || hasPausedJobs), !isStopping, !isRelinking else { return }
    cancellationChoice = choice
    isStopping = true
    // Wake suspended encoders so cancellation can drain before output cleanup.
    nativeMedia.cancelActiveProcess()
    ffmpeg.cancelActiveProcess()
    if !isRunning {
      finishCancellation(choice)
      cancellationChoice = nil
      isStopping = false
      isPaused = false
      saveSessionNow()
    }
  }

  private func finishCancellation(_ choice: ArchiveCancellationChoice) {
    let sourceIDs = Set(jobs.filter { $0.isSelected || $0.state == .paused }.map(\.sourceFolderID))
    let sources = sourceFolders.filter { sourceIDs.contains($0.id) }
    let roots = destinationRoots(for: sources)
    let protectedPaths = Set(jobs.map { $0.sourceURL.resolvingSymlinksInPath().standardizedFileURL.path })
    var errors: [String] = []
    // Pausing renames the output folder. Find partials in every state root,
    // including the original-copy fallback path, after all workers have drained.
    for job in jobs where sourceIDs.contains(job.sourceFolderID) && [.paused, .compressing].contains(job.state) {
      let plan = SmartCompressionPlanner.plan(for: job, baseSettings: settings)
      guard let source = sources.first(where: { $0.id == job.sourceFolderID }) else { continue }
      let jobRoots = destinationRoots(for: [source])
      for root in jobRoots {
        let candidates = Set([
          OutputPathBuilder.partialURL(for: OutputPathBuilder.finalURL(for: job, root: root, plan: plan)),
          OutputPathBuilder.partialURL(for: root.appendingPathComponent(job.relativePath))
        ])
        for partial in candidates where FileManager.default.fileExists(atPath: partial.path) {
          do { try removeGeneratedFile(partial, roots: jobRoots, protectedPaths: protectedPaths) }
          catch { errors.append("\(partial.lastPathComponent)：\(error.localizedDescription)") }
        }
      }
    }
    for index in jobs.indices where sourceIDs.contains(jobs[index].sourceFolderID) {
      if jobs[index].state == .paused || jobs[index].state == .compressing || (jobs[index].state == .ready && jobs[index].isSelected) {
        jobs[index].state = .cancelled
        jobs[index].message = "使用者已取消封存"
        jobs[index].progress = 0
      }
    }
    if choice == .deleteGenerated {
      for index in jobs.indices where sourceIDs.contains(jobs[index].sourceFolderID) {
        guard let output = jobs[index].outputURL else { continue }
        do {
          try removeGeneratedFile(output, roots: roots, protectedPaths: protectedPaths)
          jobs[index].outputURL = nil
          jobs[index].outputBytes = nil
          jobs[index].progress = 0
          jobs[index].state = .cancelled
          jobs[index].message = "使用者已取消封存並刪除產生的檔案"
        } catch { errors.append("\(output.lastPathComponent)：\(error.localizedDescription)") }
      }
      let reportRoots = roots + (centralizedOutputFolder.map { [$0] } ?? [])
      var removedReports: Set<URL> = []
      for report in generatedReportURLs {
        guard reportRoots.contains(where: { report.standardizedFileURL.path.hasPrefix($0.standardizedFileURL.path + "/") }) else { continue }
        do {
          try removeGeneratedFile(report, roots: reportRoots, protectedPaths: protectedPaths)
          removedReports.insert(report)
        } catch { errors.append("\(report.lastPathComponent)：\(error.localizedDescription)") }
      }
      generatedReportURLs.removeAll { removedReports.contains($0) }
      // Some projects never reached the first write. Only prune directories we created.
      for directory in createdOutputDirectories.sorted(by: { $0.path.count > $1.path.count }) {
        let path = directory.standardizedFileURL.path
        guard roots.contains(where: { path == $0.path || path.hasPrefix($0.path + "/") }),
          !protectedPaths.contains(path) else { continue }
        if rmdir(path) != 0 && errno != ENOENT && errno != ENOTEMPTY {
          errors.append(directory.lastPathComponent + "：" + String(cString: strerror(errno)))
        }
      }
      createdOutputDirectories.removeAll()
    } else {
      do { try transitionOutputFoldersToCurrentStates(for: sourceIDs) }
      catch { alertMessage = error.localizedDescription }
    }
    if !errors.isEmpty { alertMessage = "封存已取消，但部分輸出無法刪除：\n" + errors.joined(separator: "\n") }
    recordProcessedJobsInHistory()
    estimatedRemainingSeconds = nil
    remainingTimeIsCalibrating = false
    currentJobName = ""
    saveSessionNow()
  }

  private func removeGeneratedFile(_ url: URL, roots: [URL], protectedPaths: Set<String>) throws {
    let fileManager = FileManager.default
    let path = url.resolvingSymlinksInPath().standardizedFileURL.path
    guard !protectedPaths.contains(path), let root = roots.first(where: {
      path.hasPrefix($0.resolvingSymlinksInPath().standardizedFileURL.path + "/")
    }) else {
      throw CocoaError(.fileWriteNoPermission)
    }
    // A disconnected destination must not be mistaken for successfully deleted output.
    guard fileManager.fileExists(atPath: root.deletingLastPathComponent().path) else {
      throw StorageAccessError.destinationUnavailable(root)
    }
    if fileManager.fileExists(atPath: url.path) {
      let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
      guard values.isRegularFile == true, values.isSymbolicLink != true else { throw CocoaError(.fileWriteNoPermission) }
      try fileManager.removeItem(at: url)
    }
    var directory = url.deletingLastPathComponent()
    while directory.standardizedFileURL == root.standardizedFileURL || directory.standardizedFileURL.path.hasPrefix(root.standardizedFileURL.path + "/") {
      if directory.standardizedFileURL == centralizedOutputFolder?.standardizedFileURL { break }
      guard fileManager.fileExists(atPath: directory.path),
        try fileManager.contentsOfDirectory(atPath: directory.path).isEmpty else { break }
      if rmdir(directory.path) != 0 { break }
      if directory.standardizedFileURL == root.standardizedFileURL { break }
      directory.deleteLastPathComponent()
    }
  }

  func resume() { resume(offersRelinking: true) }

  func resume(offersRelinking: Bool) {
    guard canResume, !isRelinking else { return }
    let pausedJobIDs = Set(jobs.filter { $0.state == .paused }.map(\.id))
    guard ensureStorageAvailable(for: pausedJobIDs, offersRelinking: offersRelinking && !isRunning, onRelinked: { [weak self] in
      self?.resume()
    }) else {
      return
    }
    if isRunning {
      do {
        try transitionOutputFolders(
          for: Set(jobs.filter { $0.state == .paused }.map(\.sourceFolderID)),
          to: .compressing,
          createIfMissing: false
        )
      } catch {
        alertMessage = error.localizedDescription
        return
      }
      for index in jobs.indices where jobs[index].state == .paused {
        jobs[index].state = .compressing
      }
      resumeRemainingTimeTracking()
      isPaused = false
      nativeMedia.resumeActiveProcesses()
      ffmpeg.resumeActiveProcess()
      return
    }

    for index in jobs.indices where jobs[index].state == .paused {
      jobs[index].state = .ready
      jobs[index].progress = 0
      jobs[index].message = "已從上次安全暫停點恢復；此檔案將從頭重新處理"
      jobs[index].isSelected = true
    }
    start()
  }

  func prepareForTermination() {
    guard isRunning else {
      saveSessionNow()
      return
    }
    isStopping = true
    isPaused = true
    nativeMedia.pauseActiveProcesses()
    ffmpeg.pauseActiveProcess()
    for index in jobs.indices where jobs[index].state == .compressing {
      jobs[index].state = .paused
      jobs[index].message = "App 已關閉；下次開啟可繼續這批工作"
    }
    try? transitionOutputFolders(
      for: Set(jobs.filter { $0.state == .paused }.map(\.sourceFolderID)),
      to: .paused,
      createIfMissing: false
    )
    saveSessionNow()
    nativeMedia.cancelActiveProcess()
    ffmpeg.cancelActiveProcess()
  }

  func revealOutputs() {
    let roots = outputRoots(for: sourceFolders).filter {
      FileManager.default.fileExists(atPath: $0.path)
    }
    guard !roots.isEmpty else {
      alertMessage = "輸出資料夾尚未建立。"
      return
    }
    NSWorkspace.shared.activateFileViewerSelecting(roots)
  }

  @discardableResult
  func replaceSourceFolderURL(
    id: UUID,
    with newURL: URL,
    requiredJobIDs: Set<UUID>? = nil
  ) -> Bool {
    guard !isRunning, !isScanning, !isRelinking else { return false }
    guard let sourceIndex = sourceFolders.firstIndex(where: { $0.id == id }) else { return false }
    let standardizedURL = newURL.standardizedFileURL
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: standardizedURL.path, isDirectory: &isDirectory),
      isDirectory.boolValue
    else { return false }

    let jobsToValidate = relinkableJobs(for: id, requiredJobIDs: requiredJobIDs)
    let resolution = SourceRelinkResolver.resolve(
      selectedFolder: standardizedURL,
      jobs: jobsToValidate,
      originalRoot: sourceFolders[sourceIndex].url
    )
    guard case .matched(let match) = resolution else {
      alertMessage = relinkErrorMessage(resolution)
      return false
    }

    applySourceRelink(id: id, match: match)
    saveSessionNow()
    return true
  }

  func chooseReplacementProjectFolder(id: UUID) {
    guard let source = sourceFolders.first(where: { $0.id == id }),
      !isScanning, !isRelinking, !isStopping, (!isRunning || isPaused)
    else { return }
    let panel = NSOpenPanel()
    panel.title = "重新連接專案資料夾「\(source.displayName)」"
    panel.message = "請選擇搬移後的專案資料夾，或 NAS／外接磁碟的新掛載位置。會核對待處理檔案的相對路徑、檔名與容量。"
    panel.prompt = "重新連接"
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = false
    if FileManager.default.fileExists(atPath: source.url.deletingLastPathComponent().path) {
      panel.directoryURL = source.url.deletingLastPathComponent()
    }
    guard panel.runModal() == .OK, let selectedURL = panel.url else { return }
    Task { await reconnectProjectFolder(id: id, with: selectedURL) }
  }

  @discardableResult
  func reconnectProjectFolder(id: UUID, with selectedURL: URL) async -> Bool {
    guard let source = sourceFolders.first(where: { $0.id == id }),
      !isScanning, !isRelinking, !isStopping, (!isRunning || isPaused)
    else { return false }
    let selected = selectedURL.standardizedFileURL
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: selected.path, isDirectory: &isDirectory),
      isDirectory.boolValue
    else {
      alertMessage = "選取的位置不是可讀取的專案資料夾。"
      return false
    }
    isRelinking = true
    defer { isRelinking = false }
    let candidates = relinkableJobs(for: id)
    let result = await Task.detached(priority: .utility) {
      SourceRelinkResolver.resolve(selectedFolder: selected, jobs: candidates, originalRoot: source.url)
    }.value
    guard case .matched(let match) = result else {
      alertMessage = relinkErrorMessage(result)
      return false
    }
    if sourceFolders.contains(where: { $0.id != id && $0.url.standardizedFileURL == match.root }) {
      alertMessage = "此專案資料夾已加入來源清單。"
      return false
    }
    if outputStrategy == .centralized, centralizedOutputFolder?.standardizedFileURL == match.root {
      alertMessage = "集中輸出資料夾不可與來源資料夾相同。"
      return false
    }
    if isRunning {
      // An in-flight encoder still holds old file descriptors. Drain it before
      // changing any URL; the paused file is restarted on the next resume.
      isStoppingForRelink = true
      isStopping = true
      nativeMedia.cancelActiveProcess()
      ffmpeg.cancelActiveProcess()
      while isRunning { try? await Task.sleep(for: .milliseconds(100)) }
    }
    applySourceRelink(id: id, match: match)
    for index in jobs.indices where jobs[index].sourceFolderID == id && jobs[index].state == .paused {
      jobs[index].progress = 0
      jobs[index].message = "已重新連接專案資料夾；按「繼續」會從頭處理此檔案"
    }
    saveSessionNow()
    return true
  }

  private func relinkableJobs(for id: UUID, requiredJobIDs: Set<UUID>? = nil) -> [VideoJob] {
    jobs.filter {
      $0.sourceFolderID == id && $0.state != .completed
        && (requiredJobIDs == nil || requiredJobIDs!.contains($0.id))
    }
  }

  private func applySourceRelink(id: UUID, match: SourceRelinkMatch) {
    guard let sourceIndex = sourceFolders.firstIndex(where: { $0.id == id }) else { return }
    let oldRoot = sourceFolders[sourceIndex].url.standardizedFileURL
    sourceFolders[sourceIndex].url = match.root
    for index in jobs.indices where jobs[index].sourceFolderID == id {
      jobs[index].sourceRootURL = match.root
      jobs[index].sourceURL = match.fileURLs[jobs[index].id]
        ?? match.root.appendingPathComponent(jobs[index].relativePath)
      if outputStrategy == .alongside, sourceFolders[sourceIndex].outputParentURL == nil,
        let outputURL = jobs[index].outputURL?.standardizedFileURL {
        let oldParent = oldRoot.deletingLastPathComponent().path + "/"
        if outputURL.path.hasPrefix(oldParent) {
          let relative = String(outputURL.path.dropFirst(oldParent.count))
          let relocatedOutput = match.root.deletingLastPathComponent()
            .appendingPathComponent(relative)
          if FileManager.default.fileExists(atPath: relocatedOutput.path) {
            jobs[index].outputURL = relocatedOutput
          }
        }
      }
    }
  }

  private func relinkErrorMessage(_ result: SourceRelinkResult) -> String {
    switch result {
    case .ambiguous:
      return "找到多個檔名與容量相同的候選檔案；請選擇更接近原專案的資料夾。"
    case .searchLimitReached, .selectionTooBroad:
      return "選取範圍太大，已停止搜尋；請直接選擇原專案資料夾。"
    default:
      return "找不到與原紀錄檔名及容量相符的媒體檔案，已保留舊路徑。"
    }
  }

  private func ensureStorageAvailable(
    for jobIDs: Set<UUID>,
    offersRelinking: Bool,
    onRelinked: @escaping @MainActor () -> Void
  ) -> Bool {
    let availability = storageAvailability(for: jobIDs)
    guard !availability.isAvailable else { return true }

    let relinkSourceIDs = sourceIDsRequiringRelink(availability, jobIDs: jobIDs)
    let canRelink = offersRelinking
      && (!relinkSourceIDs.isEmpty || availability.missingOutputRoot != nil)
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = "儲存位置尚未連線"
    alert.informativeText = storageUnavailableMessage(availability)
    alert.addButton(withTitle: "稍後再試")
    if canRelink {
      alert.addButton(withTitle: "重新連結位置…")
    }
    guard canRelink, alert.runModal() == .alertSecondButtonReturn else {
      if !canRelink { _ = alert.runModal() }
      return false
    }

    _ = beginRelinkingUnavailableStorage(
      availability,
      sourceIDs: relinkSourceIDs,
      requiredJobIDs: jobIDs,
      onRelinked: onRelinked
    )
    return false
  }

  private func storageAvailability(for jobIDs: Set<UUID>) -> StorageAvailabilityResult {
    StorageAvailabilityChecker.check(
      sources: sourceFolders,
      jobs: jobs,
      jobIDs: jobIDs,
      outputStrategy: outputStrategy,
      centralizedOutputFolder: centralizedOutputFolder
    )
  }

  private func storageUnavailableMessage(_ availability: StorageAvailabilityResult, includesRecovery: Bool = true) -> String {
    var lines: [String] = []
    for id in availability.missingSourceFolderIDs {
      if let source = sourceFolders.first(where: { $0.id == id }) {
        lines.append("找不到來源：\(source.url.path)")
      }
    }
    if !availability.missingSourceFiles.isEmpty {
      let first = availability.missingSourceFiles[0]
      lines.append("有 \(availability.missingSourceFiles.count) 個來源檔案目前無法使用。第一個：\(first.path)")
    }
    if let output = availability.missingOutputRoot {
      lines.append("找不到輸出根目錄：\(output.path)")
    }
    if includesRecovery { lines.append("請重新連線儲存裝置、下載雲端原檔，或重新連結位置。") }
    return lines.joined(separator: "\n")
  }

  private func sourceIDsRequiringRelink(
    _ availability: StorageAvailabilityResult,
    jobIDs: Set<UUID>
  ) -> [UUID] {
    var ids = Set(availability.missingSourceFolderIDs)
    let missingPaths = Set(availability.missingSourceFiles.map(\.standardizedFileURL.path))
    for job in jobs
      where jobIDs.contains(job.id) && missingPaths.contains(job.sourceURL.standardizedFileURL.path)
    {
      ids.insert(job.sourceFolderID)
    }
    return ids.sorted { $0.uuidString < $1.uuidString }
  }

  private func beginRelinkingUnavailableStorage(
    _ availability: StorageAvailabilityResult,
    sourceIDs: [UUID],
    requiredJobIDs: Set<UUID>,
    onRelinked: @escaping @MainActor () -> Void
  ) -> Bool {
    var selections: [(id: UUID, selected: URL, original: URL, jobs: [VideoJob])] = []
    var selectedByOldVolume: [String: URL] = [:]
    for id in sourceIDs {
      guard let source = sourceFolders.first(where: { $0.id == id }) else { return false }
      let oldComponents = source.url.standardizedFileURL.pathComponents
      let oldVolume = oldComponents.count >= 3 && oldComponents[1] == "Volumes"
        ? NSString.path(withComponents: Array(oldComponents.prefix(3))) : source.url.path
      let selected: URL
      if let reused = selectedByOldVolume[oldVolume] {
        selected = reused
      } else {
        let panel = NSOpenPanel()
        panel.title = "重新連結來源「\(source.displayName)」"
        panel.message = "可選擇新的 NAS 掛載點或原專案資料夾；軟體會核對檔名與容量。"
        panel.prompt = "重新連結"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return false }
        selected = url.standardizedFileURL
        selectedByOldVolume[oldVolume] = selected.pathComponents.count > 3
          ? selected.deletingLastPathComponent() : selected
      }
      selections.append((
        id: id, selected: selected, original: source.url,
        jobs: jobs.filter { $0.sourceFolderID == id && requiredJobIDs.contains($0.id) }
      ))
    }

    var newOutputRoot: URL?
    if availability.missingOutputRoot != nil {
      let panel = NSOpenPanel()
      panel.title = "重新連結封存輸出位置"
      panel.prompt = "使用此位置"
      panel.canChooseDirectories = true
      panel.canChooseFiles = false
      panel.canCreateDirectories = true
      panel.allowsMultipleSelection = false
      guard panel.runModal() == .OK, let url = panel.url else { return false }
      newOutputRoot = url.standardizedFileURL
    }
    isRelinking = true
    Task { [weak self] in
      let resolutions = await Task.detached(priority: .utility) {
        selections.map { selection in
          SourceRelinkResolver.resolve(
            selectedFolder: selection.selected,
            jobs: selection.jobs,
            originalRoot: selection.original
          )
        }
      }.value
      guard let self else { return }
      defer { self.isRelinking = false }
      for resolution in resolutions {
        guard case .matched = resolution else {
          self.alertMessage = self.relinkErrorMessage(resolution)
          return
        }
      }
      // Keep all recorded source paths unchanged until every selected project
      // has been resolved successfully.
      for (selection, resolution) in zip(selections, resolutions) {
        if case .matched(let match) = resolution {
          self.applySourceRelink(id: selection.id, match: match)
        }
      }
      if let newOutputRoot, let missingOutputRoot = availability.missingOutputRoot {
        if self.outputStrategy == .alongside {
          for index in self.sourceFolders.indices
            where self.sourceFolders[index].outputParentURL?.standardizedFileURL == missingOutputRoot.standardizedFileURL {
            self.sourceFolders[index].outputParentURL = newOutputRoot
          }
        } else {
          self.centralizedOutputFolder = newOutputRoot
        }
      }
      let remaining = self.storageAvailability(for: requiredJobIDs)
      guard remaining.isAvailable else {
        self.alertMessage = self.storageUnavailableMessage(remaining)
        return
      }
      self.saveSessionNow()
      self.isRelinking = false
      onRelinked()
    }
    return true
  }

  private func runQueue(settings: CompressionSettings) async {
    let indices = jobs.indices.filter { jobs[$0].isSelected && jobs[$0].state == .ready }
    let concurrency = batchConcurrency(settings: settings, jobCount: indices.count)

    if concurrency == 1 {
      for index in indices where !isStopping {
        await runJob(at: index, settings: settings)
      }
      return
    }

    await withTaskGroup(of: Int.self) { group in
      var nextPosition = 0
      for _ in 0..<concurrency {
        guard nextPosition < indices.count else { break }
        let index = indices[nextPosition]
        nextPosition += 1
        group.addTask { @MainActor [weak self] in
          guard let self else { return index }
          await self.runJob(at: index, settings: settings)
          return index
        }
      }

      while await group.next() != nil {
        guard !isStopping, nextPosition < indices.count else { continue }
        let index = indices[nextPosition]
        nextPosition += 1
        group.addTask { @MainActor [weak self] in
          guard let self else { return index }
          await self.runJob(at: index, settings: settings)
          return index
        }
      }
    }
  }

  private func batchConcurrency(settings: CompressionSettings, jobCount: Int) -> Int {
    let videoSettings = jobs.lazy.filter { $0.isSelected && [.ready, .paused].contains($0.state) }
      .compactMap { SmartCompressionPlanner.plan(for: $0, baseSettings: settings).videoSettings }
    let usesOnlyHardware = !videoSettings.isEmpty && videoSettings.allSatisfy { $0.videoEncoder == .hevcVideoToolbox }
    let requested = usesOnlyHardware
      ? settings.parallelJobs.resolvedCount(
        recommendedLimit: nativeMedia.recommendedParallelEncoderSessions,
        resourceUsageMode: settings.resourceUsageMode
      )
      : 1
    return min(max(1, requested), max(1, jobCount))
  }

  private func prepareRemainingTimeEstimate(settings: CompressionSettings) {
    let selected = selectedJobs
    estimateConcurrency = batchConcurrency(settings: settings, jobCount: selected.count)
    // Freeze all selected weights for this batch, including already completed items
    // when continuing an archive. ETA calibration must not move the denominator.
    let baselines = Dictionary(uniqueKeysWithValues: jobs.filter(\.isSelected).map { job in
      (job.id, remainingTimeBaseline(for: job, settings: settings, includeStorageCosts: true))
    })
    overallProgressWeights = baselines.mapValues(\.seconds)
    let pendingIDs = Set(selected.map(\.id))
    remainingTimeBaselines = baselines.filter { pendingIDs.contains($0.key) }
    jobTimeTracking = [:]
    workloadMultipliers = [:]
    remainingTimeIsCalibrating = true
    estimatedRemainingSeconds = RemainingTimeEstimator.queueRemainingSeconds(
      individualRemainingSeconds: remainingTimeBaselines.values.map(\.seconds),
      concurrency: estimateConcurrency
    )
  }

  private func remainingTimeBaseline(
    for job: VideoJob,
    settings: CompressionSettings,
    includeStorageCosts: Bool
  ) -> RemainingTimeBaseline {
    let plan = SmartCompressionPlanner.plan(for: job, baseSettings: settings)
    let workload: EstimatedWorkload
    let videoSettings: CompressionSettings
    switch plan.actionKind {
    case .videoTranscode:
      videoSettings = plan.videoSettings ?? settings
      workload = .video(videoSettings.videoEncoder)
    case .audioTranscode:
      videoSettings = settings
      workload = .audio(plan.audioSettings?.codec ?? .opus)
    case .copy, .imageCompress:
      videoSettings = settings
      workload = .copy
    }
    let sourceIsRemote = includeStorageCosts && volumeIsLocal(at: job.sourceURL) == false
    let destinationURL: URL? = {
      if outputStrategy == .centralized { return centralizedOutputFolder }
      guard let source = sourceFolders.first(where: { $0.id == job.sourceFolderID }) else { return nil }
      return source.outputParentURL ?? source.url.deletingLastPathComponent()
    }()
    let destinationIsRemote = includeStorageCosts && destinationURL.flatMap(volumeIsLocal(at:)) == false
    let estimatedOutput = SmartCompressionPlanner.estimatedOutputBytes(
      for: job,
      baseSettings: settings
    )
    return RemainingTimeEstimator.baseline(
      for: RemainingTimeBaselineInput(
        workload: workload,
        duration: job.metadata.duration,
        frameRate: job.metadata.frameRate,
        targetPixelCount: estimatedTargetPixelCount(for: job, settings: videoSettings),
        inputBytes: job.originalBytes,
        estimatedOutputBytes: estimatedOutput,
        sourceIsRemote: sourceIsRemote,
        destinationIsRemote: destinationIsRemote,
        stagesRemoteOutputLocally: settings.stageNetworkOutputLocally,
        encodingSpeed: videoSettings.speed,
        resourceUsageMode: videoSettings.resourceUsageMode
      )
    )
  }

  private func estimatedTargetPixelCount(
    for job: VideoJob,
    settings: CompressionSettings
  ) -> Int? {
    let sourcePixels = job.metadata.displayDimensions.map { $0.width * $0.height }
    let targetPixels = settings.targetDimensions.map { $0.long * $0.short }
    switch (sourcePixels, targetPixels) {
    case let (source?, target?): return min(source, target)
    case let (source?, nil): return source
    case let (nil, target?): return target
    default: return nil
    }
  }

  private func volumeIsLocal(at url: URL) -> Bool? {
    var candidate = url.standardizedFileURL
    let fileManager = FileManager.default
    while !fileManager.fileExists(atPath: candidate.path) {
      let parent = candidate.deletingLastPathComponent()
      guard parent.path != candidate.path else { return nil }
      candidate = parent
    }
    return try? candidate.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal
  }

  private func beginRemainingTimeTracking(for id: UUID, at now: TimeInterval) {
    jobTimeTracking[id] = JobTimeTracking(startedAt: now)
    updateRemainingTimeEstimate(at: now)
  }

  private func pauseRemainingTimeTracking() {
    let now = ProcessInfo.processInfo.systemUptime
    for id in jobTimeTracking.keys where jobTimeTracking[id]?.pausedAt == nil {
      jobTimeTracking[id]?.pausedAt = now
    }
  }

  private func resumeRemainingTimeTracking() {
    let now = ProcessInfo.processInfo.systemUptime
    for id in jobTimeTracking.keys {
      guard let pausedAt = jobTimeTracking[id]?.pausedAt else { continue }
      jobTimeTracking[id]?.pausedDuration += max(0, now - pausedAt)
      jobTimeTracking[id]?.pausedAt = nil
    }
    updateRemainingTimeEstimate(at: now)
  }

  private func finishRemainingTimeTracking(for id: UUID) {
    let now = ProcessInfo.processInfo.systemUptime
    if let job = jobs.first(where: { $0.id == id }),
      job.state == .completed,
      let baseline = remainingTimeBaselines[id],
      let timing = jobTimeTracking[id]
    {
      let elapsed = timing.activeElapsed(at: now)
      if elapsed >= 3, baseline.seconds > 0 {
        let multiplier = min(20, max(0.1, elapsed / baseline.seconds))
        workloadMultipliers[baseline.workload, default: []].append(multiplier)
        workloadMultipliers[baseline.workload] = Array(
          workloadMultipliers[baseline.workload, default: []].suffix(8)
        )
      }
    }
    jobTimeTracking.removeValue(forKey: id)
    updateRemainingTimeEstimate(at: now)
  }

  private func updateRemainingTimeEstimate(
    at now: TimeInterval = ProcessInfo.processInfo.systemUptime
  ) {
    guard isRunning else { return }
    var liveMultipliers = workloadMultipliers
    var hasAdaptiveObservation = workloadMultipliers.values.contains { !$0.isEmpty }

    for job in jobs where job.state == .compressing || job.state == .paused {
      guard let baseline = remainingTimeBaselines[job.id],
        let timing = jobTimeTracking[job.id],
        let observedTotal = RemainingTimeEstimator.observedTotalSeconds(
          baselineSeconds: baseline.seconds,
          progress: progressValue(for: job),
          activeElapsed: timing.activeElapsed(at: now)
        )
      else { continue }
      liveMultipliers[baseline.workload, default: []].append(
        min(20, max(0.1, observedTotal / baseline.seconds))
      )
      hasAdaptiveObservation = true
    }

    func multiplier(for workload: EstimatedWorkload) -> Double {
      let values = liveMultipliers[workload, default: []].sorted()
      guard !values.isEmpty else { return 1 }
      return values[values.count / 2]
    }

    let remaining = jobs.compactMap { job -> TimeInterval? in
      guard job.isSelected, let baseline = remainingTimeBaselines[job.id] else { return nil }
      switch job.state {
      case .ready:
        return baseline.seconds * multiplier(for: baseline.workload)
      case .compressing, .paused:
        let fallback = baseline.seconds * multiplier(for: baseline.workload)
        guard let timing = jobTimeTracking[job.id],
          let observedTotal = RemainingTimeEstimator.observedTotalSeconds(
            baselineSeconds: baseline.seconds,
            progress: progressValue(for: job),
            activeElapsed: timing.activeElapsed(at: now)
          )
        else { return fallback * (1 - min(0.99, progressValue(for: job))) }
        return observedTotal * (1 - min(0.99, progressValue(for: job)))
      default:
        return nil
      }
    }
    guard let next = RemainingTimeEstimator.queueRemainingSeconds(
      individualRemainingSeconds: remaining,
      concurrency: estimateConcurrency
    ) else {
      estimatedRemainingSeconds = nil
      return
    }

    if hasAdaptiveObservation, let previous = estimatedRemainingSeconds {
      let newWeight = next > previous ? 0.6 : 0.35
      estimatedRemainingSeconds = previous * (1 - newWeight) + next * newWeight
    } else {
      estimatedRemainingSeconds = next
    }
    remainingTimeIsCalibrating = !hasAdaptiveObservation
  }

  func liveProgress(for id: UUID) -> ArchiveJobProgress? {
    liveProgress[id]
  }

  private func progressValue(for job: VideoJob) -> Double {
    max(job.progress, liveProgress[job.id]?.fraction ?? 0)
  }

  private func progressHandler(
    for id: UUID, transform: @escaping (Double) -> (Double, String?)
  ) -> @Sendable (Double) -> Void {
    let gate = ArchiveProgressGate()
    let progress = liveProgress[id]
    return { [weak self, weak progress] value in
      guard gate.shouldSend() else { return }
      let (fraction, message) = transform(value)
      Task { @MainActor in
        guard let self, let progress, self.liveProgress[id] === progress,
          self.isRunning, !self.isPaused, !self.isStopping else { return }
        guard fraction >= progress.fraction else { return }
        progress.fraction = fraction
        if let message { progress.message = message }
        let now = ProcessInfo.processInfo.systemUptime
        if now - self.lastProgressEstimate >= 1 {
          self.lastProgressEstimate = now
          self.updateRemainingTimeEstimate(at: now)
        }
      }
    }
  }

  private func recordProcessedJobsInHistory() {
    let terminalStates: Set<JobState> = [.completed, .skipped, .failed, .cancelled]
    var updated = historyEntries
    var didChange = false

    for job in jobs where terminalStates.contains(job.state) {
      guard !hiddenHistoryJobIDs.contains(job.id) else { continue }
      if let index = updated.firstIndex(where: { $0.id == job.id }) {
        guard !updated[index].matches(job) else { continue }
        updated[index] = TranscodeHistoryEntry(job: job)
      } else {
        updated.append(TranscodeHistoryEntry(job: job))
      }
      didChange = true
    }

    guard didChange else { return }
    historyEntries = updated
      .sorted { $0.recordedAt > $1.recordedAt }
      .prefix(1_000)
      .map { $0 }
  }

  private func runJob(at index: Int, settings: CompressionSettings) async {
    while isPaused && !isStopping { try? await Task.sleep(for: .milliseconds(100)) }
    guard !isStopping, jobs.indices.contains(index) else { return }
    let sourceURL = jobs[index].sourceURL
    guard !StorageAvailabilityChecker.sourceIsOffline(sourceURL) else {
      pauseForOfflineStorage(StorageAccessError.sourceUnavailable(sourceURL).localizedDescription)
      return
    }
    activeSourceURLs[index] = sourceURL
    defer { activeSourceURLs.removeValue(forKey: index) }
    currentJobName = "[\(jobs[index].sourceDisplayName)] \(jobs[index].displayName)"
    jobs[index].state = .compressing
    jobs[index].progress = 0
    if jobs[index].metadata == .unknown && (jobs[index].mediaRole.isVideo || jobs[index].mediaRole == .audioMaster) {
      // Historical records retain file identity but not the original media probe.
      // Read it again before planning to preserve bit depth, HDR and audio properties.
      let input = jobs[index].sourceURL
      if ffmpeg.isAvailable, let metadata = try? await ffmpeg.probe(input) {
        jobs[index].metadata = metadata
      } else if let metadata = try? await nativeMedia.probe(input) {
        jobs[index].metadata = metadata
      } else if !isStopping && !StorageAvailabilityChecker.sourceIsOffline(input) {
        jobs[index].mediaRole = .projectFile
        jobs[index].classificationReason = "無法轉碼此媒體，完整複製原檔"
      }
      while isPaused && !isStopping { try? await Task.sleep(for: .milliseconds(100)) }
      guard !isStopping else {
        jobs[index].state = .paused
        jobs[index].message = offlinePauseMessage ?? "已安全停止媒體探測，下次可繼續"
        return
      }
    }
    let plan = SmartCompressionPlanner.plan(for: jobs[index], baseSettings: settings)
    currentJobName = "[\(jobs[index].sourceDisplayName)] \(jobs[index].displayName)"
    jobs[index].state = .compressing
    jobs[index].progress = 0
    var pipelineMessage = plan.pipelineMessage
    if let videoSettings = plan.videoSettings,
       FFmpegService.canUseCPUEffects(settings: videoSettings, input: jobs[index].metadata) {
      pipelineMessage += " • CPU 畫面調整（效果近似）"
    }
    jobs[index].message = pipelineMessage
    let transcodeStartedAt = ProcessInfo.processInfo.systemUptime
    let liveID = jobs[index].id
    liveProgress[liveID] = ArchiveJobProgress()
    beginRemainingTimeTracking(for: liveID, at: transcodeStartedAt)
    defer {
      liveProgress.removeValue(forKey: liveID)
      finishRemainingTimeTracking(for: liveID)
    }

    guard !StorageAvailabilityChecker.sourceIsOffline(sourceURL) else {
      pauseForOfflineStorage(StorageAccessError.sourceUnavailable(sourceURL).localizedDescription)
      return
    }

    guard let source = sourceFolders.first(where: { $0.id == jobs[index].sourceFolderID }),
      let destinationRoot = OutputPathBuilder.destinationRoot(
        for: source,
        strategy: outputStrategy,
        centralizedRoot: centralizedOutputFolder,
        state: .compressing
      )
    else {
      jobs[index].state = .failed
      jobs[index].message = "找不到這個專案的輸出位置"
      return
    }

    var finalURL = OutputPathBuilder.finalURL(for: jobs[index], root: destinationRoot, plan: plan)
    var partialURL = OutputPathBuilder.partialURL(for: finalURL)
    var scratchDirectory: URL?
    var transcodeURL = partialURL

    do {
      let destinationAnchor = outputStrategy == .centralized
        ? centralizedOutputFolder
        : source.outputParentURL ?? source.url.deletingLastPathComponent()
      guard let destinationAnchor,
        FileManager.default.fileExists(atPath: destinationAnchor.path)
      else {
        throw StorageAccessError.destinationUnavailable(
          destinationAnchor ?? destinationRoot.deletingLastPathComponent())
      }
      let parent = finalURL.deletingLastPathComponent()
      var pending = parent
      var missing: [URL] = []
      while pending.path.hasPrefix(destinationRoot.path + "/") && !FileManager.default.fileExists(atPath: pending.path) {
        missing.append(pending)
        pending.deleteLastPathComponent()
      }
      try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
      createdOutputDirectories.formUnion(missing)

      if FileManager.default.fileExists(atPath: finalURL.path) {
        jobs[index].state = .skipped
        jobs[index].progress = 1
        jobs[index].message = "輸出檔已存在；為避免覆寫而略過"
        return
      }

      if FileManager.default.fileExists(atPath: partialURL.path) {
        try FileManager.default.removeItem(at: partialURL)
      }

      let destinationIsLocal = try? finalURL.deletingLastPathComponent()
        .resourceValues(forKeys: [.volumeIsLocalKey])
        .volumeIsLocal
      let stagesOutputLocally = NetworkOutputStaging.shouldStage(
        enabled: settings.stageNetworkOutputLocally,
        destinationIsLocal: destinationIsLocal
      )
      if stagesOutputLocally {
        let directory = FileManager.default.temporaryDirectory
          .appendingPathComponent("VideoArchiveCompressor-Staging", isDirectory: true)
          .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        scratchDirectory = directory
        transcodeURL = directory.appendingPathComponent(partialURL.lastPathComponent)
        jobs[index].message = "\(pipelineMessage) • 先寫入 Mac 本機暫存"
      }
      defer {
        if let scratchDirectory {
          try? FileManager.default.removeItem(at: scratchDirectory)
        }
      }

      let jobID = jobs[index].id
      let sourceDuration = jobs[index].metadata.duration
      let sourceFrameRate = jobs[index].metadata.frameRate
      let updateProgress = progressHandler(for: jobID) { value in
        let elapsed = ProcessInfo.processInfo.systemUptime - transcodeStartedAt
        let detail = Self.performanceText(progress: value, duration: sourceDuration,
          frameRate: sourceFrameRate, elapsed: elapsed)
        let fraction = stagesOutputLocally ? min(0.90, value * 0.90) : min(0.96, value * 0.96)
        return (fraction, detail.map { "\(pipelineMessage) • \($0)" })
      }
      var fallbackReason: String?
      do {
        switch plan.actionKind {
        case .videoTranscode:
          guard let videoSettings = plan.videoSettings else {
            throw FFmpegServiceError.validationFailed("智慧影片設定不完整")
          }
          if videoSettings.videoEncoder == .hevcVideoToolbox {
            try await nativeMedia.transcode(
              input: jobs[index].sourceURL,
              output: transcodeURL,
              settings: videoSettings,
              inputMetadata: jobs[index].metadata,
              duration: jobs[index].metadata.duration,
              progress: updateProgress
            )
          } else {
            try await ffmpeg.transcode(
              input: jobs[index].sourceURL,
              output: transcodeURL,
              settings: videoSettings,
              inputMetadata: jobs[index].metadata,
              duration: jobs[index].metadata.duration,
              progress: updateProgress
            )
          }
        case .audioTranscode:
          guard let audioSettings = plan.audioSettings else {
            throw FFmpegServiceError.validationFailed("智慧音訊設定不完整")
          }
          try await ffmpeg.transcodeAudio(
            input: jobs[index].sourceURL,
            output: transcodeURL,
            settings: audioSettings,
            preserveMetadata: plan.audioMetadata ?? settings.preserveMetadata,
            duration: jobs[index].metadata.duration,
            resourceUsageMode: settings.resourceUsageMode,
            progress: updateProgress
          )
        case .imageCompress:
          let input = jobs[index].sourceURL
          let imageOutput = transcodeURL
          let recipe = settings.qualityRecipe
          if plan.rawRecipe != nil {
            try await RawImageCompressionService.compress(input: input, output: imageOutput, recipe: recipe, distance: plan.rawDistance, effort: plan.rawEffort, runner: ffmpeg)
          } else {
            try await Task.detached(priority: .utility) {
              try ImageCompressionService.compress(input: input, output: imageOutput, recipe: recipe, quality: plan.imageQuality)
            }.value
          }
        case .copy:
          jobs[index].progress = 0
          let copyJobID = jobs[index].id
          try await NetworkOutputStaging.copyAndVerify(
            from: jobs[index].sourceURL,
            to: transcodeURL,
            expectedBytes: jobs[index].originalBytes,
            progress: progressHandler(for: copyJobID) { value in
              (stagesOutputLocally ? min(0.88, value * 0.88) : min(0.96, value * 0.96), nil)
            }
          )
        }
        guard !isStopping, !Task.isCancelled else { throw CancellationError() }
        switch plan.actionKind {
        case .videoTranscode:
          guard let videoSettings = plan.videoSettings else {
            throw FFmpegServiceError.validationFailed("智慧影片設定不完整")
          }
          if videoSettings.videoEncoder == .hevcVideoToolbox {
            _ = try await nativeMedia.validate(
              output: transcodeURL, against: jobs[index], settings: videoSettings)
          } else {
            _ = try await ffmpeg.validate(
              output: transcodeURL, against: jobs[index], settings: videoSettings)
          }
        case .audioTranscode:
          guard let audioSettings = plan.audioSettings else {
            throw FFmpegServiceError.validationFailed("智慧音訊設定不完整")
          }
          _ = try await ffmpeg.validateAudio(
            output: transcodeURL,
            against: jobs[index],
            settings: audioSettings
          )
        case .imageCompress:
          if plan.rawRecipe == nil {
            try ImageCompressionService.validate(input: jobs[index].sourceURL, output: transcodeURL)
          }
        case .copy:
          let copiedValues = try transcodeURL.resourceValues(forKeys: [.fileSizeKey])
          guard Int64(copiedValues.fileSize ?? -1) == jobs[index].originalBytes else {
            throw FFmpegServiceError.validationFailed("複製檔案的容量與原檔不一致")
          }
        }
      } catch {
        guard !isStopping, !Task.isCancelled, plan.actionKind != .copy else { throw error }
        if StorageAvailabilityChecker.sourceIsOffline(sourceURL) || StorageAvailabilityChecker.interruptedAccess(error) {
          throw error
        }
        fallbackReason = error.localizedDescription
        try? FileManager.default.removeItem(at: transcodeURL)
        try await NetworkOutputStaging.copyAndVerify(
          from: jobs[index].sourceURL, to: transcodeURL,
          expectedBytes: jobs[index].originalBytes
        )
      }
      let completedPerformance = Self.performanceText(
        progress: 1,
        duration: sourceDuration,
        frameRate: sourceFrameRate,
        elapsed: ProcessInfo.processInfo.systemUptime - transcodeStartedAt
      )
      let outputValues = try transcodeURL.resourceValues(forKeys: [.fileSizeKey])
      var outputBytes = Int64(outputValues.fileSize ?? 0)
      if fallbackReason == nil, plan.rawRecipe != nil,
        !RawImageSupport.meetsSavings(inputBytes: jobs[index].originalBytes, outputBytes: outputBytes) {
        fallbackReason = "容量無改善：RAW 輸出未至少縮小 5%，保留原檔封存，未計為壓縮成功"
      }
      var copiedOriginal = plan.actionKind == .copy || fallbackReason != nil
      if plan.actionKind != .copy && (fallbackReason != nil || outputBytes >= jobs[index].originalBytes) {
        try FileManager.default.removeItem(at: transcodeURL)
        finalURL = destinationRoot.appendingPathComponent(jobs[index].relativePath)
        partialURL = OutputPathBuilder.partialURL(for: finalURL)
        guard !FileManager.default.fileExists(atPath: finalURL.path) else {
          throw FFmpegServiceError.validationFailed("原檔封存位置已有檔案，請確認後重試")
        }
        if !stagesOutputLocally { transcodeURL = partialURL }
        try await NetworkOutputStaging.copyAndVerify(
          from: jobs[index].sourceURL, to: transcodeURL,
          expectedBytes: jobs[index].originalBytes
        )
        outputBytes = jobs[index].originalBytes
        copiedOriginal = true
      }

      if stagesOutputLocally {
        jobs[index].progress = 0.92
        jobs[index].message = "轉碼與驗證完成，正在從 Mac 本機暫存寫回 NAS"
        let stagedJobID = jobs[index].id
        try await NetworkOutputStaging.copyAndVerify(
          from: transcodeURL,
          to: partialURL,
          expectedBytes: outputBytes,
          progress: progressHandler(for: stagedJobID) { value in
            (0.92 + min(1, value) * 0.06, nil)
          }
        )
        jobs[index].progress = 0.98
      }

      guard !isStopping else { throw CancellationError() }
      if StorageAvailabilityChecker.sourceIsOffline(sourceURL) {
        throw StorageAccessError.sourceUnavailable(sourceURL)
      }
      try FileManager.default.moveItem(at: partialURL, to: finalURL)
      jobs[index].outputURL = finalURL
      jobs[index].outputBytes = outputBytes
      jobs[index].progress = 1

      if settings.deleteOriginalAfterVerification && !copiedOriginal && !jobs[index].mediaRole.protectsOriginalFromAutomaticDeletion {
        do {
          try FileManager.default.removeItem(at: jobs[index].sourceURL)
          jobs[index].message = ["完整驗證通過，原檔已永久刪除", completedPerformance]
            .compactMap { $0 }
            .joined(separator: " • ")
        } catch {
          jobs[index].message = "輸出完成，但原檔刪除失敗：\(error.localizedDescription)"
        }
      } else {
        let preservationMessage = copiedOriginal
          ? "已完整複製原檔到封存專案" + (fallbackReason.map { "；無法安全轉碼：\($0)" } ?? "（無需轉碼或壓縮後未變小）")
          : plan.rawRecipe != nil
          ? "完整驗證通過；有損 DNG 已縮小至少 5%，RAW 來源已保留"
          : jobs[index].mediaRole.protectsOriginalFromAutomaticDeletion
          ? "完整驗證通過；相機母檔／可能 Log 已依安全規則保留"
          : "完整驗證通過，原檔已保留"
        jobs[index].message = [preservationMessage, completedPerformance]
          .compactMap { $0 }
          .joined(separator: " • ")
      }
      jobs[index].state = .completed
    } catch {
      try? FileManager.default.removeItem(at: partialURL)
      if isStopping {
        jobs[index].state = .paused
        jobs[index].message = offlinePauseMessage ?? "App 已安全停止此檔處理；原檔未變更，下次開啟可繼續"
      } else if error is StorageAccessError {
        pauseForOfflineStorage(error.localizedDescription)
      } else if StorageAvailabilityChecker.sourceIsOffline(sourceURL) || StorageAvailabilityChecker.interruptedAccess(error) {
        pauseForOfflineStorage(StorageAccessError.sourceUnavailable(sourceURL).localizedDescription)
      } else {
        jobs[index].state = .failed
        jobs[index].message = error.localizedDescription
      }
    }
  }

  nonisolated private static func performanceText(
    progress: Double,
    duration: Double?,
    frameRate: Double?,
    elapsed: TimeInterval
  ) -> String? {
    guard let duration, duration > 0, elapsed > 0.05 else { return nil }
    let processedSeconds = max(0, min(1, progress)) * duration
    let realtime = processedSeconds / elapsed
    if let frameRate, frameRate > 0 {
      return String(format: "%.2f× 即時／%.0f fps", realtime, realtime * frameRate)
    }
    return String(format: "%.2f× 即時", realtime)
  }

  private func outputRoots(for sources: [SourceFolder]) -> [URL] {
    sources.compactMap { source in
      let roots = OutputPathBuilder.stateRoots(
        for: source,
        strategy: outputStrategy,
        centralizedRoot: centralizedOutputFolder
      )
      return ProjectOutputState.allCases.compactMap { roots[$0] }.first {
        FileManager.default.fileExists(atPath: $0.path)
      }
    }
  }

  private func destinationRoots(for sources: [SourceFolder]) -> [URL] {
    sources.flatMap {
      OutputPathBuilder.stateRoots(
        for: $0,
        strategy: outputStrategy,
        centralizedRoot: centralizedOutputFolder
      ).values
    }
  }

  private func synchronizeRestoredOutputFolders() {
    let restorableStates: Set<JobState> = [.paused, .completed, .skipped, .failed, .cancelled]
    let sourceIDs = Set(
      jobs.filter { restorableStates.contains($0.state) }.map(\.sourceFolderID)
    )
    try? transitionOutputFoldersToCurrentStates(for: sourceIDs)
  }

  private func transitionOutputFoldersToCurrentStates(for sourceIDs: Set<UUID>) throws {
    for sourceID in sourceIDs {
      let sourceJobs = jobs.filter { $0.sourceFolderID == sourceID && $0.isSelected }
      let resolvedIDs = Set(sourceJobs.filter { $0.state == .completed }.map(\.id))
      let unresolvedHistory = historyEntries.contains {
        $0.sourceFolderID == sourceID && ($0.state == .failed || $0.state == .cancelled)
          && !resolvedIDs.contains($0.id)
      }
      let state: ProjectOutputState
      if sourceJobs.contains(where: { $0.state == .compressing }) {
        state = .compressing
      } else if sourceJobs.contains(where: { $0.state == .paused }) {
        state = .paused
      } else if sourceJobs.contains(where: { $0.state == .failed || $0.state == .cancelled })
        || unresolvedHistory {
        state = .failed
      } else {
        state = .completed
      }
      try transitionOutputFolders(for: Set([sourceID]), to: state, createIfMissing: true)
    }
  }

  func transitionOutputFolders(
    for sourceIDs: Set<UUID>,
    to state: ProjectOutputState,
    createIfMissing: Bool
  ) throws {
    let fileManager = FileManager.default
    for source in sourceFolders where sourceIDs.contains(source.id) {
      let roots = OutputPathBuilder.stateRoots(
        for: source,
        strategy: outputStrategy,
        centralizedRoot: centralizedOutputFolder
      )
      guard let desiredRoot = roots[state] else { continue }
      let existingRoots = ProjectOutputState.allCases.compactMap { roots[$0] }.filter {
        fileManager.fileExists(atPath: $0.path)
      }
      let otherRoots = existingRoots.filter { $0 != desiredRoot }
      if fileManager.fileExists(atPath: desiredRoot.path), !otherRoots.isEmpty {
        throw OutputFolderStateError.conflictingFolders(source.displayName)
      }
      if otherRoots.count > 1 {
        throw OutputFolderStateError.conflictingFolders(source.displayName)
      }

      if let oldRoot = otherRoots.first {
        try fileManager.moveItem(at: oldRoot, to: desiredRoot)
        updateOutputURLs(from: oldRoot, to: desiredRoot, sourceFolderID: source.id)
      } else if createIfMissing && !fileManager.fileExists(atPath: desiredRoot.path) {
        try fileManager.createDirectory(at: desiredRoot, withIntermediateDirectories: true)
        createdOutputDirectories.insert(desiredRoot)
      }
    }
  }

  private func updateOutputURLs(from oldRoot: URL, to newRoot: URL, sourceFolderID: UUID) {
    let oldPrefix = oldRoot.standardizedFileURL.path + "/"
    createdOutputDirectories = Set(createdOutputDirectories.map { directory in
      if directory.path == oldRoot.path { return newRoot }
      guard directory.path.hasPrefix(oldPrefix) else { return directory }
      return newRoot.appendingPathComponent(String(directory.path.dropFirst(oldPrefix.count)), isDirectory: true)
    })
    generatedReportURLs = generatedReportURLs.map { url in
      let path = url.standardizedFileURL.path
      return path.hasPrefix(oldPrefix) ? newRoot.appendingPathComponent(String(path.dropFirst(oldPrefix.count))) : url
    }
    for index in historyEntries.indices {
      guard let outputURL = historyEntries[index].outputURL?.standardizedFileURL,
        outputURL.path.hasPrefix(oldPrefix)
      else { continue }
      historyEntries[index].outputURL = newRoot.appendingPathComponent(
        String(outputURL.path.dropFirst(oldPrefix.count))
      )
    }
    for index in jobs.indices where jobs[index].sourceFolderID == sourceFolderID {
      guard let outputURL = jobs[index].outputURL?.standardizedFileURL,
        outputURL.path.hasPrefix(oldPrefix)
      else { continue }
      let relativePath = String(outputURL.path.dropFirst(oldPrefix.count))
      jobs[index].outputURL = newRoot.appendingPathComponent(relativePath)
    }
  }

  private func uniqueOutputName(for baseName: String) -> String {
    var candidate = baseName
    var number = 2
    let used = Set(sourceFolders.map { $0.outputName.lowercased() })
    while used.contains(candidate.lowercased()) {
      candidate = "\(baseName)_\(number)"
      number += 1
    }
    return candidate
  }

  private func writeReports(settings: CompressionSettings) async {
    let finished = jobs.filter {
      $0.state == .completed || $0.state == .skipped || $0.state == .failed || $0.state == .cancelled
    }
    guard !finished.isEmpty else { return }

    if outputStrategy == .centralized, let centralizedOutputFolder {
      await writeReport(finished, to: centralizedOutputFolder, settings: settings)
      return
    }

    for source in sourceFolders {
      let sourceJobs = finished.filter { $0.sourceFolderID == source.id }
      guard !sourceJobs.isEmpty,
        let root = outputRoots(for: [source]).first
      else { continue }
      await writeReport(sourceJobs, to: root, settings: settings)
    }
  }

  private func observeSessionChanges() {
    $sourceFolders.dropFirst().sink { [weak self] _ in self?.scheduleSessionSave() }
      .store(in: &cancellables)
    $outputStrategy.dropFirst().sink { [weak self] _ in self?.scheduleSessionSave() }
      .store(in: &cancellables)
    $centralizedOutputFolder.dropFirst().sink { [weak self] _ in self?.scheduleSessionSave() }
      .store(in: &cancellables)
    $jobs.dropFirst().sink { [weak self] _ in self?.scheduleSessionSave() }
      .store(in: &cancellables)
    $historyEntries.dropFirst().sink { [weak self] _ in self?.scheduleSessionSave() }
      .store(in: &cancellables)
    $settings.dropFirst().sink { [weak self] _ in self?.scheduleSessionSave() }
      .store(in: &cancellables)
  }

  private func scheduleSessionSave() {
    sessionSaveTask?.cancel()
    sessionSaveTask = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .milliseconds(400))
      guard !Task.isCancelled else { return }
      self?.saveSessionNow()
    }
  }

  func saveSessionNow() {
    sessionSaveTask?.cancel()
    sessionSaveTask = nil
    do {
      if sourceFolders.isEmpty && jobs.isEmpty && historyEntries.isEmpty &&
        settings == CompressionSettings() && outputStrategy == .alongside && centralizedOutputFolder == nil {
        try sessionPersistence.remove()
        return
      }
      try sessionPersistence.save(
        CompressionSession(
          sourceFolders: sourceFolders,
          outputStrategy: outputStrategy,
          centralizedOutputFolder: centralizedOutputFolder,
          jobs: jobs,
          settings: settings,
          history: historyEntries,
          hiddenHistoryJobIDs: hiddenHistoryJobIDs,
          generatedReportURLs: generatedReportURLs,
          importedResearchHistoryIDs: importedResearchHistoryIDs
        ))
    } catch {
      // A later state change will retry. Compression must not fail solely because UI state could not be saved.
    }
  }

  private func writeReport(_ reportJobs: [VideoJob], to root: URL, settings: CompressionSettings)
    async
  {
    let report = reportJobs.map {
      CompressionReportItem(
        sourcePath: $0.sourceURL.path,
        outputPath: $0.outputURL?.path,
        originalBytes: $0.originalBytes,
        outputBytes: $0.outputBytes,
        state: $0.state.rawValue,
        message: $0.message,
        mediaRole: $0.mediaRole.rawValue,
        classificationReason: $0.classificationReason,
        specification: $0.message?.hasPrefix("已完整複製原檔") == true
          ? "原檔完整複製，未重新編碼"
          : SmartCompressionPlanner.plan(for: $0, baseSettings: settings).specificationSummary,
        recordedAt: Date()
      )
    }
    let protectedOutputPaths = Set(reportJobs.compactMap { $0.outputURL?.standardizedFileURL.path })
    let writtenURL = await Task.detached(priority: .utility) { () -> URL? in
      do {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var reportURL = root.appendingPathComponent("媒體專案壓縮報告.json")
        var suffix = 1
        while protectedOutputPaths.contains(reportURL.standardizedFileURL.path) {
          reportURL = root.appendingPathComponent("媒體專案壓縮報告-\(suffix).json")
          suffix += 1
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(report)
        try data.write(to: reportURL, options: .atomic)
        return reportURL
      } catch {
        // A NAS may deny the optional report write; completed media remains valid.
        return nil
      }
    }.value
    if let writtenURL, !generatedReportURLs.contains(writtenURL) { generatedReportURLs.append(writtenURL) }
  }
}
