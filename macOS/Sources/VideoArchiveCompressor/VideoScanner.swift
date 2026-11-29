import Foundation

struct DiscoveredVideo {
    let sourceFolder: SourceFolder
    let url: URL
    let relativePath: String
    let bytes: Int64
}

enum VideoScannerError: LocalizedError {
    case cannotReadFolder(String)

    var errorDescription: String? {
        switch self {
        case .cannotReadFolder(let path):
            return "無法讀取資料夾：\(path)"
        }
    }
}

enum VideoScanner {
    static func discover(sources: [SourceFolder], excluding outputFolders: [URL]) async throws -> [DiscoveredVideo] {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let videos = try discoverSynchronously(sources: sources, excluding: outputFolders)
                    continuation.resume(returning: videos)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func discoverSynchronously(sources: [SourceFolder], excluding outputFolders: [URL]) throws -> [DiscoveredVideo] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .totalFileAllocatedSizeKey]
        var results: [DiscoveredVideo] = []
        var seenPaths = Set<String>()
        let excludedPaths = outputFolders.map { $0.standardizedFileURL.path }

        for sourceFolder in sources {
            var enumerationError: Error?
            let source = sourceFolder.url
            guard let enumerator = FileManager.default.enumerator(
                at: source,
                includingPropertiesForKeys: keys,
                options: [],
                errorHandler: { _, error in enumerationError = error; return false }
            ) else {
                throw VideoScannerError.cannotReadFolder(source.path)
            }

            let sourcePath = source.standardizedFileURL.path

            for case let fileURL as URL in enumerator {
                let standardizedPath = fileURL.standardizedFileURL.path
                if excludedPaths.contains(where: {
                    standardizedPath == $0 || standardizedPath.hasPrefix($0 + "/")
                }) {
                    enumerator.skipDescendants()
                    continue
                }

                guard fileURL.lastPathComponent != ".DS_Store", !seenPaths.contains(standardizedPath) else { continue }
                let values = try? fileURL.resourceValues(forKeys: Set(keys))
                guard values?.isRegularFile == true else { continue }

                let relative: String
                if standardizedPath.hasPrefix(sourcePath + "/") {
                    relative = String(standardizedPath.dropFirst(sourcePath.count + 1))
                } else {
                    relative = fileURL.lastPathComponent
                }

                let bytes = Int64(values?.fileSize ?? values?.totalFileAllocatedSize ?? 0)
                results.append(DiscoveredVideo(
                    sourceFolder: sourceFolder,
                    url: fileURL,
                    relativePath: relative,
                    bytes: bytes
                ))
                seenPaths.insert(standardizedPath)
            }
            if let enumerationError { throw enumerationError }
        }

        return results.sorted {
            let sourceComparison = $0.sourceFolder.outputName.localizedStandardCompare($1.sourceFolder.outputName)
            if sourceComparison != .orderedSame { return sourceComparison == .orderedAscending }
            return $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending
        }
    }
}
