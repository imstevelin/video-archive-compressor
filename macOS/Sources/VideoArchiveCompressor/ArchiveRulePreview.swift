import Foundation

extension EncodingRecipe {
    var settingsIcon: String {
        switch self {
        case .highQuality: return "sparkle"
        case .balanced: return "slider.horizontal.3"
        case .spaceSaver: return "arrow.down.right.and.arrow.up.left"
        case .custom: return "slider.vertical.3"
        }
    }

    var settingsDescription: String {
        switch self {
        case .highQuality: return "優先保留畫面細節。預設保留影片原始解析度，音訊母檔使用無損壓縮。"
        case .balanced: return "適合一般結案封存。預設影片最高 1080p，音訊母檔轉為 Opus 96 kbps。"
        case .spaceSaver: return "優先節省空間。預設影片最高 1080p、壓縮較強，音訊母檔轉為 Opus 64 kbps。"
        case .custom: return "適合有固定交付規格的專案。以平衡方案為起點，可為每種來源格式指定輸出。"
        }
    }
}

struct ArchiveRulePreview {
    let plan: SmartJobPlan
    let headline: String
    let detail: String?
    let copyOnly: Bool

    init(kind: ArchiveFormatKind, ext: String, settings: CompressionSettings) {
        let root = URL(fileURLWithPath: "/dev/null", isDirectory: true)
        let filename = ext.isEmpty ? "preview" : "preview.\(ext)"
        let job = VideoJob(sourceFolder: SourceFolder(url: root),
            sourceURL: root.appendingPathComponent(filename), relativePath: filename, originalBytes: 0)
        plan = SmartCompressionPlanner.plan(for: job, baseSettings: settings)
        copyOnly = kind == .copy || (kind == .photo && !ImageCompressionService.reencodingExtensions.contains(ext))
        if copyOnly {
            headline = "原樣複製"
            detail = "此格式會和其他檔案一起封存，保留原有內容與副檔名。"
        } else if let video = plan.videoSettings {
            let codec: String
            switch video.videoEncoder {
            case .hevcX265, .hevcVideoToolbox: codec = "HEVC"
            case .h264X264: codec = "H.264"
            case .av1SVT: codec = "AV1"
            }
            let size = video.targetDimensions.map { "最高 \($0.long) × \($0.short)" } ?? "原始解析度"
            headline = "\(video.container.fileExtension.uppercased()) · \(codec) · \(size)"
            detail = "依來源比例縮放。相機母檔可能套用不同畫質設定，縮不小或無法驗證時會保留原檔。"
        } else if let audio = plan.audioSettings {
            headline = audio.codec == .wavPack ? "WV · WavPack 無損" : "OPUS · \(audio.bitrateKbps ?? 96) kbps"
            detail = "壓縮後若未縮小，或未通過聲道與聲音驗證，會保留原檔。"
        } else if plan.rawRecipe != nil {
            headline = "DNG · 有損 JPEG XL"
            detail = "保留原解析度與 RAW 後製能力。新檔至少要縮小 5%，原始 RAW 會保留。"
        } else if plan.actionKind == .imageCompress {
            headline = "\(ext.uppercased()) · 原格式壓縮"
            detail = "依系統支援重新壓縮單張影像。動畫、多頁或無法安全壓縮的照片會原樣複製。"
        } else {
            headline = "原樣複製"
            detail = "封存資料夾會保留此檔案原本的格式和內容。"
        }
    }
}
