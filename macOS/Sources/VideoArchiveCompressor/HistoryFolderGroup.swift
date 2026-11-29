import Foundation

struct HistoryFolderGroup: Identifiable {
  let id: String
  let name: String
  let entries: [TranscodeHistoryEntry]

  var firstActivityAt: Date { entries.map(\.recordedAt).min() ?? .distantFuture }
  var latestActivityAt: Date { entries.map(\.recordedAt).max() ?? .distantPast }
  var completedAt: Date? {
    entries.filter { $0.state == .completed || $0.state == .skipped }
      .map(\.recordedAt).max()
  }
  var completedCount: Int { entries.filter { $0.state == .completed || $0.state == .skipped }.count }
  var failedCount: Int { entries.filter { $0.state == .failed || $0.state == .cancelled }.count }
  var isCancelled: Bool { entries.contains { $0.state == .cancelled } }
  var needsAttention: Bool { !isCancelled && failedCount > 0 }
  var isComplete: Bool { !entries.isEmpty && failedCount == 0 }

  var sortDate: Date { completedAt ?? latestActivityAt }
  var fileCount: Int { entries.count }
  var originalBytes: Int64 { entries.reduce(0) { $0 + $1.originalBytes } }
  var outputBytes: Int64 { entries.reduce(0) { $0 + ($1.outputBytes ?? 0) } }
  var statusText: String {
    if isCancelled { return "已取消" }
    return failedCount > 0 ? "需處理 \(failedCount)" : "已完成"
  }

  static func grouped(_ entries: [TranscodeHistoryEntry]) -> [HistoryFolderGroup] {
    let grouped = Dictionary(grouping: entries) { entry in
      entry.sourceFolderID.map { "source:\($0.uuidString)" }
        ?? "legacy:\(legacyFolderPath(for: entry))"
    }
    return grouped.map { id, values in
      HistoryFolderGroup(
        id: id,
        name: values[0].sourceDisplayName,
        entries: values.sorted {
          if $0.recordedAt != $1.recordedAt { return $0.recordedAt < $1.recordedAt }
          return $0.id.uuidString < $1.id.uuidString
        }
      )
    }
    .sorted {
      if $0.sortDate != $1.sortDate { return $0.sortDate > $1.sortDate }
      return $0.id < $1.id
    }
  }

  private static func legacyFolderPath(for entry: TranscodeHistoryEntry) -> String {
    let components = entry.sourceURL.standardizedFileURL.pathComponents
    guard let folderIndex = components.lastIndex(of: entry.sourceDisplayName) else {
      return entry.sourceURL.deletingLastPathComponent().standardizedFileURL.path
    }
    return NSString.path(withComponents: Array(components[...folderIndex]))
  }
}
