import Foundation

struct StorageAvailabilityResult: Equatable {
  var missingSourceFolderIDs: [UUID] = []
  var missingSourceFiles: [URL] = []
  var missingOutputRoot: URL?

  var isAvailable: Bool {
    missingSourceFolderIDs.isEmpty && missingSourceFiles.isEmpty && missingOutputRoot == nil
  }
}

enum StorageAvailabilityChecker {
  static func check(
    sources: [SourceFolder],
    jobs: [VideoJob],
    jobIDs: Set<UUID>,
    outputStrategy: OutputStrategy,
    centralizedOutputFolder: URL?,
    fileManager: FileManager = .default
  ) -> StorageAvailabilityResult {
    let selectedJobs = jobs.filter { jobIDs.contains($0.id) }
    let selectedSourceIDs = Set(selectedJobs.map(\.sourceFolderID))
    var result = StorageAvailabilityResult()

    for source in sources where selectedSourceIDs.contains(source.id) {
      var isDirectory: ObjCBool = false
      if !fileManager.fileExists(atPath: source.url.path, isDirectory: &isDirectory)
        || !isDirectory.boolValue
      {
        result.missingSourceFolderIDs.append(source.id)
      }
    }

    let missingSourceIDs = Set(result.missingSourceFolderIDs)
    result.missingSourceFiles = selectedJobs.compactMap { job in
      guard !missingSourceIDs.contains(job.sourceFolderID),
        !fileManager.fileExists(atPath: job.sourceURL.path)
      else { return nil }
      return job.sourceURL
    }

    if outputStrategy == .alongside {
      for source in sources where selectedSourceIDs.contains(source.id) {
        guard let outputParent = source.outputParentURL else { continue }
        var isDirectory: ObjCBool = false
        if !fileManager.fileExists(atPath: outputParent.path, isDirectory: &isDirectory)
          || !isDirectory.boolValue {
          result.missingOutputRoot = outputParent
          break
        }
      }
    }

    if outputStrategy == .centralized,
      let centralizedOutputFolder
    {
      var isDirectory: ObjCBool = false
      if !fileManager.fileExists(atPath: centralizedOutputFolder.path, isDirectory: &isDirectory)
        || !isDirectory.boolValue
      {
        result.missingOutputRoot = centralizedOutputFolder
      }
    }

    result.missingSourceFolderIDs.sort { $0.uuidString < $1.uuidString }
    result.missingSourceFiles.sort { $0.path < $1.path }
    return result
  }
}

enum StorageAccessError: LocalizedError {
  case sourceUnavailable(URL)
  case destinationUnavailable(URL)

  var errorDescription: String? {
    switch self {
    case .sourceUnavailable(let url):
      return "來源檔案不存在或儲存裝置已離線：\(url.path)"
    case .destinationUnavailable(let url):
      return "輸出位置不存在或儲存裝置已離線：\(url.path)"
    }
  }
}
