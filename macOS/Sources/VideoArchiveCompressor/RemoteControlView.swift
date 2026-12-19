import SwiftUI
import UniformTypeIdentifiers

struct RemoteControlView: View {
    @EnvironmentObject private var remote: RemoteControl
    @State private var selection: UUID?
    @State private var showsPairing = false
    @State private var showsHosting = false
    @State private var drafts: [UUID: RemoteDraft] = [:]
    @State private var pendingForget: RemotePeer?


    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("遠端操控").font(.title2.weight(.semibold))
                Spacer(minLength: 4)
                Button {
                    showsHosting = true
                } label: {
                    Label(remote.enabled ? "本機接收中" : "接收連線", systemImage: remote.enabled ? "dot.radiowaves.left.and.right" : "network")
                }
                .applyingGlassButtonStyle()
                .help("管理這台 Mac 的接收連線")
                if !remote.peers.isEmpty {
                    Button("配對裝置", systemImage: "plus") { showsPairing = true }
                        .applyingGlassButtonStyle()
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 30)
            .padding(.bottom, 12)
            Divider()
            if remote.peers.isEmpty {
                ContentUnavailableView {
                    Label("尚未配對裝置", systemImage: "desktopcomputer")
                } description: {
                    Text("在另一台裝置開啟接收連線，再用該裝置的 IP 和 PIN 配對。")
                } actions: {
                    Button("配對裝置…", systemImage: "plus") { showsPairing = true }
                        .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .padding(.top, 22)
            } else {
                HSplitView {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("已配對裝置")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 14)
                        List(selection: $selection) {
                            ForEach(remote.peers) { peer in
                                HStack(spacing: 9) {
                                    Image(systemName: "desktopcomputer")
                                        .font(.system(size: 16, weight: .medium))
                                        .foregroundStyle(Color.accentColor)
                                        .frame(width: 24, height: 26)
                                        .accessibilityHidden(true)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(peer.name).fontWeight(.medium).lineLimit(1)
                                        let online = remote.peerConnections[peer.id]
                                        HStack(spacing: 4) {
                                            Circle().fill(online == true ? Color.green : Color.secondary)
                                                .frame(width: 5, height: 5)
                                                .accessibilityHidden(true)
                                            Text(online == true ? "已連線" : online == false ? "離線" : "檢查中…")
                                        }
                                        .font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer(minLength: 2)
                                    Button {
                                        pendingForget = peer
                                    } label: {
                                        Image(systemName: "ellipsis.circle")
                                            .frame(width: 24, height: 24)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.borderless)
                                    .help("忘記此裝置…")
                                    .accessibilityLabel("忘記 \(peer.name)")
                                }
                                .padding(.vertical, 3)
                                .accessibilityElement(children: .contain)
                                .tag(peer.id)
                            }
                        }
                        .listStyle(.sidebar)
                    }
                    .padding(.top, 12)
                    .frame(minWidth: 140, idealWidth: 170, maxWidth: 220, maxHeight: .infinity)
                    if let peer = remote.peers.first(where: { $0.id == selection }) {
                        RemoteDeviceDetail(peer: peer, draft: Binding(
                            get: { drafts[peer.id] ?? RemoteDraft() },
                            set: { drafts[peer.id] = $0 }
                        ))
                        .id(peer.id)
                        .frame(minWidth: 325, maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ContentUnavailableView("選擇裝置", systemImage: "desktopcomputer")
                            .frame(minWidth: 325, maxHeight: .infinity)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear { if selection == nil { selection = remote.peers.first?.id } }
        .sheet(isPresented: $showsPairing) {
            RemotePairingSheet { peer in selection = peer.id }
        }
        .sheet(isPresented: $showsHosting) { RemoteHostingSheet() }
        .task {
            while !Task.isCancelled {
                await remote.refreshPeerConnections()
                do { try await Task.sleep(for: .seconds(3)) }
                catch { break }
            }
        }
        .alert("忘記此裝置？", isPresented: Binding(
            get: { pendingForget != nil }, set: { if !$0 { pendingForget = nil } }
        )) {
            Button("取消", role: .cancel) {}
            if let peer = pendingForget {
                Button(role: .destructive) {
                    remote.forget(peer)
                    drafts[peer.id] = nil
                    if selection == peer.id { selection = remote.peers.first?.id }
                } label: {
                    Text(verbatim: "忘記 \(peer.name)")
                }
            }
        }
        .alert("遠端操控", isPresented: Binding(
            get: { remote.error != nil }, set: { if !$0 { remote.error = nil } }
        )) {
            Button("好") { remote.error = nil }
        } message: {
            Text(remote.error ?? "")
        }
    }
}

private struct RemotePairingSheet: View {
    @EnvironmentObject private var remote: RemoteControl
    @Environment(\.dismiss) private var dismiss
    @State private var ip = ""
    @State private var pin = ""
    @State private var busy = false
    @State private var error: String?
    let paired: (RemotePeer) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("配對裝置").font(.title2.weight(.semibold))
            Text("請在要控制的裝置開啟「接收連線」，再輸入該裝置的 IP 和 PIN。")
                .foregroundStyle(.secondary)
            Form {
                TextField("IP 位址", text: $ip, prompt: Text("例如 192.168.1.20"))
                SecureField("六位數 PIN", text: $pin)
            }
            .disabled(busy)
            if let error { Text(error).foregroundStyle(.red).accessibilityLabel(error) }
            HStack {
                if busy { ProgressView("正在驗證 PIN…").controlSize(.small) }
                Spacer()
                Button("取消", role: .cancel) { dismiss() }.disabled(busy)
                Button("配對") {
                    busy = true
                    error = nil
                    Task {
                        defer { busy = false }
                        do {
                            paired(try await remote.pair(ip: ip, pin: pin))
                            dismiss()
                        } catch {
                            self.error = error.localizedDescription
                        }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(busy || ip.isEmpty || pin.utf8.count != 6)
            }
        }
        .padding(24)
        .frame(width: 510)
        .interactiveDismissDisabled(busy)
    }
}

private struct RemoteHostingSheet: View {
    @EnvironmentObject private var remote: RemoteControl
    @Environment(\.dismiss) private var dismiss
    @State private var pendingRevoke: RemoteClient?
    @State private var preparing = false
    @State private var name = ""
    @State private var nameError: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "dot.radiowaves.left.and.right")
                    .font(.title2.weight(.medium))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 42, height: 42)
                    .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 11))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("接收遠端連線").font(.title2.weight(.semibold))
                    Text("管理其他裝置如何連線至這台 Mac。").foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(20)
            Divider()
            Form {
                Section("這台 Mac") {
                    LabeledContent("裝置名稱") {
                        TextField("裝置名稱", text: $name)
                            .labelsHidden().textFieldStyle(.roundedBorder)
                            .frame(minWidth: 180, idealWidth: 220)
                            .onSubmit(saveName)
                        Button("儲存", action: saveName)
                            .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || name == remote.deviceName)
                    }
                    if let nameError { Text(nameError).foregroundStyle(.red) }
                }
                Section("接收連線") {
                    LabeledContent("狀態") {
                        Label(remote.enabled ? "接收中" : "已關閉", systemImage: remote.enabled ? "circle.fill" : "circle")
                            .foregroundStyle(remote.enabled ? Color.green : Color.secondary)
                    }
                    if remote.enabled {
                        LabeledContent("IP 位址", value: Self.addresses).textSelection(.enabled)
                        LabeledContent("配對 PIN") {
                            Text(remote.pairingCode)
                                .font(.title3.weight(.semibold).monospacedDigit())
                                .textSelection(.enabled)
                        }
                        Text("PIN 每十分鐘更新。已配對的裝置可繼續連線。")
                            .font(.callout).foregroundStyle(.secondary)
                    } else if preparing {
                        HStack(alignment: .top, spacing: 9) {
                            Image(systemName: "lock.shield").foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                            Text("請允許區域網路連線，並在系統設定的「完整磁碟存取權」允許此 App。若系統要求重新開啟 App，請依提示操作。")
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        ControlGroup {
                            Button("區域網路設定…") { RemoteHostPermissions.openSettings("Privacy_LocalNetwork") }
                            Button("完整磁碟存取權…") { RemoteHostPermissions.openSettings("Privacy_AllFiles") }
                        }
                    }
                }
                Section("已授權裝置") {
                    if remote.clients.isEmpty {
                        Text("尚無裝置配對到這台 Mac。").foregroundStyle(.secondary)
                    }
                    ForEach(remote.clients) { client in
                        LabeledContent {
                            Button("撤銷…", role: .destructive) { pendingRevoke = client }
                        } label: {
                            Label(client.name, systemImage: "desktopcomputer").lineLimit(1)
                        }
                    }
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                if remote.enabled {
                    Button("停止接收連線") { remote.stop(); preparing = false }
                } else if preparing {
                    Button("已授權，開始接收") { remote.setEnabled(true) }
                        .applyingProminentGlassButtonStyle()
                } else {
                    Button("準備接收連線") {
                        preparing = true
                        RemoteHostPermissions.prepareLocalNetwork()
                    }
                    .applyingProminentGlassButtonStyle()
                }
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(16)
        }
        .frame(width: 550, height: remote.enabled || preparing ? 530 : 430)
        .onAppear { name = remote.deviceName }
        .confirmationDialog("撤銷遠端存取？", isPresented: Binding(
            get: { pendingRevoke != nil }, set: { if !$0 { pendingRevoke = nil } }
        ), titleVisibility: .visible) {
            if let client = pendingRevoke {
                Button("撤銷 \(client.name)", role: .destructive) { remote.revoke(client) }
            }
        }
        .alert("無法更新遠端連線", isPresented: Binding(
            get: { remote.error != nil }, set: { if !$0 { remote.error = nil } }
        )) {
            Button("好") { remote.error = nil }
        } message: {
            Text(remote.error ?? "")
        }
    }

    private func saveName() {
        do {
            try remote.setHostName(name)
            name = remote.deviceName
            nameError = nil
        } catch { nameError = error.localizedDescription }
    }

    private static var addresses: String {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0 else { return "127.0.0.1" }
        defer { freeifaddrs(interfaces) }
        var addresses: [String] = []
        var current = interfaces
        while let interface = current {
            defer { current = interface.pointee.ifa_next }
            guard let address = interface.pointee.ifa_addr, address.pointee.sa_family == AF_INET,
                  interface.pointee.ifa_flags & UInt32(IFF_UP) != 0,
                  interface.pointee.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count),
                           nil, 0, NI_NUMERICHOST) == 0 {
                addresses.append(String(cString: host))
            }
        }
        return addresses.isEmpty ? "127.0.0.1" : addresses.joined(separator: "、")
    }
}

private struct RemoteDraft {
    var path: String?
    var recipe = "balanced"
    var container = ""
}

private struct RemoteDeviceDetail: View {
    enum Tab: String { case files = "檔案", tasks = "任務" }

    @EnvironmentObject private var remote: RemoteControl
    @State private var tab = Tab.files
    @State private var listing: RemoteDirectory?
    @State private var status: RemoteStatus?
    @State private var filePage = 0
    @State private var selectedFiles: Set<String> = []
    @State private var supportsMultipleSources = false
    @State private var taskPage = 0
    @State private var busy = false
    @State private var live = false
    @State private var taskUpdate = 0
    @State private var statusError: String?
    @State private var actionError: String?
    @State private var showsStart = false
    @State private var pendingStart: RemoteRequest?
    @State private var pendingCancel: UUID?
    @State private var back: [String?] = []
    @State private var forward: [String?] = []
    @State private var fileSort = [KeyPathComparator(\RemoteFile.name)]
    @State private var taskSelection: Set<UUID> = []
    @State private var taskSort = [KeyPathComparator(\RemoteTaskRow.name)]
    @State private var collapsedProjects: Set<UUID> = []
    let peer: RemotePeer
    @Binding var draft: RemoteDraft

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(peer.name).font(.headline).lineLimit(1)
                    Text(peer.ip).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
                Spacer(minLength: 6)
                Picker("裝置內容", selection: $tab) {
                    Text(Tab.files.rawValue).tag(Tab.files)
                    Text(Tab.tasks.rawValue).tag(Tab.tasks)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
                Text(live ? status?.phase ?? "已連線" : statusError == nil ? "連線中…" : "無法連線")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

            }
            if let statusError, !live { Text(statusError).font(.caption).foregroundStyle(.secondary) }
            if let actionError { Text(actionError).font(.callout).foregroundStyle(.red) }
            switch tab {
            case .files: files
            case .tasks: tasks
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: peer.ip) {
            busy = true
            await browse(path: draft.path, page: 0)
            while !Task.isCancelled {
                await refresh()
                do { try await Task.sleep(for: .seconds(2)) }
                catch { break }
            }
        }
        .confirmationDialog("在 \(peer.name) 開始封存？", isPresented: $showsStart, titleVisibility: .visible) {
            Button("開始封存") {
                if let pendingStart { perform(pendingStart) }
                pendingStart = nil
            }
        } message: {
            Text("封存結果會儲存在遠端裝置上。原檔會保留。")
        }
    }

    private var scanPaths: [String] {
        guard let listing else { return [] }
        if selectedFiles.isEmpty { return listing.path.map { [$0] } ?? [] }
        return listing.entries.filter { $0.directory && selectedFiles.contains($0.id) }.map(\.path)
    }

    private var files: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                ControlGroup {
                    Button("上一個位置", systemImage: "chevron.left") { travel(backward: true) }
                        .disabled(back.isEmpty)
                    Button("下一個位置", systemImage: "chevron.right") { travel(backward: false) }
                        .disabled(forward.isEmpty)
                }
                .fixedSize()
                ControlGroup {
                    Button("磁碟與主目錄", systemImage: "externaldrive") { open(nil) }
                        .disabled(listing?.path == nil)
                    Button("上一層", systemImage: "arrow.up") { open(listing?.parent) }
                        .disabled(listing?.path == nil)
                }
                .fixedSize()
                Text(fileBreadcrumbs.last?.name ?? "磁碟與主目錄")
                    .font(.headline).lineLimit(1)
                Spacer(minLength: 0)
                Button("重新載入", systemImage: "arrow.clockwise") { open(listing?.path, page: filePage) }
                    .help("重新載入")
            }
            .labelStyle(.iconOnly)
            .disabled(busy)
            .padding(.bottom, 10)

            Table((listing?.entries ?? []).sorted(using: fileSort), selection: $selectedFiles, sortOrder: $fileSort) {
                TableColumn("名稱", value: \.name) { file in
                    Label {
                        Text(file.name).lineLimit(1)
                    } icon: {
                        Image(systemName: file.symbol)
                            .foregroundStyle(file.directory ? Color.accentColor : Color.secondary)
                    }
                    .help(file.name)
                }.width(min: 135, ideal: 260)
                TableColumn("大小", value: \.sortableBytes) { file in
                    Text(file.bytes.map { ByteFormatter.string($0) } ?? "—")
                        .monospacedDigit().foregroundStyle(.secondary)
                }.width(min: 66, ideal: 82)
                TableColumn("種類", value: \.kind) { file in
                    Text(file.kind).foregroundStyle(.secondary)
                }.width(min: 65, ideal: 100)
                TableColumn("修改日期", value: \.sortableDate) { file in
                    if let date = file.modifiedAt {
                        Text(Date(timeIntervalSince1970: date), format: .dateTime.year().month().day().hour().minute())
                            .foregroundStyle(.secondary)
                    } else {
                        Text("—").foregroundStyle(.secondary)
                    }
                }.width(min: 80, ideal: 133)
            }
            .tableStyle(.inset(alternatesRowBackgrounds: true))
            .contextMenu(forSelectionType: String.self) { ids in
                if let folder = folder(in: ids) {
                    Button("打開資料夾", systemImage: "folder") { open(folder.path) }.disabled(busy)
                }
            } primaryAction: { ids in
                if let folder = folder(in: ids) { open(folder.path) }
            }
            .overlay {
                if listing?.entries.isEmpty == true {
                    Text("此資料夾沒有可顯示的項目").foregroundStyle(.secondary).allowsHitTesting(false)
                } else if listing == nil && busy {
                    ProgressView().controlSize(.small)
                }
            }
            Divider()
            filePathBar
            Divider()
            HStack {
                pageButtons(page: filePage, hasMore: listing?.hasMore == true) { open(listing?.path, page: $0) }
                if !selectedFiles.isEmpty {
                    Text("已選取 \(selectedFiles.count) 個項目").font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Button(scanPaths.count > 1 ? "掃描 \(scanPaths.count) 個資料夾" : "掃描資料夾") {
                    let paths = scanPaths
                    perform(RemoteRequest(operation: .scan, path: paths.first,
                                          paths: paths.count > 1 ? paths : nil), showTasks: true)
                }
                .applyingProminentGlassButtonStyle()
                .disabled(!live || busy || scanPaths.isEmpty || scanPaths.count > 16 ||
                          (scanPaths.count > 1 && !supportsMultipleSources) || status?.canScan != true)
                .help(!supportsMultipleSources && scanPaths.count > 1 ? "請先將主機更新到支援多選掃描的版本。" :
                      "單擊選取，按住 Command 多選，雙擊開啟。")
            }
            .padding(.top, 9)
        }
    }

    private func folder(in ids: Set<String>) -> RemoteFile? {
        guard ids.count == 1 else { return nil }
        return listing?.entries.first { ids.contains($0.id) && $0.directory }
    }

    private var fileBreadcrumbs: [RemotePathComponent] {
        RemotePathComponent.components(of: listing?.path)
    }

    private var filePathBar: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(spacing: 5) {
                    Button { open(nil) } label: {
                        Label("磁碟", systemImage: "externaldrive")
                    }
                    .disabled(listing?.path == nil || busy)
                    ForEach(fileBreadcrumbs) { component in
                        Image(systemName: "chevron.right").font(.caption2).accessibilityHidden(true)
                        Button(component.name) { open(component.path) }
                            .disabled(component.path == listing?.path || busy)
                            .id(component.id)
                    }
                }
                .buttonStyle(.plain)
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
            }
            .scrollIndicators(.hidden)
            .onChange(of: listing?.path, initial: true) { _, _ in
                if let path = fileBreadcrumbs.last?.id { proxy.scrollTo(path, anchor: .trailing) }
            }
            .accessibilityLabel("目前路徑")
        }
    }

    private var tasks: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let status {
                if status.phase == "掃描中" {
                    ProgressView(status.message.isEmpty ? "掃描中…" : status.message).controlSize(.small)
                } else if status.controls.map({ $0.canPause || $0.canResume || $0.canCancel }) == true ||
                            ["封存中", "已暫停", "正在停止"].contains(status.phase) {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Label(status.phase, systemImage: status.phase == "已暫停" ? "pause.circle" : "archivebox")
                                .font(.headline)
                            Spacer()
                            if let time = status.remainingTime { Text(time).foregroundStyle(.secondary) }
                            Text(min(1, max(0, status.progress)), format: .percent.precision(.fractionLength(0)))
                                .monospacedDigit()
                        }
                        ProgressView(value: status.progress).accessibilityLabel("批次封存進度")
                        if !status.message.isEmpty {
                            Text(status.message).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                        if status.controls == nil {
                            Text("更新主機 App 後即可在此控制批次。").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                } else if !status.message.isEmpty {
                    Text(status.message).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            taskTable
            pageButtons(page: taskPage, hasMore: status?.hasMore == true) { page in
                taskPage = page
                taskSelection.removeAll()
                perform(RemoteRequest(operation: .status, page: page))
            }
            if let selection = selectedTask {
                VStack(alignment: .leading, spacing: 4) {
                    Label(selection.name, systemImage: selection.symbol).font(.headline)
                    Text(selection.relativePath).textSelection(.enabled)
                        .lineLimit(2).truncationMode(.middle)
                    if let detail = selection.job?.message, !detail.isEmpty {
                        Text(detail).lineLimit(2)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
            } else if taskSelection.count > 1 {
                Text("已選取 \(taskSelection.count) 個項目").font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            taskActions
        }
    }

    private var taskRows: [RemoteTaskRow] {
        RemoteTaskRow.grouped(status?.jobs ?? []).sorted(using: taskSort)
    }

    private var selectedTask: RemoteTaskRow? {
        guard taskSelection.count == 1 else { return nil }
        return taskRows.lazy.flatMap { [$0] + $0.files }.first { taskSelection.contains($0.id) }
    }

    private var taskTable: some View {
        Table(of: RemoteTaskRow.self, selection: $taskSelection, sortOrder: $taskSort) {
            TableColumn("") { row in
                if let job = row.job {
                    Toggle(isOn: Binding(get: { job.selected }, set: { selected in
                        perform(RemoteRequest(operation: .select, page: taskPage, jobID: job.id, selected: selected))
                    })) { Text(verbatim: "封存\(row.name)") }
                    .toggleStyle(.checkbox).labelsHidden()
                    .disabled(!live || busy || !job.editable)
                }
            }.width(22)
            TableColumn("名稱", value: \.name) { row in
                WorkspaceTaskName(name: row.name, symbol: row.symbol, path: row.relativePath,
                                  isProject: row.job == nil, indented: row.job?.projectId != nil,
                                  collapsed: collapsedProjects.contains(row.id)) {
                    if collapsedProjects.contains(row.id) { collapsedProjects.remove(row.id) }
                    else { collapsedProjects.insert(row.id); taskSelection.subtract(row.files.map(\.id)) }
                }
            }.width(min: 130, ideal: 235)
            TableColumn("類型", value: \.kind) { row in
                Text(row.kind).foregroundStyle(.secondary)
            }.width(min: 65, ideal: 98)
            TableColumn("容量", value: \.bytes) { row in
                Text(row.bytes < 0 ? "—" : ByteFormatter.string(row.bytes)).monospacedDigit()
            }.width(min: 66, ideal: 88)
            TableColumn("狀態", value: \.state) { row in
                if let fraction = row.job?.progress {
                    WorkspaceTaskProgress(fraction: fraction)
                } else {
                    Text(row.state).foregroundStyle(row.job?.failed == true ? Color.red : Color.secondary)
                }
            }.width(min: 75, ideal: 110)
        } rows: {
            ForEach(taskRows) { row in
                TableRow(row)
                if !collapsedProjects.contains(row.id) {
                    ForEach(row.files.sorted(using: taskSort)) { TableRow($0) }
                }
            }
        }
        .tableStyle(.inset(alternatesRowBackgrounds: true))
        .overlay {
            if status?.jobs.isEmpty == true && status?.phase != "掃描中" {
                Text("掃描資料夾後，檔案會顯示在此處。").foregroundStyle(.secondary).allowsHitTesting(false)
            }
        }
    }

    private var taskActions: some View {
        ViewThatFits(in: .horizontal) {
            HStack { archiveOptions; Spacer(); batchButtons }
            VStack(alignment: .leading, spacing: 8) {
                archiveOptions
                HStack { Spacer(); batchButtons }
            }
        }
        .disabled(!live || busy)
    }

    private var archiveOptions: some View {
        HStack {
            Picker("方案", selection: $draft.recipe) {
                Text("最高畫質").tag("quality")
                Text("平衡").tag("balanced")
                Text("最小檔案").tag("small")
                Text("主機的自訂方案").tag("custom")
            }
            Picker("影片格式", selection: $draft.container) {
                Text("依方案").tag("")
                ForEach(OutputContainer.allCases) { Text($0.fileExtension.uppercased()).tag($0.fileExtension) }
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .disabled(status?.canStart != true)
    }

    private var batchButtons: some View {
        HStack {
            if let controls = status?.controls, controls.canPause || controls.canResume || controls.canCancel {
                if controls.canPause {
                    Button("暫停", systemImage: "pause.fill") { control(.pause, run: controls.runId) }
                        .applyingGlassButtonStyle()
                }
                if controls.canResume {
                    Button("繼續", systemImage: "play.fill") { control(.resume, run: controls.runId) }
                        .applyingProminentGlassButtonStyle()
                }
                if controls.canCancel {
                    Button("取消批次…", systemImage: "stop.fill") { pendingCancel = controls.runId }
                        .applyingGlassButtonStyle()
                }
            } else {
                Button("開始封存", systemImage: "play.fill") {
                    pendingStart = RemoteRequest(operation: .start, page: taskPage, recipe: draft.recipe,
                                                 container: draft.container.isEmpty ? nil : draft.container,
                                                 revision: status?.revision)
                    showsStart = true
                }
                .applyingProminentGlassButtonStyle()
                .disabled(status?.canStart != true)
            }
        }
        .fixedSize()
        .confirmationDialog("取消 \(peer.name) 上的批次？", isPresented: Binding(
            get: { pendingCancel != nil }, set: { if !$0 { pendingCancel = nil } }
        ), titleVisibility: .visible) {
            if let run = pendingCancel {
                Button("保留已完成輸出") { control(.cancel, run: run, delete: false) }
                Button("移除本批輸出", role: .destructive) { control(.cancel, run: run, delete: true) }
                Button("返回", role: .cancel) {}
            }
        } message: {
            Text("選擇如何處理已完成的輸出。主機會保護仍需保留的檔案。")
        }
    }

    private func control(_ operation: RemoteRequest.Operation, run: UUID, delete: Bool? = nil) {
        perform(RemoteRequest(operation: operation, page: taskPage, runId: run, deleteGenerated: delete))
    }

    @ViewBuilder
    private func pageButtons(page: Int, hasMore: Bool, go: @escaping (Int) -> Void) -> some View {
        if page > 0 || hasMore {
            HStack {
                Button("上一頁") { go(page - 1) }.disabled(page == 0 || busy)
                Text("第 \(page + 1) 頁").font(.caption)
                Button("下一頁") { go(page + 1) }.disabled(!hasMore || busy)
            }
        }
    }

    private func refresh() async {
        guard !busy else { return }
        let page = taskPage
        let update = taskUpdate
        do {
            let reply = try await remote.send(RemoteRequest(operation: .status, page: page), to: peer)
            guard !busy, !Task.isCancelled, page == taskPage, update == taskUpdate else { return }
            status = reply.status
            supportsMultipleSources = reply.supportsMultipleSources == true
            statusError = nil
            live = true
        } catch {
            guard !busy, !Task.isCancelled, update == taskUpdate else { return }
            statusError = error.localizedDescription
            live = false
        }
    }

    private enum Navigation { case normal, back, forward }

    private func travel(backward: Bool) {
        guard let path = (backward ? back : forward).last else { return }
        open(path, navigation: backward ? .back : .forward)
    }

    private func open(_ path: String?, page: Int = 0, navigation: Navigation = .normal) {
        guard !busy else { return }
        busy = true
        Task { await browse(path: path, page: page, navigation: navigation) }
    }

    private func browse(path: String?, page: Int, navigation: Navigation = .normal) async {
        defer { busy = false }
        do {
            let reply = try await remote.send(RemoteRequest(operation: .browse, path: path, page: page), to: peer)
            guard !Task.isCancelled, let directory = reply.directory else { return }
            let previous = listing?.path
            if directory.path != previous, listing != nil {
                switch navigation {
                case .normal: back.append(previous); forward.removeAll()
                case .back: back.removeLast(); forward.append(previous)
                case .forward: forward.removeLast(); back.append(previous)
                }
            }
            if directory.path != previous || page != filePage { selectedFiles.removeAll() }
            else { selectedFiles.formIntersection(directory.entries.map(\.id)) }
            listing = directory
            draft.path = directory.path
            filePage = page
            actionError = nil
        } catch {
            if !Task.isCancelled { actionError = error.localizedDescription }
        }
    }

    private func perform(_ request: RemoteRequest, showTasks: Bool = false) {
        guard !busy else { return }
        busy = true
        taskUpdate += 1
        actionError = nil
        Task {
            defer { busy = false }
            do {
                status = try await remote.send(request, to: peer).status
                if showTasks { taskPage = 0; taskSelection.removeAll(); collapsedProjects.removeAll(); tab = .tasks }
            } catch {
                actionError = error.localizedDescription
            }
        }
    }
}

private extension RemoteFile {
    var sortableBytes: Int64 { bytes ?? -1 }
    var sortableDate: Double { modifiedAt ?? 0 }
    var fileType: UTType? {
        let suffix = (name as NSString).pathExtension
        return suffix.isEmpty ? nil : UTType(filenameExtension: suffix)
    }
    var kind: String {
        if volume == true { return "磁碟" }
        if directory { return "資料夾" }
        return fileType?.localizedDescription ?? "檔案"
    }
    var symbol: String {
        if volume == true { return "externaldrive.fill" }
        if directory { return "folder.fill" }
        if fileType?.conforms(to: .movie) == true { return "film" }
        if fileType?.conforms(to: .audio) == true { return "waveform" }
        if fileType?.conforms(to: .image) == true { return "photo" }
        return "doc"
    }
}

struct RemotePathComponent: Identifiable, Equatable {
    let name: String
    let path: String
    var id: String { path }

    static func components(of path: String?) -> [Self] {
        guard let path, !path.isEmpty else { return [] }
        let windows = !path.hasPrefix("/")
        let separator: Character = windows ? "\\" : "/"
        if windows, path.hasPrefix("\\\\") {
            let parts = path.split(separator: separator)
            guard parts.count >= 2 else { return [.init(name: path, path: path)] }
            let share = "\\\\" + parts.prefix(2).joined(separator: "\\")
            return build(root: .init(name: share, path: share), parts: parts.dropFirst(2), separator: separator)
        }
        let parts = path.split(separator: separator)
        if windows, let drive = parts.first, drive.hasSuffix(":") {
            return build(root: .init(name: String(drive), path: String(drive) + "\\"),
                         parts: parts.dropFirst(), separator: separator)
        }
        if !windows {
            return build(root: .init(name: "系統磁碟", path: "/"), parts: parts[...], separator: separator)
        }
        return [.init(name: path, path: path)]
    }

    private static func build(root: Self, parts: ArraySlice<Substring>, separator: Character) -> [Self] {
        var components = [root]
        var path = root.path
        for part in parts {
            if path.last != separator { path.append(separator) }
            path.append(contentsOf: part)
            components.append(.init(name: String(part), path: path))
        }
        return components
    }
}

private struct RemoteTaskRow: Identifiable {
    let id: UUID
    let name: String
    let job: RemoteJob?
    var files: [Self] = []

    var relativePath: String { job?.name ?? name }
    var kind: String { job == nil ? "\(files.count) 個檔案" : job?.kind ?? "—" }
    var bytes: Int64 {
        if let job { return job.bytes ?? -1 }
        return files.reduce(0) { $0 + max(0, $1.bytes) }
    }
    var state: String {
        if let job { return job.state }
        let states = Set(files.map(\.state))
        if states.count == 1 { return states.first ?? "" }
        if files.contains(where: { $0.job?.progress != nil }) { return "處理中" }
        return files.contains(where: { $0.job?.failed == true }) ? "有失敗項目" : "多種狀態"
    }
    var symbol: String {
        if let job { return job.icon ?? "doc" }
        return "folder.fill"
    }

    static func grouped(_ jobs: [RemoteJob]) -> [Self] {
        Dictionary(grouping: jobs, by: \.projectId).flatMap { project, members -> [Self] in
            let rows = members.map { job in
                let name = job.name.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init)
                return Self(id: job.id, name: name ?? job.name, job: job)
            }
            guard let project, let name = members.first?.projectName else { return rows }
            return [Self(id: project, name: name, job: nil, files: rows)]
        }
    }
}
