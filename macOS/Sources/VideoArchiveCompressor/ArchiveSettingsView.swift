import SwiftUI

struct ArchiveSettingsView: View {
    private enum Page { case overview, formats, rule, output }
    private enum ResetScope { case recipe, format }

    @EnvironmentObject private var store: CompressorStore
    @State private var page: Page = .overview
    @State private var recipe: EncodingRecipe = .balanced
    @State private var kind: ArchiveFormatKind = .video
    @State private var ext = "mp4"
    @State private var formatSearch = ""
    @State private var pendingReset: ResetScope?

    private var rules: [String: ArchiveFormatRule] {
        store.settings.archiveProfiles?[recipe.rawValue] ?? [:]
    }
    private var rule: ArchiveFormatRule { rules[ext] ?? ArchiveFormatRule() }
    private var locked: Bool { store.isRunning || store.hasPausedJobs || store.isScanning || store.isRelinking }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            switch page {
            case .overview: overview
            case .formats: formatLibrary
            case .rule: ruleEditor
            case .output: outputSettings
            }
        }
        .alert(pendingReset == .recipe ? "恢復「\(recipe.title)」的所有規則？" : "恢復 \(ArchiveFormatKind.title(for: ext)) 的規則？",
            isPresented: Binding(get: { pendingReset != nil }, set: { if !$0 { pendingReset = nil } })) {
            Button("恢復預設", role: .destructive) {
                switch pendingReset {
                case .recipe: store.settings.archiveProfiles?[recipe.rawValue] = nil
                case .format: store.settings.archiveProfiles?[recipe.rawValue]?[ext] = nil
                case nil: break
                }
                pendingReset = nil
            }
            Button("取消", role: .cancel) { pendingReset = nil }
        } message: {
            Text(pendingReset == .recipe
                ? "這個方案下已調整的格式會回到原始設定。"
                : "這個格式的所有參數會回到「\(recipe.title)」的原始設定。")
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 9) {
            switch page {
            case .overview:
                PageHeading(title: "封存設定", subtitle: "點選方案即可套用到工作區。用「編輯規則」指定各種來源檔案的輸出。")
            case .formats:
                back("封存設定") { page = .overview }
                PageHeading(title: recipe.title, subtitle: recipe == store.settings.qualityRecipe
                    ? "工作區使用中。點選一列即可調整該來源格式的封存結果。"
                    : "正在編輯此方案的規則。工作區使用「\(store.settings.qualityRecipe.title)」。")
            case .rule:
                back("\(recipe.title)的格式規則") { page = .formats }
                PageHeading(title: "\(sourceFormat(ext)) 的封存規則",
                    subtitle: "\(recipe.title) · \(kind.rawValue)來源")
            case .output:
                back("封存設定") { page = .overview }
                PageHeading(title: "輸出位置與原檔", subtitle: "這些設定會套用到工作區的所有方案。")
            }
            if locked {
                Label("工作進行中，可先查看設定。", systemImage: "lock")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 26)
        .padding(.top, 43)
        .padding(.bottom, 16)
    }

    private func back(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Label(title, systemImage: "chevron.left") }
            .buttonStyle(.plain)
            .foregroundStyle(Color.accentColor)
    }

    private func scrollPage<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16, content: content)
                .frame(maxWidth: 860, alignment: .leading)
                .padding(24)
                .frame(maxWidth: .infinity)
        }
    }

    private var overview: some View {
        scrollPage {
            Text("封存方案").font(.headline)
            VStack(spacing: 0) {
                ForEach(EncodingRecipe.allCases) { option in
                    if option != .highQuality { Divider() }
                    recipeRow(option)
                }
            }
            .background(.background, in: RoundedRectangle(cornerRadius: 12))
            .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(.quaternary) }

            Button {
                page = .output
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "folder").foregroundStyle(.tint)
                    Text("輸出位置、原檔與效能").font(.body.weight(.medium))
                    Spacer()
                    Image(systemName: "chevron.right").foregroundStyle(.secondary)
                }
                .padding(14)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .background(.background, in: RoundedRectangle(cornerRadius: 12))
            .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(.quaternary) }
        }
    }

    private func recipeRow(_ option: EncodingRecipe) -> some View {
        let active = option == store.settings.qualityRecipe
        let count = store.settings.archiveProfiles?[option.rawValue]?.count ?? 0
        return HStack(spacing: 12) {
            Button {
                store.applyRecipe(option)
            } label: {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: active ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(active ? Color.accentColor : Color.secondary)
                        .frame(width: 22)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(option.title).font(.headline)
                        if active {
                            Text("工作區使用中").font(.caption.weight(.medium)).foregroundStyle(.tint)
                        }
                        Text(option.settingsDescription).font(.callout).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if count > 0 { Text("已調整 \(count) 種格式").font(.caption).foregroundStyle(.secondary) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("選用\(option.title)")
            .accessibilityValue(active ? "工作區使用中" : "")
            .accessibilityHint(option.settingsDescription)
            .disabled(locked)

            Button {
                recipe = option
                kind = .video
                formatSearch = ""
                page = .formats
            } label: {
                Label("編輯規則", systemImage: "chevron.right")
                    .labelStyle(.titleAndIcon)
                    .font(.callout)
            }
            .buttonStyle(.link)
            .fixedSize()
            .accessibilityLabel("編輯\(option.title)的格式規則")
        }
        .padding(14)
    }

    private func sourceFormat(_ item: String) -> String {
        item.isEmpty ? ArchiveFormatKind.title(for: item) : "." + item.uppercased()
    }

    private func formatMapping(_ item: String, result: String) -> some View {
        HStack(spacing: 10) {
            Text(sourceFormat(item)).font(.body.weight(.semibold))
                .frame(width: 94, alignment: .leading)
            Image(systemName: "arrow.right")
                .foregroundStyle(.secondary)
                .frame(width: 18)
                .accessibilityHidden(true)
            Text(result)
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var formatLibrary: some View {
        scrollPage {
            Picker("來源類型", selection: $kind) {
                ForEach(ArchiveFormatKind.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .onChange(of: kind) { _, _ in formatSearch = "" }
            TextField("搜尋來源副檔名，例如 .MOV", text: $formatSearch)
                .textFieldStyle(.roundedBorder)

            let query = formatSearch.trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "."))
            let formats = kind.extensions.filter { query.isEmpty || ArchiveFormatKind.title(for: $0).localizedCaseInsensitiveContains(query) }
            if formats.isEmpty {
                Text("這個類型沒有符合的格式。").foregroundStyle(.secondary)
            } else {
                VStack(spacing: 0) {
                    HStack(spacing: 10) {
                        Text("來源格式").frame(width: 94, alignment: .leading)
                        Color.clear.frame(width: 18, height: 1)
                        Text("封存結果").frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(11)
                    Divider()
                    ForEach(formats, id: \.self) { item in
                        if item != formats.first { Divider() }
                        let result = preview(for: item).headline
                        Button {
                            ext = item
                            page = .rule
                        } label: {
                            HStack(spacing: 10) {
                                formatMapping(item, result: result)
                                if rules[item] != nil { Text("已調整").font(.caption).foregroundStyle(.secondary) }
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                                    .accessibilityHidden(true)
                            }
                            .padding(11)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(sourceFormat(item))，封存結果：\(result)")
                        .accessibilityHint("編輯這個來源格式的規則")
                    }
                }
                .background(.background, in: RoundedRectangle(cornerRadius: 10))
                .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(.quaternary) }
            }

            if !rules.isEmpty {
                Button("恢復此方案的所有規則…") { pendingReset = .recipe }
                    .buttonStyle(.link)
                    .disabled(locked)
            }
        }
    }

    private func preview(for item: String, factory: Bool = false) -> ArchiveRulePreview {
        var settings = store.settings
        settings.qualityRecipe = recipe
        if factory { settings.archiveProfiles?[recipe.rawValue]?[item] = nil }
        return ArchiveRulePreview(kind: kind, ext: item, settings: settings)
    }

    private var archiveAction: Binding<ArchiveFormatAction?> {
        Binding(get: { kind != .audio && rule.action == .encode ? nil : rule.action },
            set: { value(\.action).wrappedValue = $0 })
    }

    private var ruleEditor: some View {
        let result = preview(for: ext)
        let defaults = preview(for: ext, factory: true)
        return Form {
            Section("輸出結果") {
                formatMapping(ext, result: result.headline)
                if let detail = result.detail { hint(detail) }
                if result.headline != defaults.headline {
                    LabeledContent("方案預設", value: defaults.headline)
                }
                if kind != .copy && !result.copyOnly {
                    LabeledContent("如何封存 \(sourceFormat(ext))") {
                        Picker("如何封存 \(sourceFormat(ext))", selection: archiveAction) {
                            Text(kind == .audio ? "依音訊類型自動處理" : "依下方設定壓縮").tag(nil as ArchiveFormatAction?)
                            Text("原樣複製").tag(Optional(ArchiveFormatAction.copy))
                            if kind == .audio {
                                Text("重新編碼").tag(Optional(ArchiveFormatAction.encode))
                            }
                        }.labelsHidden()
                    }
                }
                if rules[ext] != nil {
                    Button("恢復此格式全部預設…") { pendingReset = .format }
                        .buttonStyle(.link)
                }
                ForEach(result.plan.videoSettings?.validationErrors ?? [], id: \.self) { error in
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
            }

            if rule.action != .copy && !result.copyOnly {
                switch kind {
                case .video:
                    if let video = result.plan.videoSettings, let standard = defaults.plan.videoSettings {
                        videoControls(video, standard: standard)
                    }
                case .audio: audioControls(result, standard: defaults)
                case .photo: photoControls
                case .raw: rawControls
                case .copy: EmptyView()
                }
            }
        }
        .formStyle(.grouped)
        .disabled(locked)
        .id(ext)
    }

    private func videoControls(_ video: CompressionSettings, standard: CompressionSettings) -> some View {
        let encoder = video.videoEncoder
        return Group {
            Section("常用設定") {
                choice("輸出副檔名", \.container, OutputContainer.allCases, standard: standard.container)
                choice("畫面尺寸上限", \.resolution, ResolutionPreset.allCases, standard: standard.resolution)
                if video.resolution == .custom {
                    integer("長邊（像素）", \.customLongEdge, 1920, 16...16384, step: 2)
                    integer("短邊（像素）", \.customShortEdge, 1080, 16...16384, step: 2)
                    hint("填入偶數。封存會保留畫面比例，較小的來源不會放大。")
                }
                choice("影片編碼", \.videoEncoder, VideoEncoder.allCases, standard: standard.videoEncoder)
                hint("HEVC 通常節省更多空間。需要支援較舊的播放器時，可選 H.264。")
            }
            Section("進階設定") {
                DisclosureGroup("畫質、速度與影格") {
                    choice("控制檔案大小的方式", \.rateControl, RateControlMode.allCases, standard: standard.rateControl)
                    if video.rateControl == .averageBitrate {
                        decimal("平均位元率（Mbps）", \.targetVideoBitrateMbps, 6, 0.1...500, step: 0.1)
                        decimal("峰值位元率（Mbps）", \.maxVideoBitrateMbps, 9, 0.1...500, step: 0.1)
                        hint("平均位元率越高，通常檔案越大。峰值須大於或等於平均值。")
                    } else if encoder.usesHardwareQuality {
                        integer("硬體編碼畫質", \.hardwareQuality, 65, 1...100)
                    } else {
                        integer("目標畫質（CRF）", \.crf, standard.crf, encoder.crfRange)
                        hint("同一編碼器的 CRF 越低，通常細節保留越多、檔案越大。相機母檔可能使用不同的預設值。")
                    }
                    choice("編碼速度", \.speed, EncodingSpeed.allCases, standard: standard.speed)
                    choice("色彩取樣與位深", \.pixelFormat, PixelFormatOption.allCases, standard: standard.pixelFormat)
                    if encoder != .hevcVideoToolbox || rule.frameRate != nil || rule.deinterlace != nil {
                        choice("每秒影格數", \.frameRate, FrameRateOption.allCases, standard: standard.frameRate)
                        choice("交錯掃描處理", \.deinterlace, DeinterlaceMode.allCases, standard: standard.deinterlace)
                    }
                    if encoder == .hevcX265 { flag("保留相機母檔的顆粒", \.preserveCameraGrain) }
                }
                DisclosureGroup("影片中的音訊、字幕與資料") {
                    choice("音訊編碼", \.audioCodec, AudioCodecOption.allCases, standard: standard.audioCodec)
                    if video.audioCodec != .copy {
                        integer("每軌音訊位元率（kbps）", \.audioBitrateKbps, standard.audioBitrateKbps, 32...512)
                    }
                    flag("保留中繼資料", \.preserveMetadata)
                    if encoder != .hevcVideoToolbox { flag("保留章節", \.preserveChapters) }
                    if video.container == .mkv { flag("保留字幕軌", \.copySubtitlesWhenSupported) }
                    if video.container != .mkv { flag("最佳化網路播放", \.optimizeForNetworkUse) }
                    if video.container != .mkv { hint("需要保留字幕軌時，請在常用設定選擇 MKV。") }
                }
                if encoder == .hevcX265 {
                    DisclosureGroup("曝光、色彩與銳利度") {
                        settingRow("處理時調整畫面") {
                            Toggle("處理時調整畫面", isOn: effect(\.enabled)).labelsHidden()
                            reset("畫面調整", \.frameEffects)
                        }
                        if rule.frameEffects?.enabled == true {
                            effectSlider("曝光", \.exposure, -5...5)
                            effectSlider("對比", \.contrast, 0...3)
                            effectSlider("飽和度", \.saturation, 0...3)
                            effectSlider("模糊", \.blur, 0...10)
                            effectSlider("銳化", \.sharpen, 0...3)
                        }
                    }
                }
            }
        }
    }

    private func audioControls(_ result: ArchiveRulePreview, standard: ArchiveRulePreview) -> some View {
        Section("音訊品質") {
            if let audio = result.plan.audioSettings {
                choice("輸出格式", \.standaloneCodec, StandaloneAudioCodec.allCases,
                    standard: standard.plan.audioSettings?.codec ?? (recipe == .highQuality ? .wavPack : .opus))
                if audio.codec == .opus {
                    integer("Opus 位元率（kbps）", \.standaloneBitrate, recipe == .spaceSaver ? 64 : 96, 16...256)
                }
                hint("WavPack 保留可驗證的聲音樣本。Opus 較省空間，位元率越高通常會保留更多細節。")
                DisclosureGroup("中繼資料") { flag("保留中繼資料", \.preserveMetadata) }
            } else {
                hint("這類已壓縮的音訊會直接複製。若仍想縮小容量，可在上方選「重新編碼」。")
            }
        }
    }

    @ViewBuilder
    private var photoControls: some View {
        if ImageCompressionService.lossyQualityExtensions.contains(ext) {
            Section("照片品質") {
                integer("圖片品質（%）", \.imageQuality, recipe == .highQuality ? 95 : recipe == .spaceSaver ? 70 : 85, 1...100)
                hint("較高的品質通常保留更多細節，檔案也會較大。")
            }
        }
    }

    private var rawControls: some View {
        Section("RAW 畫質") {
            decimal("畫質損失（JPEG XL Distance）", \.rawDistance,
                Double(RawImageSupport.distance(recipe)) ?? 0.5, 0.1...25, step: 0.1)
            hint("數字越小，保留的細節越多。DNG 需要相容的後製軟體。")
            DisclosureGroup("編碼速度與壓縮效率") {
                integer("編碼力度（Effort）", \.rawEffort, 7, 1...9)
                hint("較高的力度通常更慢。它調整壓縮效率，畫質損失由上方數值控制。")
            }
        }
    }

    private var outputSettings: some View {
        Form {
            Section("封存結果放在哪裡") {
                Picker("輸出位置", selection: $store.outputStrategy) {
                    ForEach(OutputStrategy.allCases) { Text($0.displayName).tag($0) }
                }.pickerStyle(.radioGroup)
                if store.outputStrategy == .centralized {
                    LabeledContent("集中輸出資料夾") {
                        Button(store.centralizedOutputFolder?.path ?? "選擇資料夾…", action: store.chooseCentralizedOutputFolder)
                    }
                }
                hint(store.outputStrategy.detail)
            }
            Section("原始檔案") {
                Toggle("驗證成功後刪除符合條件的原檔", isOn: $store.settings.deleteOriginalAfterVerification)
                hint("建議保留原檔。啟用刪除後，開始封存前會再次確認。相機母檔與 RAW 仍保留。")
            }
            Section("進階設定") {
                DisclosureGroup("硬體效能與網路磁碟") {
                    settingRow("系統資源") {
                        Picker("系統資源", selection: $store.settings.resourceUsageMode) {
                            ForEach(ResourceUsageMode.allCases) { Text($0.rawValue).tag($0) }
                        }.labelsHidden()
                        resetButton("系統資源", enabled: store.settings.resourceUsageMode != .balanced) {
                            store.settings.resourceUsageMode = .balanced
                        }
                    }
                    settingRow("Apple 硬體同時處理檔案數") {
                        Picker("Apple 硬體同時處理檔案數", selection: $store.settings.parallelJobs) {
                            ForEach(ParallelJobOption.allCases) { Text($0.label).tag($0) }
                        }.labelsHidden()
                        resetButton("同時處理檔案數", enabled: store.settings.parallelJobs != .automatic) {
                            store.settings.parallelJobs = .automatic
                        }
                    }
                    settingRow("網路磁碟輸出先寫到本機，再回寫") {
                        Toggle("網路磁碟輸出先寫到本機，再回寫", isOn: $store.settings.stageNetworkOutputLocally)
                            .labelsHidden()
                        resetButton("網路磁碟本機暫存", enabled: store.settings.stageNetworkOutputLocally) {
                            store.settings.stageNetworkOutputLocally = false
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .disabled(locked)
    }

    private func hint(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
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

    private func settingRow<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        LabeledContent(title) {
            HStack(spacing: 8, content: content)
        }
    }

    private func resetButton(_ title: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "arrow.counterclockwise")
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .help("恢復「\(title)」預設")
        .accessibilityLabel("恢復「\(title)」預設")
        .disabled(!enabled)
        .fixedSize()
    }

    private func reset<T>(_ title: String, _ keyPath: WritableKeyPath<ArchiveFormatRule, T?>) -> some View {
        resetButton(title, enabled: rule[keyPath: keyPath] != nil) {
            value(keyPath).wrappedValue = nil
        }
    }

    private func choice<T: Hashable & RawRepresentable>(
        _ title: String, _ keyPath: WritableKeyPath<ArchiveFormatRule, T?>, _ choices: [T], standard: T
    ) -> some View where T.RawValue == String {
        settingRow(title) {
            Picker(title, selection: value(keyPath)) {
                Text("預設 · \(standard.rawValue)").tag(nil as T?)
                ForEach(choices, id: \.self) {
                    Text($0.rawValue).tag(Optional($0))
                }
            }
            .labelsHidden()
            reset(title, keyPath)
        }
    }

    private func flag(_ title: String, _ keyPath: WritableKeyPath<ArchiveFormatRule, Bool?>) -> some View {
        settingRow(title) {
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
        settingRow(title) {
            let storage = value(keyPath)
            let field = Binding(get: { storage.wrappedValue }, set: {
                storage.wrappedValue = $0.map { min(range.upperBound, max(range.lowerBound, $0)) }
            })
            TextField(title, value: field, format: .number.grouping(.never), prompt: Text("\(fallback)（預設）"))
                .labelsHidden()
                .frame(width: 98)
            Stepper(title, value: Binding(get: {
                min(range.upperBound, max(range.lowerBound, field.wrappedValue ?? fallback))
            }, set: { field.wrappedValue = $0 }), in: range, step: step)
            .labelsHidden()
            reset(title, keyPath)
        }
    }

    private func decimal(_ title: String, _ keyPath: WritableKeyPath<ArchiveFormatRule, Double?>,
                         _ fallback: Double, _ range: ClosedRange<Double>, step: Double) -> some View {
        settingRow(title) {
            let storage = value(keyPath)
            let field = Binding(get: { storage.wrappedValue }, set: {
                storage.wrappedValue = $0.map { min(range.upperBound, max(range.lowerBound, $0)) }
            })
            TextField(title, value: field, format: .number.precision(.fractionLength(0...2)), prompt: Text("\(fallback)（預設）"))
                .labelsHidden()
                .frame(width: 98)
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
        return settingRow(title) {
            Text(binding.wrappedValue.formatted(.number.precision(.fractionLength(2))))
                .monospacedDigit()
            Slider(value: binding, in: range, step: 0.05).accessibilityLabel(title)
            resetButton(title, enabled: binding.wrappedValue != VideoFrameEffects()[keyPath: keyPath]) {
                binding.wrappedValue = VideoFrameEffects()[keyPath: keyPath]
            }
        }
    }
}
