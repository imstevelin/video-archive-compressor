import SwiftUI

struct ArchiveSettingsView: View {
    @EnvironmentObject private var store: CompressorStore
    @State private var recipe: EncodingRecipe = .balanced
    @State private var kind: ArchiveFormatKind = .video
    @State private var ext = "mp4"

    private var rule: ArchiveFormatRule {
        store.settings.archiveProfiles?[recipe.rawValue]?[ext] ?? ArchiveFormatRule()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("封存設定")
                .font(.largeTitle.weight(.semibold))
                .padding(.horizontal, 24)
                .padding(.top, 48)
            Form {
                Section("封存方案") {
                    Picker("工作區使用的方案", selection: Binding(
                        get: { store.settings.qualityRecipe },
                        set: { store.applyRecipe($0) }
                    )) {
                        ForEach(EncodingRecipe.allCases) { Text($0.title).tag($0) }
                    }
                    Picker("編輯方案", selection: $recipe) {
                        ForEach(EncodingRecipe.allCases) { Text($0.title).tag($0) }
                    }
                    Button("將\(recipe.title)恢復為預設") {
                        store.settings.archiveProfiles?[recipe.rawValue] = nil
                    }
                    if recipe == .custom {
                        Text("自訂方案以平衡設定為起點。每種副檔名可獨立調整。")
                            .foregroundStyle(.secondary)
                    }
                }

                Section("檔案格式") {
                    Picker("類型", selection: Binding(get: { kind }, set: {
                        kind = $0
                        ext = $0.extensions[0]
                    })) {
                        ForEach(ArchiveFormatKind.allCases) { Text($0.rawValue).tag($0) }
                    }
                    Picker("副檔名", selection: $ext) {
                        ForEach(kind.extensions, id: \.self) { Text(ArchiveFormatKind.title(for: $0)).tag($0) }
                    }
                    if kind == .copy {
                        LabeledContent("處理方式", value: "保留原檔")
                    } else {
                        choice("處理方式", \.action, ArchiveFormatAction.allCases)
                        Button("恢復此格式預設") { store.settings.archiveProfiles?[recipe.rawValue]?[ext] = nil }
                    }
                }

                if rule.action != .copy {
                    switch kind {
                    case .video: videoControls
                    case .audio: audioControls
                    case .photo: photoControls
                    case .raw: rawControls
                    case .copy: EmptyView()
                    }
                }

                Section("系統資源與檔案") {
                    Picker("系統資源", selection: $store.settings.resourceUsageMode) {
                        ForEach(ResourceUsageMode.allCases) { Text($0.rawValue).tag($0) }
                    }
                    Button("恢復系統資源預設") { store.settings.resourceUsageMode = .balanced }
                    Picker("Apple 硬體同時處理檔案數", selection: $store.settings.parallelJobs) {
                        ForEach(ParallelJobOption.allCases) { Text($0.label).tag($0) }
                    }
                    Button("恢復同時處理檔案數預設") { store.settings.parallelJobs = .automatic }
                    Toggle("NAS 先寫入 Mac 本機暫存", isOn: $store.settings.stageNetworkOutputLocally)
                    Button("恢復 NAS 暫存預設") { store.settings.stageNetworkOutputLocally = false }
                }
            }
            .formStyle(.grouped)
            .disabled(store.isRunning || store.hasPausedJobs || store.isScanning || store.isRelinking)
        }
        .onAppear { recipe = store.settings.qualityRecipe }
    }

    private var videoErrors: [String] {
        let directory = URL(fileURLWithPath: "/")
        let job = VideoJob(sourceFolder: SourceFolder(url: directory),
            sourceURL: directory.appendingPathComponent("file").appendingPathExtension(ext),
            relativePath: "file.\(ext)", originalBytes: 0, mediaRole: .generalVideo)
        var settings = store.settings
        settings.qualityRecipe = recipe
        return SmartCompressionPlanner.plan(for: job, baseSettings: settings).videoSettings?.validationErrors ?? []
    }

    private var videoControls: some View {
        let encoder = rule.videoEncoder ?? store.settings.videoEncoder
        return Group {
            Section("影片") {
                choice("輸出容器", \.container, OutputContainer.allCases)
                choice("影片編碼器", \.videoEncoder, VideoEncoder.allCases)
                ForEach(videoErrors, id: \.self) { error in
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
                choice("解析度上限", \.resolution, ResolutionPreset.allCases)
                if rule.resolution == .custom {
                    integer("長邊", \.customLongEdge, 1920, 16...16384, step: 2)
                    integer("短邊", \.customShortEdge, 1080, 16...16384, step: 2)
                }
                choice("位元率控制", \.rateControl, RateControlMode.allCases)
                if rule.rateControl == .averageBitrate {
                    decimal("平均位元率（Mbps）", \.targetVideoBitrateMbps, 6, 0.1...500, step: 0.1)
                    decimal("峰值位元率（Mbps）", \.maxVideoBitrateMbps, 9, 0.1...500, step: 0.1)
                } else if encoder.usesHardwareQuality {
                    integer("硬體品質", \.hardwareQuality, 65, 1...100)
                } else {
                    integer("CRF", \.crf, encoder.recommendedCRF(for: recipe), 0...63)
                }
                choice("編碼速度", \.speed, EncodingSpeed.allCases)
                choice("像素格式", \.pixelFormat, PixelFormatOption.allCases)
                choice("影格率", \.frameRate, FrameRateOption.allCases)
                choice("去交錯", \.deinterlace, DeinterlaceMode.allCases)
                flag("相機母檔使用 x265 grain 調校", \.preserveCameraGrain)
            }
            Section("內嵌音訊與容器") {
                choice("音訊編碼", \.audioCodec, AudioCodecOption.allCases)
                if rule.audioCodec != .copy {
                    integer("每軌音訊位元率（kbps）", \.audioBitrateKbps, 192, 32...512)
                }
                flag("保留中繼資料", \.preserveMetadata)
                flag("保留章節", \.preserveChapters)
                flag("保留 MKV 字幕", \.copySubtitlesWhenSupported)
                flag("最佳化網路播放", \.optimizeForNetworkUse)
            }
            if encoder == .hevcX265 {
                Section("畫面調整") {
                    Toggle("套用畫面調整", isOn: effect(\.enabled))
                    if rule.frameEffects?.enabled == true {
                        effectSlider("曝光", \.exposure, -5...5)
                        effectSlider("對比", \.contrast, 0...3)
                        effectSlider("飽和度", \.saturation, 0...3)
                        effectSlider("模糊", \.blur, 0...10)
                        effectSlider("銳化", \.sharpen, 0...3)
                    }
                    reset("畫面調整", \.frameEffects)
                }
            }
        }
    }

    private var audioControls: some View {
        Section("獨立音訊") {
            choice("輸出編碼", \.standaloneCodec, StandaloneAudioCodec.allCases)
            if rule.standaloneCodec != .wavPack {
                integer("Opus 位元率（kbps）", \.standaloneBitrate, recipe == .spaceSaver ? 64 : 96, 16...256)
            }
            flag("保留中繼資料", \.preserveMetadata)
            Text("已壓縮音訊預設保留原檔。若要重新編碼，請選「使用下列轉存設定」。")
                .foregroundStyle(.secondary)
        }
    }

    private var photoControls: some View {
        Section("原格式壓縮") {
            if ImageCompressionService.lossyQualityExtensions.contains(ext) {
                integer("圖片品質（%）", \.imageQuality, recipe == .highQuality ? 95 : recipe == .spaceSaver ? 70 : 85, 1...100)
            }
            Text("依系統支援壓縮單張影像；動畫、多頁或無法安全編碼的照片保留原檔。")
                .foregroundStyle(.secondary)
        }
    }

    private var rawControls: some View {
        Section("有損 DNG（JPEG XL）") {
            decimal("Distance", \.rawDistance, Double(RawImageSupport.distance(recipe)) ?? 0.5, 0.1...25, step: 0.1)
            integer("編碼 Effort", \.rawEffort, 7, 1...9)
            Text("至少縮小 5% 才採用 DNG。原始 RAW 會保留。")
                .foregroundStyle(.secondary)
        }
    }

    private func value<T>(_ keyPath: WritableKeyPath<ArchiveFormatRule, T?>) -> Binding<T?> {
        Binding(get: { rule[keyPath: keyPath] }, set: { value in
            var profiles = store.settings.archiveProfiles ?? [:]
            var updated = rule
            updated[keyPath: keyPath] = value
            if updated == ArchiveFormatRule() {
                profiles[recipe.rawValue]?[ext] = nil
            } else {
                profiles[recipe.rawValue, default: [:]][ext] = updated
            }
            store.settings.archiveProfiles = profiles
        })
    }

    private func reset<T>(_ title: String, _ keyPath: WritableKeyPath<ArchiveFormatRule, T?>) -> some View {
        Button {
            value(keyPath).wrappedValue = nil
        } label: {
            Image(systemName: "arrow.counterclockwise")
        }
        .buttonStyle(.borderless)
        .help("恢復「\(title)」預設")
        .accessibilityLabel("恢復「\(title)」預設")
        .disabled(rule[keyPath: keyPath] == nil)
    }

    private func choice<T: Hashable & RawRepresentable>(
        _ title: String, _ keyPath: WritableKeyPath<ArchiveFormatRule, T?>, _ choices: [T]
    ) -> some View where T.RawValue == String {
        LabeledContent(title) {
            Picker(title, selection: value(keyPath)) {
                Text("依方案預設").tag(nil as T?)
                ForEach(choices, id: \.self) {
                    Text($0.rawValue).tag(Optional($0))
                }
            }
            .labelsHidden()
            reset(title, keyPath)
        }
    }

    private func flag(_ title: String, _ keyPath: WritableKeyPath<ArchiveFormatRule, Bool?>) -> some View {
        LabeledContent(title) {
            Picker(title, selection: value(keyPath)) {
                Text("依方案預設").tag(nil as Bool?)
                Text("開啟").tag(Optional(true))
                Text("關閉").tag(Optional(false))
            }
            .labelsHidden()
            reset(title, keyPath)
        }
    }

    private func integer(_ title: String, _ keyPath: WritableKeyPath<ArchiveFormatRule, Int?>,
                         _ fallback: Int, _ range: ClosedRange<Int>, step: Int = 1) -> some View {
        LabeledContent(title) {
            let storage = value(keyPath)
            let field = Binding(get: { storage.wrappedValue }, set: {
                storage.wrappedValue = $0.map { min(range.upperBound, max(range.lowerBound, $0)) }
            })
            TextField(title, value: field, format: .number.grouping(.never), prompt: Text("預設"))
                .labelsHidden()
                .frame(width: 68)
            Stepper(title, value: Binding(get: {
                min(range.upperBound, max(range.lowerBound, field.wrappedValue ?? fallback))
            }, set: { field.wrappedValue = $0 }), in: range, step: step)
            .labelsHidden()
            reset(title, keyPath)
        }
    }

    private func decimal(_ title: String, _ keyPath: WritableKeyPath<ArchiveFormatRule, Double?>,
                         _ fallback: Double, _ range: ClosedRange<Double>, step: Double) -> some View {
        LabeledContent(title) {
            let storage = value(keyPath)
            let field = Binding(get: { storage.wrappedValue }, set: {
                storage.wrappedValue = $0.map { min(range.upperBound, max(range.lowerBound, $0)) }
            })
            TextField(title, value: field, format: .number.precision(.fractionLength(0...2)), prompt: Text("預設"))
                .labelsHidden()
                .frame(width: 68)
            Stepper(title, value: Binding(get: {
                min(range.upperBound, max(range.lowerBound, field.wrappedValue ?? fallback))
            }, set: { field.wrappedValue = $0 }), in: range, step: step)
            .labelsHidden()
            reset(title, keyPath)
        }
    }

    private func effect<T>(_ keyPath: WritableKeyPath<VideoFrameEffects, T>) -> Binding<T> {
        Binding(get: { (rule.frameEffects ?? VideoFrameEffects())[keyPath: keyPath] }, set: {
            var effects = rule.frameEffects ?? VideoFrameEffects()
            effects[keyPath: keyPath] = $0
            value(\.frameEffects).wrappedValue = effects
        })
    }

    private func effectSlider(_ title: String, _ keyPath: WritableKeyPath<VideoFrameEffects, Double>,
                              _ range: ClosedRange<Double>) -> some View {
        let binding = effect(keyPath)
        return LabeledContent(title) {
            Text(binding.wrappedValue.formatted(.number.precision(.fractionLength(2))))
                .monospacedDigit()
            Slider(value: binding, in: range, step: 0.05).accessibilityLabel(title)
            Button {
                binding.wrappedValue = VideoFrameEffects()[keyPath: keyPath]
            } label: {
                Image(systemName: "arrow.counterclockwise")
            }
            .buttonStyle(.borderless)
            .help("恢復「\(title)」預設")
            .accessibilityLabel("恢復「\(title)」預設")
        }
    }
}
