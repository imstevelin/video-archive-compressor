import SwiftUI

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
                .help("管理這台 Mac 的接收連線")
                if !remote.peers.isEmpty {
                    Button("配對裝置", systemImage: "plus") { showsPairing = true }
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 38)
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
                                Label {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(peer.name).lineLimit(1)
                                        let online = remote.peerConnections[peer.id]
                                        Label(online == true ? "已連線" : online == false ? "離線" : "檢查中…",
                                              systemImage: online == true ? "circle.fill" : "circle")
                                            .font(.caption)
                                            .foregroundStyle(online == true ? Color.green : Color.secondary)
                                    }
                                } icon: {
                                    Image(systemName: "desktopcomputer")
                                }
                                .tag(peer.id)
                                .contextMenu {
                                    Button("忘記此裝置…", role: .destructive) { pendingForget = peer }
                                }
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
                        ), forget: { pendingForget = peer })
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
        .confirmationDialog("忘記此裝置？", isPresented: Binding(
            get: { pendingForget != nil }, set: { if !$0 { pendingForget = nil } }
        ), titleVisibility: .visible) {
            if let peer = pendingForget {
                Button("忘記 \(peer.name)", role: .destructive) {
                    remote.forget(peer)
                    drafts[peer.id] = nil
                    if selection == peer.id { selection = remote.peers.first?.id }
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
        VStack(alignment: .leading, spacing: 14) {
            Text("接收遠端連線").font(.title2.weight(.semibold))
            HStack {
                TextField("主機名稱", text: $name)
                    .onSubmit(saveName)
                Button("儲存名稱", action: saveName)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || name == remote.deviceName)
            }
            if let nameError { Text(nameError).foregroundStyle(.red) }
            if remote.enabled {
                Button("停止接收連線") { remote.stop(); preparing = false }
            } else if !preparing {
                Button("準備接收連線") {
                    preparing = true
                    RemoteHostPermissions.prepareLocalNetwork()
                }
                .buttonStyle(.borderedProminent)
            } else {
                VStack(alignment: .leading, spacing: 9) {
                    Text("請先允許區域網路連線，並在系統設定將此 App 加入「完整磁碟存取權」。若系統要求重新開啟 App，請照提示操作。")
                        .foregroundStyle(.secondary)
                    HStack {
                        Button("區域網路設定…") { RemoteHostPermissions.openSettings("Privacy_LocalNetwork") }
                        Button("完整磁碟存取權…") { RemoteHostPermissions.openSettings("Privacy_AllFiles") }
                    }
                    Button("已授權，開始接收") { remote.setEnabled(true) }
                        .buttonStyle(.borderedProminent)
                }
            }
            if remote.enabled {
                LabeledContent("IP 位址", value: Self.addresses)
                    .textSelection(.enabled)
                LabeledContent("配對 PIN", value: remote.pairingCode)
                    .font(.title3.monospacedDigit())
                    .textSelection(.enabled)
                Text("PIN 每十分鐘更新。已配對的裝置可繼續連線。").font(.callout).foregroundStyle(.secondary)

            }
            if !remote.clients.isEmpty {
                Divider()
                Text("已授權的裝置").font(.headline)
                ScrollView {
                    VStack(alignment: .leading) {
                        ForEach(remote.clients) { client in
                            HStack {
                                Text(client.name)
                                Spacer()
                                Button("撤銷…", role: .destructive) { pendingRevoke = client }
                            }
                        }
                    }
                }
                .frame(maxHeight: 150)
            }
            HStack {
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 490)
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
    @State private var statusError: String?
    @State private var actionError: String?
    @State private var showsStart = false
    @State private var pendingStart: RemoteRequest?
    let peer: RemotePeer
    @Binding var draft: RemoteDraft
    let forget: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(peer.name).font(.headline).lineLimit(1)
                    Text(peer.ip).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
                Spacer()
                Text(live ? status?.phase ?? "已連線" : statusError == nil ? "連線中…" : "無法連線")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Menu {
                    Button("忘記此裝置…", role: .destructive, action: forget)
                } label: {
                    Label("裝置選項", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
                }
                .menuIndicator(.hidden)
            }
            if let statusError, !live { Text(statusError).font(.caption).foregroundStyle(.secondary) }
            if let actionError { Text(actionError).font(.callout).foregroundStyle(.red) }
            Picker("裝置內容", selection: $tab) {
                Text(Tab.files.rawValue).tag(Tab.files)
                Text(Tab.tasks.rawValue).tag(Tab.tasks)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            switch tab {
            case .files: files
            case .tasks: tasks
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: peer.ip) {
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
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button("磁碟", systemImage: "externaldrive") { open(nil) }.disabled(busy)
                Button("上一層", systemImage: "arrow.up") { open(listing?.parent) }
                    .disabled(busy || listing?.path == nil)
                Spacer()
                Button("重新載入", systemImage: "arrow.clockwise") { open(listing?.path, page: filePage) }
                    .labelStyle(.iconOnly)
                    .disabled(busy)
            }
            Text(listing?.path ?? "磁碟與主目錄")
                .font(.callout.monospaced()).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            List(listing?.entries ?? [], selection: $selectedFiles) { file in
                Label(file.name, systemImage: file.directory ? "folder" : "doc")
                    .tag(file.id)
            }
            .listStyle(.inset)
            .contextMenu(forSelectionType: String.self) { files in
                if files.count == 1, let folder = listing?.entries.first(where: { files.contains($0.id) && $0.directory }) {
                    Button("打開資料夾") { open(folder.path) }.disabled(busy)
                }
            } primaryAction: { files in
                if files.count == 1, let folder = listing?.entries.first(where: { files.contains($0.id) && $0.directory }) {
                    open(folder.path)
                }
            }
            pageButtons(page: filePage, hasMore: listing?.hasMore == true) {
                open(listing?.path, page: $0)
            }
            HStack {
                Spacer()
                Button(scanPaths.isEmpty ? "掃描資料夾" : "掃描 \(scanPaths.count) 個資料夾") {
                    let paths = scanPaths
                    perform(RemoteRequest(operation: .scan, path: paths.first,
                                          paths: paths.count > 1 ? paths : nil), showTasks: true)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!live || busy || scanPaths.isEmpty || scanPaths.count > 16 ||
                          (scanPaths.count > 1 && !supportsMultipleSources) || status?.canScan != true)
                .help(!supportsMultipleSources && scanPaths.count > 1 ? "請先將主機更新到支援多選掃描的版本。" :
                      "單擊選取，按住 Command 多選，雙擊開啟。")
            }
        }
    }

    private var tasks: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let status {
                if !status.sources.isEmpty {
                    Text(status.sources.joined(separator: "、")).font(.callout)
                        .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                }
                if !status.message.isEmpty {
                    Text(status.message).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                }
                if status.phase == "掃描中" {
                    ProgressView().controlSize(.small)
                } else if !status.jobs.isEmpty {
                    ProgressView(value: status.progress).accessibilityLabel("封存進度")
                }
            }
            List(status?.jobs ?? []) { job in
                HStack {
                    Toggle(job.name, isOn: Binding(get: { job.selected }, set: { selected in
                        perform(RemoteRequest(operation: .select, page: taskPage, jobID: job.id, selected: selected))
                    }))
                    .toggleStyle(.checkbox)
                    .disabled(!live || busy || !job.editable)
                    .lineLimit(1)
                    Spacer()
                    Text(job.state).font(.caption).foregroundStyle(.secondary)
                }
            }
            .listStyle(.inset)
            .overlay {
                if status?.jobs.isEmpty == true && status?.phase != "掃描中" {
                    Text("目前沒有檔案").foregroundStyle(.secondary).allowsHitTesting(false)
                }
            }
            pageButtons(page: taskPage, hasMore: status?.hasMore == true) { page in
                taskPage = page
                perform(RemoteRequest(operation: .status, page: page))
            }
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
            HStack {
                Spacer()
                Button("開始封存") {
                    pendingStart = RemoteRequest(operation: .start, page: taskPage, recipe: draft.recipe,
                                                 container: draft.container.isEmpty ? nil : draft.container,
                                                 revision: status?.revision)
                    showsStart = true
                }
                    .buttonStyle(.borderedProminent)
                    .disabled(!live || busy || status?.canStart != true)
            }
        }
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
        do {
            let reply = try await remote.send(RemoteRequest(operation: .status, page: page), to: peer)
            guard !busy, !Task.isCancelled, page == taskPage else { return }
            status = reply.status
            supportsMultipleSources = reply.supportsMultipleSources == true
            statusError = nil
            live = true
        } catch {
            guard !busy, !Task.isCancelled else { return }
            statusError = error.localizedDescription
            live = false
        }
    }

    private func open(_ path: String?, page: Int = 0) {
        guard !busy else { return }
        busy = true
        Task { await browse(path: path, page: page) }
    }

    private func browse(path: String?, page: Int) async {
        defer { busy = false }
        do {
            let reply = try await remote.send(RemoteRequest(operation: .browse, path: path, page: page), to: peer)
            guard !Task.isCancelled else { return }
            listing = reply.directory
            if path != draft.path || page != filePage { selectedFiles.removeAll() }
            draft.path = reply.directory?.path
            filePage = page
            actionError = nil
        } catch {
            if !Task.isCancelled { actionError = error.localizedDescription }
        }
    }

    private func perform(_ request: RemoteRequest, showTasks: Bool = false) {
        guard !busy else { return }
        busy = true
        actionError = nil
        Task {
            defer { busy = false }
            do {
                status = try await remote.send(request, to: peer).status
                if showTasks { taskPage = 0; tab = .tasks }
            } catch {
                actionError = error.localizedDescription
            }
        }
    }
}
