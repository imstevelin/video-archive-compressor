import Darwin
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
        sourceIsOffline(job.sourceURL)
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

  static func sourceIsOffline(_ url: URL) -> Bool {
    var status = stat()
    if fstatat(AT_FDCWD, url.path, &status, 0) == 0 {
      return status.st_flags & UInt32(SF_DATALESS) != 0
        || (status.st_mode & S_IFMT) == S_IFDIR
    }
    return offlineErrno(errno)
  }

  static func interruptedAccess(_ error: Error) -> Bool {
    let underlying = error as NSError
    if underlying.domain == NSPOSIXErrorDomain {
      return offlineErrno(Int32(clamping: underlying.code), includesMissingPath: false)
    }
    return (underlying.userInfo[NSUnderlyingErrorKey] as? NSError).map(interruptedAccess) ?? false
  }

  private static func offlineErrno(_ code: Int32, includesMissingPath: Bool = true) -> Bool {
    switch code {
    case ENOENT, ENOTDIR: return includesMissingPath
    case ENODEV, ENXIO, ESTALE, ENOTCONN, ETIMEDOUT, EHOSTDOWN, EHOSTUNREACH, ENETDOWN, ENETUNREACH:
      return true
    default: return false
    }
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
