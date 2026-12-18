import Foundation

struct SourceFolder: Identifiable, Codable, Hashable {
    let id: UUID
    var url: URL
    let outputName: String
    var outputParentURL: URL?

    init(id: UUID = UUID(), url: URL, outputName: String? = nil, outputParentURL: URL? = nil) {
        self.id = id
        self.url = url.standardizedFileURL
        self.outputName = outputName ?? url.lastPathComponent
        self.outputParentURL = outputParentURL?.standardizedFileURL
    }

    var displayName: String { url.lastPathComponent }
}

enum OutputStrategy: String, CaseIterable, Identifiable, Codable {
    case alongside = "各來源旁分別輸出"
    case centralized = "集中到指定資料夾"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .alongside: return "原專案旁"
        case .centralized: return "集中到指定位置"
        }
    }

    var detail: String {
        switch self {
        case .alongside:
            return "在原專案的母資料夾，新增資料夾儲存完整專案檔案（包含壓縮後內容與無法壓縮內容）"
        case .centralized:
            return "在指定的輸出位置，為每個原專案新增獨立資料夾，儲存完整專案檔案（包含壓縮後內容與無法壓縮內容）"
        }
    }
}

enum EncodingRecipe: String, CaseIterable, Identifiable, Codable {
    case highQuality = "智慧最無損（高畫質）"
    case balanced = "智慧中等壓縮（建議）"
    case spaceSaver = "智慧極致壓縮"
    case custom = "自訂"

    var title: String {
        switch self {
        case .highQuality: return "最高畫質"
        case .balanced: return "平衡（建議）"
        case .spaceSaver: return "最小檔案"
        case .custom: return "自訂"
        }
    }

    var id: String { rawValue }

    var encodingSpeed: EncodingSpeed {
        .balanced
    }
}

enum ResolutionPreset: String, CaseIterable, Identifiable, Codable {
    case source = "保持原始解析度"
    case dci4K = "DCI 4K（4096×2160）"
    case uhd4K = "UHD 4K（3840×2160）"
    case qhd = "QHD / 2.5K（2560×1440）"
    case fullHD = "Full HD（1920×1080）"
    case hd = "HD（1280×720）"
    case custom = "自訂長短邊"

    var id: String { rawValue }

    func dimensions(customLongEdge: Int, customShortEdge: Int) -> (long: Int, short: Int)? {
        switch self {
        case .source: return nil
        case .dci4K: return (4_096, 2_160)
        case .uhd4K: return (3_840, 2_160)
        case .qhd: return (2_560, 1_440)
        case .fullHD: return (1_920, 1_080)
        case .hd: return (1_280, 720)
        case .custom:
            let long = max(16, customLongEdge / 2 * 2)
            let short = max(16, min(customShortEdge, long) / 2 * 2)
            return (long, short)
        }
    }

    func fileToken(customLongEdge: Int, customShortEdge: Int) -> String {
        guard let dimensions = dimensions(customLongEdge: customLongEdge, customShortEdge: customShortEdge) else {
            return "native"
        }
        return "\(dimensions.long)x\(dimensions.short)max"
    }
}

enum VideoEncoder: String, CaseIterable, Identifiable, Codable {
    case hevcX265 = "H.265（x265・CPU 高畫質・預設）"
    case h264X264 = "H.264（x264・CPU）"
    case av1SVT = "AV1（SVT-AV1・CPU）"
    case hevcVideoToolbox = "H.265（Apple 硬體・快速備用）"

    var id: String { rawValue }

    var ffmpegName: String {
        switch self {
        case .hevcX265: return "libx265"
        case .hevcVideoToolbox: return "hevc_videotoolbox"
        case .h264X264: return "libx264"
        case .av1SVT: return "libsvtav1"
        }
    }

    var expectedCodec: String {
        switch self {
        case .hevcX265, .hevcVideoToolbox: return "hevc"
        case .h264X264: return "h264"
        case .av1SVT: return "av1"
        }
    }

    var fileToken: String {
        switch self {
        case .hevcX265: return "h265"
        case .hevcVideoToolbox: return "h265-vt"
        case .h264X264: return "h264"
        case .av1SVT: return "av1"
        }
    }

    var detail: String {
        switch self {
        case .hevcX265: return "純 CPU；壓縮效率較佳，但速度慢、CPU 負載高"
        case .hevcVideoToolbox: return "軟體內建 AVFoundation／VideoToolbox／Metal；強制硬體 HEVC，不安裝 FFmpeg 也能使用"
        case .h264X264: return "相容性最高，但同畫質容量通常大於 H.265"
        case .av1SVT: return "壓縮效率高、耗時較長，舊播放器與剪輯軟體相容性有限"
        }
    }

    var crfRange: ClosedRange<Int> { self == .av1SVT ? 0...63 : 0...51 }

    func recommendedCRF(for recipe: EncodingRecipe) -> Int {
        switch self {
        case .hevcX265:
            switch recipe {
            case .highQuality: return 18
            case .balanced, .custom: return 22
            case .spaceSaver: return 26
            }
        case .hevcVideoToolbox: return 24
        case .h264X264:
            switch recipe {
            case .highQuality: return 18
            case .balanced, .custom: return 21
            case .spaceSaver: return 24
            }
        case .av1SVT:
            switch recipe {
            case .highQuality: return 25
            case .balanced, .custom: return 30
            case .spaceSaver: return 35
            }
        }
    }

    var defaultCRF: Int { recommendedCRF(for: .balanced) }

    var crfScaleExplanation: String {
        switch self {
        case .hevcX265: return "x265 CRF 0–51；完成片／一般影片三檔為 18／22／26，相機 Log 會自適應為 18／20／24。"
        case .h264X264: return "x264 CRF 0–51；目前預設為 18／21／24。"
        case .av1SVT: return "SVT-AV1 CRF 0–63；目前預設為 25／30／35。"
        case .hevcVideoToolbox: return "VideoToolbox 使用 0–100 品質值，不是 CRF。"
        }
    }

    var balancedEstimateMbps: Double {
        switch self {
        case .h264X264: return 6.5
        case .hevcX265: return 4.5
        case .av1SVT: return 4.0
        case .hevcVideoToolbox: return 5.3
        }
    }

    var estimatedCRFStepForRateDoubling: Double {
        self == .av1SVT ? 10 : 6
    }

    var usesHardwareQuality: Bool { self == .hevcVideoToolbox }
}

enum RateControlMode: String, CaseIterable, Identifiable, Codable {
    case constantQuality = "固定品質（CRF / Quality）"
    case averageBitrate = "目標平均位元率"

    var id: String { rawValue }
}

enum EncodingSpeed: String, CaseIterable, Identifiable, Codable {
    case fastest = "極快"
    case fast = "快速"
    case balanced = "平衡"
    case quality = "高品質"
    case maximumQuality = "最高品質／最慢"

    var id: String { rawValue }

    func ffmpegPreset(for encoder: VideoEncoder) -> String? {
        if encoder == .hevcVideoToolbox { return nil }
        if encoder == .av1SVT {
            switch self {
            case .fastest: return "9"
            case .fast: return "8"
            case .balanced: return "6"
            case .quality: return "4"
            case .maximumQuality: return "2"
            }
        }
        switch self {
        case .fastest: return "veryfast"
        case .fast: return "fast"
        case .balanced: return "medium"
        case .quality: return "slow"
        case .maximumQuality: return "slower"
        }
    }
}

enum PixelFormatOption: String, CaseIterable, Identifiable, Codable {
    case automatic = "自動保留來源位深"
    case yuv420p8 = "8-bit 4:2:0"
    case yuv420p10 = "10-bit 4:2:0"
    case yuv422p10 = "10-bit 4:2:2"

    var id: String { rawValue }

    func ffmpegName(for encoder: VideoEncoder, input: VideoMetadata) -> String {
        let wantsTenBit: Bool
        let wants422: Bool
        switch self {
        case .automatic:
            let format = input.pixelFormat?.lowercased() ?? ""
            wantsTenBit = format.contains("10") || format.contains("12")
            wants422 = format.contains("422")
        case .yuv420p8:
            wantsTenBit = false
            wants422 = false
        case .yuv420p10:
            wantsTenBit = true
            wants422 = false
        case .yuv422p10:
            wantsTenBit = true
            wants422 = true
        }

        if encoder == .hevcVideoToolbox {
            if wants422 { return "p210le" }
            return wantsTenBit ? "p010le" : "yuv420p"
        }
        if wants422 { return "yuv422p10le" }
        return wantsTenBit ? "yuv420p10le" : "yuv420p"
    }
}

enum OutputContainer: String, CaseIterable, Identifiable, Codable {
    case mp4 = "MP4（通用交付）"
    case mov = "MOV（影視工作流程）"
    case mkv = "MKV（多音軌／字幕歸檔）"

    var id: String { rawValue }

    var fileExtension: String {
        switch self {
        case .mp4: return "mp4"
        case .mov: return "mov"
        case .mkv: return "mkv"
        }
    }
}

enum AudioCodecOption: String, CaseIterable, Identifiable, Codable {
    case aac = "AAC-LC"
    case opus = "Opus"
    case copy = "複製原始音訊（不重編碼）"

    var id: String { rawValue }
}

enum FrameRateOption: String, CaseIterable, Identifiable, Codable {
    case source = "保持來源幀率／VFR"
    case fps23976 = "23.976 fps"
    case fps24 = "24 fps"
    case fps25 = "25 fps"
    case fps2997 = "29.97 fps"
    case fps30 = "30 fps"
    case fps50 = "50 fps"
    case fps5994 = "59.94 fps"
    case fps60 = "60 fps"

    var id: String { rawValue }

    var ffmpegValue: String? {
        switch self {
        case .source: return nil
        case .fps23976: return "24000/1001"
        case .fps24: return "24"
        case .fps25: return "25"
        case .fps2997: return "30000/1001"
        case .fps30: return "30"
        case .fps50: return "50"
        case .fps5994: return "60000/1001"
        case .fps60: return "60"
        }
    }
}

enum DeinterlaceMode: String, CaseIterable, Identifiable, Codable {
    case off = "不去交錯"
    case bwdif = "BWDIF 高品質去交錯"

    var id: String { rawValue }
}

enum ResourceUsageMode: String, CaseIterable, Identifiable, Codable {
    case responsive = "低干擾／3 張佇列"
    case balanced = "全速平衡／4 張佇列（建議）"
    case maximum = "全速／8 張較深佇列"

    var id: String { rawValue }

    var detail: String {
        switch self {
        case .responsive:
            return "低優先 Metal，並將同時存在的輸出影格限為 3 張。"
        case .balanced:
            return "正常 GPU 優先度、不固定限速；以 4 張影格的有界佇列防止記憶體膨脹。"
        case .maximum:
            return "關閉省電與影格重排、啟用編碼速度優先、8 張佇列；自動並行依硬體建議值。"
        }
    }

    var usesLowPriorityGPU: Bool { self == .responsive }

    var maximumInFlightFrames: Int {
        switch self {
        case .responsive: return 3
        case .balanced: return 4
        case .maximum: return 8
        }
    }
}

enum ParallelJobOption: Int, CaseIterable, Identifiable, Codable {
    case automatic = 0
    case one = 1
    case two = 2
    case three = 3
    case four = 4

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .automatic: return "自動（依 VideoToolbox 建議）"
        case .one: return "1 支影片"
        case .two: return "2 支影片"
        case .three: return "3 支影片"
        case .four: return "4 支影片"
        }
    }

    func resolvedCount(
        recommendedLimit: Int,
        resourceUsageMode _: ResourceUsageMode
    ) -> Int {
        if self == .automatic {
            return min(4, max(1, recommendedLimit))
        }
        return rawValue
    }
}

struct VideoFrameEffects: Codable, Equatable {
    var enabled = false
    var exposure = 0.0
    var contrast = 1.0
    var saturation = 1.0
    var blur = 0.0
    var sharpen = 0.0

    var hasColorAdjustment: Bool { exposure != 0 || contrast != 1 || saturation != 1 }
    var isActive: Bool { enabled && (hasColorAdjustment || blur != 0 || sharpen != 0) }
    var valuesAreValid: Bool {
        exposure.isFinite && (-5...5).contains(exposure) &&
        contrast.isFinite && (0...3).contains(contrast) &&
        saturation.isFinite && (0...3).contains(saturation) &&
        blur.isFinite && (0...10).contains(blur) &&
        sharpen.isFinite && (0...3).contains(sharpen)
    }
    func cpuFilters(for input: VideoMetadata) -> [String] {
        func value(_ number: Double) -> String {
            String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), number)
        }
        var filters: [String] = []
        if hasColorAdjustment {
            // geq preserves 8/10-bit samples; YUV-domain adjustment is visibly approximate.
            let depth = input.pixelFormat?.lowercased().contains("10") == true ? 10 : 8
            let scale = 1 << (depth - 8)
            let peak = (1 << depth) - 1
            let black = (input.colorRange == "pc" ? 0 : 16) * scale
            let midpoint = (input.colorRange == "pc" ? 127.5 : 125.5) * Double(scale)
            let neutral = 128 * scale
            let gain = pow(2, exposure)
            let luma = "clip(((lum(X,Y)-\(black))*\(value(gain))+\(black)-\(value(midpoint)))*\(value(contrast))+\(value(midpoint)),0,\(peak))"
            let chroma = { (plane: String) in "clip((\(plane)(X,Y)-\(neutral))*\(value(self.saturation))+\(neutral),0,\(peak))" }
            filters.append("geq=lum='\(luma)':cb='\(chroma("cb"))':cr='\(chroma("cr"))'")
        }
        if blur > 0 { filters.append("gblur=sigma=\(value(blur))") }
        if sharpen > 0 { filters.append("unsharp=luma_amount=\(value(sharpen)):chroma_amount=0") }
        return filters
    }
}

struct CompressionSettings: Codable, Equatable {
    var archiveProfiles: [String: [String: ArchiveFormatRule]]? = nil
    var resolution: ResolutionPreset = .fullHD
    var customLongEdge = 1_920
    var customShortEdge = 1_080
    var videoEncoder: VideoEncoder = .hevcX265
    var qualityRecipe: EncodingRecipe = .balanced
    var enableHardwareDecodeAndFilters = false
    var frameEffects: VideoFrameEffects? = nil
    var rateControl: RateControlMode = .constantQuality
    var crf = VideoEncoder.hevcX265.recommendedCRF(for: .balanced)
    var hardwareQuality = 65
    var targetVideoBitrateMbps = 6.0
    var maxVideoBitrateMbps = 9.0
    var speed: EncodingSpeed = .balanced
    var preserveCameraGrain = false
    var pixelFormat: PixelFormatOption = .automatic
    var container: OutputContainer = .mp4
    var audioCodec: AudioCodecOption = .aac
    var audioBitrateKbps = 192
    var frameRate: FrameRateOption = .source
    var deinterlace: DeinterlaceMode = .off
    var resourceUsageMode: ResourceUsageMode = .balanced
    var parallelJobs: ParallelJobOption = .automatic
    var optimizeForNetworkUse = false
    var stageNetworkOutputLocally = false
    var preserveMetadata = true
    var preserveChapters = true
    var copySubtitlesWhenSupported = true
    var deleteOriginalAfterVerification = false

    var targetDimensions: (long: Int, short: Int)? {
        resolution.dimensions(customLongEdge: customLongEdge, customShortEdge: customShortEdge)
    }

    var compatibilityWarnings: [String] {
        var warnings = validationErrors
        if copySubtitlesWhenSupported && container != .mkv {
            warnings.append("MP4／MOV 不會複製字幕；選擇 MKV 才會原樣保留字幕軌。")
        }
        if audioCodec == .copy && container != .mkv {
            warnings.append("原音複製可能因來源音訊編碼不受 MP4／MOV 支援而失敗；MKV 最穩妥。")
        }
        if pixelFormat == .yuv422p10 && container == .mp4 {
            warnings.append("10-bit 4:2:2 的 MP4 播放相容性較低；專業歸檔建議使用 MOV 或 MKV。")
        }
        if videoEncoder == .hevcVideoToolbox {
            if preserveChapters {
                warnings.append("內建 MP4／MOV 管線目前不複製章節；影像、音訊與檔案 Metadata 仍會驗證。")
            }
            if pixelFormat == .automatic {
                warnings.append("自動模式會讓一般素材輸出 Main 8、10-bit／HDR 素材輸出 Main10，並保留色彩標記。")
            } else if pixelFormat == .yuv420p8 {
                warnings.append("強制 8-bit 會降低 10-bit／HDR 素材的位深；這類素材建議使用自動或 10-bit 4:2:0。")
            }
        }
        if resourceUsageMode == .maximum && videoEncoder == .hevcVideoToolbox {
            warnings.append("全速模式會關閉省電與影格重排，並要求 VideoToolbox 優先速度；轉檔會更快，但壓縮效率可能略降。")
        }
        if optimizeForNetworkUse {
            warnings.append("網路播放最佳化會調整 MP4／MOV 索引位置；FFmpeg 流程需要額外掃描整個輸出檔，歸檔到 NAS 時會延長收尾時間。")
        }
        if stageNetworkOutputLocally {
            warnings.append("NAS 本機暫存會先把壓縮結果寫到 Mac，再複製回網路磁碟；請確認本機有足夠可用空間。")
        }
        return warnings
    }

    var validationErrors: [String] {
        var errors: [String] = []
        if resolution == .custom && (!(16...16384).contains(customLongEdge) ||
            !(16...16384).contains(customShortEdge) || customLongEdge < customShortEdge ||
            customLongEdge % 2 != 0 || customShortEdge % 2 != 0) {
            errors.append("自訂解析度需要偶數，且長邊不可小於短邊。")
        }
        if rateControl == .averageBitrate && (!(0.1...500).contains(targetVideoBitrateMbps) ||
            !(targetVideoBitrateMbps...500).contains(maxVideoBitrateMbps)) {
            errors.append("峰值位元率需大於或等於平均位元率。")
        }
        if rateControl == .constantQuality && !videoEncoder.usesHardwareQuality && !videoEncoder.crfRange.contains(crf) {
            errors.append("CRF 超出此編碼器支援範圍。")
        }
        if let effects = frameEffects, effects.enabled {
            if !effects.valuesAreValid { errors.append("畫面調整數值超出支援範圍。") }
            if effects.isActive && videoEncoder != .hevcX265 {
                errors.append("畫面調整目前需要 x265 軟體編碼。")
            }
        }
        if audioCodec == .opus && container != .mkv {
            errors.append("Opus 音訊請搭配 MKV 容器。")
        }
        if videoEncoder == .av1SVT && container == .mov {
            errors.append("AV1 不建議使用 MOV；請改選 MP4 或 MKV。")
        }
        if pixelFormat == .yuv422p10 && videoEncoder == .av1SVT {
            errors.append("目前的 SVT-AV1 流程不支援 10-bit 4:2:2；請改用 10-bit 4:2:0。")
        }
        if videoEncoder == .hevcVideoToolbox {
            if container == .mkv {
                errors.append("內建 Apple 硬體管線支援 MP4／MOV；MKV 請改用選用的 FFmpeg 編碼器。")
            }
            if audioCodec == .opus {
                errors.append("內建 Apple 硬體管線支援 AAC 或原音複製，不支援 Opus。")
            }
            if pixelFormat == .yuv422p10 {
                errors.append("內建 HEVC 硬體管線目前輸出 4:2:0；10-bit 請選 10-bit 4:2:0。")
            }
            if frameRate != .source {
                errors.append("內建硬體管線目前保持來源幀率；指定 CFR 請使用選用的 FFmpeg 編碼器。")
            }
            if deinterlace != .off {
                errors.append("內建硬體管線目前不處理交錯掃描；去交錯請使用選用的 FFmpeg 編碼器。")
            }
        }
        return errors
    }

    var specificationSummary: String {
        let resolutionText: String
        if let dimensions = targetDimensions {
            resolutionText = "長邊 ≤ \(dimensions.long)、短邊 ≤ \(dimensions.short)（不放大）"
        } else {
            resolutionText = "保持來源解析度"
        }

        let rateText: String
        if rateControl == .averageBitrate {
            rateText = String(format: "平均 %.1f Mbps／峰值 %.1f Mbps", targetVideoBitrateMbps, maxVideoBitrateMbps)
        } else if videoEncoder.usesHardwareQuality {
            rateText = "VideoToolbox Quality \(hardwareQuality) / 100"
        } else {
            rateText = "CRF \(crf)"
        }

        let preset = videoEncoder == .hevcVideoToolbox
            ? "VideoToolbox \(speed.rawValue)"
            : speed.ffmpegPreset(for: videoEncoder).map { "preset \($0)" } ?? "編碼器自動"
        let audio: String
        switch audioCodec {
        case .aac: audio = "AAC-LC \(audioBitrateKbps) kbps／軌"
        case .opus: audio = "Opus \(audioBitrateKbps) kbps／軌"
        case .copy: audio = "音訊原樣複製"
        }
        let subtitles = container == .mkv && copySubtitlesWhenSupported ? "字幕原樣複製" : "不輸出字幕"

        return [
            resolutionText,
            videoEncoder.rawValue,
            hardwarePipelineSummary,
            "資源模式：\(resourceUsageMode.rawValue)",
            "同時轉檔：\(parallelJobs.label)",
            rateText,
            preset,
            preserveCameraGrain && videoEncoder == .hevcX265 ? "x265 grain tune" : nil,
            pixelFormat.rawValue,
            frameRate.rawValue,
            audio,
            "\(container.rawValue)／\(subtitles)",
            optimizeForNetworkUse ? "網路播放最佳化" : "快速歸檔收尾",
            stageNetworkOutputLocally ? "NAS 輸出先寫本機暫存" : "直接寫入目的地"
        ].compactMap { $0 }.joined(separator: "  •  ")
    }

    var hardwarePipelineSummary: String {
        guard videoEncoder == .hevcVideoToolbox else {
            return "FFmpeg \(videoEncoder.ffmpegName) 純 CPU 軟體編碼"
        }
        return "VideoToolbox 硬解 + YUV 內建縮放／位深轉換 + readiness 背壓 + Metal 旋轉回退 + 強制硬體 HEVC Main／Main10"
    }

    var rateControlFileToken: String {
        if rateControl == .averageBitrate {
            return String(format: "%.1fmbps", targetVideoBitrateMbps).replacingOccurrences(of: ".", with: "p")
        }
        return videoEncoder.usesHardwareQuality ? "q\(hardwareQuality)" : "crf\(crf)"
    }

    mutating func activateRecipe(_ recipe: EncodingRecipe) {
        guard qualityRecipe != recipe else { return }
        videoEncoder = .hevcX265
        apply(recipe)
        frameEffects = nil
    }

    mutating func apply(_ recipe: EncodingRecipe) {
        qualityRecipe = recipe
        if videoEncoder == .hevcVideoToolbox {
            videoEncoder = .hevcX265
        }
        enableHardwareDecodeAndFilters = false
        rateControl = .constantQuality
        pixelFormat = .automatic
        container = .mp4
        audioCodec = .aac
        frameRate = .source
        deinterlace = .off
        optimizeForNetworkUse = false
        preserveCameraGrain = false
        crf = videoEncoder.recommendedCRF(for: recipe)
        speed = recipe.encodingSpeed
        switch recipe {
        case .highQuality:
            audioBitrateKbps = 256
        case .balanced, .custom:
            audioBitrateKbps = 192
        case .spaceSaver:
            audioBitrateKbps = 128
        }
    }
}

struct VideoMetadata: Codable, Equatable {
    var duration: Double?
    var width: Int?
    var height: Int?
    var codec: String?
    var pixelFormat: String?
    var colorTransfer: String?
    var colorPrimaries: String?
    var colorMatrix: String?
    var colorRange: String?
    var frameRate: Double?
    var fieldOrder: String?
    var rotationDegrees: Int?
    var formatName: String?
    var formatBrand: String?
    var overallBitrate: Int64?
    var videoBitrate: Int64?
    var dataStreamCount: Int = 0
    var audioStreamCount: Int = 0
    var audioCodec: String?
    var audioSampleRate: Int?
    var audioChannels: Int?
    var audioSampleFormat: String?
    var audioBitsPerRawSample: Int?
    var subtitleStreamCount: Int = 0

    static let unknown = VideoMetadata()

    var isInterlaced: Bool {
        ["tt", "bb", "tb", "bt"].contains(fieldOrder?.lowercased() ?? "")
    }

    var isHDR: Bool {
        guard let transfer = colorTransfer?.lowercased() else { return false }
        return transfer == "smpte2084" || transfer == "arib-std-b67"
    }

    var isHigherThanEightBit: Bool {
        if isHDR { return true }
        guard let format = pixelFormat?.lowercased() else { return false }
        return format.contains("10-bit") || format.contains("12-bit") ||
            format.contains("p010") || format.contains("p210") ||
            format.contains("yuv420p10") || format.contains("yuv422p10") || format.contains("yuv444p10")
    }

    var supportsFullVideoToolboxPipeline: Bool {
        guard let codec = codec?.lowercased(),
              let width, let height,
              width > 0, height > 0 else { return false }
        let isHardwareDecodable = codec == "h264" || codec == "hevc"
        let format = pixelFormat?.lowercased() ?? ""
        let is420 = format.isEmpty || format.contains("420") || format == "nv12" || format == "p010le"
        return isHardwareDecodable && is420
    }

    var displayDimensions: (width: Int, height: Int)? {
        guard let width, let height else { return nil }
        let normalizedRotation = abs(rotationDegrees ?? 0) % 180
        return normalizedRotation == 90 ? (height, width) : (width, height)
    }
}

enum JobState: String, Codable {
    case ready
    case compressing
    case paused
    case completed
    case skipped
    case failed
    case cancelled

    var canRequeue: Bool { self == .failed || self == .skipped || self == .cancelled }

    var label: String {
        switch self {
        case .ready: return "等待中"
        case .compressing: return "壓縮中"
        case .paused: return "已暫停"
        case .completed: return "已完成"
        case .skipped: return "已略過"
        case .failed: return "失敗"
        case .cancelled: return "已取消"
        }
    }
}

struct VideoJob: Identifiable, Codable {
    let id: UUID
    let sourceFolderID: UUID
    var sourceRootURL: URL
    let sourceDisplayName: String
    var sourceURL: URL
    let relativePath: String
    let originalBytes: Int64
    var metadata: VideoMetadata
    var mediaRole: MediaRole
    var classificationReason: String
    var isSelected: Bool
    var state: JobState
    var progress: Double
    var outputURL: URL?
    var outputBytes: Int64?
    var message: String?

    init(
        id: UUID = UUID(),
        sourceFolder: SourceFolder,
        sourceURL: URL,
        relativePath: String,
        originalBytes: Int64,
        metadata: VideoMetadata = .unknown,
        mediaRole: MediaRole? = nil,
        classificationReason: String? = nil
    ) {
        self.id = id
        self.sourceFolderID = sourceFolder.id
        self.sourceRootURL = sourceFolder.url
        self.sourceDisplayName = sourceFolder.displayName
        self.sourceURL = sourceURL
        self.relativePath = relativePath
        self.originalBytes = originalBytes
        self.metadata = metadata
        let classification = SmartMediaClassifier.classify(
            url: sourceURL,
            relativePath: relativePath,
            metadata: metadata
        )
        self.mediaRole = mediaRole ?? classification.role
        self.classificationReason = classificationReason ?? classification.reason
        self.isSelected = true
        self.state = .ready
        self.progress = 0
        if metadata.isHDR {
            self.message = "\(self.mediaRole.rawValue)：\(self.classificationReason) • HDR / HLG 將保留 10-bit Main10 與色彩標記"
        } else if metadata.isHigherThanEightBit {
            self.message = "\(self.mediaRole.rawValue)：\(self.classificationReason) • 自動保留 10-bit Main10 輸出"
        } else {
            self.message = "\(self.mediaRole.rawValue)：\(self.classificationReason)"
        }
    }

    var displayName: String { sourceURL.lastPathComponent }

    var dimensionsText: String {
        guard let width = metadata.width, let height = metadata.height else {
            if let sampleRate = metadata.audioSampleRate {
                return sampleRate % 1_000 == 0 ? "\(sampleRate / 1_000) kHz" : "\(sampleRate) Hz"
            }
            return "—"
        }
        return "\(width)×\(height)"
    }

    var durationText: String {
        guard let duration = metadata.duration, duration.isFinite else { return "—" }
        return DurationFormatter.string(from: duration)
    }
}

struct TranscodeHistoryEntry: Identifiable, Codable, Equatable {
    let id: UUID
    let sourceFolderID: UUID?
    let displayName: String
    let sourceDisplayName: String
    let sourceURL: URL
    var outputURL: URL?
    let originalBytes: Int64
    let outputBytes: Int64?
    let mediaRole: MediaRole
    let state: JobState
    let message: String?
    let recordedAt: Date

    init(job: VideoJob, recordedAt: Date = Date()) {
        id = job.id
        sourceFolderID = job.sourceFolderID
        displayName = job.displayName
        sourceDisplayName = job.sourceDisplayName
        sourceURL = job.sourceURL
        outputURL = job.outputURL
        originalBytes = job.originalBytes
        outputBytes = job.outputBytes
        mediaRole = job.mediaRole
        state = job.state
        message = job.message
        self.recordedAt = recordedAt
    }

    var roleName: String { mediaRole.rawValue }
    var stateLabel: String { state.label }
    var sortableOutputBytes: Int64 { outputBytes ?? -1 }

    func matches(_ job: VideoJob) -> Bool {
        displayName == job.displayName
            && sourceDisplayName == job.sourceDisplayName
            && sourceURL == job.sourceURL
            && outputURL == job.outputURL
            && originalBytes == job.originalBytes
            && outputBytes == job.outputBytes
            && mediaRole == job.mediaRole
            && state == job.state
            && message == job.message
    }
}

struct CompressionReportItem: Codable {
    let sourcePath: String
    let outputPath: String?
    let originalBytes: Int64
    let outputBytes: Int64?
    let state: String
    let message: String?
    let mediaRole: String
    let classificationReason: String
    let specification: String
    let recordedAt: Date
}

enum ArchiveEstimator {
    static func estimatedOutputBytes(for job: VideoJob, settings: CompressionSettings) -> Int64 {
        guard let duration = job.metadata.duration, duration > 0 else {
            let codecRatio: Double
            switch settings.videoEncoder {
            case .h264X264: codecRatio = 0.34
            case .hevcVideoToolbox: codecRatio = 0.29
            case .hevcX265: codecRatio = 0.25
            case .av1SVT: codecRatio = 0.22
            }
            return Int64(Double(job.originalBytes) * codecRatio)
        }

        let videoMbps: Double
        if settings.rateControl == .averageBitrate {
            videoMbps = max(0.1, settings.targetVideoBitrateMbps)
        } else {
            let resolutionScale: Double
            let inputPixels = Double((job.metadata.width ?? 1_920) * (job.metadata.height ?? 1_080))
            if let dimensions = settings.targetDimensions {
                let targetPixels = Double(dimensions.long * dimensions.short)
                resolutionScale = max(0.25, min(inputPixels, targetPixels) / Double(1_920 * 1_080))
            } else {
                resolutionScale = max(0.25, inputPixels / Double(1_920 * 1_080))
            }

            if settings.videoEncoder.usesHardwareQuality {
                videoMbps = settings.videoEncoder.balancedEstimateMbps
                    * pow(2, Double(settings.hardwareQuality - 65) / 20)
                    * resolutionScale
            } else {
                // CRF scales are encoder-specific. Anchor every codec at its own balanced
                // recommendation instead of treating equal CRF numbers as equal quality.
                let crfDistance = Double(settings.videoEncoder.defaultCRF - settings.crf)
                videoMbps = settings.videoEncoder.balancedEstimateMbps
                    * pow(2, crfDistance / settings.videoEncoder.estimatedCRFStepForRateDoubling)
                    * resolutionScale
            }
        }

        let audioMbps: Double
        switch settings.audioCodec {
        case .aac, .opus: audioMbps = Double(settings.audioBitrateKbps) / 1_000
        case .copy: audioMbps = 0.256
        }
        return max(0, Int64(duration * (videoMbps + audioMbps) * 1_000_000 / 8))
    }
}

enum VideoFileSupport {
    static let extensions: Set<String> = [
        "mov", "mp4", "m4v", "mkv", "avi", "mts", "m2ts", "mpg", "mpeg",
        "wmv", "webm", "flv", "3gp", "crm", "braw", "r3d", "mxf"
    ]

    static func isSupported(_ url: URL) -> Bool {
        extensions.contains(url.pathExtension.lowercased())
    }
}

enum MediaFileSupport {
    static let audioExtensions: Set<String> = [
        "wav", "wave", "aif", "aiff", "caf", "w64",
        "mp3", "m4a", "aac", "opus", "flac", "wv"
    ]

    static func isSupported(_ url: URL) -> Bool {
        VideoFileSupport.isSupported(url) ||
            audioExtensions.contains(url.pathExtension.lowercased()) ||
            SidecarFileSupport.isSupported(url)
    }
}

enum SidecarFileSupport {
    static let extensions: Set<String> = ["xml", "xmp", "bim", "cube"]

    static func isSupported(_ url: URL) -> Bool {
        extensions.contains(url.pathExtension.lowercased())
    }
}

enum ProjectOutputState: String, CaseIterable {
    case compressing = "壓縮中"
    case paused = "壓縮暫停"
    case failed = "壓縮失敗"
    case completed = "壓縮完成"
}

enum OutputPathBuilder {
    static func destinationRoot(
        for source: SourceFolder,
        strategy: OutputStrategy,
        centralizedRoot: URL?,
        state: ProjectOutputState = .completed
    ) -> URL? {
        let folderName = source.outputName + "_" + state.rawValue
        switch strategy {
        case .alongside:
            return (source.outputParentURL ?? source.url.deletingLastPathComponent())
                .appendingPathComponent(folderName, isDirectory: true)
        case .centralized:
            return centralizedRoot?.appendingPathComponent(folderName, isDirectory: true)
        }
    }

    static func stateRoots(
        for source: SourceFolder,
        strategy: OutputStrategy,
        centralizedRoot: URL?
    ) -> [ProjectOutputState: URL] {
        Dictionary(uniqueKeysWithValues: ProjectOutputState.allCases.compactMap { state in
            destinationRoot(
                for: source,
                strategy: strategy,
                centralizedRoot: centralizedRoot,
                state: state
            ).map { (state, $0) }
        })
    }

    static func finalURL(for job: VideoJob, root: URL, settings: CompressionSettings) -> URL {
        let relativePath = job.relativePath as NSString
        let relativeDirectory = relativePath.deletingLastPathComponent
        let stem = (relativePath.lastPathComponent as NSString).deletingPathExtension
        let sourceExtension = (relativePath.pathExtension as String).lowercased()
        var directory = root
        if relativeDirectory != "." && relativeDirectory != "/" && !relativeDirectory.isEmpty {
            directory.appendPathComponent(relativeDirectory, isDirectory: true)
        }
        let resolution = settings.resolution.fileToken(
            customLongEdge: settings.customLongEdge,
            customShortEdge: settings.customShortEdge
        )
        return directory
            .appendingPathComponent(
                "\(stem)_\(sourceExtension)_\(resolution)_\(settings.videoEncoder.fileToken)_\(settings.rateControlFileToken)"
            )
            .appendingPathExtension(settings.container.fileExtension)
    }

    static func finalURL(for job: VideoJob, root: URL, plan: SmartJobPlan) -> URL {
        switch plan.actionKind {
        case .videoTranscode:
            return finalURL(for: job, root: root, settings: plan.videoSettings ?? CompressionSettings())
        case .audioTranscode:
            let relativePath = job.relativePath as NSString
            let relativeDirectory = relativePath.deletingLastPathComponent
            let stem = (relativePath.lastPathComponent as NSString).deletingPathExtension
            let sourceExtension = (relativePath.pathExtension as String).lowercased()
            var directory = root
            if relativeDirectory != "." && relativeDirectory != "/" && !relativeDirectory.isEmpty {
                directory.appendPathComponent(relativeDirectory, isDirectory: true)
            }
            let audio = plan.audioSettings ?? StandaloneAudioSettings(codec: .opus, bitrateKbps: 96)
            return directory
                .appendingPathComponent("\(stem)_\(sourceExtension)_\(audio.fileToken)")
                .appendingPathExtension(audio.codec.fileExtension)
        case .imageCompress where plan.rawRecipe != nil:
            let recipe = plan.rawRecipe!
            let original = root.appendingPathComponent(job.relativePath)
            let ext = original.pathExtension.lowercased()
            let token = "lossy-dng-d" + RawImageSupport.distance(recipe, override: plan.rawDistance)
            return original.deletingPathExtension().appendingPathExtension(ext + "-" + token)
                .appendingPathExtension(RawImageSupport.outputExtension(recipe))
        case .copy, .imageCompress:
            return root.appendingPathComponent(job.relativePath)
        }
    }

    static func partialURL(for finalURL: URL) -> URL {
        finalURL.deletingPathExtension()
            .appendingPathExtension("videocompressor-partial")
            .appendingPathExtension(finalURL.pathExtension)
    }
}

enum ByteFormatter {
    private static let formatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useMB, .useGB, .useTB]
        formatter.countStyle = .file
        formatter.includesUnit = true
        return formatter
    }()

    static func string(_ bytes: Int64) -> String {
        formatter.string(fromByteCount: bytes)
    }
}

enum DurationFormatter {
    static func string(from seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let hours = total / 3_600
        let minutes = (total % 3_600) / 60
        let remainingSeconds = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, remainingSeconds)
        }
        return String(format: "%d:%02d", minutes, remainingSeconds)
    }
}
