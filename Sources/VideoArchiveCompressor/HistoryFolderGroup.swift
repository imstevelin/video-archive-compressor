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
  var isComplete: Bool { !entries.isEmpty && failedCount == 0 }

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
      if $0.firstActivityAt != $1.firstActivityAt { return $0.firstActivityAt < $1.firstActivityAt }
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
