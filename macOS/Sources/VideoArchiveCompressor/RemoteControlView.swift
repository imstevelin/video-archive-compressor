import SwiftUI
import UniformTypeIdentifiers

struct RemotePeerSection: View {
    @EnvironmentObject private var remote: RemoteControl
    @State private var expanded = true

    var body: some View {
        Section("已配對裝置", isExpanded: $expanded) {
            if remote.peers.isEmpty { Text("尚未配對裝置").foregroundStyle(.secondary) }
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
                        remote.pendingForget = peer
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
                .contentShape(Rectangle())
                .onTapGesture { remote.selectedPeerID = peer.id }
                .listRowBackground(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(remote.selectedPeerID == peer.id ? Color.accentColor.opacity(0.16) : Color.clear)
                )
                .accessibilityAddTraits(remote.selectedPeerID == peer.id ? .isSelected : [])
            }
            .onMove(perform: remote.movePeers)
        }
    }
}

struct RemoteControlView: View {
    @EnvironmentObject private var remote: RemoteControl
    private var selection: UUID? {
        get { remote.selectedPeerID }
        nonmutating set { remote.selectedPeerID = newValue }
    }
    @State private var showsPairing = false
    @State private var showsHosting = false
    @State private var drafts: [UUID: RemoteDraft] = [:]
    private var pendingForget: RemotePeer? {
        get { remote.pendingForget }
        nonmutating set { remote.pendingForget = newValue }
    }


    var body: some View {
        VStack(spacing: 0) {
            WorkspaceQueueToolbar {
                if let peer = remote.peers.first(where: { $0.id == selection }) {
                    Image(systemName: "desktopcomputer").foregroundStyle(.tint)
                    Text(peer.name).font(.headline).lineLimit(1).help(peer.name)
                    Text(peer.ip).font(.callout).foregroundStyle(.secondary)
                        .lineLimit(1).textSelection(.enabled).help(peer.ip)
                } else {
                    Text("遠端操控").font(.archiveTitle)
                }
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
            if remote.peers.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "desktopcomputer")
                        .font(.system(size: 46, weight: .medium))
                        .foregroundStyle(Color.accentColor.gradient)
                    Text("配對第一台裝置").font(.archiveTitle)
                    Text("在另一台裝置開啟「接收連線」，再輸入該裝置的 IP 和六位數 PIN。")
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("配對裝置…", systemImage: "plus") { showsPairing = true }
                        .applyingProminentGlassButtonStyle()
                        .controlSize(.large)
                        .padding(.top, 6)
                }
                .padding(32)
                .frame(maxWidth: 480)
                .archivePanel()
                .padding(20)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Group {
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
            Text("配對裝置").font(.archiveTitle)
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
    @State private var folders: [URL] = []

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
                    Text("接收遠端連線").font(.archiveTitle)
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
                Section("共享資料夾") {
                    ForEach(remote.enabled ? remote.sharedFolders : folders, id: \.path) { url in
                        HStack {
                            Label(url.path == "/" ? "系統磁碟 /" : url.path, systemImage: "folder.fill")
                                .lineLimit(1).truncationMode(.middle).help(url.path)
                            Spacer()
                            if !remote.enabled {
                                Button { folders.removeAll { $0 == url } } label: { Image(systemName: "minus.circle") }
                                    .buttonStyle(.borderless).accessibilityLabel("移除共享項目")
                            }
                        }
                    }
                    if !remote.enabled {
                        Button(folders.isEmpty ? "選擇資料夾或磁碟…" : "加入資料夾或磁碟…") {
                            let picker = NSOpenPanel()
                            picker.canChooseFiles = false
                            picker.canChooseDirectories = true
                            picker.allowsMultipleSelection = true
                            picker.prompt = "共享"
                            if picker.runModal() == .OK {
                                for url in picker.urls where !folders.contains(url) { folders.append(url) }
                            }
                        }
                    }
                    Text("可按住 Command 多選。選取磁碟會共享其中所有可讀取的資料夾。")
                        .font(.caption).foregroundStyle(.secondary)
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
                Button(remote.enabled ? "完成" : "取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if remote.enabled {
                    Button("停止接收連線") { remote.stop(); folders = []; preparing = false }
                } else if preparing {
                    Button("已授權，開始接收") { remote.setEnabled(true, sharing: folders) }.disabled(folders.isEmpty)
                        .applyingProminentGlassButtonStyle()
                } else {
                    Button("準備接收連線") {
                        preparing = true
                        RemoteHostPermissions.prepareLocalNetwork()
                    }.disabled(folders.isEmpty)
                    .applyingProminentGlassButtonStyle()
                }

            }
            .padding(16)
        }
        .frame(width: 550, height: remote.enabled || preparing ? 660 : 560)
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

extension RemoteStatus {
    var showsQueue: Bool {
        !jobs.isEmpty || (queue?.jobs ?? 0) > 0 || hasMore ||
        ["掃描中", "封存中", "已暫停", "正在停止", "重新連結中"].contains(phase) ||
        (!canScan && (!sources.isEmpty || queue?.canClear == true))
    }
}

private struct RemoteDeviceDetail: View {
    @EnvironmentObject private var remote: RemoteControl
    @State private var choosingNext = false
    private var showingQueue: Bool {
        status?.showsQueue == true && !(choosingNext && status?.canScan == true)
    }
    @State private var shareSession: UUID?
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
    @State private var pendingCancel: RemoteTaskControls?
    @State private var back: [String?] = []
    @State private var forward: [String?] = []
    @State private var fileSort = [KeyPathComparator(\RemoteFile.name)]
    @State private var taskSelection: Set<UUID> = []
    @State private var taskSort = [KeyPathComparator(\RemoteTaskRow.name)]
    @State private var showsTaskSettings = false
    @State private var pendingClear: String?
    let peer: RemotePeer
    @Binding var draft: RemoteDraft

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !live, let statusError {
                WorkspaceQueueJobMessage(text: statusError, failed: true)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 6)
            } else if !live && status != nil {
                ProgressView("重新連線中…").controlSize(.small).padding(8)
            }
            if let actionError {
                WorkspaceQueueJobMessage(text: actionError, failed: true)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 6)
            }
            if status == nil {
                if statusError == nil {
                    ProgressView("正在讀取工作區…").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ContentUnavailableView("無法讀取工作區", systemImage: "network.slash",
                        description: Text("請確認主機已開啟接收連線。連線恢復後會自動重試。"))
                }
            } else if showingQueue {
                tasks
            } else {
                files
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: peer.ip) {
            while !Task.isCancelled {
                await refresh()
                do { try await Task.sleep(for: .seconds(2)) }
                catch { break }
            }
        }
        .onChange(of: status != nil && !showingQueue && live && listing == nil) { _, needsFiles in
            if needsFiles { open(draft.path) }
        }
        .onChange(of: [draft.recipe, draft.container]) { _, _ in
            taskUpdate += 1
            status?.queue?.estimatedBytes = nil
            Task { await refresh() }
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

    private var scanHint: String {
        if let status, !status.canScan { return status.message.isEmpty ? "主機目前無法掃描" : status.message }
        if scanPaths.count > 16 { return "一次最多選取 16 個資料夾" }
        if scanPaths.count > 1 && !supportsMultipleSources { return "請更新主機以支援多選掃描" }
        if !selectedFiles.isEmpty {
            return scanPaths.isEmpty ? "請選取資料夾，無法單獨掃描檔案" : "將掃描所選的 \(scanPaths.count) 個資料夾"
        }
        return listing?.path == nil ? "雙擊開啟資料夾，按住 ⌘ 可多選" : "未選取項目時會掃描目前資料夾"
    }

    private var files: some View {
        VStack(alignment: .leading, spacing: 0) {
            fileNavigation

            Table((listing?.entries ?? []).sorted(using: fileSort), selection: $selectedFiles, sortOrder: $fileSort) {
                TableColumn("名稱", value: \.name) { file in
                    Label {
                        Text(file.name).lineLimit(1).truncationMode(.middle)
                    } icon: {
                        Image(systemName: file.symbol)
                            .symbolRenderingMode(.hierarchical)
                            .frame(width: 18)
                            .foregroundStyle(file.directory ? Color.accentColor : Color.secondary)
                    }
                    .help(file.name)
                }.width(min: 135, ideal: 260)
                TableColumn("大小", value: \.sortableBytes) { file in
                    Text(file.bytes.map { ByteFormatter.string($0) } ?? "—")
                        .monospacedDigit().foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .trailing)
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
            .contextMenu(forSelectionType: String.self) { ids in
                if let folder = folder(in: ids) {
                    Button("打開資料夾", systemImage: "folder") { open(folder.path) }.disabled(busy)
                }
            } primaryAction: { ids in
                if let folder = folder(in: ids) { open(folder.path) }
            }
            .overlay {
                if listing?.entries.isEmpty == true {
                    ContentUnavailableView(
                        listing?.path == nil ? "尚無共享資料夾" : "此資料夾沒有可顯示的項目",
                        systemImage: "folder",
                        description: Text(listing?.path == nil ? "請在主機的「接收連線」中選擇共享資料夾。" : "可從上方路徑返回其他資料夾。")
                    )
                    .allowsHitTesting(false)
                } else if listing == nil && busy {
                    ProgressView().controlSize(.small)
                }
            }
            Divider()
            HStack {
                pageButtons(page: filePage, hasMore: listing?.hasMore == true) { open(listing?.path, page: $0) }
                Text(scanHint).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                    .help(scanHint)
                if busy { ProgressView().controlSize(.small) }
                Spacer(minLength: 4)
                Button(scanPaths.count > 1 ? "掃描 \(scanPaths.count) 個資料夾" : "掃描資料夾", systemImage: "magnifyingglass") {
                    let paths = scanPaths
                    perform(RemoteRequest(operation: .scan, path: paths.first,
                                          paths: paths.count > 1 ? paths : nil))
                }
                .applyingProminentGlassButtonStyle()
                .disabled(!live || busy || scanPaths.isEmpty || scanPaths.count > 16 ||
                          (scanPaths.count > 1 && !supportsMultipleSources) || status?.canScan != true)
                .help(!supportsMultipleSources && scanPaths.count > 1 ? "請先將主機更新到支援多選掃描的版本。" :
                      "單擊選取，按住 Command 多選，雙擊開啟。")
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background(.bar)
        }
    }

    private func folder(in ids: Set<String>) -> RemoteFile? {
        guard ids.count == 1 else { return nil }
        return listing?.entries.first { ids.contains($0.id) && $0.directory }
    }

    private var fileBreadcrumbs: [RemotePathComponent] {
        let parts = RemotePathComponent.components(of: listing?.path)
        guard let root = listing?.shareRoot else { return parts }
        return Array(parts.drop(while: { $0.path != root }))
    }

    private var fileNavigation: some View {
        HStack(spacing: 12) {
            ControlGroup {
                Button("上一個位置", systemImage: "chevron.left") { travel(backward: true) }
                    .disabled(back.isEmpty).help("上一個位置")
                Button("下一個位置", systemImage: "chevron.right") { travel(backward: false) }
                    .disabled(forward.isEmpty).help("下一個位置")
            }
            .labelStyle(.iconOnly)
            .fixedSize()
            Button("上一層", systemImage: "arrow.up") { open(listing?.parent) }
                .labelStyle(.iconOnly).disabled(listing?.path == nil).help("上一層")
            filePathBar
            if choosingNext && status?.showsQueue == true {
                Button("返回佇列", systemImage: "list.bullet") { choosingNext = false }
                    .fixedSize()
            }
            Button("重新載入", systemImage: "arrow.clockwise") { open(listing?.path, page: filePage) }
                .labelStyle(.iconOnly).help("重新載入")
        }
        .disabled(busy)
        .padding(.horizontal, 20)
        .frame(height: 44)
        .archiveBar()
    }

    private var filePathBar: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    if listing?.path == nil {
                        Label("共享資料夾", systemImage: "folder.fill").font(.headline)
                    } else {
                        Button("共享資料夾", systemImage: "folder.fill") { open(nil) }
                            .foregroundStyle(.secondary)
                    }
                    ForEach(fileBreadcrumbs) { component in
                        Image(systemName: "chevron.right").font(.caption2)
                            .foregroundStyle(.tertiary).accessibilityHidden(true)
                        Group {
                            if component.path == listing?.path {
                                Text(component.name).font(.headline)
                            } else {
                                Button(component.name) { open(component.path) }
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: 240)
                        .help(component.name)
                        .id(component.id)
                    }
                }
                .buttonStyle(.plain)
                .padding(.vertical, 5)
            }
            .scrollIndicators(.hidden)
            .onChange(of: listing?.path, initial: true) { _, _ in
                if let path = fileBreadcrumbs.last?.id { proxy.scrollTo(path, anchor: .trailing) }
            }
            .accessibilityLabel("目前路徑")
        }
    }

    private var tasks: some View {
        VStack(spacing: 0) {
            taskToolbar
            if let status, status.controls == nil {
                Label("請更新 \(peer.name) 的主機程式，以使用暫停、繼續及取消。", systemImage: "info.circle")
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20).padding(.bottom, 10)
            }
            Divider()
            taskHeader
            Divider()
            if status?.jobs.isEmpty != false {
                ContentUnavailableView(
                    status?.phase == "掃描中" ? "正在掃描與分類專案檔案" : "目前沒有可封存的檔案",
                    systemImage: status?.phase == "掃描中" ? "folder.badge.gearshape" : "film.stack",
                    description: Text(status?.phase == "掃描中" ? "掃描完成後會顯示檔案。" : "請確認主機的來源資料夾與掃描狀態。")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                taskTable
                if status?.queue?.canEdit == true || taskPage > 0 || status?.hasMore == true {
                    Divider()
                    taskFooter
                }
            }
        }
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private var taskToolbar: some View {
        WorkspaceQueueToolbar {
            if status?.canScan == true {
                Button { choosingNext = true } label: { Image(systemName: "folder.badge.plus") }
                    .help("選擇下一個專案")
                    .accessibilityLabel("選擇下一個專案")
                    .disabled(!live || busy)
            }
            Button { showsTaskSettings.toggle() } label: { Image(systemName: "slider.horizontal.3") }
                .accessibilityLabel("封存設定")
                .help("封存設定")
                .popover(isPresented: $showsTaskSettings, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("封存設定").font(.headline)
                        archiveOptions
                        if status?.queue?.usesSavedSettings == true {
                            Text("已開始過的專案會沿用原批次設定。")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .padding(16)
                }
            if let queue = status?.queue, queue.canClear {
                Button { pendingClear = queue.revision } label: { Image(systemName: "trash") }
                    .help("移除所有來源")
                    .accessibilityLabel("移除所有來源")
                    .disabled(!live || busy)
                    .confirmationDialog("清空 \(peer.name) 的工作區？", isPresented: Binding(
                        get: { pendingClear != nil }, set: { if !$0 { pendingClear = nil } }
                    ), titleVisibility: .visible) {
                        if let revision = pendingClear {
                            Button("清空隊列", role: .destructive) {
                                perform(RemoteRequest(operation: .clearQueue, revision: revision))
                            }
                        }
                        Button("取消", role: .cancel) {}
                    } message: {
                        Text("將移除目前的來源與待處理項目。原始檔案、已完成輸出及封存紀錄會保留。")
                    }
            }
            Spacer(minLength: 0)
            if busy { ProgressView().controlSize(.small).accessibilityLabel("正在與主機同步") }
            batchButtons
                .disabled(!live || busy)
        }
    }

    @ViewBuilder
    private var taskHeader: some View {
        if let status {
            if ["封存中", "已暫停", "正在停止"].contains(status.phase) {
                WorkspaceQueueProgressHeader(title: status.phase, current: status.message,
                    progress: status.progress, paused: status.phase == "已暫停", remainingTime: status.remainingTime)
                if status.controls?.canResume != true && status.phase == "已暫停" && !status.message.isEmpty {
                    Text(status.message).font(.caption).foregroundStyle(.secondary)
                        .padding(.horizontal, 20).padding(.bottom, 10)
                }
            } else {
                let queue = status.queue
                let count = queue.map { "\($0.projects) 個專案 · \($0.jobs) 個檔案" }
                    ?? "\(status.sources.count) 個專案 · 第 \(taskPage + 1) 頁 \(status.jobs.count) 個檔案"
                if status.phase == "已結束", let queue {
                    WorkspaceQueueCompletionHeader(needsAttention: queue.retryable > 0, summary: count) {
                        if queue.retryable > 0 {
                            Button("重新加入隊列 \(queue.retryable) 個", systemImage: "text.badge.plus") { editQueue(.requeue) }
                                .disabled(!live || busy || !queue.canEdit)
                        }
                        if queue.canClear {
                            Button("新工作") { pendingClear = queue.revision }
                                .applyingProminentGlassButtonStyle()
                                .disabled(!live || busy)
                        }
                    }
                } else {
                    WorkspaceQueueReadyHeader(title: queueTitle(status), subtitle: count) {
                        if let queue, queue.canEdit, queue.jobs > 0 {
                            Button("取消全選") { editQueue(.selectQueue, selected: false) }.disabled(!live || busy || queue.selected == 0)
                            Button("選取全部") { editQueue(.selectQueue, selected: true) }.disabled(!live || busy)
                        }
                    } notice: {
                        if status.queue == nil && status.controls != nil {
                            WorkspaceQueueJobMessage(text: "請更新主機 App，以使用重新加入隊列及清空工作區。", failed: false)
                        }
                        if !status.message.isEmpty {
                            WorkspaceQueueJobMessage(text: status.message, failed: false)
                        }
                        if let queue, queue.canEdit, queue.retryable > 0 {
                            Button("重新加入隊列 \(queue.retryable) 個", systemImage: "text.badge.plus") {
                                editQueue(.requeue)
                            }.disabled(!live || busy)
                        }
                    }
                }
            }
        }
    }

    private func queueTitle(_ status: RemoteStatus) -> String {
        switch status.phase {
        case "待命": return status.jobs.isEmpty ? "工作區" : "準備封存"
        case "已結束": return (status.queue?.retryable ?? 0) > 0 ? "已完成，但有項目需要處理" : "封存完成"
        default: return status.phase
        }
    }

    private var taskRows: [RemoteTaskRow] {
        RemoteTaskRow.grouped(status?.jobs ?? []).sorted(using: taskSort).map { row in
            var sorted = row
            sorted.files.sort(using: taskSort)
            return sorted
        }
    }

    private var taskTable: some View {
        WorkspaceQueueFiles(groups: taskRows, selection: $taskSelection, sortOrder: $taskSort) { row in
            if let job = row.job {
                Toggle(isOn: Binding(get: { job.selected }, set: { selected in
                    perform(RemoteRequest(operation: .select, page: taskPage, jobID: job.id, selected: selected))
                })) { Text(verbatim: "封存\(row.name)") }
                    .toggleStyle(.checkbox).labelsHidden()
                    .disabled(!live || busy || !job.editable)
                    .opacity(job.editable || job.progress != nil ? 1 : 0)
            } else if let queue = status?.queue,
                      let project = queue.projectSelections.first(where: { $0.id == row.id }), project.editable > 0 {
                Toggle(isOn: Binding(get: { project.selected == project.editable }, set: { selected in
                    editQueue(.selectQueue, project: row.id, selected: selected)
                })) { Text(verbatim: "封存\(row.name)") }
                    .toggleStyle(.checkbox).labelsHidden()
                    .disabled(!live || busy || !queue.canEdit)
            }
        } statusCell: { row in
            if let fraction = row.job?.progress {
                WorkspaceTaskProgress(fraction: fraction)
            } else {
                Text(row.status).foregroundStyle(row.failed ? Color.red : Color.secondary)
            }
        } selectionMenu: { ids in
            let jobs = (status?.jobs ?? []).filter { job in
                job.retryable == true && (ids.contains(job.id) || job.projectId.map(ids.contains) == true)
            }
            if !jobs.isEmpty {
                Button("重新加入隊列", systemImage: "text.badge.plus") {
                    if ids.count == 1, let project = taskRows.first(where: { ids.contains($0.id) && $0.isProject }) {
                        editQueue(.requeue, project: project.id)
                    } else {
                        editQueue(.requeue, jobs: jobs.map(\.id))
                    }
                }.disabled(!live || busy || status?.queue?.canEdit != true)
            }
        } details: {
            let jobs = (status?.jobs ?? []).filter { taskSelection.contains($0.id) }
            if jobs.count == 1, let job = jobs.first {
                WorkspaceQueueFileDetail(name: RemoteTaskRow.fileName(job.name),
                    metadata: [job.kind, job.detail].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "),
                    path: job.name, specification: job.specification) {
                    if let message = job.message, !message.isEmpty {
                        WorkspaceQueueJobMessage(text: message, failed: job.failed == true)
                    }
                }
            } else if jobs.count > 1 {
                let known = jobs.compactMap(\.bytes)
                WorkspaceQueueSelectionDetail(count: jobs.count, bytes: known.count == jobs.count ? known.reduce(0, +) : nil)
            }
        }
    }

    private var taskFooter: some View {
        HStack(spacing: 12) {
            if let queue = status?.queue {
                Label("已選取 \(queue.selected) 個", systemImage: "checkmark.circle")
                Text(ByteFormatter.string(queue.selectedBytes))
                if let estimate = queue.estimatedBytes {
                    Text("→ 約 " + ByteFormatter.string(estimate)).monospacedDigit()
                }
            }
            Spacer(minLength: 0)
            pageButtons(page: taskPage, hasMore: status?.hasMore == true) { page in
                perform(RemoteRequest(operation: .status, page: page))
            }
        }
        .font(.callout).foregroundStyle(.secondary)
        .padding(.horizontal, 20)
        .frame(minHeight: 44)
    }

    private func editQueue(_ operation: RemoteRequest.Operation, project: UUID? = nil, jobs: [UUID]? = nil, selected: Bool? = nil) {
        guard let queue = status?.queue else { return }
        perform(RemoteRequest(operation: operation, page: taskPage, selected: selected,
                              revision: queue.revision, projectId: project, jobIds: jobs))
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
        .disabled(status?.queue?.canEdit == false)
    }

    private var batchButtons: some View {
        HStack(spacing: 10) {
            if let controls = status?.controls, controls.canPause || controls.canResume || controls.canCancel {
                Button("取消批次…", systemImage: "stop.fill") { pendingCancel = controls }
                    .applyingGlassButtonStyle()
                    .disabled(!controls.canCancel && !controls.canPause)
                if controls.canPause {
                    Button("暫停", systemImage: "pause.fill") { control(.pause, run: controls.runId) }
                        .applyingProminentGlassButtonStyle()
                } else {
                    Button("繼續", systemImage: "play.fill") { control(.resume, run: controls.runId) }
                        .applyingProminentGlassButtonStyle()
                        .disabled(!controls.canResume)
                        .help(controls.canResume ? "繼續目前批次" : "請在主機確認來源與原檔刪除設定")
                }
            } else if status?.phase == "正在停止" || status?.phase == "掃描中" {
                ProgressView(status?.phase ?? "").controlSize(.small)
            } else if status?.canStart == true || !(status?.jobs.isEmpty ?? true) {
                Button(status?.phase == "已暫停" ? "繼續封存" : "開始封存", systemImage: "play.fill") {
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
            if let controls = pendingCancel {
                Button("保留已完成輸出") { cancelBatch(controls, deleteGenerated: false) }
                Button("移除本批輸出", role: .destructive) { cancelBatch(controls, deleteGenerated: true) }
                Button("返回", role: .cancel) {}
            }
        } message: {
            Text("選擇如何處理已完成的輸出。主機會保護仍需保留的檔案。")
        }
    }

    private func cancelBatch(_ controls: RemoteTaskControls, deleteGenerated: Bool) {
        let request = RemoteRequest(operation: .cancel, page: taskPage, runId: controls.runId,
                                    deleteGenerated: deleteGenerated)
        // Older Mac hosts accept cancellation only after pausing the same batch.
        perform(request, pauseBeforeCancel: !controls.canCancel && controls.canPause)
    }

    private func control(_ operation: RemoteRequest.Operation, run: UUID) {
        perform(RemoteRequest(operation: operation, page: taskPage, runId: run))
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

    private func withPreview(_ request: RemoteRequest) -> RemoteRequest {
        guard request.operation != .start else { return request }
        var update = request
        update.recipe = draft.recipe
        update.container = draft.container.isEmpty ? nil : draft.container
        return update
    }

    private func refresh() async {
        guard !busy else { return }
        let page = taskPage
        let update = taskUpdate
        do {
            let reply = try await remote.send(withPreview(RemoteRequest(operation: .status, page: page)), to: peer)
            guard !busy, !Task.isCancelled, page == taskPage, update == taskUpdate else { return }
            if shareSession != reply.shareSession {
                shareSession = reply.shareSession
                listing = nil
                draft.path = nil
                selectedFiles.removeAll()
                back.removeAll()
                forward.removeAll()
                filePage = 0
                choosingNext = false
                actionError = nil
            }
            if page > 0, reply.status?.jobs.isEmpty == true {
                taskPage = 0
                taskSelection.removeAll()
                await refresh()
                return
            }
            if let snapshot = reply.status { apply(snapshot, page: page) }
            supportsMultipleSources = reply.supportsMultipleSources == true
            statusError = nil
            live = true
        } catch {
            guard !busy, !Task.isCancelled, update == taskUpdate else { return }
            statusError = error.localizedDescription
            live = false
        }
    }

    private func apply(_ snapshot: RemoteStatus, page: Int) {
        if !snapshot.canScan || !snapshot.showsQueue { choosingNext = false }
        if page != taskPage || !snapshot.showsQueue { taskSelection.removeAll() }
        taskPage = page
        status = snapshot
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
            guard !Task.isCancelled else { return }
            if listing == nil && path != nil {
                await browse(path: nil, page: 0)
                if listing != nil { actionError = "上次的資料夾無法開啟，請重新選擇來源。" }
            } else {
                actionError = error.localizedDescription
            }
        }
    }

    private func perform(_ request: RemoteRequest, pauseBeforeCancel: Bool = false) {
        guard !busy else { return }
        busy = true
        taskUpdate += 1
        actionError = nil
        Task {
            defer { busy = false }
            do {
                if pauseBeforeCancel {
                    let pause = RemoteRequest(operation: .pause, page: request.page, runId: request.runId)
                    let paused = try await remote.send(pause, to: peer).status
                    status = paused
                    guard let controls = paused?.controls, controls.runId == request.runId, controls.canCancel else {
                        throw RemoteFailure.message("批次狀態已變更，請重新確認後再取消。")
                    }
                }
                guard let snapshot = try await remote.send(withPreview(request), to: peer).status else {
                    throw RemoteFailure.message("未收到主機的工作區狀態。")
                }
                if request.operation == .scan || request.operation == .clearQueue {
                    choosingNext = false
                    selectedFiles.removeAll()
                    taskSelection.removeAll()
                    listing = nil
                    filePage = 0
                }
                apply(snapshot, page: request.page ?? 0)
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

private struct RemoteTaskRow: WorkspaceQueueRow {
    let id: UUID
    let name: String
    let job: RemoteJob?
    var files: [Self] = []

    var relativePath: String { job?.name ?? name }
    var isProject: Bool { job == nil }
    var indented: Bool { job?.projectId != nil }
    var failed: Bool { job?.failed ?? (job?.state == "失敗") }
    var fileType: UTType? {
        let suffix = (name as NSString).pathExtension
        return suffix.isEmpty ? nil : UTType(filenameExtension: suffix)
    }
    var kind: String { job == nil ? "\(files.count) 個檔案" : job?.kind ?? fileType?.localizedDescription ?? "檔案" }
    var bytes: Int64 {
        if let job { return job.bytes ?? -1 }
        return files.reduce(0) { $0 + max(0, $1.bytes) }
    }
    var status: String {
        if let job { return job.state }
        let states = Set(files.map(\.status))
        if states.count == 1 { return states.first ?? "" }
        if files.contains(where: { $0.job?.progress != nil }) { return "處理中" }
        return files.contains(where: { $0.job?.failed == true }) ? "有失敗項目" : "多種狀態"
    }
    var symbol: String {
        if isProject { return "folder.fill" }
        if let icon = job?.icon { return icon }
        if fileType?.conforms(to: .movie) == true { return "film" }
        if fileType?.conforms(to: .audio) == true { return "waveform" }
        if fileType?.conforms(to: .image) == true { return "photo" }
        return "doc"
    }

    static func fileName(_ path: String) -> String {
        path.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? path
    }

    static func grouped(_ jobs: [RemoteJob]) -> [Self] {
        Dictionary(grouping: jobs, by: \.projectId).flatMap { project, members -> [Self] in
            let rows = members.map { job in
                Self(id: job.id, name: fileName(job.name), job: job)
            }
            guard let project, let name = members.first?.projectName else { return rows }
            return [Self(id: project, name: name, job: nil, files: rows)]
        }
    }
}
