import Foundation

enum RawImageSupport {
    static let extensions: Set<String> = Set("raw dng cr2 cr3 crw nef nrw arw srf sr2 orf rw2 raf pef srw erf 3fr fff iiq mos mef mrw kdc dcr dcs rwl".split(separator: " ").map(String.init))
    static func contains(_ url: URL) -> Bool { extensions.contains(url.pathExtension.lowercased()) }
    static func outputExtension(_ recipe: EncodingRecipe) -> String { recipe == .spaceSaver ? "jxl" : "dng" }
    static func summary(_ recipe: EncodingRecipe) -> String {
        switch recipe {
        case .highQuality: return "RAW → 有損 DNG 1.7.1（JPEG XL distance 0.5；保留相機色彩資料）"
        case .balanced: return "RAW → 無損 DNG 1.7.1（JPEG XL distance 0；保留 RAW 調整能力）"
        case .spaceSaver: return "RAW → 有損 JPEG XL（16-bit sRGB；distance 1；不保留 RAW 調整能力）"
        }
    }
}

enum RawImageCompressionService {
    // Copy photographic metadata, never sensor layout, raw color matrices or raw bit depth
    // into a rendered RGB image. Bake orientation into pixels before JPEG XL encoding.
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

    static func compress(input: URL, output: URL, recipe: EncodingRecipe, runner: FFmpegService) async throws {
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
        if recipe != .spaceSaver {
            try await run(dnglab, ["convert", "--compression", "jxl", "--jxl-distance", recipe == .balanced ? "0" : "0.5",
                "--jxl-effort", "7", "--embed-raw", "false", "--dng-preview", "false",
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
            if recipe == .balanced {
                let sampleFormat = try await runner.runHelper(executable: exiftool,
                    arguments: ["-s3", "-n", "-SampleFormat", input.path])
                let formats = String(decoding: sampleFormat, as: UTF8.self).split(whereSeparator: { $0.isWhitespace })
                guard (before["bitDepth"] as? Int ?? 32) <= 16, !formats.contains("3") else {
                    throw FFmpegServiceError.validationFailed("浮點 RAW 無法逐樣本核對，保留原檔封存")
                }
                let sourcePixels = directory.appendingPathComponent("source.pnm")
                let resultPixels = directory.appendingPathComponent("result.pnm")
                for (source, target) in [(input, sourcePixels), (output, resultPixels)] {
                    try await run(dnglab, ["process-raw", "--skip-steps", "all", source.path, target.path])
                }
                let header = try FileHandle(forReadingFrom: sourcePixels)
                let magic = try header.read(upToCount: 2)
                try header.close()
                guard magic == Data("P5".utf8) || magic == Data("P6".utf8),
                    let width = before["rawWidth"] as? Int, let height = before["rawHeight"] as? Int else {
                    throw FFmpegServiceError.validationFailed("無法核對 RAW 無損像素")
                }
                let format = magic == Data("P5".utf8) ? "gray16le" : "rgb48le"
                let a = try await runner.imagePixelHash(sourcePixels, crop: (width, height), pixelFormat: format)
                let b = try await runner.imagePixelHash(resultPixels, crop: (width, height), pixelFormat: format)
                guard a == b else { throw FFmpegServiceError.validationFailed("無損 DNG 感光像素與 RAW 原檔不同") }
            }
            try await validateMetadata(input: input, output: output, runner: runner, environment: environment)
        } else {
            let rendered = directory.appendingPathComponent("rendered.ppm")
            let reference = directory.appendingPathComponent("oriented.png")
            let decoded = directory.appendingPathComponent("decoded.ppm")
            try await run(dnglab, ["process-raw", "--color-space", "srgb", "--denoise-luma", "0", "--denoise-chroma", "0", "--sharpen", "0", input.path, rendered.path])
            let exiftool = try tool("exiftool")
            let orientationData = try await runner.runHelper(executable: exiftool,
                arguments: ["-s3", "-n", "-IFD0:Orientation", input.path])
            let orientation = Int(String(decoding: orientationData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 1
            let filters = [2: "hflip", 3: "hflip,vflip", 4: "vflip", 5: "transpose=0",
                6: "transpose=1", 7: "transpose=3", 8: "transpose=2"]
            guard let ffmpeg = runner.ffmpegURL else { throw FFmpegServiceError.executableMissing("ffmpeg") }
            var args = ["-v", "error", "-nostdin", "-n", "-noautorotate", "-i", rendered.path,
                "-map_metadata", "-1", "-frames:v", "1", "-pix_fmt", "rgb48be"]
            if let filter = filters[orientation] { args += ["-vf", filter] }
            try await run(ffmpeg, args + [reference.path])
            try await run(try tool("cjxl"), [reference.path, output.path, "--distance",
                "1", "--effort", "7", "--container=1"])
            try await run(exiftool, ["-n", "-overwrite_original", "-TagsFromFile", input.path]
                + metadataTags.filter { $0 != "EXIF:Orientation" }.map { $0 == "XMP:all" ? "-XMP" : "-\($0)" } + ["-EXIF:Orientation#=1", "-XMP-tiff:Orientation#=1", output.path])
            try await validateMetadata(input: input, output: output, runner: runner, environment: environment, rendered: true)
            try await run(try tool("djxl"), [output.path, decoded.path, "--bits_per_sample=16"])
            let before = try await runner.probe(reference)
            let after = try await runner.probe(decoded)
            guard before.width == after.width, before.height == after.height,
                (before.width ?? 0) > 0, (before.height ?? 0) > 0 else {
                throw FFmpegServiceError.validationFailed("RAW 顯影尺寸驗證失敗")
            }

        }
        guard (try output.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) > 0 else {
            throw FFmpegServiceError.validationFailed("RAW 壓縮輸出為空")
        }
    }
    private static func validateMetadata(input: URL, output: URL, runner: FFmpegService,
        environment: [String: String], rendered: Bool = false) async throws {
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
            if rendered && (String(describing: key) == "Orientation" || String(describing: key).hasSuffix(":Orientation")) { continue }
            guard let expected = value as? NSObject, expected.isEqual(encoded[key]) else {
                throw FFmpegServiceError.validationFailed("RAW 拍攝中繼資料未保留：\(key)")
            }
        }
    }

}
