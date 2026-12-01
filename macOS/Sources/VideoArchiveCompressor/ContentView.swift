import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var store: CompressorStore
    @Environment(\.openWindow) private var openWindow
    @State private var showsCancelArchive = false
    @State private var selectedPage: SidebarPage = .workspace
    @State private var showsInspector = false
    @State private var showsAdvancedSettings = false
    @State private var isDropTargeted = false
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var sourcesExpanded = true
    @State private var currentWorkExpanded = true
    @State private var historySearch = ""
    @State private var selectedJobIDs: Set<UUID> = []
    @State private var selectedHistoryFiles: Set<UUID> = []
    @State private var historyIDsPendingClear: Set<UUID> = []
    @State private var showsClearHistoryConfirmation = false
    @State private var historyFileSortOrder = [KeyPathComparator(\TranscodeHistoryEntry.displayName)]
    @State private var selectedHistoryProject: String?
    @State private var historySortOrder = [KeyPathComparator(\HistoryFolderGroup.sortDate, order: .reverse)]

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            sidebar
                .navigationSplitViewColumnWidth(min: 240, ideal: 270, max: 350)
        } detail: {
            GeometryReader { geometry in
                HStack(spacing: 0) {
                    detail
                    if showsInspector {
                        Divider()
                        settingsInspector
                            .frame(width: min(350, max(300, geometry.size.width * 0.35)))
                    }
                }
                .frame(width: geometry.size.width, height: geometry.size.height)
            }
            .navigationTitle("")
            .ignoresSafeArea(.container, edges: .top)
        }
        .navigationSplitViewStyle(.balanced)
        .applyingGlassButtonStyle()
        .hidingWindowToolbarBackground()
        .onChange(of: columnVisibility) { _, visibility in
            if visibility != .all { columnVisibility = .all }
        }
        .background(WindowConfigurator().frame(width: 0, height: 0))
        .onReceive(NotificationCenter.default.publisher(for: .showArchiveAbout)) { _ in selectedPage = .about }
        .onAppear {
            ArchiveWindowCoordinator.shared.openMainWindow = {
                openWindow(id: "main")
            }
        }
        .alert("無法完成操作", isPresented: Binding(
            get: { store.alertMessage != nil },
            set: { if !$0 { store.alertMessage = nil } }
        )) {
            Button("好") { store.alertMessage = nil }
        } message: {
            Text(store.alertMessage ?? "")
        }
        .alert("取消這批封存？", isPresented: $showsCancelArchive) {
            Button("刪除所有產生的檔案", role: .destructive) { store.cancelArchive(.deleteGenerated) }
            Button("保留完成壓縮的檔案") { store.cancelArchive(.keepCompleted) }
            Button("返回", role: .cancel) {}
        } message: {
            Text("未完成的檔案會停止處理並清除。你可以刪除本批封存產生的所有檔案，或保留已完成的壓縮檔案與複製的附件。此操作不會刪除來源檔案；刪除輸出後無法復原。")
        }
        .alert("清除轉碼紀錄？", isPresented: $showsClearHistoryConfirmation) {
            Button("清除 \(historyIDsPendingClear.count) 筆紀錄", role: .destructive) {
                store.clearHistoryEntries(ids: historyIDsPendingClear)
                if let selected = selectedHistoryProject,
                   !historyGroups.contains(where: { $0.id == selected }) {
                    selectedHistoryProject = nil
                    selectedHistoryFiles = []
                }
                historyIDsPendingClear = []
            }
            Button("保留紀錄", role: .cancel) { historyIDsPendingClear = [] }
        } message: {
            Text("只從紀錄清單移除所選項目；來源檔案、封存檔案與目前隊列都會保留。")
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            store.prepareForTermination()
        }
    }

    private var sidebar: some View {
        List(selection: $selectedPage) {
            Section("封存") {
                Label("工作區", systemImage: "square.stack.3d.up")
                    .tag(SidebarPage.workspace)
                HStack {
                    Label("轉碼紀錄", systemImage: "clock.arrow.circlepath")
                    Spacer()
                    if !store.historyEntries.isEmpty {
                        Text("\(store.historyEntries.count)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .tag(SidebarPage.history)
            }

            Section {
                Label("關於", systemImage: "info.circle").tag(SidebarPage.about)
            }

            Section("來源", isExpanded: $sourcesExpanded) {
                if store.sourceFolders.isEmpty {
                    Text("尚未加入資料夾")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(store.sourceFolders) { source in
                        HStack(spacing: 8) {
                            Image(systemName: "folder.fill")
                                .foregroundStyle(.tint)
                                .frame(width: 18)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(source.displayName).lineLimit(1)
                                Text(source.url.deletingLastPathComponent().path)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                if let outputParentURL = source.outputParentURL {
                                    Text("封存：\(outputParentURL.path)")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                            }

                            Spacer(minLength: 4)

                            Button {
                                store.chooseReplacementProjectFolder(id: source.id)
                            } label: {
                                Image(systemName: "arrow.triangle.2.circlepath")
                                    .font(.caption)
                            }
                            .buttonStyle(.plain)
                            .help("重新連接專案資料夾「\(source.displayName)」")
                            .accessibilityLabel("重新連接專案資料夾 \(source.displayName)")
                            .disabled((store.isRunning && !store.isPaused) || store.isScanning || store.isRelinking || store.isStopping)

                            Button {
                                store.removeSourceFolder(source)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("移除「\(source.displayName)」")
                            .accessibilityLabel("移除來源 \(source.displayName)")
                            .disabled(store.isRunning || store.isScanning)
                        }
                        .contextMenu {
                            Button("重新連接專案資料夾…", systemImage: "arrow.triangle.2.circlepath") {
                                store.chooseReplacementProjectFolder(id: source.id)
                            }
                            .disabled((store.isRunning && !store.isPaused) || store.isScanning || store.isRelinking || store.isStopping)
                            Button("移除來源", systemImage: "minus.circle", role: .destructive) {
                                store.removeSourceFolder(source)
                            }
                            .disabled(store.isRunning || store.isScanning)
                        }
                    }
                }
            }

            if !store.jobs.isEmpty {
                Section("目前工作", isExpanded: $currentWorkExpanded) {
                    LabeledContent("所有檔案", value: "\(store.jobs.count)")
                    LabeledContent("已選取", value: "\(selectedReadyCount)")
                    LabeledContent("已處理", value: "\(processedCount)")
                }
            }
        }
        .listStyle(.sidebar)
        .buttonStyle(.plain)
        .contentMargins(.horizontal, 12, for: .scrollContent)
        .contentMargins(.top, 12, for: .scrollContent)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 10) {
                Divider()
                Button(action: store.chooseSourceFolders) {
                    Label("加入資料夾…", systemImage: "folder.badge.plus")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 8)
                }
                .buttonStyle(.borderless)
                .disabled(store.isRunning || store.isScanning)
                Button(action: store.clearSourceFolders) {
                    Label("移除所有來源", systemImage: "trash")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("僅移除來源清單，原始資料夾不會刪除")
                .disabled(store.sourceFolders.isEmpty || store.isRunning || store.isScanning)
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 18)
        }
        .toolbar(removing: .sidebarToggle)
        .navigationTitle("")
    }

    private var detail: some View {
        GeometryReader { geometry in
            detailContent
                .frame(width: geometry.size.width, height: geometry.size.height)
                .clipped()
        }
    }

    @ViewBuilder
    private var detailContent: some View {
        switch selectedPage {
        case .workspace:
            VStack(spacing: 0) {
                workspaceActionsBar
                workspace
            }
        case .about:
            AboutView()
        case .history:
            VStack(spacing: 0) {
                workspaceActionsBar
                historyPage
            }
        }
    }

    private var workspaceActionsBar: some View {
        HStack(spacing: 16) {
            if store.isRelinking {
                ProgressView("正在重新連結…")
                    .controlSize(.small)
            }
            Spacer(minLength: 0)
            Button(action: store.chooseSourceFolders) {
                Image(systemName: "folder.badge.plus")
            }
            .help("加入一個或多個專案資料夾")
            .disabled(store.isRunning || store.isScanning || store.isRelinking)

            if !store.sourceFolders.isEmpty && !store.isRunning {
                Button(action: store.scan) {
                    Image(systemName: "arrow.clockwise")
                }
                .help("重新掃描所有來源資料夾")
                .disabled(store.isScanning || store.isRelinking)
            }
            Button {
                showsInspector.toggle()
            } label: {
                Image(systemName: "sidebar.right")
            }
            .help(showsInspector ? "隱藏設定" : "顯示設定")

            if (store.isPaused || store.hasPausedJobs) && !store.isStopping {
                Button("取消", systemImage: "xmark") { showsCancelArchive = true }
                    .disabled(store.isRelinking)
            }
            if store.isRunning {
                if store.isPaused {
                    Button("繼續", systemImage: "play.fill", action: store.resume)
                        .disabled(!store.canResume)
                } else {
                    Button("暫停", systemImage: "pause.fill", action: store.pause)
                        .disabled(store.isStopping)
                }
            } else if store.hasPausedJobs {
                Button("繼續", systemImage: "play.fill", action: store.resume)
                    .disabled(!store.canResume)
            } else if !store.jobs.isEmpty && !isFinishedBatch {
                Button(startButtonTitle, systemImage: "play.fill", action: store.start)
                    .disabled(!store.canStartSelectedJobs || store.isRelinking)
                    .help(startHelp)
            }
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 20)
        .frame(height: 52)
        .background(Color(nsColor: .windowBackgroundColor))
        .zIndex(1)
    }

    @ViewBuilder
    private var workspace: some View {
        if store.isScanning {
            scanningView
        } else if store.jobs.isEmpty {
            sourceSetupView
        } else {
            jobsView
        }
    }

    private var sourceSetupView: some View {
        ScrollView {
            VStack(spacing: 22) {
                EmptyDropView(
                    isTargeted: isDropTargeted,
                    sourceCount: store.sourceFolders.count,
                    chooseFolders: store.chooseSourceFolders
                )
                .dropDestination(for: URL.self) { urls, _ in
                    store.addSourceFolders(urls)
                } isTargeted: { targeted in
                    isDropTargeted = targeted
                }

                GroupBox("掃描前摘要") {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 0) {
                            settingsSummary
                        }
                        VStack(alignment: .leading, spacing: 14) {
                            settingsSummary
                        }
                    }
                    .padding(.vertical, 4)
                }

                HStack {
                    Text("掃描會列出所有專案檔案，不會修改原始檔案。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("檢查設定…") { showsInspector = true }
                    Button("掃描 \(store.sourceFolders.count) 個來源", systemImage: "magnifyingglass", action: store.scan)
                        .applyingProminentGlassButtonStyle()
                        .disabled(store.sourceFolders.isEmpty)
                }
            }
            .frame(maxWidth: 820)
            .padding(32)
            .frame(maxWidth: .infinity)
        }
        .background(Color(nsColor: .controlBackgroundColor))
    }

    @ViewBuilder
    private var settingsSummary: some View {
        SettingsSummaryRow(
            title: "封存方案",
            value: shortRecipeName(store.settings.qualityRecipe),
            systemImage: "dial.medium"
        )
        .frame(maxWidth: .infinity, alignment: .leading)

        Divider().frame(height: 36).padding(.horizontal, 18)

        SettingsSummaryRow(
            title: "輸出位置",
            value: outputSummary,
            systemImage: "externaldrive"
        )
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var scanningView: some View {
        VStack(spacing: 16) {
            ProgressView()
                .controlSize(.large)
            Text("正在掃描與分類專案檔案")
                .font(.title2.weight(.semibold))
            Text(store.scanProgressText.isEmpty ? "正在讀取來源資料夾…" : store.scanProgressText)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private var jobsView: some View {
        VStack(spacing: 0) {
            sessionHeader
            Divider()

            WorkspaceFilesView(selection: $selectedJobIDs)
            .safeAreaPadding(.bottom, bottomStatusBarHeight)
            .background(Color(nsColor: .controlBackgroundColor))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .controlBackgroundColor))
        .overlay(alignment: .bottom) {
            if showsBottomStatusBar {
                bottomStatusBar
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity)
                    .zIndex(10)
            }
        }
    }

    private var showsBottomStatusBar: Bool {
        !store.isRunning && !isFinishedBatch
    }

    private var bottomStatusBarHeight: CGFloat {
        showsBottomStatusBar ? 44 : 0
    }

    @ViewBuilder
    private var sessionHeader: some View {
        if store.isRunning {
            HStack(spacing: 14) {
                Image(systemName: store.isPaused ? "pause.circle.fill" : "arrow.triangle.2.circlepath")
                    .font(.title2)
                    .foregroundStyle(store.isPaused ? Color.orange : Color.accentColor)
                VStack(alignment: .leading, spacing: 4) {
                    Text(store.isStopping ? (store.isCancelling ? "正在取消封存" : "正在安全儲存進度") : (store.isPaused ? "壓縮已暫停" : processingTitle))
                        .font(.headline)
                    Text(store.currentJobName)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 5) {
                    Text("\(Int(store.overallProgress * 100))%")
                        .font(.headline.monospacedDigit())
                    ProgressView(value: store.overallProgress)
                        .frame(width: 220)
                    if store.isPaused {
                        Text("剩餘時間會在繼續後更新")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if let remainingTime = store.remainingTimeText {
                        Label(remainingTime, systemImage: "clock")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    } else {
                        Text("正在計算剩餘時間…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(20)
        } else if isFinishedBatch {
            HStack(spacing: 14) {
                Image(systemName: failedCount > 0 ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                    .font(.title2)
                    .foregroundStyle(failedCount > 0 ? .orange : .green)
                VStack(alignment: .leading, spacing: 4) {
                    Text(failedCount > 0 ? "已完成，但有項目需要處理" : "壓縮完成")
                        .font(.headline)
                    Text(completionSubtitle)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if retryableCount > 0 {
                    Button("重新加入隊列 \(retryableCount) 個", action: store.prepareFailedJobsForRetry)
                }
                if completedCount > 0 {
                    Button("在 Finder 顯示", action: store.revealOutputs)
                }
                Button("新工作", action: store.clearSourceFolders)
                    .applyingProminentGlassButtonStyle()
            }
            .padding(20)
        } else {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top) {
                    PageHeading(
                        title: readyHeaderTitle,
                        subtitle: "\(store.sourceFolders.count) 個專案 · \(store.jobs.count) 個檔案 · \(roleSummary)"
                    )
                    HStack {
                        Button("取消全選") { store.selectAll(false) }
                        Button("選取全部") { store.selectAll(true) }
                    }
                }
                if let blocker = readinessBlocker {
                    readinessNotice(blocker)
                }
            }
            .padding(20)
        }
    }

    private var bottomStatusBar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                Label("已選取 \(selectedReadyCount) 個", systemImage: "checkmark.circle")
                Text(ByteFormatter.string(store.totalInputBytes))
                Image(systemName: "arrow.right").foregroundStyle(.tertiary)
                Text("預估 \(ByteFormatter.string(store.estimatedOutputBytes))")
                Spacer(minLength: 12)
                if store.estimatedSavingsBytes > 0 {
                    Text("約節省 \(ByteFormatter.string(store.estimatedSavingsBytes))")
                        .foregroundStyle(.green)
                }
            }

            HStack(spacing: 8) {
                Label("\(selectedReadyCount) 個", systemImage: "checkmark.circle")
                Text(ByteFormatter.string(store.totalInputBytes))
                Image(systemName: "arrow.right").foregroundStyle(.tertiary)
                Text(ByteFormatter.string(store.estimatedOutputBytes))
                Spacer(minLength: 8)
                if store.estimatedSavingsBytes > 0 {
                    Text("省 \(ByteFormatter.string(store.estimatedSavingsBytes))")
                        .foregroundStyle(.green)
                }
            }
        }
        .help("RAW 待處理容量依實測樣本估算：最高畫質約保留 55%、標準 35%、最佳容量 18%，不是容量保證。無法處理或未達 5% 縮減會保留原檔；已完成項目使用實際輸出容量。")
        .font(.callout)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 20)
        .frame(minHeight: 44)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private func readinessNotice(_ blocker: ReadinessBlocker) -> some View {
        HStack(spacing: 10) {
            Image(systemName: blocker.icon)
                .foregroundStyle(blocker.color)
            VStack(alignment: .leading, spacing: 2) {
                Text(blocker.title).font(.callout.weight(.semibold))
                Text(blocker.message).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if blocker == .outputLocation {
                Button("選擇輸出位置…", action: chooseCentralizedOutput)
            } else if blocker == .invalidSettings {
                Button("檢查設定") { showsInspector = true }
            }
        }
        .padding(12)
        .background(blocker.color.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var historyPage: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("搜尋專案、檔名或路徑", text: $historySearch)
                    .textFieldStyle(.plain)
                if !historySearch.isEmpty {
                    Button("清除搜尋", systemImage: "xmark.circle.fill") { historySearch = "" }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.plain)
                }
                Spacer()
                Button("最新完成", systemImage: "arrow.down") {
                    historySortOrder = [KeyPathComparator(\HistoryFolderGroup.sortDate, order: .reverse)]
                }
                .buttonStyle(.borderless)
                Button("清除紀錄…", systemImage: "trash") {
                    confirmClearHistory(ids: Set(store.historyEntries.map(\.id)))
                }
                .buttonStyle(.borderless)
                .disabled(store.historyEntries.isEmpty || store.isRunning || store.isScanning || store.isRelinking)
            }
            .padding(.horizontal, 20)
            .frame(height: 48)
            Divider()
            if store.historyEntries.isEmpty {
                ContentUnavailableView("尚無轉碼紀錄", systemImage: "clock.arrow.circlepath",
                                       description: Text("專案處理完成後，會在這裡顯示封存結果。"))
            } else {
                Table(historyGroups, selection: $selectedHistoryProject, sortOrder: $historySortOrder) {
                    TableColumn("專案名稱", value: \.name) { group in
                        Label(group.name, systemImage: "folder.fill")
                            .lineLimit(1)
                            .help(group.entries.first?.sourceURL.deletingLastPathComponent().path ?? group.name)
                    }.width(min: 160, ideal: 230)
                    TableColumn("狀態", value: \.statusText) { group in
                        Text(group.statusText).foregroundStyle(group.needsAttention ? .orange : .secondary)
                    }.width(min: 70, ideal: 85)
                    TableColumn("最近完成", value: \.sortDate) { group in
                        Text(group.sortDate.formatted(date: .numeric, time: .shortened))
                            .foregroundStyle(.secondary)
                    }.width(min: 130, ideal: 155)
                    TableColumn("檔案", value: \.fileCount) { group in
                        Text("\(group.entries.count)").monospacedDigit()
                    }.width(50)
                    TableColumn("原始容量", value: \.originalBytes) { group in
                        Text(ByteFormatter.string(group.originalBytes)).monospacedDigit()
                    }.width(min: 80, ideal: 95)
                    TableColumn("封存容量", value: \.outputBytes) { group in
                        Text(ByteFormatter.string(group.outputBytes)).monospacedDigit()
                    }.width(min: 80, ideal: 95)
                }
                .contextMenu(forSelectionType: String.self) { ids in
                    let groups = historyGroups.filter { ids.contains($0.id) }
                    if !groups.isEmpty {
                        let retryIDs = Set(groups.flatMap { $0.entries.filter { $0.state.canRequeue }.map(\.id) })
                        if !retryIDs.isEmpty {
                            Button("重新連接專案資料夾並加入隊列…", systemImage: "arrow.triangle.2.circlepath") {
                                reconnectHistoryFiles(retryIDs)
                            }
                            .disabled(store.isRunning || store.isScanning || store.isRelinking)
                        }
                        Button("重新加入隊列", systemImage: "text.badge.plus") {
                            let newIDs = groups.reduce(into: Set<UUID>()) { result, group in
                                result.formUnion(store.requeueHistoryProject(group.entries))
                            }
                            if !newIDs.isEmpty {
                                selectedJobIDs = newIDs
                                selectedPage = .workspace
                            }
                        }
                        .disabled(store.isRunning || store.isScanning || store.isRelinking)
                        Button("清除此專案紀錄…", systemImage: "trash", role: .destructive) {
                            confirmClearHistory(ids: Set(groups.flatMap { $0.entries.map(\.id) }))
                        }
                        .disabled(store.isRunning || store.isScanning || store.isRelinking)
                    }
                    if let id = ids.first,
                       let output = historyGroups.first(where: { $0.id == id })?.entries.compactMap(\.outputURL).first {
                        Button("在 Finder 顯示封存檔案") { NSWorkspace.shared.activateFileViewerSelecting([output]) }
                    }
                }
                if let group = historyGroups.first(where: { $0.id == selectedHistoryProject }) {
                    Divider()
                    HStack {
                        Label(group.name, systemImage: "folder")
                        Spacer()
                        Text("\(group.entries.count) 個檔案").foregroundStyle(.secondary)
                        let retryIDs = retryableHistoryIDs(in: group)
                        if !retryIDs.isEmpty {
                            Button("重新連接並加入隊列…", systemImage: "arrow.triangle.2.circlepath") {
                                reconnectHistoryFiles(retryIDs)
                            }
                            .disabled(store.isRunning || store.isScanning || store.isRelinking)
                            .help("選取新的專案資料夾，將失敗、取消或略過的檔案加入工作區")
                        }
                    }
                    .font(.callout)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                    Table(group.entries.sorted(using: historyFileSortOrder), selection: $selectedHistoryFiles, sortOrder: $historyFileSortOrder) {
                        TableColumn("檔案名稱", value: \.displayName) { entry in
                            Label(entry.displayName, systemImage: entry.mediaRole.systemImage)
                                .help(entry.sourceURL.path)
                        }.width(min: 160, ideal: 280)
                        TableColumn("結果", value: \.stateLabel) { entry in
                            Text(entry.state.label).foregroundStyle(historyColor(entry.state))
                                .help(entry.message ?? entry.state.label)
                        }.width(80)
                        TableColumn("類型", value: \.roleName) { entry in Text(entry.mediaRole.rawValue) }.width(min: 90, ideal: 120)
                        TableColumn("原始容量", value: \.originalBytes) { entry in Text(ByteFormatter.string(entry.originalBytes)).monospacedDigit() }.width(95)
                        TableColumn("封存容量", value: \.sortableOutputBytes) { entry in
                            Text(entry.outputBytes.map(ByteFormatter.string) ?? "—").monospacedDigit()
                        }.width(95)
                    }
                    .frame(minHeight: 140, idealHeight: 230, maxHeight: 300)
                    .contextMenu(forSelectionType: UUID.self) { ids in
                        let retryIDs = Set(group.entries.filter { ids.contains($0.id) && $0.state.canRequeue }.map(\.id))
                        if !retryIDs.isEmpty {
                            Button("重新連接並加入隊列…", systemImage: "arrow.triangle.2.circlepath") {
                                reconnectHistoryFiles(retryIDs)
                            }
                            .disabled(store.isRunning || store.isScanning || store.isRelinking)
                            Button("重新加入隊列", systemImage: "text.badge.plus") {
                                if store.requeueHistoryEntries(ids: retryIDs) {
                                    selectedJobIDs = retryIDs
                                    selectedPage = .workspace
                                }
                            }
                            .disabled(store.isRunning || store.isScanning || store.isRelinking)
                        }
                        let outputs = group.entries.filter { ids.contains($0.id) }.compactMap(\.outputURL)
                        if !outputs.isEmpty {
                            Button("在 Finder 顯示") { NSWorkspace.shared.activateFileViewerSelecting(outputs) }
                        }
                    } primaryAction: { ids in
                        let outputs = group.entries.filter { ids.contains($0.id) }.compactMap(\.outputURL)
                        NSWorkspace.shared.activateFileViewerSelecting(outputs)
                    }
                }
                HStack {
                    Text("\(historyGroups.count) 個專案")
                    Spacer()
                    Text(historyGroups.isEmpty ? "沒有符合的紀錄" : "點選欄位標題排序 · 選取專案查看檔案")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
            }
        }
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private func retryableHistoryIDs(in group: HistoryFolderGroup) -> Set<UUID> {
        let entries = group.entries.filter { $0.state.canRequeue }
        let selected = Set(entries.filter { selectedHistoryFiles.contains($0.id) }.map(\.id))
        return selected.isEmpty ? Set(entries.map(\.id)) : selected
    }

    private func reconnectHistoryFiles(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.title = "重新連接轉碼紀錄的專案資料夾"
        panel.message = "選擇新專案資料夾或新掛載位置。核對檔名與容量後，所選檔案會加入工作區隊列。"
        panel.prompt = "重新連接並加入隊列"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            let queued = await store.reconnectHistoryEntries(ids: ids, with: url)
            if !queued.isEmpty {
                selectedJobIDs = queued
                selectedPage = .workspace
            }
        }
    }

    private var historyGroups: [HistoryFolderGroup] {
        HistoryFolderGroup.grouped(store.historyEntries).filter { group in
            let query = historySearch.trimmingCharacters(in: .whitespacesAndNewlines)
            return query.isEmpty || group.name.localizedStandardContains(query) || group.entries.contains {
                $0.displayName.localizedStandardContains(query) || $0.sourceURL.path.localizedStandardContains(query)
                    || ($0.outputURL?.path.localizedStandardContains(query) ?? false)
            }
        }.sorted(using: historySortOrder)
    }

    private func confirmClearHistory(ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        historyIDsPendingClear = ids
        showsClearHistoryConfirmation = true
    }

    private var settingsInspector: some View {
        VStack(spacing: 0) {
            HStack {
                Text("工作設定")
                    .font(.headline)
                Spacer()
                Button("收起設定", systemImage: "xmark") {
                    showsInspector = false
                }
                .labelStyle(.iconOnly)
                .help("收起設定")
                .accessibilityLabel("收起設定")
            }
            .padding(.horizontal, 16)
            .frame(height: 52)
            Divider()
            settingsForm
                .environment(\.isEnabled, !store.isRunning)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var settingsForm: some View {
        Form {
            Section {
                Picker("輸出位置", selection: $store.outputStrategy) {
                    ForEach(OutputStrategy.allCases) { strategy in
                        Text(strategy.displayName).tag(strategy)
                    }
                }
                .pickerStyle(.radioGroup)

                Text(store.outputStrategy.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if store.outputStrategy == .centralized {
                    LabeledContent("目的地") {
                        Button(store.centralizedOutputFolder?.lastPathComponent ?? "選擇…", action: store.chooseCentralizedOutputFolder)
                    }
                }
            } header: {
                Text("輸出位置")
            }

            Section("封存方案") {
                Picker("方案", selection: Binding(
                    get: { store.settings.qualityRecipe },
                    set: { store.applyRecipe($0) }
                )) {
                    ForEach(EncodingRecipe.allCases) { recipe in
                        Text(shortRecipeName(recipe)).tag(recipe)
                    }
                }
                Text(recipeDescription)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("自動保留來源影格率與色彩資訊；偵測到交錯影格時去交錯。影片使用 x265 軟體編碼。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                DisclosureGroup("進階調整（選用）", isExpanded: $showsAdvancedSettings) {
                    advancedSettingsContent
                }
            }

            Section("檔案安全") {
                Toggle("驗證後刪除可刪除的原檔", isOn: $store.settings.deleteOriginalAfterVerification)
                if store.settings.deleteOriginalAfterVerification {
                    Label("NAS 刪除可能無法復原；相機母檔會永遠保留。", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            if !store.settings.validationErrors.isEmpty {
                Section("需要處理") {
                    ForEach(store.settings.validationErrors, id: \.self) { error in
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .applyingGlassButtonStyle()
    }

    private var advancedSettingsContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            advancedSettingsGroup("編碼與效能") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("影像編碼器").font(.subheadline)
                    Picker("影像編碼器", selection: Binding(
                        get: { store.settings.videoEncoder },
                        set: { store.selectVideoEncoder($0) }
                    )) {
                        ForEach(store.availableVideoEncoders) { encoder in
                            Text(shortEncoderName(encoder)).tag(encoder)
                        }
                    }
                    .labelsHidden()
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("系統資源").font(.subheadline)
                    Picker("系統資源", selection: $store.settings.resourceUsageMode) {
                        ForEach(ResourceUsageMode.allCases) { mode in
                            Text(shortResourceMode(mode)).tag(mode)
                        }
                    }
                    .labelsHidden()
                }
                if store.settings.videoEncoder == .hevcVideoToolbox {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("同時轉檔").font(.subheadline)
                        Picker("同時轉檔", selection: $store.settings.parallelJobs) {
                            ForEach(ParallelJobOption.allCases) { option in
                                Text(option == .automatic ? "自動" : option.label).tag(option)
                            }
                        }
                        .labelsHidden()
                    }
                }
            }

            advancedSettingsGroup("影格處理") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("影格率").font(.subheadline)
                    Picker("影格率", selection: $store.settings.frameRate) {
                        ForEach(FrameRateOption.allCases) { rate in Text(rate.rawValue).tag(rate) }
                    }
                    .labelsHidden()
                }
                Text("保持來源會保留原始影格時間；交錯影格會自動去交錯。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if store.settings.videoEncoder == .hevcX265 {
                advancedSettingsGroup("畫面調整") {
                    advancedSettingsToggle("啟用畫面調整", isOn: Binding(
                        get: { store.settings.frameEffects?.enabled == true },
                        set: { var effects = store.settings.frameEffects ?? VideoFrameEffects(); effects.enabled = $0; store.settings.frameEffects = effects }
                    ))
                    if store.settings.frameEffects?.enabled == true {
                        effectSlider("曝光（EV）", keyPath: \.exposure, range: -5...5, step: 0.1)
                        effectSlider("對比", keyPath: \.contrast, range: 0...3, step: 0.05)
                        effectSlider("飽和度", keyPath: \.saturation, range: 0...3, step: 0.05)
                        effectSlider("模糊", keyPath: \.blur, range: 0...10, step: 0.1)
                        effectSlider("銳化", keyPath: \.sharpen, range: 0...3, step: 0.05)
                        Button("重設調整") {
                            var effects = VideoFrameEffects(); effects.enabled = true; store.settings.frameEffects = effects
                        }
                    }
                    Text("預設不改變畫面。調色適用標記明確的 Rec.709 SDR；Log／HDR 不自動轉換。調整由 CPU 套用。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            advancedSettingsGroup("檔案處理") {
                advancedSettingsToggle("NAS 輸出先寫入 Mac 本機暫存", isOn: $store.settings.stageNetworkOutputLocally)
                advancedSettingsToggle("保留檔案 Metadata", isOn: $store.settings.preserveMetadata)
            }
        }
        .padding(.top, 12)
        .padding(.bottom, 4)
    }

    private func advancedSettingsGroup<Content: View>(
        _ title: String, @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.subheadline.weight(.semibold))
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))
    }

    private func advancedSettingsToggle(_ title: String, isOn: Binding<Bool>) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Text(title)
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Toggle(title, isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
        }
    }

    private func effectSlider(_ title: String, keyPath: WritableKeyPath<VideoFrameEffects, Double>, range: ClosedRange<Double>, step: Double) -> some View {
        let value = Binding<Double>(
            get: { (store.settings.frameEffects ?? VideoFrameEffects())[keyPath: keyPath] },
            set: { var effects = store.settings.frameEffects ?? VideoFrameEffects(); effects[keyPath: keyPath] = $0; store.settings.frameEffects = effects }
        )
        return VStack(alignment: .leading) {
            HStack {
                Text(title)
                Spacer()
                Text(value.wrappedValue.formatted(.number.precision(.fractionLength(2))))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Slider(value: value, in: range, step: step)
                .accessibilityLabel(title)
        }
    }

    private var isFinishedBatch: Bool {
        guard !store.jobs.isEmpty, !store.isRunning, !store.isScanning else { return false }
        return store.jobs.allSatisfy { $0.state != .ready && $0.state != .compressing && $0.state != .paused }
    }

    private var selectedReadyCount: Int { store.selectedJobs.count }
    private var completedCount: Int { store.jobs.filter { $0.state == .completed }.count }
    private var failedCount: Int { store.jobs.filter { $0.state == .failed }.count }
    private var skippedCount: Int { store.jobs.filter { $0.state == .skipped }.count }
    private var cancelledCount: Int { store.jobs.filter { $0.state == .cancelled }.count }
    private var retryableCount: Int { failedCount + cancelledCount + skippedCount }
    private var processedCount: Int { completedCount + failedCount + skippedCount + cancelledCount }
    private var roleSummary: String { WorkspaceSummary.roles(store.jobs) }

    private var readinessBlocker: ReadinessBlocker? {
        if !store.hasValidOutputDestination || store.hasConflictingOutputDestination { return .outputLocation }
        if !store.settings.validationErrors.isEmpty { return .invalidSettings }
        if !store.canUseSelectedEncoder { return .encoderUnavailable }
        if selectedReadyCount == 0 { return .noSelection }
        return nil
    }

    private var startHelp: String {
        readinessBlocker?.message ?? "開始封存已選取的檔案"
    }

    private var startButtonTitle: String {
        processedCount > 0 ? "繼續處理 \(selectedReadyCount) 個" : "開始處理 \(selectedReadyCount) 個"
    }

    private var readyHeaderTitle: String {
        if cancelledCount > 0 { return "選擇要繼續處理的檔案" }
        if selectedReadyCount == 0 { return "選擇要封存的檔案" }
        return "\(selectedReadyCount) 個檔案已準備完成"
    }

    private var processingTitle: String {
        let total = max(1, store.jobs.filter(\.isSelected).count)
        return "正在處理第 \(min(total, processedCount + 1))／\(total) 個"
    }

    private var completionSubtitle: String {
        var parts: [String] = []
        if completedCount > 0 { parts.append("\(completedCount) 個完成") }
        if skippedCount > 0 { parts.append("\(skippedCount) 個略過") }
        if failedCount > 0 { parts.append("\(failedCount) 個失敗") }
        if cancelledCount > 0 { parts.append("\(cancelledCount) 個已停止") }
        if store.completedSavingsBytes > 0 { parts.append("節省 \(ByteFormatter.string(store.completedSavingsBytes))") }
        return parts.joined(separator: " · ")
    }

    private var outputSummary: String {
        switch store.outputStrategy {
        case .alongside: return "原專案旁"
        case .centralized: return store.centralizedOutputFolder?.lastPathComponent ?? "尚未選擇"
        }
    }

    private var recipeDescription: String {
        switch store.settings.qualityRecipe {
        case .highQuality:
            return "相機母檔保留原始解析度與可用的 10-bit；影片使用 x265 CRF 18，WAV 使用無損 WavPack；RAW 相片轉輕度有損 DNG（distance 0.2，保留 RAW 後製能力，至少縮小 5%）。"
        case .balanced:
            return "在畫質、時間與空間之間取得平衡；相機母檔最高 1080p、x265 CRF 20，完成片使用 CRF 22；RAW 相片轉有損 DNG（distance 0.5，保留 RAW 後製能力，至少縮小 5%）。"
        case .spaceSaver:
            return "使用較強壓縮以節省最多空間；相機母檔最高 1080p、x265 CRF 24；RAW 相片轉較強有損 DNG（distance 1.0，保留 RAW 後製能力，至少縮小 5%）。"
        }
    }

    private func shortRecipeName(_ recipe: EncodingRecipe) -> String {
        switch recipe {
        case .highQuality: return "最高畫質"
        case .balanced: return "平衡（建議）"
        case .spaceSaver: return "最小檔案"
        }
    }

    private func shortEncoderName(_ encoder: VideoEncoder) -> String {
        switch encoder {
        case .hevcVideoToolbox: return "HEVC · Apple 硬體"
        case .hevcX265: return "HEVC · x265"
        case .h264X264: return "H.264 · x264"
        case .av1SVT: return "AV1 · SVT"
        }
    }

    private func shortResourceMode(_ mode: ResourceUsageMode) -> String {
        switch mode {
        case .responsive: return "低干擾"
        case .balanced: return "全速平衡"
        case .maximum: return "最高速度"
        }
    }

    private func historyIcon(_ state: JobState) -> String {
        switch state {
        case .completed: return "checkmark.circle.fill"
        case .skipped: return "forward.circle.fill"
        case .failed: return "xmark.octagon.fill"
        case .cancelled: return "stop.circle.fill"
        default: return "clock"
        }
    }

    private func historyColor(_ state: JobState) -> Color {
        switch state {
        case .completed: return .green
        case .skipped: return .orange
        case .failed: return .red
        default: return .secondary
        }
    }

    private func chooseCentralizedOutput() {
        store.outputStrategy = .centralized
        store.chooseCentralizedOutputFolder()
    }
}

private extension View {
    @ViewBuilder
    func hidingWindowToolbarBackground() -> some View {
        if #available(macOS 15.0, *) {
            toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        } else {
            toolbarBackground(.hidden, for: .windowToolbar)
        }
    }
}

private enum SidebarPage: Hashable {
    case workspace
    case history
    case about
}

private enum ReadinessBlocker: Equatable {
    case outputLocation
    case invalidSettings
    case encoderUnavailable
    case noSelection

    var title: String {
        switch self {
        case .outputLocation: return "請選擇有效的輸出位置"
        case .invalidSettings: return "有設定需要修正"
        case .encoderUnavailable: return "目前編碼器無法使用"
        case .noSelection: return "尚未選取檔案"
        }
    }

    var message: String {
        switch self {
        case .outputLocation: return "集中輸出需要指定資料夾，且不能與來源相同。"
        case .invalidSettings: return "開啟設定以檢查不相容的選項。"
        case .encoderUnavailable: return "請重新複製完整 App 以修復內建編碼工具，或改用可用的 Apple 硬體編碼器。"
        case .noSelection: return "請至少選取一個等待處理的檔案。"
        }
    }

    var icon: String { self == .noSelection ? "info.circle.fill" : "exclamationmark.triangle.fill" }
    var color: Color { self == .noSelection ? .blue : .orange }
}
