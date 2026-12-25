import SwiftUI

// Project identity, rather than its name, keeps same-name source folders separate.
struct WorkspaceFileItem: Identifiable {
  let id: UUID
  let name: String
  let sourceID: UUID
  let job: VideoJob?
  let files: [WorkspaceFileItem]
  var isProject: Bool { job == nil }
  var kind: String { job?.mediaRole.conciseLabel ?? "\(files.count) 個檔案" }
  var bytes: Int64 { job?.originalBytes ?? files.reduce(0) { $0 + $1.bytes } }
  var status: String {
    if let job { return job.state.label }
    let completed = files.filter { $0.job?.state == .completed }.count
    if completed == files.count { return "已完成" }
    if files.allSatisfy({ $0.job?.state == .ready }) { return "等待處理" }
    if files.contains(where: { $0.job?.state == .compressing }) {
      return "處理中 \(completed)／\(files.count)"
    }
    if files.contains(where: { $0.job?.state == .failed }) { return "有失敗項目" }
    return "已完成 \(completed)／\(files.count)"
  }
  static func grouped(_ jobs: [VideoJob]) -> [WorkspaceFileItem] {
    Dictionary(grouping: jobs, by: \.sourceFolderID).map { id, jobs in
      WorkspaceFileItem(
        id: id, name: jobs[0].sourceDisplayName, sourceID: id, job: nil,
        files: jobs.sorted {
          $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending
        }.map {
          WorkspaceFileItem(id: $0.id, name: $0.displayName, sourceID: id, job: $0, files: [])
        })
    }.sorted {
      let comparison = $0.name.localizedStandardCompare($1.name)
      return comparison == .orderedSame
        ? $0.id.uuidString < $1.id.uuidString : comparison == .orderedAscending
    }
  }
}

extension MediaRole {
  var conciseLabel: String {
    switch self {
    case .cameraOriginal: return "相機母檔"
    case .finishedVideo: return "完成影片"
    case .generalVideo: return "一般影片"
    case .audioMaster: return "音訊母檔"
    case .compressedAudio: return "已壓縮音訊"
    case .metadataSidecar: return "側錄與色彩設定"
    case .image: return "圖片"
    case .projectFile: return "專案附件"
    }
  }
}

enum WorkspaceSummary {
  static func roles(_ jobs: [VideoJob]) -> String {
    let categories: [(String, Set<MediaRole>)] = [
      ("相機母檔", [.cameraOriginal]), ("完成影片", [.finishedVideo]),
      ("一般影片", [.generalVideo]), ("音訊", [.audioMaster, .compressedAudio]),
      ("圖片", [.image]), ("附件", [.metadataSidecar, .projectFile]),
    ]
    return categories.compactMap { name, roles in
      let count = jobs.filter { roles.contains($0.mediaRole) }.count
      return count > 0 ? "\(count) 個\(name)" : nil
    }.joined(separator: "、")
  }
}

struct WorkspaceFilesView: View {
  @EnvironmentObject private var store: CompressorStore
  @Binding var selection: Set<UUID>
  @State private var sortOrder = [KeyPathComparator(\WorkspaceFileItem.name)]

  @State private var groups: [WorkspaceFileItem] = []
  @State private var jobIndices: [UUID: Int] = [:]

  private var isLocked: Bool { store.isRunning || store.isScanning || store.isRelinking }
  private var selectedFiles: [VideoJob] {
    selection.compactMap { id in
      guard let index = jobIndices[id], store.jobs.indices.contains(index), store.jobs[index].id == id else { return nil }
      return store.jobs[index]
    }
  }

  var body: some View {
    WorkspaceQueueFiles(groups: groups, selection: $selection, sortOrder: $sortOrder) { item in
      let eligible = isLocked ? [] : eligibleJobs(for: item)
      let hasEligible = item.job.map { $0.state == .ready } ?? item.files.contains { $0.job?.state == .ready }
      Toggle(
        "",
        isOn: Binding(
          get: {
            if isLocked {
              return item.job?.isSelected ?? item.files.allSatisfy { $0.job?.isSelected == true }
            }
            return !eligible.isEmpty && eligible.allSatisfy(\.isSelected)
          },
          set: { value in
            guard !isLocked else { return }
            var jobs = store.jobs
            let ids = Set(eligible.map(\.id))
            for index in jobs.indices where ids.contains(jobs[index].id) && jobs[index].state == .ready {
              jobs[index].isSelected = value
            }
            store.jobs = jobs
          }
        )
      )
      .toggleStyle(.checkbox).labelsHidden()
      .disabled(isLocked || !hasEligible)
      .opacity(hasEligible ? 1 : 0)
      .accessibilityLabel("封存\(item.name)")
    } statusCell: { item in
      if let job = item.job, job.state == .compressing || job.state == .paused {
        if let progress = store.liveProgress(for: job.id) {
          LiveFileProgress(progress: progress)
        } else {
          Text("\(Int(job.progress * 100))%").font(.caption.monospacedDigit())
        }
      } else {
        Text(item.status).foregroundStyle(item.job?.state == .failed ? .red : .secondary)
      }
    } selectionMenu: { ids in
      let fileIDs = resolvedFileIDs(ids)
      let retryIDs = Set(
        store.jobs.filter { fileIDs.contains($0.id) && $0.state.canRequeue }.map(\.id))
      if !retryIDs.isEmpty {
        Button("重新加入隊列", systemImage: "text.badge.plus") {
          if store.requeueJobs(ids: retryIDs) { selection = retryIDs }
        }.disabled(isLocked)
      }
      if let job = store.jobs.first(where: { fileIDs.contains($0.id) }) {
        Button("在 Finder 顯示來源") {
          NSWorkspace.shared.activateFileViewerSelecting([job.sourceURL])
        }
      }
    } details: {
      if let job = selectedFiles.first, selectedFiles.count == 1 {
        WorkspaceQueueFileDetail(
          name: job.displayName,
          metadata: [job.mediaRole.conciseLabel, job.dimensionsText == "—" ? nil : job.dimensionsText,
                     job.durationText == "—" ? nil : job.durationText].compactMap { $0 }.joined(separator: " · "),
          path: job.relativePath,
          specification: SmartCompressionPlanner.plan(for: job, baseSettings: store.settings).specificationSummary
        ) {
          if job.state == .compressing, let progress = store.liveProgress(for: job.id) {
            LiveFileMessage(progress: progress, initialMessage: job.message)
          } else if let message = job.message, !message.isEmpty {
            WorkspaceQueueJobMessage(text: message, failed: job.state == .failed)
          }
        }
      } else if selectedFiles.count > 1 {
        WorkspaceQueueSelectionDetail(count: selectedFiles.count, bytes: selectedFiles.reduce(0) { $0 + $1.originalBytes })
      }
    }
    .onReceive(store.workspaceRows) { rebuildRows($0) }
    .onChange(of: sortOrder) { _, _ in rebuildRows(store.jobs) }
  }

  private func eligibleJobs(for item: WorkspaceFileItem) -> [VideoJob] {
    (item.job.map { [$0] } ?? item.files.compactMap(\.job)).filter { $0.state == .ready }
  }

  private func rebuildRows(_ jobs: [VideoJob]) {
    jobIndices = Dictionary(uniqueKeysWithValues: jobs.enumerated().map { ($0.element.id, $0.offset) })
    groups = WorkspaceFileItem.grouped(jobs).sorted(using: sortOrder).map { group in
      WorkspaceFileItem(id: group.id, name: group.name, sourceID: group.sourceID,
        job: nil, files: group.files.sorted(using: sortOrder))
    }
  }

  private func resolvedFileIDs(_ ids: Set<UUID>) -> Set<UUID> {
    ids.union(groups.filter { ids.contains($0.id) }.flatMap { $0.files.map(\.id) })
  }
}


protocol WorkspaceQueueRow: Identifiable where ID == UUID {
  var name: String { get }
  var kind: String { get }
  var bytes: Int64 { get }
  var status: String { get }
  var isProject: Bool { get }
  var indented: Bool { get }
  var symbol: String { get }
  var relativePath: String { get }
  var files: [Self] { get }
}

extension WorkspaceFileItem: WorkspaceQueueRow {
  var indented: Bool { !isProject }
  var symbol: String { job?.mediaRole.systemImage ?? "folder.fill" }
  var relativePath: String { job?.relativePath ?? name }
}

struct WorkspaceQueueFiles<Row: WorkspaceQueueRow, Checkbox: View, Status: View, Menu: View, Details: View>: View {
  let groups: [Row]
  @Binding var selection: Set<UUID>
  @Binding var sortOrder: [KeyPathComparator<Row>]
  @ViewBuilder let checkbox: (Row) -> Checkbox
  @ViewBuilder let statusCell: (Row) -> Status
  @ViewBuilder let selectionMenu: (Set<UUID>) -> Menu
  @ViewBuilder let details: () -> Details
  @State private var collapsedProjects: Set<UUID> = []

  var body: some View {
    VStack(spacing: 0) {
      GeometryReader { geometry in
        Table(of: Row.self, selection: $selection, sortOrder: $sortOrder) {
          TableColumn("") { checkbox($0) }.width(22)
          TableColumn("名稱", value: \.name) { item in
            WorkspaceTaskName(name: item.name, symbol: item.symbol, path: item.relativePath,
                              isProject: item.isProject, indented: item.indented,
                              collapsed: collapsedProjects.contains(item.id)) {
              if collapsedProjects.contains(item.id) { collapsedProjects.remove(item.id) }
              else { collapsedProjects.insert(item.id) }
            }
          }.width(min: 140, ideal: geometry.size.width < 800 ? 190 : 320)
          TableColumn("類型", value: \.kind) { item in
            Text(item.kind).foregroundStyle(.secondary)
          }.width(min: 85, ideal: 98)
          TableColumn("容量", value: \.bytes) { item in
            Text(item.bytes < 0 ? "—" : ByteFormatter.string(item.bytes)).monospacedDigit()
          }.width(min: 75, ideal: 88)
          TableColumn("狀態", value: \.status) { statusCell($0) }.width(min: 85, ideal: 110)
        } rows: {
          ForEach(groups) { group in
            TableRow(group)
            if !collapsedProjects.contains(group.id) {
              ForEach(group.files) { TableRow($0) }
            }
          }
        }
        .contextMenu(forSelectionType: UUID.self) { selectionMenu($0) }
      }
      details()
    }
  }
}

struct WorkspaceQueueFileDetail<Message: View>: View {
  let name: String
  let metadata: String
  let path: String
  let specification: String?
  @ViewBuilder let message: () -> Message

  var body: some View {
    VStack(spacing: 0) {
      Divider()
      VStack(alignment: .leading, spacing: 6) {
        HStack {
          Text(name).font(.callout.weight(.semibold)).lineLimit(1)
          Spacer()
          Text(metadata).font(.caption).foregroundStyle(.secondary)
        }
        Text("專案內位置：\(path)")
          .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
        if let specification, !specification.isEmpty {
          Text(specification).font(.caption).lineLimit(2)
        }
        message()
      }
      .textSelection(.enabled)
      .padding(.horizontal, 20).padding(.vertical, 12)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(Color(nsColor: .windowBackgroundColor))
    }
  }
}

struct WorkspaceQueueSelectionDetail: View {
  let count: Int
  let bytes: Int64?

  var body: some View {
    Divider()
    let size = bytes.map { " · \(ByteFormatter.string($0))" } ?? ""
    Text("已選取 \(count) 個檔案\(size)")
      .font(.caption).foregroundStyle(.secondary)
      .padding(12).frame(maxWidth: .infinity, alignment: .leading)
  }
}

struct WorkspaceQueueJobMessage: View {
  let text: String
  let failed: Bool

  var body: some View {
    Text(text).font(.caption).foregroundStyle(failed ? .red : .secondary).lineLimit(2)
  }
}

struct WorkspaceQueueToolbar<Actions: View>: View {
  @ViewBuilder let actions: () -> Actions

  var body: some View {
    ArchiveToolbar {
      HStack(spacing: 12, content: actions)
        .applyingGlassButtonStyle()
    }
    .padding(.horizontal, 20)
    .frame(height: 52)
    .archiveBar()
  }
}

struct WorkspaceQueueReadyHeader<Actions: View, Notice: View>: View {
  let title: String
  let subtitle: String
  @ViewBuilder let actions: () -> Actions
  @ViewBuilder let notice: () -> Notice

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(alignment: .top) {
        PageHeading(title: title, subtitle: subtitle)
        HStack(content: actions)
      }
      notice()
    }
    .padding(20)
  }
}

struct WorkspaceQueueCompletionHeader<Actions: View>: View {
  let needsAttention: Bool
  let summary: String
  @ViewBuilder let actions: () -> Actions

  var body: some View {
    HStack(spacing: 14) {
      Image(systemName: needsAttention ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
        .font(.title2)
        .foregroundStyle(needsAttention ? .orange : .green)
      VStack(alignment: .leading, spacing: 4) {
        Text(needsAttention ? "已完成，但有項目需要處理" : "壓縮完成").font(.headline)
        Text(summary).font(.callout).foregroundStyle(.secondary)
      }
      Spacer(minLength: 0)
      actions()
    }
    .padding(20)
  }
}

struct WorkspaceQueueProgressHeader: View {
  let title: String
  let current: String
  let progress: Double
  let paused: Bool
  let remainingTime: String?

  var body: some View {
    HStack(spacing: 14) {
      Image(systemName: paused ? "pause.circle.fill" : "arrow.triangle.2.circlepath")
        .font(.title2)
        .foregroundStyle(paused ? Color.orange : Color.accentColor)
      VStack(alignment: .leading, spacing: 4) {
        Text(title).font(.headline)
        Text(current).font(.callout).foregroundStyle(.secondary).lineLimit(1)
      }
      Spacer(minLength: 8)
      VStack(alignment: .trailing, spacing: 5) {
        Text("\(Int((min(1, max(0, progress)) * 100).rounded()))%").font(.headline.monospacedDigit())
        ProgressView(value: progress).accessibilityLabel("批次封存進度")
        if paused {
          Text("剩餘時間會在繼續後更新").font(.caption).foregroundStyle(.secondary)
        } else if let remainingTime {
          Label(remainingTime, systemImage: "clock").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        } else {
          Text("正在計算剩餘時間…").font(.caption).foregroundStyle(.secondary)
        }
      }
      .frame(minWidth: 95, idealWidth: 220, maxWidth: 220)
    }
    .padding(20)
  }
}

private struct LiveFileProgress: View {
  @ObservedObject var progress: ArchiveJobProgress

  var body: some View {
    WorkspaceTaskProgress(fraction: progress.fraction)
  }
}

struct WorkspaceTaskProgress: View {
  let fraction: Double

  var body: some View {
    HStack(spacing: 6) {
      ProgressView(value: fraction).frame(minWidth: 45)
      Text(fraction, format: .percent.precision(.fractionLength(0))).font(.caption.monospacedDigit())
    }
  }
}

struct WorkspaceTaskName: View {
  let name: String
  let symbol: String
  let path: String
  let isProject: Bool
  let indented: Bool
  let collapsed: Bool
  let toggleProject: () -> Void

  var body: some View {
    HStack(spacing: 6) {
      if isProject {
        Button(action: toggleProject) {
          Image(systemName: collapsed ? "chevron.right" : "chevron.down")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .frame(width: 14, height: 20)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(collapsed ? "展開" : "收合")\(name)")
      } else if indented {
        Color.clear.frame(width: 14, height: 1)
      }
      Label(name, systemImage: symbol)
        .fontWeight(isProject ? .semibold : .regular)
        .lineLimit(1)
        .help(path)
    }
  }
}

private struct LiveFileMessage: View {
  @ObservedObject var progress: ArchiveJobProgress
  let initialMessage: String?

  var body: some View {
    Text(progress.message ?? initialMessage ?? "")
      .font(.caption)
      .foregroundStyle(.secondary)
      .lineLimit(2)
  }
}
