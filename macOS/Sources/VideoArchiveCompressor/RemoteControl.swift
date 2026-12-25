import Foundation
import Network
import SwiftUI

struct RemoteRequest: Codable {
    enum Operation: String, Codable { case pair, pairSecure, status, browse, scan, select, start, pause, resume, cancel, clearQueue, selectQueue, requeue }
    var version = 1
    let operation: Operation
    var credential = ""
    var name: String?
    var path: String?
    var page: Int?
    var jobID: UUID?
    var selected: Bool?
    var recipe: String?
    var container: String?
    var revision: String?
    var pairingMessage: Data?
    var paths: [String]?
    var summaryOnly: Bool?
    var runId: UUID?
    var deleteGenerated: Bool?
    var projectId: UUID?
    var jobIds: [UUID]?
}

struct RemoteReply: Codable {
    var error: String?
    var credential: String?
    var name: String?
    var directory: RemoteDirectory?
    var status: RemoteStatus?
    var pairingMessage: Data?
    var pairingProof: Data?
    var supportsMultipleSources: Bool?
    var shareSession: UUID?
}

struct RemotePairingConfirmation: Codable {
    let pairingProof: Data
    var previousCredential: String?
}

struct RemoteDirectory: Codable {
    var path: String?
    var parent: String?
    var entries: [RemoteFile]
    var hasMore: Bool
    var shareRoot: String?
    var shareRootName: String?
}

struct RemoteFile: Codable, Identifiable {
    let path: String
    let name: String
    let directory: Bool
    var bytes: Int64?
    var modifiedAt: Double?
    var volume: Bool?
    var id: String { path }
}

struct RemoteStatus: Codable {
    let phase: String
    let message: String
    let progress: Double
    let sources: [String]
    var jobs: [RemoteJob]
    var hasMore: Bool
    let canScan: Bool
    let canStart: Bool
    let revision: String
    var controls: RemoteTaskControls?
    var remainingTime: String?
    var queue: RemoteQueueSummary?

    // Older Windows hosts embedded the percentage and ETA in the activity label.
    var progressDetails: (activity: String, eta: String?) {
        let parts = message.components(separatedBy: "　·　")
        if remainingTime == nil, parts.count == 3, parts[0].contains("%"), parts[1].hasPrefix("預估剩餘 ") {
            return (parts[2], parts[1])
        }
        return (message, remainingTime)
    }
}

struct RemoteQueueSummary: Codable {
    let revision: String
    let canEdit: Bool
    let canClear: Bool
    let projects: Int
    let jobs: Int
    let selected: Int
    let selectedBytes: Int64
    let retryable: Int
    let projectSelections: [RemoteProjectSelection]
    var usesSavedSettings: Bool?
    var estimatedBytes: Int64?
}

struct RemoteProjectSelection: Codable {
    let id: UUID
    let editable: Int
    let selected: Int
}

struct RemoteTaskControls: Codable {
    let runId: UUID
    let canPause: Bool
    let canResume: Bool
    let canCancel: Bool
}

struct RemoteJob: Codable, Identifiable {
    let id: UUID
    let name: String
    let state: String
    let editable: Bool
    let selected: Bool
    var projectId: UUID?
    var projectName: String?
    var kind: String?
    var icon: String?
    var bytes: Int64?
    var progress: Double?
    var message: String?
    var failed: Bool?
    var retryable: Bool?
    var specification: String?
    var detail: String?
}

struct RemotePeer: Codable, Identifiable {
    var id = UUID()
    let ip: String
    var name: String
    let fingerprint: String
    let credential: String
}

struct RemoteClient: Codable, Identifiable {
    var id = UUID()
    let name: String
    let credentialHash: String
}

@MainActor
final class RemoteControl: ObservableObject {
    @Published private(set) var peers: [RemotePeer] = []
    @Published private(set) var peerConnections: [UUID: Bool] = [:]
    @Published private(set) var deviceName = Host.current().localizedName ?? "Mac"
    @Published private(set) var clients: [RemoteClient] = []
    @Published private(set) var enabled = false
    @Published private(set) var pairingCode = ""
    @Published private(set) var fingerprint = ""
    @Published var error: String?

    private struct Settings: Codable {
        var hostName: String?
        var identity: RemoteIdentity?
        var peers: [RemotePeer] = []
        var clients: [RemoteClient] = []
    }

    private let store: CompressorStore
    private let directory: URL
    private let port: NWEndpoint.Port
    private let bindHost: NWEndpoint.Host?
    private let pinLifetime: Duration
    private var settings = Settings()
    private var settingsAvailable = true
    private var listener: NWListener?
    private var connections: [UUID: NWConnection] = [:]
    private var renewal: Task<Void, Never>?
    private var pinExpires = ContinuousClock.now
    private var failedAttempts: [ContinuousClock.Instant] = []
    private var storageFile: URL { directory.appendingPathComponent("devices.json") }

    init(store: CompressorStore, directory: URL = CompressionSessionPersistence.defaultFileURL()
        .deletingLastPathComponent().appendingPathComponent("RemoteControl", isDirectory: true),
        port: NWEndpoint.Port = RemoteTransport.port, bindHost: NWEndpoint.Host? = nil,
        pinLifetime: Duration = .seconds(600)
    ) {
        self.port = port
        self.bindHost = bindHost
        self.pinLifetime = pinLifetime
        self.store = store
        self.directory = directory
        do {
            if FileManager.default.fileExists(atPath: storageFile.path) {
                settings = try JSONDecoder().decode(Settings.self, from: Data(contentsOf: storageFile))
                peers = settings.peers
                clients = settings.clients
                deviceName = settings.hostName ?? deviceName
            }
        } catch {
            settingsAvailable = false
            self.error = "無法讀取已配對裝置。請檢查應用程式資料夾的存取權限。"
        }
    }

    private var shareSession = UUID()
    @Published private(set) var sharedFolders: [URL] = []

    func setEnabled(_ newValue: Bool, sharing folders: [URL] = []) {
        if !newValue { stop(); return }
        guard listener == nil else { return }
        do {
            let roots = folders.map { $0.standardizedFileURL.resolvingSymlinksInPath() }
            guard !roots.isEmpty, roots.allSatisfy({ root in
                (try? root.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true &&
                FileManager.default.isReadableFile(atPath: root.path)
            }) else { throw RemoteFailure.message("請選擇可讀取的共享資料夾或磁碟。") }
            shareSession = UUID()
            sharedFolders = roots
            let identity: RemoteIdentity
            if let saved = settings.identity {
                identity = saved
            } else {
                identity = try RemoteIdentity.make()
                var updated = settings
                updated.identity = identity
                try save(updated)
            }
            let server = try RemoteTransport.server(identity: identity.securityIdentity(), port: port, bindHost: bindHost)
            listener = server
            server.stateUpdateHandler = { [weak self, weak server] state in
                Task { @MainActor in
                    guard let self, let server, self.listener === server else { return }
                    switch state {
                    case .ready:
                        self.enabled = true
                        self.rotatePIN()
                    case .failed:
                        self.stop()
                        self.error = "無法開啟遠端連線。請確認 TCP 47826 連接埠可用。"
                    default: break
                    }
                }
            }
            server.newConnectionHandler = { [weak self, weak server] connection in
                Task { @MainActor in
                    guard let self, let server, self.listener === server else { connection.cancel(); return }
                    self.accept(connection)
                }
            }
            fingerprint = RemoteTransport.hash(identity.certificate)
            RemoteTransport.start(server)
        } catch {
            self.error = error.localizedDescription
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        connections.values.forEach { $0.cancel() }
        connections.removeAll()
        renewal?.cancel()
        renewal = nil
        pairingCode = ""
        enabled = false
        sharedFolders = []
    }

    func pair(ip: String, pin: String) async throws -> RemotePeer {
        guard let ip = RemoteTransport.normalizedIP(ip) else {
            throw RemoteFailure.message("請輸入遠端裝置的 IPv4 或 IPv6 位址。")
        }
        guard Self.validPIN(pin) else { throw RemoteFailure.message("請輸入六位數 PIN 碼。") }
        let pairing = try RemotePairing(pin: pin, server: false)
        let observation = RemoteCertificateObservation()
        let connection = RemoteTransport.client(ip: ip, observation: observation, port: port)
        let deadline = RemoteTransport.closeAfterDeadline(connection)
        defer { deadline.cancel(); connection.cancel() }

        RemoteTransport.start(connection)
        try await RemoteTransport.send(RemoteRequest(operation: .pairSecure, name: deviceName,
                                                      pairingMessage: pairing.message), to: connection)
        let challenge = try await RemoteTransport.receive(RemoteReply.self, from: connection)
        if let error = challenge.error { throw RemoteFailure.message(error) }
        guard let fingerprint = observation.observed(), let message = challenge.pairingMessage,
              let serverProof = challenge.pairingProof else { throw RemoteFailure.invalidResponse }
        let proofs = try pairing.finish(message: message, fingerprint: fingerprint)
        guard proofs.verify(serverProof, fromServer: true) else { throw Self.invalidPIN }
        let previous = peers.first { $0.fingerprint == fingerprint }
        try await RemoteTransport.send(RemotePairingConfirmation(pairingProof: proofs.client,
                                                                 previousCredential: previous?.credential), to: connection)
        let result = try await RemoteTransport.receive(RemoteReply.self, from: connection)
        if let error = result.error { throw RemoteFailure.message(error) }
        guard let name = result.name, let credential = result.credential else { throw RemoteFailure.invalidResponse }
        let peer = RemotePeer(id: previous?.id ?? UUID(), ip: ip, name: name,
                              fingerprint: fingerprint, credential: credential)
        try savePeer(peer)
        return peer
    }

    func setHostName(_ value: String) throws {
        let name = String(value.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
        guard !name.isEmpty else { throw RemoteFailure.message("請輸入主機名稱。") }
        var updated = settings
        updated.hostName = name
        try save(updated)
        deviceName = name
    }

    func refreshPeerConnections() async {
        await withTaskGroup(of: Void.self) { group in
            for peer in peers {
                group.addTask { [weak self] in
                    _ = try? await self?.send(.init(operation: .status, summaryOnly: true), to: peer)
                }
            }
        }
    }

    // Keep transport responses bounded and display all rows in a single scrolling list.
    func sendComplete(_ request: RemoteRequest, to peer: RemotePeer) async throws -> RemoteReply {
        var first = try await send(request, to: peer)
        if var directory = first.directory, directory.hasMore {
            var paths = Set(directory.entries.map(\.path))
            var page = 1
            while directory.hasMore {
                try Task.checkCancellation()
                var next = request
                next.page = page
                let reply = try await send(next, to: peer)
                guard reply.shareSession == first.shareSession, let part = reply.directory,
                      part.path == directory.path, !part.entries.isEmpty,
                      part.entries.allSatisfy({ paths.insert($0.path).inserted }) else {
                    throw RemoteFailure.message("資料夾內容已變更，請重新載入。")
                }
                directory.entries.append(contentsOf: part.entries)
                directory.hasMore = part.hasMore
                page += 1
            }
            first.directory = directory
        }
        if var status = first.status, status.phase != "掃描中", status.hasMore {
            var ids = Set(status.jobs.map(\.id))
            var page = 1
            while status.hasMore {
                try Task.checkCancellation()
                // Execute commands only once. Read the rest of the queue with status requests.
                let next = RemoteRequest(operation: .status, page: page, recipe: request.recipe, container: request.container)
                guard let part = try await send(next, to: peer).status,
                      part.sources == status.sources, part.queue?.jobs == status.queue?.jobs,
                      !part.jobs.isEmpty,
                      part.jobs.allSatisfy({ ids.insert($0.id).inserted }) else {
                    throw RemoteFailure.message("工作序列已變更，正在等候重新整理。")
                }
                status.jobs.append(contentsOf: part.jobs)
                status.hasMore = part.hasMore
                page += 1
            }
            first.status = status
        }
        return first
    }

    func send(_ request: RemoteRequest, to peer: RemotePeer) async throws -> RemoteReply {
        var authenticated = request
        authenticated.credential = peer.credential
        do {
            let reply = try await Self.exchange(authenticated, ip: peer.ip, fingerprint: peer.fingerprint, port: port)
            if !Task.isCancelled { recordConnection(to: peer, name: reply.name, online: true) }
            return reply
        } catch {
            // An application-level error still came from the authenticated host.
            if !Task.isCancelled {
                switch error {
                case RemoteFailure.message where request.operation != .status: break
                default: recordConnection(to: peer, name: nil, online: false)
                }
            }
            throw error
        }
    }

    private func recordConnection(to peer: RemotePeer, name: String?, online: Bool) {
        guard let index = settings.peers.firstIndex(where: {
            $0.id == peer.id && $0.credential == peer.credential && $0.ip == peer.ip
        }) else { return }
        if peerConnections[peer.id] != online { peerConnections[peer.id] = online }
        if let name, !name.isEmpty, name != settings.peers[index].name {
            var updated = settings
            updated.peers[index].name = name
            update(updated)
        }
    }

    @Published var selectedPeerID: UUID?
    @Published var pendingForget: RemotePeer?

    func movePeers(from offsets: IndexSet, to destination: Int) {
        var updated = settings
        updated.peers.move(fromOffsets: offsets, toOffset: destination)
        update(updated)
    }

    func forget(_ peer: RemotePeer) {
        var updated = settings
        updated.peers.removeAll { $0.id == peer.id }
        peerConnections[peer.id] = nil
        update(updated)
    }

    func revoke(_ client: RemoteClient) {
        var updated = settings
        updated.clients.removeAll { $0.id == client.id }
        update(updated)
    }

    private func update(_ updated: Settings) {
        do { try save(updated) }
        catch { self.error = error.localizedDescription }
    }

    private func savePeer(_ peer: RemotePeer) throws {
        var updated = settings
        updated.peers.removeAll { $0.fingerprint == peer.fingerprint }
        updated.peers.append(peer)
        try save(updated)
    }

    private func save(_ updated: Settings) throws {
        guard settingsAvailable else { throw RemoteFailure.message("無法更新裝置配對資料。") }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(updated).write(to: storageFile, options: .atomic)
        settings = updated
        peers = settings.peers
        clients = settings.clients
    }

    private func rotatePIN() {
        let previous = Int(pairingCode) ?? 999_999
        let code = Int.random(in: 0...999_998)
        pairingCode = String(format: "%06d", code >= previous ? code + 1 : code)
        pinExpires = ContinuousClock.now + pinLifetime
        renewal?.cancel()
        renewal = Task { [weak self, pinLifetime] in
            do { try await Task.sleep(for: pinLifetime) }
            catch { return }
            self?.rotatePIN()
        }
    }

    private static func validPIN(_ pin: String) -> Bool {
        pin.utf8.count == 6 && pin.utf8.allSatisfy { (48...57).contains($0) }
    }

    private func accept(_ connection: NWConnection) {
        guard enabled, connections.count < 24 else { connection.cancel(); return }
        let id = UUID()
        connections[id] = connection
        let deadline = RemoteTransport.closeAfterDeadline(connection)
        RemoteTransport.start(connection)
        Task { [weak self] in
            defer {
                deadline.cancel()
                connection.cancel()
                self?.connections[id] = nil
            }
            guard let self, let request = try? await RemoteTransport.receive(RemoteRequest.self, from: connection),
                  self.connections[id] != nil else { return }
            let response: RemoteReply
            do {
                if request.operation == .pairSecure {
                    response = try await self.authorizePairing(request, connection: connection, id: id)
                } else {
                    response = try await self.respond(to: request)
                }
            }
            catch { response = RemoteReply(error: error.localizedDescription) }
            guard self.connections[id] != nil else { return }
            try? await RemoteTransport.send(response, to: connection)
        }
    }

    private static func exchange(_ request: RemoteRequest, ip: String, fingerprint: String, port: NWEndpoint.Port) async throws -> RemoteReply {
        let connection = RemoteTransport.client(ip: ip, fingerprint: fingerprint, port: port)
        let reply: RemoteReply
        do { reply = try await RemoteTransport.exchange(request, with: connection, reply: RemoteReply.self) }
        catch is DecodingError { throw RemoteFailure.invalidResponse }
        catch { throw RemoteFailure.connection }
        if let error = reply.error { throw RemoteFailure.message(error) }
        return reply
    }

    private func respond(to request: RemoteRequest) async throws -> RemoteReply {
        guard request.version == 1 else { throw RemoteFailure.message("兩台裝置需要使用相容的版本。") }
        if request.operation == .pair { throw RemoteFailure.message("請將操作端更新到支援 PIN 配對的版本。") }
        let hash = RemoteTransport.hash(Data(request.credential.utf8))
        guard request.credential.utf8.count == 64,
              clients.contains(where: { $0.credentialHash == hash }) else {
            throw RemoteFailure.message("此裝置尚未配對，或配對已在主機上移除。")
        }
        let page = request.page ?? 0
        guard (0...100_000).contains(page) else { throw RemoteFailure.invalidResponse }
        let roots = sharedFolders
        if request.operation != .browse && !(request.operation == .status && request.summaryOnly == true) &&
            !store.sourceFolders.allSatisfy({ Self.shareRoot(for: $0.url, roots: roots) != nil }) {
            guard request.operation == .status else { throw RemoteFailure.message("主機工作區含未共享的來源。") }
            return RemoteReply(name: deviceName, status: RemoteStatus(phase: "待命", message: "主機工作區含未共享的來源，請先在主機完成或清空工作。", progress: 0, sources: [], jobs: [], hasMore: false, canScan: false, canStart: false, revision: ""), shareSession: shareSession)
        }
        switch request.operation {
        case .pair, .pairSecure: throw RemoteFailure.invalidResponse
        case .status:
            let status = request.summaryOnly == true ? nil : store.remoteStatus(page: page, request: request)
            return RemoteReply(name: deviceName, status: status, supportsMultipleSources: true, shareSession: shareSession)
        case .browse:
            let path = request.path
            let contents = try await Task.detached(priority: .utility) { try Self.browse(path: path, page: page, roots: roots) }.value
            guard enabled, roots == sharedFolders, clients.contains(where: { $0.credentialHash == hash }) else {
                throw RemoteFailure.connection
            }
            return RemoteReply(directory: contents)
        case .scan:
            let paths = request.paths ?? request.path.map { [$0] } ?? []
            guard (1...16).contains(paths.count), paths.allSatisfy({ path in
                path.hasPrefix("/") && !path.utf8.contains(0) && Self.shareRoot(for: URL(fileURLWithPath: path), roots: roots) != nil
            }) else { throw RemoteFailure.message("請選擇共享範圍內的資料夾。") }
            try store.scanRemoteFolders(paths)
        case .select:
            guard let id = request.jobID, let selected = request.selected else { throw RemoteFailure.invalidResponse }
            try store.selectRemoteJob(id: id, selected: selected)
        case .pause, .resume, .cancel:
            try store.controlRemoteArchive(request)
        case .clearQueue, .selectQueue, .requeue:
            try store.editRemoteQueue(request)
            if request.operation == .clearQueue { return RemoteReply(status: store.remoteStatus(page: 0)) }
        case .start:
            try store.startRemoteArchive(recipe: request.recipe, container: request.container, revision: request.revision)
        }
        return RemoteReply(status: store.remoteStatus(page: page, request: request))
    }

    private static let invalidPIN = RemoteFailure.message("PIN 碼不正確、已更新，或連線驗證失敗。")

    private func authorizePairing(_ request: RemoteRequest, connection: NWConnection, id: UUID) async throws -> RemoteReply {
        guard request.version == 1, let clientMessage = request.pairingMessage else { throw RemoteFailure.invalidResponse }
        let now = ContinuousClock.now
        failedAttempts.removeAll { $0.duration(to: now) >= .seconds(60) }
        guard failedAttempts.count < 5 else { throw RemoteFailure.message("配對嘗試過於頻繁，請一分鐘後再試。") }
        if now >= pinExpires { rotatePIN() }
        // Count each challenge before sending a proof, even if the client disconnects.
        failedAttempts.append(now)
        let issuedPIN = pairingCode
        let pairing = try RemotePairing(pin: issuedPIN, server: true)
        let proofs = try pairing.finish(message: clientMessage, fingerprint: fingerprint)
        try await RemoteTransport.send(RemoteReply(pairingMessage: pairing.message, pairingProof: proofs.server), to: connection)
        let confirmation = try await RemoteTransport.receive(RemotePairingConfirmation.self, from: connection)
        guard connections[id] != nil, ContinuousClock.now < pinExpires, pairingCode == issuedPIN,
              proofs.verify(confirmation.pairingProof, fromServer: false) else { throw Self.invalidPIN }
        if let credential = confirmation.previousCredential, credential.utf8.count == 64,
           clients.contains(where: { $0.credentialHash == RemoteTransport.hash(Data(credential.utf8)) }) {
            return RemoteReply(credential: credential, name: deviceName)
        }
        guard clients.count < 64 else { throw RemoteFailure.message("配對裝置已達上限，請先移除不再使用的裝置。") }
        let credential = (0..<32).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
        let name = String((request.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
        var updated = settings
        updated.clients.append(RemoteClient(name: name.isEmpty ? "未命名裝置" : name,
                                            credentialHash: RemoteTransport.hash(Data(credential.utf8))))
        try save(updated)
        return RemoteReply(credential: credential, name: deviceName)
    }

    nonisolated static func shareRoot(for url: URL, roots: [URL]) -> URL? {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        return roots.first { root in
            (path == root.path || path.hasPrefix(root.path == "/" ? "/" : root.path + "/")) &&
            root.resolvingSymlinksInPath().path == root.path &&
            FileManager.default.isReadableFile(atPath: path)
        }
    }

    nonisolated private static func browse(path: String?, page: Int, roots: [URL]) throws -> RemoteDirectory {
        let manager = FileManager.default
        let keys: Set<URLResourceKey> = [.localizedNameKey, .isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .isVolumeKey]
        let folder: URL?
        let items: [URL]
        if let path {
            guard path.hasPrefix("/"), !path.utf8.contains(0), path.utf8.count <= 4096 else {
                throw RemoteFailure.message("無法開啟此路徑。")
            }
            let target = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
            guard shareRoot(for: target, roots: roots) != nil else { throw RemoteFailure.message("此資料夾不在共享範圍內。") }
            folder = target
            items = try manager.contentsOfDirectory(at: folder!, includingPropertiesForKeys: Array(keys),
                                                    options: [.skipsHiddenFiles]).filter {
                (try? $0.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false
            }
        } else {
            folder = nil
            items = roots.filter { shareRoot(for: $0, roots: roots) != nil }
        }
        let sorted = items.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        let window = sorted.dropFirst(page * 100).prefix(100)
        let files = window.map { url in
            let values = try? url.resourceValues(forKeys: keys)
            let directory = folder == nil || values?.isDirectory == true
            // Mounts can report the automounter's localized name instead of their path name.
            let volume = url.path == "/" || values?.isVolume == true
            let name = switch (url.path, folder == nil || volume) {
            case ("/", _): "系統磁碟"
            case (_, true): url.lastPathComponent
            default: values?.localizedName ?? url.lastPathComponent
            }
            return RemoteFile(path: url.path, name: name,
                              directory: directory, bytes: directory ? nil : values?.fileSize.map(Int64.init),
                              modifiedAt: values?.contentModificationDate?.timeIntervalSince1970,
                              volume: volume)
        }
        let root = folder.flatMap { shareRoot(for: $0, roots: roots) }
        return RemoteDirectory(path: folder?.path, parent: folder?.path == root?.path ? nil : folder?.deletingLastPathComponent().path,
                               entries: files, hasMore: sorted.count > (page + 1) * 100, shareRoot: root?.path)
    }
}

@MainActor
extension CompressorStore {
    private var remoteWorkspaceBusy: Bool { isScanning || isRunning || isRelinking || isStopping }
    private var acceptsNewRemoteSource: Bool {
        guard !remoteWorkspaceBusy else { return false }
        if sourceFolders.isEmpty { return true }
        if jobs.isEmpty {
            return Set(sourceFolders.map(\.id)) == remoteScannedSourceIDs
        }
        return jobs.allSatisfy { $0.state == .completed || $0.state == .skipped || $0.state == .cancelled }
    }

    private var remoteSelectionRevision: String {
        let ids = sourceFolders.map(\.id.uuidString) + selectedJobs.map(\.id.uuidString)
        return RemoteTransport.hash(Data(ids.joined(separator: "/").utf8))
    }

    private var remoteTaskControls: RemoteTaskControls {
        RemoteTaskControls(runId: archiveRunID,
                           canPause: isRunning && !isPaused && !isStopping,
                           canResume: canResume && (isRunning || !settings.deleteOriginalAfterVerification),
                           canCancel: (isRunning || isPaused || hasPausedJobs) && !isStopping && !isRelinking)
    }

    func controlRemoteArchive(_ request: RemoteRequest) throws {
        let controls = remoteTaskControls
        guard request.runId == controls.runId else {
            throw RemoteFailure.message("批次已變更。請確認目前的任務後再試一次。")
        }
        switch request.operation {
        case .pause where controls.canPause: pause()
        case .resume where controls.canResume:
            resume(offersRelinking: false)
            guard isRunning && !isPaused else {
                throw RemoteFailure.message(alertMessage ?? "請檢查主機的來源與輸出位置，再繼續封存。")
            }
        case .cancel where controls.canCancel && request.deleteGenerated != nil:
            if isRunning && !isPaused { pause() }
            cancelArchive(request.deleteGenerated == true ? .deleteGenerated : .keepCompleted)
        default: throw RemoteFailure.message("目前無法執行此操作，請確認主機的任務狀態。")
        }
    }

    private var canEditRemoteQueue: Bool { !remoteWorkspaceBusy && !hasPausedJobs && !isPaused }

    private var remoteQueueRevision: String {
        let entries = sourceFolders.map(\.id.uuidString) + jobs.map {
            "\($0.id.uuidString):\($0.state.rawValue):\($0.isSelected)"
        }
        return RemoteTransport.hash(Data(entries.joined(separator: "/").utf8))
    }

    func editRemoteQueue(_ request: RemoteRequest) throws {
        let available = request.operation == .clearQueue ? !remoteWorkspaceBusy : canEditRemoteQueue
        guard available, request.revision == remoteQueueRevision else {
            throw RemoteFailure.message("隊列已變更，或主機正在處理工作。請確認隊列後再試。")
        }
        switch request.operation {
        case .clearQueue:
            clearSourceFolders()
            remoteScannedSourceIDs.removeAll()
            alertMessage = nil
            saveSessionNow()
        case .selectQueue:
            guard let selected = request.selected else { throw RemoteFailure.invalidResponse }
            var updated = jobs
            for index in updated.indices where
                (updated[index].state == .ready || updated[index].state == .failed) &&
                (request.projectId == nil || updated[index].sourceFolderID == request.projectId) {
                updated[index].isSelected = selected
            }
            jobs = updated
            saveSessionNow()
        case .requeue:
            guard (request.jobIds?.count ?? 0) <= 100 else { throw RemoteFailure.invalidResponse }
            let eligible = Set(jobs.filter {
                $0.state.canRequeue && (request.projectId == nil || $0.sourceFolderID == request.projectId)
            }.map(\.id))
            let ids = request.jobIds.map { Set($0).intersection(eligible) } ?? eligible
            guard !ids.isEmpty else { throw RemoteFailure.message("沒有可重新加入隊列的檔案。") }
            guard requeueJobs(ids: ids) else { throw RemoteFailure.message(alertMessage ?? "目前無法重新加入隊列。") }
        default:
            throw RemoteFailure.invalidResponse
        }
    }

    func remoteStatus(page: Int, request: RemoteRequest? = nil) -> RemoteStatus {
        let preview = (try? remoteSettings(recipe: request?.recipe, container: request?.container)) ?? settings
        let phase: String
        if isStopping { phase = "正在停止" }
        else if isPaused || hasPausedJobs { phase = "已暫停" }
        else if isRunning { phase = "封存中" }
        else if isRelinking { phase = "重新連結中" }
        else if !jobs.isEmpty && jobs.allSatisfy({ $0.state != .ready }) { phase = "已結束" }
        else { phase = "待命" }
        if isScanning {
            return RemoteStatus(phase: "掃描中", message: scanProgressText, progress: scanFraction,
                                sources: sourceFolders.prefix(16).map(\.url.path), jobs: [], hasMore: false,
                                canScan: false, canStart: false, revision: "")
        }
        let message = alertMessage ?? (currentJobName.isEmpty ? scanProgressText : currentJobName)
        let visible = jobs.dropFirst(page * 100).prefix(100)
        let selected = selectedJobs
        let groups = Dictionary(grouping: jobs, by: \.sourceFolderID)
        let queue = RemoteQueueSummary(revision: remoteQueueRevision, canEdit: canEditRemoteQueue,
            canClear: !remoteWorkspaceBusy && (!sourceFolders.isEmpty || !jobs.isEmpty),
            projects: sourceFolders.count, jobs: jobs.count, selected: selected.count,
            selectedBytes: selected.reduce(0) { $0 + $1.originalBytes },
            retryable: jobs.filter { $0.state.canRequeue }.count,
            projectSelections: Set(visible.map(\.sourceFolderID)).map { id in
                let eligible = (groups[id] ?? []).filter { $0.state == .ready || $0.state == .failed }
                return RemoteProjectSelection(id: id, editable: eligible.count, selected: eligible.filter(\.isSelected).count)
            })
        var summary = queue
        if canEditRemoteQueue {
            summary.estimatedBytes = selected.reduce(Int64(0)) {
                $0 + SmartCompressionPlanner.estimatedOutputBytes(for: $1, baseSettings: preview)
            }
        }
        return RemoteStatus(phase: phase, message: message, progress: overallProgress,
                            sources: sourceFolders.prefix(16).map(\.url.path),
                            jobs: visible.map {
            RemoteJob(id: $0.id, name: $0.relativePath, state: $0.state.label,
                      editable: canEditRemoteQueue && ($0.state == .ready || $0.state == .failed),
                      selected: $0.isSelected, projectId: $0.sourceFolderID, projectName: $0.sourceDisplayName,
                      kind: $0.mediaRole.conciseLabel, icon: $0.mediaRole.systemImage, bytes: $0.originalBytes,
                      progress: $0.state == .compressing || $0.state == .paused
                        ? liveProgress(for: $0.id)?.fraction ?? $0.progress : nil,
                      message: $0.message, failed: $0.state == .failed, retryable: $0.state.canRequeue,
                      specification: SmartCompressionPlanner.plan(for: $0, baseSettings: preview).specificationSummary,
                      detail: [$0.dimensionsText, $0.durationText].filter { $0 != "—" }.joined(separator: " · "))
        }, hasMore: jobs.count > (page + 1) * 100, canScan: acceptsNewRemoteSource,
                            canStart: !remoteWorkspaceBusy && !hasPausedJobs && !selectedJobs.isEmpty,
                            revision: remoteSelectionRevision, controls: remoteTaskControls, remainingTime: remainingTimeText, queue: summary)
    }

    func scanRemoteFolders(_ paths: [String]) throws {
        guard acceptsNewRemoteSource else {
            throw RemoteFailure.message("遠端工作區已有待處理的來源。請先完成該工作或在主機上清空來源。")
        }
        guard (1...16).contains(paths.count) else {
            throw RemoteFailure.message("請選擇 1 到 16 個專案資料夾。")
        }
        let manager = FileManager.default
        let folders = try paths.map { path in
            guard path.hasPrefix("/"), !path.utf8.contains(0), path.utf8.count <= 4096 else {
                throw RemoteFailure.message("無法開啟此路徑。")
            }
            let folder = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
            var isDirectory: ObjCBool = false
            guard manager.fileExists(atPath: folder.path, isDirectory: &isDirectory),
                  isDirectory.boolValue, manager.isReadableFile(atPath: folder.path), folder.path != "/" else {
                throw RemoteFailure.message("請選擇可讀取且具有上層資料夾的專案資料夾。")
            }
            return folder
        }
        let unique = Set(folders)
        guard unique.allSatisfy({ folder in
            !unique.contains(where: { $0 != folder && folder.path.hasPrefix($0.path + "/") })
        }) else { throw RemoteFailure.message("選取的資料夾彼此重疊，請移除其中的子資料夾。") }
        let previousSources = sourceFolders
        let previousJobs = jobs
        let previousProgress = scanProgressText
        clearSourceFolders()
        if !addSourceFolders(folders) || sourceFolders.count != unique.count {
            sourceFolders = previousSources
            jobs = previousJobs
            scanProgressText = previousProgress
            throw RemoteFailure.message("無法加入所選的專案資料夾。")
        }
        remoteScannedSourceIDs = Set(sourceFolders.map(\.id))
        alertMessage = nil
        scan()
    }

    func selectRemoteJob(id: UUID, selected: Bool) throws {
        guard !remoteWorkspaceBusy, !hasPausedJobs,
              let index = jobs.firstIndex(where: { $0.id == id && ($0.state == .ready || $0.state == .failed) }) else {
            throw RemoteFailure.message("檔案已變更或目前無法選取。")
        }
        jobs[index].isSelected = selected
    }

    private func remoteSettings(recipe: String?, container: String?) throws -> CompressionSettings {
        let recipes: [String: EncodingRecipe] = [
            "quality": .highQuality, "balanced": .balanced, "small": .spaceSaver, "custom": .custom
        ]
        guard let recipe, let preset = recipes[recipe] else { throw RemoteFailure.invalidResponse }
        var requested = settings
        requested.activateRecipe(preset)
        requested.deleteOriginalAfterVerification = false
        if let container {
            guard let format = OutputContainer.allCases.first(where: { $0.fileExtension == container }) else {
                throw RemoteFailure.invalidResponse
            }
            var profiles = requested.archiveProfiles ?? [:]
            var rules = profiles[preset.rawValue] ?? [:]
            for ext in VideoFileSupport.extensions {
                var rule = rules[ext] ?? ArchiveFormatRule()
                rule.container = format
                if format != .mkv && rule.audioCodec == .opus { rule.audioCodec = .aac }
                rules[ext] = rule
            }
            profiles[preset.rawValue] = rules
            requested.archiveProfiles = profiles
        }
        return requested
    }

    func startRemoteArchive(recipe: String?, container: String?, revision: String?) throws {
        guard !remoteWorkspaceBusy, !hasPausedJobs, !selectedJobs.isEmpty, revision == remoteSelectionRevision else {
            throw RemoteFailure.message("工作區已變更。請確認目前的檔案清單與工作狀態後再試。")
        }
        let previousSettings = settings
        let previousStrategy = outputStrategy
        let requested = try remoteSettings(recipe: recipe, container: container)
        settings = requested
        outputStrategy = .alongside
        alertMessage = nil
        start()
        if !isRunning {
            settings = previousSettings
            outputStrategy = previousStrategy
            throw RemoteFailure.message(alertMessage ?? "目前無法開始封存。")
        }
    }
}
