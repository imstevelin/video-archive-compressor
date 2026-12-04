import Foundation

enum RawImageSupport {
    static let extensions: Set<String> = Set("raw dng cr2 cr3 crw nef nrw arw srf sr2 orf rw2 raf pef srw erf 3fr fff iiq mos mef mrw kdc dcr dcs rwl".split(separator: " ").map(String.init))
    static func contains(_ url: URL) -> Bool { extensions.contains(url.pathExtension.lowercased()) }
    static func outputExtension(_ recipe: EncodingRecipe) -> String { "dng" }
    static func distance(_ recipe: EncodingRecipe, override: Double? = nil) -> String {
        if let override { return String(override) }
        switch recipe {
        case .highQuality: return "0.2"
        case .balanced, .custom: return "0.5"
        case .spaceSaver: return "1.0"
        }
    }
    static func meetsSavings(inputBytes: Int64, outputBytes: Int64) -> Bool {
        guard inputBytes > 0, outputBytes > 0 else { return false }
        let required = inputBytes / 20 + (inputBytes % 20 == 0 ? 0 : 1)
        return outputBytes <= inputBytes - required
    }
    // Conservative size model calibrated against real Sony ARW files, including a denser image from the reported queue.
    // Include DNG tile/metadata overhead; unknown/ineffective inputs still copy intact.
    static func estimatedOutputBytes(originalBytes: Int64, recipe: EncodingRecipe) -> Int64 {
        guard originalBytes > 0 else { return 0 }
        let percent: Int64
        switch recipe {
        case .highQuality: percent = 55
        case .balanced, .custom: percent = 35
        case .spaceSaver: percent = 18
        }
        let scaled = originalBytes / 100 * percent + originalBytes % 100 * percent / 100
        let estimate = max(160 * 1024, scaled)
        return meetsSavings(inputBytes: originalBytes, outputBytes: estimate) ? estimate : originalBytes
    }
    static func summary(_ recipe: EncodingRecipe, override: Double? = nil) -> String {
        "RAW → 有損 DNG 1.7.1（JPEG XL distance \(distance(recipe, override: override))；原解析度、保留 RAW 調整能力；至少縮小 5%）"
    }

}

enum RawImageCompressionService {
    // Keep the sensor data in DNG for every recipe; transfer photographic metadata
    // without replacing the converter's sensor layout or camera calibration tags.
    static let metadataTags = ["Make", "Model", "LensModel", "ExposureTime", "FNumber", "ISO",
        "DateTimeOriginal", "CreateDate", "OffsetTimeOriginal", "FocalLength", "Artist", "Copyright",
        "Orientation"].map { "EXIF:" + $0 } + ["GPS:all", "XMP:all"]

    static func tool(_ name: String) throws -> URL {
        let directories = [Bundle.main.resourceURL?.appendingPathComponent("Tools").path,
            ProcessInfo.processInfo.environment["RAW_TOOLS_DIRECTORY"], "/opt/homebrew/bin", "/usr/local/bin"].compactMap { $0 }
        guard let url = directories.map({ URL(fileURLWithPath: $0).appendingPathComponent(name) })
            .first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
            throw FFmpegServiceError.executableMissing(name)
        }
        return url
    }

    static func compress(input: URL, output: URL, recipe: EncodingRecipe, distance: Double? = nil, effort: Int? = nil, runner: FFmpegService) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("raw-archive-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let dnglab = try tool("dnglab")
        var environment = ProcessInfo.processInfo.environment
        let libraryPaths = [dnglab.deletingLastPathComponent().appendingPathComponent("lib/libjxl.0.11.dylib").path,
            "/opt/homebrew/opt/jpeg-xl/lib/libjxl.dylib", "/usr/local/opt/jpeg-xl/lib/libjxl.dylib"]
        if let library = libraryPaths.first(where: { FileManager.default.fileExists(atPath: $0) }) {
            environment["RAWLER_LIBJXL"] = library
        }
        func run(_ executable: URL, _ args: [String]) async throws {
            try Task.checkCancellation()
            try await runner.runHelper(executable: executable, arguments: args, environment: environment)
            try Task.checkCancellation()
        }
        try await run(dnglab, ["convert", "--compression", "jxl", "--jxl-distance", RawImageSupport.distance(recipe, override: distance),
            "--jxl-effort", String(effort ?? 7), "--embed-raw", "false", "--dng-preview", "false",
            "--dng-thumbnail", "false", input.path, output.path])
        let exiftool = try tool("exiftool")
        try await run(exiftool, ["-n", "-overwrite_original", "-TagsFromFile", input.path]
            + metadataTags.map { $0 == "XMP:all" ? "-XMP" : "-\($0)" } + [output.path])
        // Force full sensor-data decoding, rather than accepting a thumbnail as validation.
        try await run(dnglab, ["analyze", "--raw-checksum", output.path])
        let data = try await runner.runHelper(executable: exiftool,
            arguments: ["-j", "-n", "-DNGVersion", "-SubIFD:Compression", "-IFD0:Compression", "-ImageWidth", "-ImageHeight", output.path])
        guard let info = (try JSONSerialization.jsonObject(with: data) as? [[String: Any]])?.first,
            info["DNGVersion"] as? String == "1 7 1 0",
            (info["ImageWidth"] as? Int ?? 0) > 0,
            (info["ImageHeight"] as? Int ?? 0) > 0,
            info.values.contains(where: { ($0 as? Int) == 52546 }) else {
            throw FFmpegServiceError.validationFailed("DNG 1.7.1／JPEG XL 格式驗證失敗")
        }
        func rawParameters(_ url: URL) async throws -> [String: Any] {
            let bytes = try await runner.runHelper(executable: dnglab, arguments: ["analyze", "--meta", "--json", url.path], environment: environment)
            let info = try JSONSerialization.jsonObject(with: bytes) as? [String: Any]
            guard let data = info?["data"] as? [String: Any], let metadata = data["metadata"] as? [String: Any],
                let parameters = metadata["rawParams"] as? [String: Any] else {
                throw FFmpegServiceError.validationFailed("無法核對 DNG 感光元件資料")
            }
            return parameters
        }
        let before = try await rawParameters(input)
        let after = try await rawParameters(output)
        // JXL tiles may pad the sensor buffer; the visible crop and active area must stay exact.
        for key in ["rawWidth", "rawHeight"] {
            guard let source = before[key] as? Int, let encoded = after[key] as? Int,
                encoded >= source, encoded - source < 256 else {
                throw FFmpegServiceError.validationFailed("DNG 感光元件尺寸不同")
            }
        }
        for key in ["cropArea", "bitDepth", "blacklevels", "whitelevels"] {
            guard let value = before[key] as? NSObject, value.isEqual(after[key]) else {
                throw FFmpegServiceError.validationFailed("DNG 感光元件／白平衡資料不同：\(key)")
            }
        }
        func activeArea(_ parameters: [String: Any]) -> NSDictionary {
            if let area = parameters["activeArea"] as? NSDictionary { return area }
            return ["p": ["x": 0, "y": 0], "d": ["w": parameters["rawWidth"]!, "h": parameters["rawHeight"]!]] as NSDictionary
        }
        guard activeArea(before).isEqual(activeArea(after)) else {
            throw FFmpegServiceError.validationFailed("DNG 有效感光區域不同")
        }
        guard let sourceWB = before["wbCoeffs"] as? [Any], let resultWB = after["wbCoeffs"] as? [Any],
            sourceWB.count == resultWB.count else {
            throw FFmpegServiceError.validationFailed("DNG 白平衡資料遺失")
        }
        for (source, result) in zip(sourceWB, resultWB) {
            if source is NSNull && result is NSNull { continue }
            guard let a = source as? Double, let b = result as? Double,
                abs(a - b) <= max(0.0001, abs(a) * 0.0001) else {
                throw FFmpegServiceError.validationFailed("DNG 白平衡資料不同")
            }
        }
        try await validateMetadata(input: input, output: output, runner: runner, environment: environment)

        guard (try output.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) > 0 else {
            throw FFmpegServiceError.validationFailed("RAW 壓縮輸出為空")
        }
    }
    private static func validateMetadata(input: URL, output: URL, runner: FFmpegService,
        environment: [String: String]) async throws {
        let executable = try tool("exiftool")
        func metadata(_ url: URL) async throws -> NSDictionary {
            let data = try await runner.runHelper(executable: executable,
                arguments: ["-j", "-n", "-G1"] + metadataTags.map { "-\($0)" } + [url.path], environment: environment)
            guard var info = (try JSONSerialization.jsonObject(with: data) as? [[String: Any]])?.first else {
                throw FFmpegServiceError.validationFailed("無法讀取拍攝中繼資料")
            }
            info.removeValue(forKey: "SourceFile")
            return info as NSDictionary
        }
        let before = try await metadata(input)
        let after = try await metadata(output)
        // DNG writers may normalize EXIF group locations. Match tag names and values.
        func normalized(_ dictionary: NSDictionary) -> NSDictionary {
            var result: [String: Any] = [:]
            for (key, value) in dictionary {
                let name = String(describing: key)
                result[name.hasPrefix("XMP-") ? name : name.split(separator: ":").last.map(String.init) ?? ""] = value
            }
            return result as NSDictionary
        }
        let original = normalized(before)
        let encoded = normalized(after)
        for (key, value) in original {
            guard let expected = value as? NSObject, expected.isEqual(encoded[key]) else {
                throw FFmpegServiceError.validationFailed("RAW 拍攝中繼資料未保留：\(key)")
            }
        }
    }

}
