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
  @State private var collapsedProjects: Set<UUID> = []
  @State private var sortOrder = [KeyPathComparator(\WorkspaceFileItem.name)]

  private var groups: [WorkspaceFileItem] {
    WorkspaceFileItem.grouped(store.jobs).sorted(using: sortOrder)
  }
  private var isLocked: Bool { store.isRunning || store.isScanning || store.isRelinking }
  private var selectedFiles: [VideoJob] { store.jobs.filter { selection.contains($0.id) } }

  var body: some View {
    VStack(spacing: 0) {
      GeometryReader { geometry in
        Table(of: WorkspaceFileItem.self, selection: $selection, sortOrder: $sortOrder) {
          TableColumn("") { item in
            let ids = eligibleIDs(for: item)
            Toggle(
              "",
              isOn: Binding(
                get: {
                  !ids.isEmpty && store.jobs.filter { ids.contains($0.id) }.allSatisfy(\.isSelected)
                },
                set: { value in
                  guard !isLocked else { return }
                  for index in store.jobs.indices where ids.contains(store.jobs[index].id) {
                    store.jobs[index].isSelected = value
                  }
                }
              )
            )
            .toggleStyle(.checkbox).labelsHidden()
            .disabled(isLocked || ids.isEmpty)
            .opacity(ids.isEmpty ? 0 : 1)
            .accessibilityLabel("封存\(item.name)")
          }.width(22)
          TableColumn("名稱", value: \.name) { item in
            HStack(spacing: 6) {
              if item.isProject {
                Button {
                  if collapsedProjects.contains(item.id) {
                    collapsedProjects.remove(item.id)
                  } else {
                    collapsedProjects.insert(item.id)
                  }
                } label: {
                  Image(systemName: collapsedProjects.contains(item.id) ? "chevron.right" : "chevron.down")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 14, height: 20)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(collapsedProjects.contains(item.id) ? "展開" : "收合")\(item.name)")
              } else {
                Color.clear.frame(width: 14, height: 1)
              }
              Label(item.name, systemImage: item.job?.mediaRole.systemImage ?? "folder.fill")
                .fontWeight(item.isProject ? .semibold : .regular)
                .lineLimit(1)
                .help(item.job?.relativePath ?? item.name)
            }
          }.width(
            min: 140, ideal: geometry.size.width < 800 ? 190 : 320,
            max: nil)
          TableColumn("類型", value: \.kind) { item in
            Text(item.kind).foregroundStyle(.secondary)
          }.width(min: 85, ideal: 98)
          TableColumn("容量", value: \.bytes) { item in
            Text(ByteFormatter.string(item.bytes)).monospacedDigit()
          }.width(min: 75, ideal: 88)
          TableColumn("狀態", value: \.status) { item in
            if let job = item.job, job.state == .compressing || job.state == .paused {
              HStack(spacing: 6) {
                ProgressView(value: job.progress).frame(minWidth: 45)
                Text("\(Int(job.progress * 100))%")
                  .font(.caption.monospacedDigit())
              }
            } else {
              Text(item.status).foregroundStyle(item.job?.state == .failed ? .red : .secondary)
            }
          }.width(min: 85, ideal: 110)
        } rows: {
          ForEach(groups) { group in
            TableRow(group)
            if !collapsedProjects.contains(group.id) {
              ForEach(group.files.sorted(using: sortOrder)) { TableRow($0) }
            }
          }
        }
        .contextMenu(forSelectionType: UUID.self) { ids in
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
        }
      }
      if let job = selectedFiles.first, selectedFiles.count == 1 {
        Divider()
        VStack(alignment: .leading, spacing: 6) {
          HStack {
            Text(job.displayName).font(.callout.weight(.semibold)).lineLimit(1)
            Spacer()
            Text(
              [
                job.mediaRole.conciseLabel, job.dimensionsText == "—" ? nil : job.dimensionsText,
                job.durationText == "—" ? nil : job.durationText,
              ].compactMap { $0 }.joined(separator: " · ")
            )
            .font(.caption).foregroundStyle(.secondary)
          }
          Text("專案內位置：\(job.relativePath)")
            .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
          Text(
            SmartCompressionPlanner.plan(for: job, baseSettings: store.settings)
              .specificationSummary
          )
          .font(.caption).lineLimit(2)
          if let message = job.message, !message.isEmpty {
            Text(message).font(.caption).foregroundStyle(job.state == .failed ? .red : .secondary)
              .lineLimit(2)
          }
        }
        .textSelection(.enabled)
        .padding(.horizontal, 20).padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .windowBackgroundColor))
      } else if selectedFiles.count > 1 {
        Divider()
        Text(
          "已選取 \(selectedFiles.count) 個檔案 · \(ByteFormatter.string(selectedFiles.reduce(0) { $0 + $1.originalBytes }))"
        )
        .font(.caption).foregroundStyle(.secondary)
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
      }
    }
  }

  private func eligibleIDs(for item: WorkspaceFileItem) -> Set<UUID> {
    let ids = item.isProject ? Set(item.files.map(\.id)) : [item.id]
    return Set(store.jobs.filter { ids.contains($0.id) && $0.state == .ready }.map(\.id))
  }
  private func resolvedFileIDs(_ ids: Set<UUID>) -> Set<UUID> {
    ids.union(groups.filter { ids.contains($0.id) }.flatMap { $0.files.map(\.id) })
  }
}
