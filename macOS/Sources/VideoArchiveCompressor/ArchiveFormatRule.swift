import Foundation

enum ArchiveFormatKind: String, CaseIterable, Identifiable {
    case video = "影片"
    case audio = "音訊"
    case photo = "照片"
    case raw = "RAW"
    case copy = "附件與側錄"

    var id: Self { self }

    var extensions: [String] {
        switch self {
        case .video: return VideoFileSupport.extensions.sorted()
        case .audio: return MediaFileSupport.audioExtensions.sorted()
        case .photo: return ImageFileSupport.extensions.subtracting(RawImageSupport.extensions).sorted()
        case .raw: return RawImageSupport.extensions.sorted()
        case .copy: return SidecarFileSupport.extensions.sorted() + [""]
        }
    }

    static func title(for ext: String) -> String { ext.isEmpty ? "其他附件" : ext.uppercased() }
}

enum ArchiveFormatAction: String, CaseIterable, Identifiable, Codable {
    case copy = "保留原檔"
    case encode = "使用下列轉存設定"

    var id: Self { self }
}

struct ArchiveFormatRule: Codable, Equatable {
    var action: ArchiveFormatAction? = nil
    var standaloneCodec: StandaloneAudioCodec? = nil
    var standaloneBitrate: Int? = nil
    var imageQuality: Int? = nil
    var rawDistance: Double? = nil
    var rawEffort: Int? = nil
    var videoEncoder: VideoEncoder? = nil
    var container: OutputContainer? = nil
    var resolution: ResolutionPreset? = nil
    var customLongEdge: Int? = nil
    var customShortEdge: Int? = nil
    var rateControl: RateControlMode? = nil
    var crf: Int? = nil
    var hardwareQuality: Int? = nil
    var targetVideoBitrateMbps: Double? = nil
    var maxVideoBitrateMbps: Double? = nil
    var speed: EncodingSpeed? = nil
    var pixelFormat: PixelFormatOption? = nil
    var frameRate: FrameRateOption? = nil
    var deinterlace: DeinterlaceMode? = nil
    var audioCodec: AudioCodecOption? = nil
    var audioBitrateKbps: Int? = nil
    var preserveMetadata: Bool? = nil
    var preserveChapters: Bool? = nil
    var copySubtitlesWhenSupported: Bool? = nil
    var optimizeForNetworkUse: Bool? = nil
    var preserveCameraGrain: Bool? = nil
    var frameEffects: VideoFrameEffects? = nil

    func applyVideo(to settings: inout CompressionSettings) {
        if let videoEncoder { settings.videoEncoder = videoEncoder }
        if let container { settings.container = container }
        if let resolution { settings.resolution = resolution }
        if let customLongEdge { settings.customLongEdge = customLongEdge }
        if let customShortEdge { settings.customShortEdge = customShortEdge }
        if let rateControl { settings.rateControl = rateControl }
        if let crf { settings.crf = crf }
        if let hardwareQuality { settings.hardwareQuality = hardwareQuality }
        if let targetVideoBitrateMbps { settings.targetVideoBitrateMbps = targetVideoBitrateMbps }
        if let maxVideoBitrateMbps { settings.maxVideoBitrateMbps = maxVideoBitrateMbps }
        if let speed { settings.speed = speed }
        if let pixelFormat { settings.pixelFormat = pixelFormat }
        if let frameRate { settings.frameRate = frameRate }
        if let deinterlace { settings.deinterlace = deinterlace }
        if let audioCodec { settings.audioCodec = audioCodec }
        if let audioBitrateKbps { settings.audioBitrateKbps = audioBitrateKbps }
        if let preserveMetadata { settings.preserveMetadata = preserveMetadata }
        if let preserveChapters { settings.preserveChapters = preserveChapters }
        if let copySubtitlesWhenSupported { settings.copySubtitlesWhenSupported = copySubtitlesWhenSupported }
        if let optimizeForNetworkUse { settings.optimizeForNetworkUse = optimizeForNetworkUse }
        if let preserveCameraGrain { settings.preserveCameraGrain = preserveCameraGrain }
        if let frameEffects { settings.frameEffects = frameEffects }
    }
}

extension CompressionSettings {
    mutating func migrateLegacyFormatSettings() {
        guard archiveProfiles == nil else { return }
        var rules: [String: ArchiveFormatRule] = [:]
        var video = ArchiveFormatRule()
        if videoEncoder != .hevcX265 { video.videoEncoder = videoEncoder }
        if frameEffects != nil { video.frameEffects = frameEffects }
        if frameRate != .source { video.frameRate = frameRate }
        if deinterlace != .off { video.deinterlace = deinterlace }
        if hardwareQuality != 65 { video.hardwareQuality = hardwareQuality }
        if !preserveMetadata { video.preserveMetadata = false }
        if !preserveChapters { video.preserveChapters = false }
        if !copySubtitlesWhenSupported { video.copySubtitlesWhenSupported = false }
        if video != ArchiveFormatRule() {
            for ext in VideoFileSupport.extensions { rules[ext] = video }
        }
        if !preserveMetadata {
            for ext in MediaFileSupport.audioExtensions { rules[ext] = ArchiveFormatRule(preserveMetadata: false) }
        }

        let recipe = qualityRecipe
        apply(recipe)
        videoEncoder = .hevcX265
        frameEffects = nil
        hardwareQuality = 65
        preserveMetadata = true
        preserveChapters = true
        copySubtitlesWhenSupported = true
        archiveProfiles = rules.isEmpty ? [:] : [recipe.rawValue: rules]
    }


    func formatRule(for ext: String) -> ArchiveFormatRule? {
        archiveProfiles?[qualityRecipe.rawValue]?[ext]
    }
}
