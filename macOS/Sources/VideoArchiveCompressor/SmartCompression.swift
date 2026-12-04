import Foundation

enum MediaRole: String, CaseIterable, Codable {
    case cameraOriginal = "相機母檔／可能 Log"
    case finishedVideo = "完成影片"
    case generalVideo = "一般影片"
    case audioMaster = "原始音訊母檔"
    case compressedAudio = "已壓縮音訊"
    case image = "圖片"
    case projectFile = "專案附件"
    case metadataSidecar = "相機側錄／LUT"

    var isVideo: Bool {
        switch self {
        case .cameraOriginal, .finishedVideo, .generalVideo: return true
        case .audioMaster, .compressedAudio, .metadataSidecar, .image, .projectFile: return false
        }
    }

    var protectsOriginalFromAutomaticDeletion: Bool {
        self == .cameraOriginal || self == .metadataSidecar || self == .projectFile || self == .image
    }

    var systemImage: String {
        switch self {
        case .cameraOriginal: return "camera.aperture"
        case .finishedVideo: return "checkmark.rectangle.stack"
        case .generalVideo: return "film"
        case .audioMaster: return "waveform"
        case .compressedAudio: return "music.note"
        case .image: return "photo"
        case .projectFile: return "doc"
        case .metadataSidecar: return "doc.text.magnifyingglass"
        }
    }
}

struct MediaClassification: Equatable {
    let role: MediaRole
    let reason: String
}

struct CameraLogSidecarInfo: Equatable {
    let gamma: String?
    let gamut: String?
    let sidecarURL: URL

    var confirmsLog: Bool {
        gamma?.localizedCaseInsensitiveContains("log") == true
    }

    var summary: String {
        [gamma, gamut]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "／")
    }
}

enum CameraLogSidecarInspector {
    static func inspect(videoURL: URL) -> CameraLogSidecarInfo? {
        guard VideoFileSupport.isSupported(videoURL) else { return nil }
        let directory = videoURL.deletingLastPathComponent()
        let stem = videoURL.deletingPathExtension().lastPathComponent
        let expectedNames = ["\(stem)M01.xml", "\(stem).xml"].map { $0.lowercased() }
        guard let siblings = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }

        for sidecarURL in siblings where expectedNames.contains(sidecarURL.lastPathComponent.lowercased()) {
            guard let xml = try? String(contentsOf: sidecarURL, encoding: .utf8) else { continue }
            let gamma = itemValue(named: "CaptureGammaEquation", in: xml)
            let gamut = itemValue(named: "CaptureColorPrimaries", in: xml)
            if gamma != nil || gamut != nil {
                return CameraLogSidecarInfo(gamma: gamma, gamut: gamut, sidecarURL: sidecarURL)
            }
        }
        return nil
    }

    private static func itemValue(named name: String, in xml: String) -> String? {
        guard let nameRange = xml.range(of: "name=\"\(name)\"", options: .caseInsensitive) else {
            return nil
        }
        let tail = xml[nameRange.upperBound...].prefix(512)
        guard let valueStart = tail.range(of: "value=\"", options: .caseInsensitive) else {
            return nil
        }
        let valueTail = tail[valueStart.upperBound...]
        guard let valueEnd = valueTail.firstIndex(of: "\"") else { return nil }
        return String(valueTail[..<valueEnd])
    }
}

enum SmartMediaClassifier {
    private static let masterAudioExtensions: Set<String> = ["wav", "wave", "aif", "aiff", "caf", "w64"]
    private static let finishedHints = ["/輸出/", "/成品/", "/完成/", "/output/", "/outputs/", "/export/", "/exports/", "/deliverable/", "/final/"]
    private static let cameraHints = ["/畫面/", "/素材/", "/原始/", "/footage/", "/camera/", "/original/", "/originals/", "/clips/", "/dcim/"]

    static func classify(url: URL, relativePath: String, metadata: VideoMetadata) -> MediaClassification {
        let ext = url.pathExtension.lowercased()
        if ImageFileSupport.isSupported(url) {
            return MediaClassification(role: .image, reason: "保留格式、尺寸與色彩資訊；無法安全壓縮時複製原圖")
        }
        if !MediaFileSupport.isSupported(url) {
            return MediaClassification(role: .projectFile, reason: "專案附件或無法轉碼的媒體，完整複製原檔")
        }
        if SidecarFileSupport.isSupported(url) {
            return MediaClassification(
                role: .metadataSidecar,
                reason: "保留相機 Log／色域資訊或後製 LUT，不進行轉碼"
            )
        }
        if !VideoFileSupport.isSupported(url) {
            if masterAudioExtensions.contains(ext) || metadata.audioCodec?.lowercased().hasPrefix("pcm_") == true {
                let detail = metadata.audioSampleFormat.map { "\($0) PCM" } ?? "PCM／AIFF／WAV"
                return MediaClassification(role: .audioMaster, reason: "\(detail) 適合獨立音訊封存")
            }
            return MediaClassification(role: .compressedAudio, reason: "已是壓縮或封存格式，避免重複轉碼")
        }

        let normalizedPath = "/" + relativePath
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .lowercased()
        if finishedHints.contains(where: normalizedPath.contains) {
            return MediaClassification(role: .finishedVideo, reason: "路徑顯示為輸出／交付影片")
        }

        var cameraScore = 0
        var reasons: [String] = []
        let sidecar = CameraLogSidecarInspector.inspect(videoURL: url)
        if let sidecar, sidecar.confirmsLog {
            cameraScore += 8
            reasons.append("側錄確認 \(sidecar.summary)")
        }
        if cameraHints.contains(where: normalizedPath.contains) {
            cameraScore += 3
            reasons.append("位於相機素材路徑")
        }
        let brand = metadata.formatBrand?.lowercased() ?? ""
        let format = metadata.formatName?.lowercased() ?? ""
        if brand.contains("xavc") || format.contains("mxf") {
            cameraScore += 4
            reasons.append("相機封裝格式")
        }
        if metadata.dataStreamCount > 0 {
            cameraScore += 2
            reasons.append("含相機輔助資料軌")
        }
        if metadata.isHigherThanEightBit {
            cameraScore += 1
            reasons.append("10-bit 以上")
        }
        if metadata.colorRange?.lowercased() == "pc" {
            cameraScore += 1
            reasons.append("全範圍色階")
        }
        if metadata.audioCodec?.lowercased().hasPrefix("pcm_") == true {
            cameraScore += 1
            reasons.append("內嵌 PCM 音訊")
        }
        if let width = metadata.width, let height = metadata.height, width * height >= 3_840 * 2_160 {
            cameraScore += 1
            reasons.append("4K 素材")
        }
        if cameraScore >= 4 {
            let confidence = sidecar?.confirmsLog == true ? "；確認為 Log 母檔" : "；以可能 Log 母檔保守處理"
            return MediaClassification(
                role: .cameraOriginal,
                reason: reasons.prefix(3).joined(separator: "、") + confidence
            )
        }
        return MediaClassification(role: .generalVideo, reason: "未偵測到明確相機母檔或交付片特徵")
    }
}

enum SmartJobActionKind: String, Codable {
    case videoTranscode
    case audioTranscode
    case imageCompress
    case copy
}

enum StandaloneAudioCodec: String, CaseIterable, Identifiable, Codable {
    var id: Self { self }
    case wavPack = "WavPack 無損"
    case opus = "Opus"

    var ffmpegName: String {
        switch self {
        case .wavPack: return "wavpack"
        case .opus: return "libopus"
        }
    }

    var expectedCodec: String {
        switch self {
        case .wavPack: return "wavpack"
        case .opus: return "opus"
        }
    }

    var fileExtension: String {
        switch self {
        case .wavPack: return "wv"
        case .opus: return "opus"
        }
    }
}

struct StandaloneAudioSettings: Codable, Equatable {
    let codec: StandaloneAudioCodec
    let bitrateKbps: Int?

    var fileToken: String {
        switch codec {
        case .wavPack: return "wavpack-lossless"
        case .opus: return "opus\(bitrateKbps ?? 96)"
        }
    }

    var specificationSummary: String {
        switch codec {
        case .wavPack:
            return "WavPack 無損；完整保留 32-bit float PCM"
        case .opus:
            return "Opus \(bitrateKbps ?? 96) kbps；適合口白與 Podcast 多軌封存"
        }
    }
}

struct SmartJobPlan {
    let role: MediaRole
    let actionKind: SmartJobActionKind
    let videoSettings: CompressionSettings?
    let audioSettings: StandaloneAudioSettings?
    let reason: String
    var rawRecipe: EncodingRecipe? = nil
    var rawDistance: Double? = nil
    var rawEffort: Int? = nil
    var imageQuality: Int? = nil
    var audioMetadata: Bool? = nil

    var specificationSummary: String {
        switch actionKind {
        case .videoTranscode:
            return videoSettings?.specificationSummary ?? reason
        case .audioTranscode:
            return audioSettings?.specificationSummary ?? reason
        case .imageCompress:
            if let rawRecipe { return RawImageSupport.summary(rawRecipe, override: rawDistance) }
            return imageQuality.map { "原格式圖片壓縮 · 品質 \($0)%" } ?? "原格式圖片壓縮；動畫／多頁／不支援編碼時保留原圖"
        case .copy:
            return "原檔複製，不重複轉碼"
        }
    }

    var pipelineMessage: String {
        switch actionKind {
        case .videoTranscode:
            guard let settings = videoSettings else { return reason }
            let grain = settings.preserveCameraGrain ? " • grain tune 保留 Log 細節" : ""
            let engine = settings.videoEncoder == .hevcVideoToolbox
                ? "Apple 硬體 \(settings.videoEncoder.ffmpegName)"
                : "CPU \(settings.videoEncoder.ffmpegName)"
            let quality = settings.videoEncoder.usesHardwareQuality
                ? "Quality \(settings.hardwareQuality)"
                : "CRF \(settings.crf)"
            return "\(role.rawValue) • \(engine) • \(quality)\(grain)"
        case .audioTranscode:
            return "\(role.rawValue) • \(audioSettings?.specificationSummary ?? reason)"
        case .imageCompress:
            if let rawRecipe { return RawImageSupport.summary(rawRecipe, override: rawDistance) }
            return "圖片 • 保留格式、尺寸、透明度與色彩資訊"
        case .copy:
            return role == .metadataSidecar
                ? "\(role.rawValue) • 原檔複製，保留 Log／色域辨識資訊"
                : "\(role.rawValue) • 完整複製原檔"
        }
    }
}

enum SmartCompressionPlanner {
    static func plan(for job: VideoJob, baseSettings: CompressionSettings) -> SmartJobPlan {
        let rule = baseSettings.formatRule(for: job.sourceURL.pathExtension.lowercased())
        if rule?.action == .copy {
            return SmartJobPlan(role: job.mediaRole, actionKind: .copy, videoSettings: nil,
                audioSettings: nil, reason: job.classificationReason)
        }
        switch job.mediaRole {
        case .compressedAudio where rule?.action != .encode:
            return SmartJobPlan(role: job.mediaRole, actionKind: .copy, videoSettings: nil,
                audioSettings: nil, reason: job.classificationReason)
        case .audioMaster, .compressedAudio:
            let audio: StandaloneAudioSettings
            switch baseSettings.qualityRecipe {
            case .highQuality:
                audio = StandaloneAudioSettings(codec: .wavPack, bitrateKbps: nil)
            case .balanced, .custom:
                audio = StandaloneAudioSettings(codec: .opus, bitrateKbps: 96)
            case .spaceSaver:
                audio = StandaloneAudioSettings(codec: .opus, bitrateKbps: 64)
            }
            return SmartJobPlan(
                role: job.mediaRole,
                actionKind: .audioTranscode,
                videoSettings: nil,
                audioSettings: StandaloneAudioSettings(
                    codec: rule?.standaloneCodec ?? audio.codec,
                    bitrateKbps: rule?.standaloneBitrate ?? audio.bitrateKbps
                ),
                reason: job.classificationReason,
                audioMetadata: rule?.preserveMetadata
            )
        case .image:
            return SmartJobPlan(role: job.mediaRole, actionKind: .imageCompress, videoSettings: nil, audioSettings: nil, reason: job.classificationReason,
                rawRecipe: RawImageSupport.contains(job.sourceURL) ? baseSettings.qualityRecipe : nil,
                rawDistance: rule?.rawDistance, rawEffort: rule?.rawEffort, imageQuality: rule?.imageQuality)
        case .metadataSidecar, .projectFile:
            return SmartJobPlan(
                role: job.mediaRole,
                actionKind: .copy,
                videoSettings: nil,
                audioSettings: nil,
                reason: job.classificationReason
            )
        case .cameraOriginal, .finishedVideo, .generalVideo:
            var settings = adaptiveVideoSettings(
                role: job.mediaRole,
                recipe: baseSettings.qualityRecipe,
                base: baseSettings,
                metadata: job.metadata
            )
            if let encoder = rule?.videoEncoder, encoder != settings.videoEncoder {
                var base = baseSettings
                base.videoEncoder = encoder
                settings = adaptiveVideoSettings(role: job.mediaRole, recipe: baseSettings.qualityRecipe,
                    base: base, metadata: job.metadata)
            }
            rule?.applyVideo(to: &settings)
            return SmartJobPlan(
                role: job.mediaRole,
                actionKind: .videoTranscode,
                videoSettings: settings,
                audioSettings: nil,
                reason: job.classificationReason
            )
        }
    }

    static func estimatedOutputBytes(for job: VideoJob, baseSettings: CompressionSettings) -> Int64 {
        if job.state == .completed, let actual = job.outputBytes { return max(0, actual) }
        let plan = plan(for: job, baseSettings: baseSettings)
        switch plan.actionKind {
        case .videoTranscode:
            guard let settings = plan.videoSettings else { return job.originalBytes }
            if job.mediaRole == .cameraOriginal,
               settings.videoEncoder == .hevcX265,
               baseSettings.formatRule(for: job.sourceURL.pathExtension.lowercased()) == nil,
               let duration = job.metadata.duration {
                // Calibrated against the representative 4K60 XAVC Main10 camera master
                // supplied with this project. This is more useful than a generic CRF-rate model
                // for showing the expected size of the three smart camera strategies.
                let videoMbps: Double
                switch baseSettings.qualityRecipe {
                case .highQuality: videoMbps = 22.38
                case .balanced, .custom: videoMbps = 1.78
                case .spaceSaver: videoMbps = 0.99
                }
                let audioMbps = Double(settings.audioBitrateKbps) / 1_000
                return Int64(duration * (videoMbps + audioMbps) * 1_000_000 / 8)
            }
            if job.mediaRole == .finishedVideo,
               settings.videoEncoder == .hevcX265,
               baseSettings.formatRule(for: job.sourceURL.pathExtension.lowercased()) == nil,
               let duration = job.metadata.duration {
                let videoMbps: Double
                switch baseSettings.qualityRecipe {
                case .highQuality: videoMbps = 4.43
                case .balanced, .custom: videoMbps = 2.49
                case .spaceSaver: videoMbps = 1.38
                }
                let audioMbps = Double(settings.audioBitrateKbps) / 1_000
                return Int64(duration * (videoMbps + audioMbps) * 1_000_000 / 8)
            }
            return ArchiveEstimator.estimatedOutputBytes(for: job, settings: settings)
        case .audioTranscode:
            guard let audio = plan.audioSettings else { return job.originalBytes }
            switch audio.codec {
            case .wavPack:
                return Int64(Double(job.originalBytes) * 0.64)
            case .opus:
                guard let duration = job.metadata.duration else {
                    return Int64(Double(job.originalBytes) * 0.08)
                }
                return Int64(duration * Double(audio.bitrateKbps ?? 96) * 1_000 / 8)
            }
        case .imageCompress:
            if let recipe = plan.rawRecipe {
                if plan.rawDistance != nil { return job.originalBytes }
                return RawImageSupport.estimatedOutputBytes(originalBytes: job.originalBytes, recipe: recipe)
            }
            return job.originalBytes
        case .copy:
            return job.originalBytes
        }
    }

    private static func adaptiveVideoSettings(
        role: MediaRole,
        recipe: EncodingRecipe,
        base: CompressionSettings,
        metadata: VideoMetadata
    ) -> CompressionSettings {
        var settings = base
        settings.enableHardwareDecodeAndFilters = false
        settings.rateControl = .constantQuality
        settings.pixelFormat = .automatic
        settings.container = .mp4
        settings.audioCodec = .aac
        // Archive recipes preserve source timing. An explicit advanced choice is
        // honored; detected interlaced sources are deinterlaced automatically.
        settings.frameRate = base.frameRate
        settings.deinterlace = metadata.isInterlaced ? .bwdif : base.deinterlace
        settings.optimizeForNetworkUse = false
        settings.preserveCameraGrain = role == .cameraOriginal &&
            recipe == .highQuality &&
            settings.videoEncoder == .hevcX265

        switch role {
        case .cameraOriginal:
            settings.audioBitrateKbps = recipe == .highQuality ? 256 : (recipe == .balanced ? 192 : 128)
            settings.speed = .balanced
            switch recipe {
            case .highQuality:
                settings.resolution = .source
                settings.crf = cameraCRF(for: settings.videoEncoder, recipe: recipe)
            case .balanced, .custom:
                settings.resolution = .fullHD
                settings.crf = cameraCRF(for: settings.videoEncoder, recipe: recipe)
            case .spaceSaver:
                settings.resolution = .fullHD
                settings.crf = cameraCRF(for: settings.videoEncoder, recipe: recipe)
            }
        case .finishedVideo:
            settings.resolution = recipe == .highQuality ? .source : .fullHD
            settings.speed = .balanced
            settings.crf = settings.videoEncoder.recommendedCRF(for: recipe)
            settings.audioBitrateKbps = recipe == .highQuality ? 256 : (recipe == .balanced ? 192 : 128)
        case .generalVideo:
            settings.resolution = recipe == .highQuality ? .source : .fullHD
            settings.speed = .balanced
            settings.crf = settings.videoEncoder.recommendedCRF(for: recipe)
            settings.audioBitrateKbps = recipe == .highQuality ? 256 : (recipe == .balanced ? 192 : 128)
        case .audioMaster, .compressedAudio, .metadataSidecar, .image, .projectFile:
            break
        }
        return settings
    }

    private static func cameraCRF(for encoder: VideoEncoder, recipe: EncodingRecipe) -> Int {
        switch encoder {
        case .hevcX265:
            switch recipe {
            case .highQuality: return 18
            case .balanced, .custom: return 20
            case .spaceSaver: return 24
            }
        case .h264X264:
            switch recipe {
            case .highQuality: return 18
            case .balanced, .custom: return 20
            case .spaceSaver: return 23
            }
        case .av1SVT:
            switch recipe {
            case .highQuality: return 25
            case .balanced, .custom: return 28
            case .spaceSaver: return 33
            }
        case .hevcVideoToolbox:
            return encoder.recommendedCRF(for: recipe)
        }
    }
}
