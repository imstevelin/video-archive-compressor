import Foundation

enum ArchiveCancellationChoice {
  case deleteGenerated
  case keepCompleted
}

struct CompressionSession: Codable {
  static let currentVersion = 2

  var version = currentVersion
  var savedAt = Date()
  var sourceFolders: [SourceFolder]
  var outputStrategy: OutputStrategy
  var centralizedOutputFolder: URL?
  var jobs: [VideoJob]
  var settings: CompressionSettings
  var history: [TranscodeHistoryEntry]
  var hiddenHistoryJobIDs: Set<UUID>
  var generatedReportURLs: [URL]

  init(
    version: Int = currentVersion,
    savedAt: Date = Date(),
    sourceFolders: [SourceFolder],
    outputStrategy: OutputStrategy,
    centralizedOutputFolder: URL?,
    jobs: [VideoJob],
    settings: CompressionSettings,
    history: [TranscodeHistoryEntry] = [],
    hiddenHistoryJobIDs: Set<UUID> = [],
    generatedReportURLs: [URL] = []
  ) {
    self.version = version
    self.savedAt = savedAt
    self.sourceFolders = sourceFolders
    self.outputStrategy = outputStrategy
    self.centralizedOutputFolder = centralizedOutputFolder
    self.jobs = jobs
    self.settings = settings
    self.history = history
    self.hiddenHistoryJobIDs = hiddenHistoryJobIDs
    self.generatedReportURLs = generatedReportURLs
  }

  private enum CodingKeys: String, CodingKey {
    case version
    case savedAt
    case sourceFolders
    case outputStrategy
    case centralizedOutputFolder
    case jobs
    case settings
    case history
    case hiddenHistoryJobIDs
    case generatedReportURLs
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
    savedAt = try container.decodeIfPresent(Date.self, forKey: .savedAt) ?? Date()
    sourceFolders = try container.decode([SourceFolder].self, forKey: .sourceFolders)
    outputStrategy = try container.decode(OutputStrategy.self, forKey: .outputStrategy)
    centralizedOutputFolder = try container.decodeIfPresent(URL.self, forKey: .centralizedOutputFolder)
    jobs = try container.decode([VideoJob].self, forKey: .jobs)
    settings = try container.decode(CompressionSettings.self, forKey: .settings)
    history = try container.decodeIfPresent([TranscodeHistoryEntry].self, forKey: .history) ?? []
    hiddenHistoryJobIDs = try container.decodeIfPresent(Set<UUID>.self, forKey: .hiddenHistoryJobIDs) ?? []
    generatedReportURLs = try container.decodeIfPresent([URL].self, forKey: .generatedReportURLs) ?? []
  }

  func restoredAfterLaunch() -> CompressionSession {
    var restored = self
    for index in restored.jobs.indices where restored.jobs[index].state == .compressing {
      restored.jobs[index].state = .paused
      restored.jobs[index].message = "App 上次關閉時正在處理；繼續時會安全重新處理這支檔案"
    }
    return restored
  }
}

struct CompressionSessionPersistence {
  let fileURL: URL

  static func defaultFileURL(fileManager: FileManager = .default) -> URL {
    let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
      ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
    return base
      .appendingPathComponent(Bundle.main.bundleIdentifier?.hasSuffix(".gpu-research") == true ? "VideoArchiveCompressor-GPUResearch" : "VideoArchiveCompressor", isDirectory: true)
      .appendingPathComponent("compression-session.json")
  }

  func load() throws -> CompressionSession? {
    guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
    let data = try Data(contentsOf: fileURL)
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return try decoder.decode(CompressionSession.self, from: data).restoredAfterLaunch()
  }

  func save(_ session: CompressionSession) throws {
    try FileManager.default.createDirectory(
      at: fileURL.deletingLastPathComponent(),
      withIntermediateDirectories: true
    )
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    encoder.dateEncodingStrategy = .iso8601
    try encoder.encode(session).write(to: fileURL, options: .atomic)
  }

  func remove() throws {
    guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
    try FileManager.default.removeItem(at: fileURL)
  }
}
