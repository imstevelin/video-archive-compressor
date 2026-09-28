import Darwin
import Foundation

enum FFmpegServiceError: LocalizedError {
    case executableMissing(String)
    case launchFailed(String)
    case commandFailed(String)
    case invalidProbeOutput
    case validationFailed(String)

    var errorDescription: String? {
        switch self {
        case .executableMissing(let name):
            return "找不到 \(name)。請先用 Homebrew 安裝 ffmpeg。"
        case .launchFailed(let reason):
            return "無法啟動壓縮程序：\(reason)"
        case .commandFailed(let reason):
            return reason.isEmpty ? "FFmpeg 執行失敗。" : reason
        case .invalidProbeOutput:
            return "無法讀取影片資訊。"
        case .validationFailed(let reason):
            return "輸出驗證失敗：\(reason)"
        }
    }
}

private struct ProbeResponse: Decodable {
    struct Stream: Decodable {
        struct SideData: Decodable {
            let rotation: Int?
        }

        let codecType: String?
        let codecName: String?
        let width: Int?
        let height: Int?
        let pixelFormat: String?
        let colorRange: String?
        let colorTransfer: String?
        let colorPrimaries: String?
        let colorSpace: String?
        let averageFrameRate: String?
        let fieldOrder: String?
        let bitRate: String?
        let sampleRate: String?
        let channels: Int?
        let sampleFormat: String?
        let bitsPerSample: Int?
        let bitsPerRawSample: String?
        let sideDataList: [SideData]?

        enum CodingKeys: String, CodingKey {
            case codecType = "codec_type"
            case codecName = "codec_name"
            case width
            case height
            case pixelFormat = "pix_fmt"
            case colorRange = "color_range"
            case colorTransfer = "color_transfer"
            case colorPrimaries = "color_primaries"
            case colorSpace = "color_space"
            case averageFrameRate = "avg_frame_rate"
            case fieldOrder = "field_order"
            case bitRate = "bit_rate"
            case sampleRate = "sample_rate"
            case channels
            case sampleFormat = "sample_fmt"
            case bitsPerSample = "bits_per_sample"
            case bitsPerRawSample = "bits_per_raw_sample"
            case sideDataList = "side_data_list"
        }
    }

    struct Format: Decodable {
        let duration: String?
        let formatName: String?
        let bitRate: String?
        let tags: [String: String]?

        enum CodingKeys: String, CodingKey {
            case duration
            case formatName = "format_name"
            case bitRate = "bit_rate"
            case tags
        }
    }

    let streams: [Stream]
    let format: Format?
}

final class FFmpegService: @unchecked Sendable {
    private let lock = NSLock()
    private var activeProcess: Process?
    private var pauseRequested = false

    let ffmpegURL: URL?
    let ffprobeURL: URL?
    let metalFFmpegURL: URL?

    init(searchDirectories: [String] = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"]) {
        let tools = Bundle.main.resourceURL?.appendingPathComponent("Tools", isDirectory: true)
        metalFFmpegURL = tools.map { $0.appendingPathComponent("ffmpeg-metal") }
            .flatMap { FileManager.default.isExecutableFile(atPath: $0.path) ? $0 : nil }
        ffmpegURL = Self.findExecutable(named: "ffmpeg", in: searchDirectories) ?? metalFFmpegURL
        let bundledProbe = tools?.appendingPathComponent("ffprobe")
        ffprobeURL = Self.findExecutable(named: "ffprobe", in: searchDirectories) ?? bundledProbe
            .flatMap { FileManager.default.isExecutableFile(atPath: $0.path) ? $0 : nil }
    }

    var isAvailable: Bool { ffmpegURL != nil && ffprobeURL != nil }

    func cancelActiveProcess() {
        lock.lock()
        let process = activeProcess
        pauseRequested = false
        lock.unlock()
        if process?.isRunning == true {
            Darwin.kill(process!.processIdentifier, SIGCONT)
            process?.interrupt()
        }
    }

    func pauseActiveProcess() {
        lock.lock()
        pauseRequested = true
        let process = activeProcess
        lock.unlock()
        if let process, process.isRunning {
            Darwin.kill(process.processIdentifier, SIGSTOP)
        }
    }

    func resumeActiveProcess() {
        lock.lock()
        pauseRequested = false
        let process = activeProcess
        lock.unlock()
        if let process, process.isRunning {
            Darwin.kill(process.processIdentifier, SIGCONT)
        }
    }

    func probe(_ url: URL) async throws -> VideoMetadata {
        guard let executable = ffprobeURL else {
            throw FFmpegServiceError.executableMissing("ffprobe")
        }

        let arguments = [
            "-v", "error",
            "-print_format", "json",
            "-show_entries", "stream=codec_type,codec_name,width,height,pix_fmt,color_range,color_transfer,color_primaries,color_space,avg_frame_rate,bit_rate,sample_rate,channels,sample_fmt,bits_per_sample,bits_per_raw_sample,side_data_list:stream_side_data=rotation:format=format_name,duration,bit_rate:format_tags=major_brand",
            url.path
        ]
        let data = try await runForData(executable: executable, arguments: arguments)
        guard let response = try? JSONDecoder().decode(ProbeResponse.self, from: data) else {
            throw FFmpegServiceError.invalidProbeOutput
        }
        let video = response.streams.first { $0.codecType == "video" }
        let audio = response.streams.first { $0.codecType == "audio" }
        return VideoMetadata(
            duration: response.format?.duration.flatMap(Double.init),
            width: video?.width,
            height: video?.height,
            codec: video?.codecName,
            pixelFormat: video?.pixelFormat,
            colorTransfer: video?.colorTransfer,
            colorPrimaries: video?.colorPrimaries,
            colorMatrix: video?.colorSpace,
            colorRange: video?.colorRange,
            frameRate: video?.averageFrameRate.flatMap(Self.parseRational),
            fieldOrder: video?.fieldOrder,
            rotationDegrees: video?.sideDataList?.compactMap(\.rotation).first,
            formatName: response.format?.formatName,
            formatBrand: response.format?.tags?["major_brand"],
            overallBitrate: response.format?.bitRate.flatMap(Int64.init),
            videoBitrate: video?.bitRate.flatMap(Int64.init),
            dataStreamCount: response.streams.filter { $0.codecType == "data" }.count,
            audioStreamCount: response.streams.filter { $0.codecType == "audio" }.count,
            audioCodec: audio?.codecName,
            audioSampleRate: audio?.sampleRate.flatMap(Int.init),
            audioChannels: audio?.channels,
            audioSampleFormat: audio?.sampleFormat,
            audioBitsPerRawSample: audio?.bitsPerRawSample.flatMap(Int.init) ?? audio?.bitsPerSample,
            subtitleStreamCount: response.streams.filter { $0.codecType == "subtitle" }.count
        )
    }

    func transcode(
        input: URL,
        output: URL,
        settings: CompressionSettings,
        inputMetadata: VideoMetadata,
        duration: Double?,
        progress: @escaping (Double) -> Void
    ) async throws {
        guard let executable = ffmpegURL else {
            throw FFmpegServiceError.executableMissing("ffmpeg")
        }

        if settings.frameEffects?.isActive == true,
           !Self.canUseMetalEffects(settings: settings, input: inputMetadata),
           !Self.canUseCPUEffects(settings: settings, input: inputMetadata) {
            throw FFmpegServiceError.launchFailed("此素材無法安全套用畫面調整。調色需要明確的 Rec.709 SDR 色彩標記；請關閉調色或使用適用素材。")
        }
        let usesMetal = Self.canUseMetalProcessing(settings: settings, input: inputMetadata)
        if usesMetal && metalFFmpegURL == nil {
            throw FFmpegServiceError.launchFailed("此版本未包含 Metal GPU 濾鏡，請使用 GPU 研究版 App。")
        }
        let arguments = transcodeArguments(
            input: input,
            output: output,
            settings: settings,
            inputMetadata: inputMetadata
        )
        try await runTranscode(
            executable: usesMetal ? metalFFmpegURL! : executable,
            arguments: arguments,
            duration: duration,
            resourceUsageMode: settings.resourceUsageMode,
            progress: progress
        )
    }

    func transcodeArguments(
        input: URL,
        output: URL,
        settings: CompressionSettings,
        inputMetadata: VideoMetadata
    ) -> [String] {
        let fullHardwarePipeline = Self.usesFullHardwarePipeline(settings: settings, input: inputMetadata)
        let canUseHardwareDecoder = settings.videoEncoder == .hevcVideoToolbox &&
            settings.enableHardwareDecodeAndFilters &&
            inputMetadata.supportsFullVideoToolboxPipeline

        var arguments = ["-hide_banner", "-loglevel", "error", "-nostdin", "-n"]
        if Self.canUseMetalProcessing(settings: settings, input: inputMetadata) {
            arguments += ["-hwaccel", "none"]
        }
        if canUseHardwareDecoder {
            arguments += ["-hwaccel", "videotoolbox"]
            if fullHardwarePipeline {
                arguments += ["-hwaccel_output_format", "videotoolbox_vld"]
            }
        }
        arguments += ["-i", input.path, "-map", "0:v:0", "-map", "0:a?"]

        if settings.container == .mkv && settings.copySubtitlesWhenSupported {
            arguments += ["-map", "0:s?", "-c:s", "copy"]
        }
        arguments += ["-map_metadata", settings.preserveMetadata ? "0" : "-1"]
        arguments += ["-map_chapters", settings.preserveChapters ? "0" : "-1"]

        var filters: [String] = []
        if settings.deinterlace == .bwdif {
            filters.append(
                fullHardwarePipeline
                    ? "yadif_videotoolbox=mode=send_frame:parity=auto:deint=all"
                    : (Self.canUseMetalDeinterlacing(settings: settings, input: inputMetadata)
                        ? "metal_bwdif=mode=send_frame:parity=auto:deint=all"
                        : "bwdif=mode=send_frame:parity=auto:deint=all")
            )
        }
        if let dimensions = settings.targetDimensions {
            if fullHardwarePipeline,
               let scaled = Self.scaledDimensions(input: inputMetadata, target: dimensions),
               scaled.width != inputMetadata.width || scaled.height != inputMetadata.height {
                filters.append("scale_vt=w=\(scaled.width):h=\(scaled.height)")
            } else if Self.canUseMetalScaling(settings: settings, input: inputMetadata),
                      let scaled = Self.scaledDimensions(input: inputMetadata, target: dimensions) {
                let output422 = settings.pixelFormat.ffmpegName(for: .hevcX265, input: inputMetadata) == "yuv422p10le"
                let input422 = inputMetadata.pixelFormat == "yuv422p10le"
                let conversion = input422 && !output422 ? ":out_chroma=420" : ""
                filters.append("metal_scale=w=\(scaled.width):h=\(scaled.height)\(conversion)")
            } else if !fullHardwarePipeline {
                filters.append(
                    "scale=w='if(gte(iw,ih),min(\(dimensions.long),iw),min(\(dimensions.short),iw))':" +
                    "h='if(gte(iw,ih),min(\(dimensions.short),ih),min(\(dimensions.long),ih))':" +
                    "force_original_aspect_ratio=decrease:force_divisible_by=2:" +
                    "flags=lanczos+accurate_rnd+full_chroma_int"
                )
            }
        }
        if let effects = settings.frameEffects, effects.isActive {
            if Self.canUseMetalEffects(settings: settings, input: inputMetadata) {
                filters.append(effects.metalFilter)
            } else if Self.canUseCPUEffects(settings: settings, input: inputMetadata) {
                filters.append(contentsOf: effects.cpuFilters(for: inputMetadata))
            }
        }
        if Self.canUseMetalFrameRate(settings: settings, input: inputMetadata), let rate = settings.frameRate.ffmpegValue {
            filters.append("metal_framerate=fps=\(rate)")
        } else if Self.canUseCPUFrameRate(settings: settings, input: inputMetadata), let rate = settings.frameRate.ffmpegValue {
            filters.append("framerate=fps=\(rate)")
        }
        if !filters.isEmpty {
            arguments += ["-vf", filters.joined(separator: ",")]
        }

        arguments += ["-c:v", settings.videoEncoder.ffmpegName]
        if settings.videoEncoder == .hevcVideoToolbox {
            // Never silently fall back to a software encoder when hardware mode is selected.
            arguments += ["-allow_sw", "0"]
        } else if settings.videoEncoder == .av1SVT {
            // SVT-AV1 defaults to an objective PSNR tune. Archival output should favor
            // subjective detail and sharpness instead.
            arguments += ["-svtav1-params", "tune=0"]
        } else if settings.videoEncoder == .hevcX265 && settings.preserveCameraGrain {
            arguments += ["-tune", "grain"]
        }
        if let preset = settings.speed.ffmpegPreset(for: settings.videoEncoder) {
            arguments += ["-preset", preset]
        }

        if settings.rateControl == .averageBitrate {
            let average = max(0.1, settings.targetVideoBitrateMbps)
            let maximum = max(average, settings.maxVideoBitrateMbps)
            arguments += [
                "-b:v", Self.mbps(average),
                "-maxrate", Self.mbps(maximum),
                "-bufsize", Self.mbps(maximum * 2)
            ]
        } else if settings.videoEncoder.usesHardwareQuality {
            arguments += ["-q:v", String(min(100, max(0, settings.hardwareQuality)))]
        } else {
            let crf = min(settings.videoEncoder.crfRange.upperBound, max(settings.videoEncoder.crfRange.lowerBound, settings.crf))
            arguments += ["-crf", String(crf)]
        }

        let pixelFormat = settings.pixelFormat.ffmpegName(for: settings.videoEncoder, input: inputMetadata)
        if !fullHardwarePipeline {
            arguments += ["-pix_fmt", pixelFormat]
            let colorTags: [(String, String?)] = [
                ("-color_range", inputMetadata.colorRange),
                ("-color_primaries", inputMetadata.colorPrimaries),
                ("-color_trc", inputMetadata.colorTransfer),
                ("-colorspace", inputMetadata.colorMatrix),
            ]
            for (option, rawValue) in colorTags {
                guard let value = rawValue?.lowercased(),
                      !value.isEmpty,
                      value != "unknown",
                      value != "unspecified" else { continue }
                arguments += [option, value]
            }
        }
        if Self.canUseMetalScaling(settings: settings, input: inputMetadata) {
            var vui: [String] = []
            for (key, value) in [("colorprim", inputMetadata.colorPrimaries), ("transfer", inputMetadata.colorTransfer), ("colormatrix", inputMetadata.colorMatrix)] {
                if let value, value == "bt709" || value == "bt470bg" || value == "smpte170m" {
                    vui.append("\(key)=\(value)")
                }
            }
            if inputMetadata.colorRange == "tv" { vui.append("range=limited") }
            if inputMetadata.colorRange == "pc" { vui.append("range=full") }
            if !vui.isEmpty { arguments += ["-x265-params", vui.joined(separator: ":")] }
        }
        if settings.videoEncoder == .hevcVideoToolbox {
            let profile: String
            if fullHardwarePipeline {
                let inputFormat = inputMetadata.pixelFormat?.lowercased() ?? ""
                profile = inputFormat.contains("10") || inputFormat.contains("p010") ? "main10" : "main"
            } else {
                profile = pixelFormat == "yuv420p" ? "main" : (pixelFormat == "p210le" ? "main42210" : "main10")
            }
            arguments += ["-profile:v", profile]
        }

        if let frameRate = settings.frameRate.ffmpegValue {
            if Self.canUseMetalFrameRate(settings: settings, input: inputMetadata) ||
                Self.canUseCPUFrameRate(settings: settings, input: inputMetadata) {
                // Frame-rate filters set both output time base and frame PTS.
                // FFmpeg rejects -r combined with passthrough sync mode.
                arguments += ["-fps_mode", "passthrough"]
            } else {
                arguments += ["-r", frameRate, "-fps_mode", "cfr"]
            }
        } else {
            arguments += ["-fps_mode", "passthrough"]
        }

        switch settings.audioCodec {
        case .aac:
            arguments += ["-c:a", "aac", "-b:a", "\(settings.audioBitrateKbps)k"]
        case .opus:
            arguments += ["-c:a", "libopus", "-b:a", "\(settings.audioBitrateKbps)k"]
        case .copy:
            arguments += ["-c:a", "copy"]
        }

        if settings.videoEncoder.expectedCodec == "hevc" && settings.container != .mkv {
            arguments += ["-tag:v", "hvc1"]
        }
        if settings.container != .mkv && settings.optimizeForNetworkUse {
            arguments += ["-movflags", "+faststart"]
        }
        arguments += ["-progress", "pipe:1", "-nostats", output.path]
        return arguments
    }

    func transcodeAudio(
        input: URL,
        output: URL,
        settings: StandaloneAudioSettings,
        preserveMetadata: Bool,
        duration: Double?,
        resourceUsageMode: ResourceUsageMode,
        progress: @escaping (Double) -> Void
    ) async throws {
        guard let executable = ffmpegURL else {
            throw FFmpegServiceError.executableMissing("ffmpeg")
        }
        try await runTranscode(
            executable: executable,
            arguments: audioTranscodeArguments(
                input: input,
                output: output,
                settings: settings,
                preserveMetadata: preserveMetadata
            ),
            duration: duration,
            resourceUsageMode: resourceUsageMode,
            progress: progress
        )
    }

    func audioTranscodeArguments(
        input: URL,
        output: URL,
        settings: StandaloneAudioSettings,
        preserveMetadata: Bool = true
    ) -> [String] {
        var arguments = [
            "-hide_banner", "-loglevel", "error", "-nostdin", "-n",
            "-i", input.path,
            "-map", "0:a:0", "-vn",
            "-map_metadata", preserveMetadata ? "0" : "-1"
        ]
        switch settings.codec {
        case .wavPack:
            arguments += ["-c:a", "wavpack"]
        case .opus:
            arguments += [
                "-c:a", "libopus",
                "-b:a", "\(settings.bitrateKbps ?? 96)k",
                "-vbr", "on",
                "-application", "audio"
            ]
        }
        arguments += ["-progress", "pipe:1", "-nostats", output.path]
        return arguments
    }

    func validateAudio(
        output: URL,
        against input: VideoJob,
        settings: StandaloneAudioSettings
    ) async throws -> VideoMetadata {
        let values = try output.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values.isRegularFile == true, (values.fileSize ?? 0) > 1_024 else {
            throw FFmpegServiceError.validationFailed("音訊輸出檔不存在或內容為空")
        }
        let metadata = try await probe(output)
        guard metadata.audioStreamCount > 0, metadata.audioCodec == settings.codec.expectedCodec else {
            throw FFmpegServiceError.validationFailed("音訊編碼不是預期的 \(settings.codec.rawValue)")
        }
        if let inputDuration = input.metadata.duration,
           let outputDuration = metadata.duration,
           inputDuration > 2 {
            let tolerance = max(2.0, inputDuration * 0.01)
            guard abs(inputDuration - outputDuration) <= tolerance else {
                throw FFmpegServiceError.validationFailed("音訊輸出時長與原檔不一致")
            }
        }
        if settings.codec == .wavPack {
            if let sourceRate = input.metadata.audioSampleRate,
               let outputRate = metadata.audioSampleRate,
               sourceRate != outputRate {
                throw FFmpegServiceError.validationFailed("WavPack 取樣率與原檔不一致")
            }
            if let sourceChannels = input.metadata.audioChannels,
               let outputChannels = metadata.audioChannels,
               sourceChannels != outputChannels {
                throw FFmpegServiceError.validationFailed("WavPack 聲道數與原檔不一致")
            }
        }
        return metadata
    }

    func validate(output: URL, against input: VideoJob, settings: CompressionSettings) async throws -> VideoMetadata {
        let values = try output.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values.isRegularFile == true, (values.fileSize ?? 0) > 1_024 else {
            throw FFmpegServiceError.validationFailed("輸出檔案不存在或內容為空")
        }

        let metadata = try await probe(output)
        guard metadata.codec == settings.videoEncoder.expectedCodec else {
            throw FFmpegServiceError.validationFailed("影片編碼不是預期的 \(settings.videoEncoder.rawValue)")
        }
        if let dimensions = settings.targetDimensions,
           let width = metadata.width, let height = metadata.height {
            let longEdge = max(width, height)
            let shortEdge = min(width, height)
            if longEdge > dimensions.long || shortEdge > dimensions.short {
                throw FFmpegServiceError.validationFailed("解析度超過設定的長短邊上限")
            }
        }
        if input.metadata.audioStreamCount > 0 && metadata.audioStreamCount == 0 {
            throw FFmpegServiceError.validationFailed("來源含有音訊，但輸出沒有音軌")
        }
        if input.metadata.isHigherThanEightBit && !metadata.isHigherThanEightBit {
            throw FFmpegServiceError.validationFailed("輸出未保留來源的 10-bit 以上位深")
        }
        if let sourceRange = input.metadata.colorRange?.lowercased(),
           sourceRange == "pc" || sourceRange == "tv",
           metadata.colorRange?.lowercased() != sourceRange {
            throw FFmpegServiceError.validationFailed("輸出未保留來源色階範圍")
        }
        if Self.canUseMetalScaling(settings: settings, input: input.metadata) {
            for (name, original, actual) in [("transfer", input.metadata.colorTransfer, metadata.colorTransfer),
                                            ("primaries", input.metadata.colorPrimaries, metadata.colorPrimaries),
                                            ("matrix", input.metadata.colorMatrix, metadata.colorMatrix)] {
                if let original, original != "unknown", original != "unspecified", original != actual {
                    throw FFmpegServiceError.validationFailed("Metal 輸出未保留來源色彩標記 \(name)")
                }
            }
        }
        if settings.container == .mkv,
           settings.copySubtitlesWhenSupported,
           input.metadata.subtitleStreamCount > 0,
           metadata.subtitleStreamCount == 0 {
            throw FFmpegServiceError.validationFailed("來源含有字幕，但輸出沒有字幕軌")
        }
        if let inputDuration = input.metadata.duration,
           let outputDuration = metadata.duration,
           inputDuration > 2 {
            let delta = abs(inputDuration - outputDuration)
            let tolerance = max(2.0, inputDuration * 0.03)
            guard delta <= tolerance else {
                throw FFmpegServiceError.validationFailed("輸出時長與原片不一致")
            }
        }
        return metadata
    }

    private func runForData(executable: URL, arguments: [String]) async throws -> Data {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                let output = Pipe()
                let error = Pipe()
                process.executableURL = executable
                process.arguments = arguments
                process.qualityOfService = .utility
                process.standardOutput = output
                process.standardError = error

                do {
                    try process.run()
                    process.waitUntilExit()
                    let outputData = output.fileHandleForReading.readDataToEndOfFile()
                    let errorData = error.fileHandleForReading.readDataToEndOfFile()
                    guard process.terminationStatus == 0 else {
                        let message = String(data: errorData, encoding: .utf8) ?? ""
                        continuation.resume(throwing: FFmpegServiceError.commandFailed(message.trimmingCharacters(in: .whitespacesAndNewlines)))
                        return
                    }
                    continuation.resume(returning: outputData)
                } catch {
                    continuation.resume(throwing: FFmpegServiceError.launchFailed(error.localizedDescription))
                }
            }
        }
    }

    private func runTranscode(
        executable: URL,
        arguments: [String],
        duration: Double?,
        resourceUsageMode: ResourceUsageMode,
        progress: @escaping (Double) -> Void
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let qos: DispatchQoS.QoSClass = resourceUsageMode == .responsive ? .utility : .userInitiated
            DispatchQueue.global(qos: qos).async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: FFmpegServiceError.launchFailed("服務已結束"))
                    return
                }

                let process = Process()
                let outputPipe = Pipe()
                let errorLogURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("video-archive-ffmpeg-\(UUID().uuidString).log")
                process.executableURL = executable
                process.arguments = arguments
                process.qualityOfService = resourceUsageMode == .responsive ? .utility : .userInitiated
                process.standardOutput = outputPipe

                var errorHandle: FileHandle?
                do {
                    FileManager.default.createFile(atPath: errorLogURL.path, contents: nil)
                    errorHandle = try FileHandle(forWritingTo: errorLogURL)
                    process.standardError = errorHandle
                    try process.run()
                    self.setActive(process)

                    var buffer = ""
                    var lastProgressReportUptime: TimeInterval = 0
                    while true {
                        let data = outputPipe.fileHandleForReading.availableData
                        if data.isEmpty { break }
                        buffer += String(decoding: data, as: UTF8.self)
                        let lines = buffer.components(separatedBy: .newlines)
                        buffer = lines.last ?? ""
                        for line in lines.dropLast() where line.hasPrefix("out_time=") {
                            guard let duration, duration > 0 else { continue }
                            let value = String(line.dropFirst("out_time=".count))
                            if let seconds = Self.parseFFmpegTime(value) {
                                let now = ProcessInfo.processInfo.systemUptime
                                if lastProgressReportUptime == 0 || now - lastProgressReportUptime >= 0.2 {
                                    progress(min(0.999, max(0, seconds / duration)))
                                    lastProgressReportUptime = now
                                }
                            }
                        }
                    }

                    process.waitUntilExit()
                    self.setActive(nil)
                    try? errorHandle?.close()
                    errorHandle = nil
                    let errorData = (try? Data(contentsOf: errorLogURL)) ?? Data()
                    try? FileManager.default.removeItem(at: errorLogURL)
                    guard process.terminationStatus == 0 else {
                        let message = String(data: errorData, encoding: .utf8) ?? ""
                        continuation.resume(throwing: FFmpegServiceError.commandFailed(message.trimmingCharacters(in: .whitespacesAndNewlines)))
                        return
                    }
                    progress(1)
                    continuation.resume(returning: ())
                } catch {
                    self.setActive(nil)
                    try? errorHandle?.close()
                    try? FileManager.default.removeItem(at: errorLogURL)
                    continuation.resume(throwing: FFmpegServiceError.launchFailed(error.localizedDescription))
                }
            }
        }
    }

    private func setActive(_ process: Process?) {
        lock.lock()
        activeProcess = process
        let shouldPause = pauseRequested
        lock.unlock()
        if let process, shouldPause, process.isRunning {
            Darwin.kill(process.processIdentifier, SIGSTOP)
        }
    }

    private static func parseFFmpegTime(_ value: String) -> Double? {
        let components = value.split(separator: ":")
        guard components.count == 3,
              let hours = Double(components[0]),
              let minutes = Double(components[1]),
              let seconds = Double(components[2]) else { return nil }
        return hours * 3_600 + minutes * 60 + seconds
    }

    private static func parseRational(_ value: String) -> Double? {
        let parts = value.split(separator: "/")
        if parts.count == 2, let numerator = Double(parts[0]), let denominator = Double(parts[1]), denominator != 0 {
            return numerator / denominator
        }
        return Double(value)
    }

    static func canUseMetalScaling(settings: CompressionSettings, input: VideoMetadata) -> Bool {
        guard settings.enableMetalSoftwareScaling == true, settings.videoEncoder == .hevcX265,
              !input.isHDR,
              let width = input.width, let height = input.height,
              width > 0, height > 0, width <= 8192, height <= 8192,
              width % 2 == 0, height % 2 == 0,
              let target = settings.targetDimensions,
              let scaled = scaledDimensions(input: input, target: target),
              scaled.width != input.displayDimensions?.width || scaled.height != input.displayDimensions?.height,
              ["yuv420p", "yuvj420p", "yuv420p10le", "yuv422p10le"].contains(input.pixelFormat?.lowercased() ?? ""),
              (settings.pixelFormat.ffmpegName(for: .hevcX265, input: input) == (input.isHigherThanEightBit ? "yuv420p10le" : "yuv420p") ||
               (input.pixelFormat == "yuv422p10le" && settings.pixelFormat.ffmpegName(for: .hevcX265, input: input) == "yuv422p10le"))
        else { return false }
        // Log/other transfers remain on the established CPU path until verified.
        return input.colorTransfer == nil || ["bt709", "bt470bg", "smpte170m", "unknown", "unspecified"].contains(input.colorTransfer!)
    }

    static func canUseMetalDeinterlacing(settings: CompressionSettings, input: VideoMetadata) -> Bool {
        guard settings.enableMetalSoftwareScaling == true, settings.videoEncoder == .hevcX265,
              settings.deinterlace == .bwdif,
              let width = input.width, let height = input.height,
              width >= 6, height >= 8, width <= 8192, height <= 8192,
              width % 2 == 0, height % 2 == 0 else { return false }
        return ["yuv420p", "yuvj420p", "yuv420p10le", "yuv422p10le"].contains(input.pixelFormat?.lowercased() ?? "")
    }

    static func canUseMetalProcessing(settings: CompressionSettings, input: VideoMetadata) -> Bool {
        canUseMetalScaling(settings: settings, input: input) || canUseMetalDeinterlacing(settings: settings, input: input) || canUseMetalEffects(settings: settings, input: input) || canUseMetalFrameRate(settings: settings, input: input)
    }

    static func canUseMetalFrameRate(settings: CompressionSettings, input: VideoMetadata) -> Bool {
        guard settings.enableMetalSoftwareScaling == true, settings.videoEncoder == .hevcX265,
              settings.frameRate != .source, !input.isInterlaced || settings.deinterlace == .bwdif,
              let width = input.width, let height = input.height,
              width >= 2, height >= 2, width <= 8192, height <= 8192, width % 2 == 0, height % 2 == 0 else { return false }
        return ["yuv420p", "yuvj420p", "yuv420p10le", "yuv422p10le"].contains(input.pixelFormat?.lowercased() ?? "")
    }

    static func canUseCPUFrameRate(settings: CompressionSettings, input: VideoMetadata) -> Bool {
        guard settings.videoEncoder == .hevcX265, settings.frameRate != .source,
              !input.isInterlaced || settings.deinterlace == .bwdif,
              let width = input.width, let height = input.height,
              width >= 2, height >= 2, width <= 8192, height <= 8192,
              width % 2 == 0, height % 2 == 0 else { return false }
        return ["yuv420p", "yuvj420p", "yuv420p10le", "yuv422p10le"].contains(input.pixelFormat?.lowercased() ?? "") &&
            !canUseMetalFrameRate(settings: settings, input: input)
    }

    static func canUseMetalEffects(settings: CompressionSettings, input: VideoMetadata) -> Bool {
        guard settings.enableMetalSoftwareScaling == true, settings.videoEncoder == .hevcX265,
              let effects = settings.frameEffects, effects.isActive, effects.valuesAreValid,
              let width = input.width, let height = input.height,
              width >= 2, height >= 2, width <= 8192, height <= 8192, width % 2 == 0, height % 2 == 0,
              ["yuv420p", "yuvj420p", "yuv420p10le", "yuv422p10le"].contains(input.pixelFormat?.lowercased() ?? ""),
              ["bt709", "bt470bg", "smpte170m", "bt2020nc"].contains(input.colorMatrix?.lowercased() ?? "") else { return false }
        if effects.hasColorAdjustment {
            return input.colorMatrix?.lowercased() == "bt709" && input.colorTransfer?.lowercased() == "bt709" && input.colorPrimaries?.lowercased() == "bt709"
        }
        return true
    }

    static func canUseCPUEffects(settings: CompressionSettings, input: VideoMetadata) -> Bool {
        guard settings.videoEncoder == .hevcX265,
              let effects = settings.frameEffects, effects.isActive, effects.valuesAreValid,
              ["yuv420p", "yuvj420p", "yuv420p10le", "yuv422p10le"].contains(input.pixelFormat?.lowercased() ?? "") else { return false }
        if effects.hasColorAdjustment {
            return input.colorMatrix?.lowercased() == "bt709" &&
                input.colorTransfer?.lowercased() == "bt709" &&
                input.colorPrimaries?.lowercased() == "bt709" && !input.isHDR
        }
        return true
    }

    static func usesFullHardwarePipeline(settings: CompressionSettings, input: VideoMetadata) -> Bool {
        settings.videoEncoder == .hevcVideoToolbox &&
            settings.enableHardwareDecodeAndFilters &&
            settings.pixelFormat == .automatic &&
            input.supportsFullVideoToolboxPipeline
    }

    private static func scaledDimensions(
        input: VideoMetadata,
        target: (long: Int, short: Int)
    ) -> (width: Int, height: Int)? {
        guard let display = input.displayDimensions else { return nil }
        let width = display.width
        let height = display.height
        let maximumWidth = width >= height ? target.long : target.short
        let maximumHeight = width >= height ? target.short : target.long
        let scale = min(1, min(Double(maximumWidth) / Double(width), Double(maximumHeight) / Double(height)))
        let outputWidth = max(2, Int((Double(width) * scale).rounded(.down)) / 2 * 2)
        let outputHeight = max(2, Int((Double(height) * scale).rounded(.down)) / 2 * 2)
        return (outputWidth, outputHeight)
    }

    private static func mbps(_ value: Double) -> String {
        String(format: "%.3fM", value)
    }

    private static func findExecutable(named name: String, in directories: [String]) -> URL? {
        return directories
            .map { URL(fileURLWithPath: $0, isDirectory: true).appendingPathComponent(name) }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }
}
