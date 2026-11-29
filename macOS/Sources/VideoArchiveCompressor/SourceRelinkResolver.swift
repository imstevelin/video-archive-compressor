import Foundation

struct SourceRelinkMatch {
  let root: URL
  let fileURLs: [UUID: URL]
}

enum SourceRelinkResult {
  case matched(SourceRelinkMatch)
  case missing
  case ambiguous
  case searchLimitReached
  case selectionTooBroad
}

enum SourceRelinkResolver {
  private static let searchLimit = 5_000

  static func resolve(
    selectedFolder: URL,
    jobs: [VideoJob],
    originalRoot: URL? = nil,
    fileManager: FileManager = .default
  ) -> SourceRelinkResult {
    let selected = selectedFolder.standardizedFileURL
    guard !jobs.isEmpty else {
      return .matched(SourceRelinkMatch(root: selected, fileURLs: [:]))
    }
    guard jobs.allSatisfy({ safeComponents($0.relativePath) != nil }) else { return .missing }

    if let exact = match(root: selected, jobs: jobs) {
      return .matched(exact)
    }

    // SMB may remount the same share with a numeric suffix. Before enumerating
    // anything, reconstruct the old project path below the newly chosen mount.
    if let originalRoot {
      let oldComponents = originalRoot.standardizedFileURL.pathComponents
      let oldMountIndex = oldComponents.lastIndex { mountStem($0) == mountStem(selected.lastPathComponent) }
      let suffix: [String]
      if let oldMountIndex {
        suffix = Array(oldComponents.dropFirst(oldMountIndex + 1))
      } else if oldComponents.count > 3 && oldComponents[1] == "Volumes" {
        suffix = Array(oldComponents.dropFirst(3))
      } else {
        suffix = Array(oldComponents.dropFirst())
      }
      if !suffix.isEmpty {
        for count in stride(from: suffix.count, through: 1, by: -1) {
          let candidate = suffix.suffix(count).reduce(selected) { $0.appendingPathComponent($1) }
          if let match = match(root: candidate, jobs: jobs) { return .matched(match) }
        }
      }
    }

    // Scanning an entire SMB share can issue thousands of network requests and
    // appear frozen. Ask for a project-level folder if the path hint did not fit.
    let components = selected.pathComponents
    if components.count == 3 && components[1] == "Volumes" {
      return .selectionTooBroad
    }

    guard let enumerator = fileManager.enumerator(
      at: selected,
      includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
      options: [.skipsHiddenFiles, .skipsPackageDescendants]
    ) else { return .missing }

    var matchingFiles: [UUID: [URL]] = [:]
    var count = 0
    let deadline = Date().addingTimeInterval(8)
    for case let candidate as URL in enumerator {
      count += 1
      if count > searchLimit || Date() > deadline || Task<Never, Never>.isCancelled {
        return .searchLimitReached
      }
      guard let values = try? candidate.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
        values.isRegularFile == true
      else { continue }
      for job in jobs
        where candidate.lastPathComponent.caseInsensitiveCompare(job.displayName) == .orderedSame
          && Int64(values.fileSize ?? -1) == job.originalBytes
      {
        matchingFiles[job.id, default: []].append(candidate.standardizedFileURL)
      }
    }

    // Prefer a project root where every recorded relative path is intact.
    let anchor = jobs.min { matchingFiles[$0.id, default: []].count < matchingFiles[$1.id, default: []].count }!
    let rootCandidates = Set((matchingFiles[anchor.id] ?? []).compactMap { file -> URL? in
      var root = file
      for _ in safeComponents(anchor.relativePath)! { root.deleteLastPathComponent() }
      let path = root.standardizedFileURL.path
      return path == selected.path || path.hasPrefix(selected.path + "/") ? root : nil
    })
    let completeRoots = rootCandidates.compactMap {
      match(root: $0, jobs: jobs)
    }
    if completeRoots.count == 1 { return .matched(completeRoots[0]) }
    if completeRoots.count > 1 { return .ambiguous }

    // A moved project may have a changed internal layout. Accept each media file
    // only if its name and recorded byte count identify one unique candidate.
    guard jobs.allSatisfy({ matchingFiles[$0.id, default: []].count == 1 }) else {
      return jobs.contains(where: { matchingFiles[$0.id, default: []].isEmpty })
        ? .missing : .ambiguous
    }
    let matchedURLs = Dictionary(uniqueKeysWithValues: jobs.map {
      ($0.id, matchingFiles[$0.id]![0])
    })
    let directories = matchedURLs.values.map { $0.deletingLastPathComponent().standardizedFileURL }
    let commonComponents = directories.dropFirst().reduce(directories[0].pathComponents) { common, directory in
      Array(zip(common, directory.pathComponents).prefix { $0.0 == $0.1 }.map(\.0))
    }
    let projectRoot = URL(fileURLWithPath: NSString.path(withComponents: commonComponents), isDirectory: true)
    return .matched(SourceRelinkMatch(root: projectRoot, fileURLs: matchedURLs))
  }

  private static func match(
    root: URL,
    jobs: [VideoJob]
  ) -> SourceRelinkMatch? {
    var urls: [UUID: URL] = [:]
    for job in jobs {
      guard let components = safeComponents(job.relativePath) else { return nil }
      let file = components.reduce(root) { $0.appendingPathComponent($1) }.standardizedFileURL
      guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
        values.isRegularFile == true,
        Int64(values.fileSize ?? -1) == job.originalBytes
      else { return nil }
      urls[job.id] = file
    }
    return SourceRelinkMatch(root: root, fileURLs: urls)
  }

  private static func safeComponents(_ path: String) -> [String]? {
    let components = path.split(separator: "/").map(String.init)
    guard !components.isEmpty, !path.hasPrefix("/"),
      components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." })
    else { return nil }
    return components
  }

  private static func mountStem(_ name: String) -> String {
    let pieces = name.split(separator: "-", omittingEmptySubsequences: false)
    guard pieces.count > 1, Int(pieces.last ?? "") != nil else { return name }
    return pieces.dropLast().joined(separator: "-")
  }
}
