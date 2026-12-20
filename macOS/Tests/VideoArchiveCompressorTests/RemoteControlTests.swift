import Foundation
import Network
import XCTest
@testable import VideoArchiveCompressor

final class RemoteControlTests: XCTestCase {
    @MainActor
    func testContinuousRemoteFileAndQueueLists() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("remote-list-\(UUID())")
        let source = root.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for index in 0..<105 {
            try Data("Synthetic test file".utf8).write(to: source.appendingPathComponent("item-\(index).txt"))
        }
        let port = try XCTUnwrap(NWEndpoint.Port(rawValue: UInt16.random(in: 49152...65535)))
        let store = CompressorStore(sessionURL: root.appendingPathComponent("host/session.json"))
        let host = RemoteControl(store: store, directory: root.appendingPathComponent("host/pairs"),
                                 port: port, bindHost: "127.0.0.1")
        let client = RemoteControl(store: CompressorStore(sessionURL: root.appendingPathComponent("client/session.json")),
                                   directory: root.appendingPathComponent("client/pairs"), port: port)
        host.setEnabled(true, sharing: [source])
        defer { host.stop() }
        try await until { host.enabled || host.error != nil }
        XCTAssertNil(host.error)
        let peer = try await client.pair(ip: "127.0.0.1", pin: host.pairingCode)
        let shares = try await client.send(.init(operation: .browse), to: peer).directory
        XCTAssertEqual(shares?.entries.map(\.name), [source.lastPathComponent])
        let listing = try await client.sendComplete(.init(operation: .browse, path: source.path), to: peer).directory
        XCTAssertEqual(listing?.entries.count, 105)
        XCTAssertEqual(listing?.hasMore, false)
        _ = try await client.sendComplete(.init(operation: .scan, path: source.path), to: peer)
        try await until { !store.isScanning }
        let status = try await client.sendComplete(.init(operation: .status), to: peer).status
        XCTAssertEqual(status?.jobs.count, 105)
        XCTAssertEqual(status?.hasMore, false)
        let revision = try XCTUnwrap(status?.queue?.revision)
        let cleared = try await client.sendComplete(.init(operation: .clearQueue, revision: revision), to: peer)
        XCTAssertEqual(cleared.status?.jobs.count, 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: source.path).count, 105)
    }

    @MainActor
    func testPairBrowseArchiveRotateReconnectAndRevoke() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("remote-test-\(UUID())")
        let input = root.appendingPathComponent("遠端合成專案")
        try FileManager.default.createDirectory(at: input, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = Data("synthetic archive content".utf8)
        let source = input.appendingPathComponent("附件.txt")
        try bytes.write(to: source)
        let port = try XCTUnwrap(NWEndpoint.Port(rawValue: UInt16.random(in: 49152...65535)))
        let store = CompressorStore(sessionURL: root.appendingPathComponent("host/session.json"))
        let clientStore = CompressorStore(sessionURL: root.appendingPathComponent("client/session.json"))
        let hostPath = root.appendingPathComponent("host/pairs")
        let clientPath = root.appendingPathComponent("client/pairs")
        let host = RemoteControl(store: store, directory: hostPath, port: port, bindHost: "127.0.0.1",
                                 pinLifetime: .seconds(3))
        let client = RemoteControl(store: clientStore, directory: clientPath, port: port)
        host.setEnabled(true, sharing: [root])
        defer { host.stop() }
        try await until { host.enabled || host.error != nil }
        XCTAssertNil(host.error)
        let pin = host.pairingCode
        let peer = try await client.pair(ip: "127.0.0.1", pin: pin)
        XCTAssertEqual(host.clients.count, 1)
        try host.setHostName("  測試工作站  ")
        await client.refreshPeerConnections()
        XCTAssertEqual(client.peers.first?.name, "測試工作站")
        XCTAssertEqual(client.peerConnections[peer.id], true)
        let pairedAgain = try await client.pair(ip: "127.0.0.1", pin: pin)
        XCTAssertEqual(pairedAgain.id, peer.id)
        XCTAssertEqual(pairedAgain.credential, peer.credential)
        XCTAssertEqual(pairedAgain.name, "測試工作站")
        XCTAssertEqual(host.clients.count, 1)
        let shares = try await client.send(RemoteRequest(operation: .browse), to: peer)
        XCTAssertEqual(shares.directory?.entries.count, 1)
        let shared = try XCTUnwrap(shares.directory?.entries.first)
        let top = try await client.send(RemoteRequest(operation: .browse, path: shared.path), to: peer)
        XCTAssertNil(top.directory?.parent)
        let link = root.appendingPathComponent("outside")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root.deletingLastPathComponent())
        for operation in [RemoteRequest.Operation.browse, .scan] {
            for path in [root.deletingLastPathComponent().path, link.path] {
                do {
                    _ = try await client.send(RemoteRequest(operation: operation, path: path), to: peer)
                    XCTFail("Unshared folder accepted")
                } catch { XCTAssertTrue(error.localizedDescription.contains("共享")) }
            }
        }
        let directory = try await client.send(RemoteRequest(operation: .browse, path: input.path), to: peer).directory
        XCTAssertEqual(directory?.entries.map(\.name), ["附件.txt"])
        XCTAssertEqual(directory?.entries.first?.bytes, Int64(bytes.count))
        XCTAssertNotNil(directory?.entries.first?.modifiedAt)
        let other = root.appendingPathComponent("第二個專案")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try bytes.write(to: other.appendingPathComponent("第二個附件.txt"))
        let scan = try await client.send(RemoteRequest(operation: .scan, paths: [input.path, other.path]), to: peer)
        XCTAssertEqual(scan.status?.phase, "掃描中")
        XCTAssertEqual(scan.status?.showsQueue, true)
        try await until { !store.isScanning }
        let status = try await client.send(RemoteRequest(operation: .status), to: peer).status
        XCTAssertEqual(status?.jobs.count, 2)
        XCTAssertEqual(status?.queue?.estimatedBytes, store.estimatedOutputBytes)
        XCTAssertEqual(status?.showsQueue, true)
        let job = try XCTUnwrap(status?.jobs.first { $0.name == "附件.txt" })
        XCTAssertEqual(job.projectName, "遠端合成專案")
        XCTAssertEqual(job.bytes, Int64(bytes.count))
        XCTAssertNotNil(job.projectId)
        let readied = try await client.send(RemoteRequest(operation: .select, jobID: job.id, selected: true), to: peer)
        store.settings.deleteOriginalAfterVerification = true
        let started = try await client.send(RemoteRequest(operation: .start, recipe: "balanced", container: "mkv",
                                                         revision: readied.status?.revision), to: peer)
        XCTAssertEqual(started.status?.phase, "封存中")
        try await until { !store.isRunning }
        XCTAssertEqual(store.jobs.first?.state, .completed)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(store.jobs.first { $0.displayName == "附件.txt" }?.outputURL)), bytes)
        XCTAssertEqual(try Data(contentsOf: source), bytes)

        try await until { host.pairingCode != pin }
        let afterRotation = try await client.send(RemoteRequest(operation: .status), to: peer)
        XCTAssertEqual(afterRotation.status?.phase, "已結束")
        let unpaired = RemoteControl(store: clientStore, directory: root.appendingPathComponent("unpaired"), port: port)
        do {
            _ = try await unpaired.pair(ip: "127.0.0.1", pin: pin)
            XCTFail("Previous PIN remained valid")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("PIN"))
        }

        host.stop()
        await client.refreshPeerConnections()
        XCTAssertEqual(client.peerConnections[peer.id], false)
        let restoredHost = RemoteControl(store: store, directory: hostPath, port: port, bindHost: "127.0.0.1")
        let restoredClient = RemoteControl(store: clientStore, directory: clientPath, port: port)
        restoredHost.setEnabled(true, sharing: [other])
        defer { restoredHost.stop() }
        try await until { restoredHost.enabled || restoredHost.error != nil }
        let savedPeer = try XCTUnwrap(restoredClient.peers.first)
        XCTAssertEqual(savedPeer.name, "測試工作站")
        XCTAssertEqual(restoredHost.fingerprint, peer.fingerprint)
        XCTAssertEqual(restoredHost.deviceName, "測試工作站")
        let restricted = try await restoredClient.send(RemoteRequest(operation: .status), to: savedPeer)
        XCTAssertNotNil(restricted.shareSession)
        XCTAssertNotEqual(afterRotation.shareSession, restricted.shareSession)
        XCTAssertEqual(restricted.status?.sources, [])
        XCTAssertEqual(restricted.status?.jobs.count, 0)
        XCTAssertEqual(restricted.status?.canStart, false)
        do {
            _ = try await restoredClient.send(RemoteRequest(operation: .clearQueue, revision: afterRotation.status?.queue?.revision), to: savedPeer)
            XCTFail("Cleared a queue outside the new share")
        } catch { XCTAssertTrue(error.localizedDescription.contains("共享")) }
        XCTAssertEqual(store.jobs.count, 2)

        restoredHost.revoke(try XCTUnwrap(restoredHost.clients.first))
        do {
            _ = try await restoredClient.send(RemoteRequest(operation: .status), to: savedPeer)
            XCTFail("Revoked peer retained access")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("移除"))
        }
    }

    @MainActor
    func testRemoteControlTargetsCurrentBatchAndPreservesSourceOnCancel() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("remote-control-\(UUID())")
        let input = root.appendingPathComponent("控制測試")
        try FileManager.default.createDirectory(at: input, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = input.appendingPathComponent("合成附件.txt")
        let payload = Data("archive control fixture".utf8)
        try payload.write(to: source)
        let port = try XCTUnwrap(NWEndpoint.Port(rawValue: UInt16.random(in: 49152...65535)))
        let store = CompressorStore(sessionURL: root.appendingPathComponent("host/session.json"))
        let host = RemoteControl(store: store, directory: root.appendingPathComponent("host/pairs"),
                                 port: port, bindHost: "127.0.0.1")
        let client = RemoteControl(store: CompressorStore(sessionURL: root.appendingPathComponent("client/session.json")),
                                   directory: root.appendingPathComponent("client/pairs"), port: port)
        host.setEnabled(true, sharing: [root])
        defer { host.stop() }
        try await until { host.enabled || host.error != nil }
        let peer = try await client.pair(ip: "127.0.0.1", pin: host.pairingCode)
        _ = try await client.send(RemoteRequest(operation: .scan, path: input.path), to: peer)
        try await until { !store.isScanning }

        let previous = store.archiveRunID
        store.start()
        XCTAssertTrue(store.isRunning)
        let run = store.archiveRunID
        XCTAssertNotEqual(run, previous)
        // Pause on the host before yielding so a tiny fixture cannot finish before the first request.
        store.pause()
        do {
            _ = try await client.send(RemoteRequest(operation: .resume, runId: previous), to: peer)
            XCTFail("A stale run identifier controlled a replacement batch")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("批次已變更"))
        }
        XCTAssertTrue(store.isPaused)
        let resumed = try await client.send(RemoteRequest(operation: .resume, runId: run), to: peer)
        XCTAssertEqual(resumed.status?.controls?.canPause, true)
        try await until { !store.isRunning }
        XCTAssertEqual(store.jobs.first?.state, .completed)

        // Use a new project so the cancellation path can be asserted independently.
        let next = root.appendingPathComponent("取消測試")
        try FileManager.default.createDirectory(at: next, withIntermediateDirectories: true)
        let nextFile = next.appendingPathComponent("保留附件.txt")
        try payload.write(to: nextFile)
        _ = try await client.send(RemoteRequest(operation: .scan, path: next.path), to: peer)
        try await until { !store.isScanning }
        store.start()
        let active = try XCTUnwrap(store.remoteStatus(page: 0).controls)
        XCTAssertTrue(active.canPause)
        XCTAssertTrue(active.canCancel)
        XCTAssertThrowsError(try store.controlRemoteArchive(RemoteRequest(operation: .cancel, runId: run,
                                                                          deleteGenerated: false)))
        try store.controlRemoteArchive(RemoteRequest(operation: .cancel, runId: active.runId, deleteGenerated: false))
        XCTAssertEqual(store.remoteStatus(page: 0).phase, "正在停止")
        try await until { !store.isRunning }
        XCTAssertEqual(store.jobs.first?.state, .cancelled)
        XCTAssertEqual(try Data(contentsOf: nextFile), payload)
    }

    @MainActor
    func testRemoteQueueSelectRetryAndClearRetainsArchivedFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("remote-queue-\(UUID())")
        let input = root.appendingPathComponent("隊列測試")
        try FileManager.default.createDirectory(at: input, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = input.appendingPathComponent("合成附件.txt")
        let pending = input.appendingPathComponent("等待中的附件.txt")
        let bytes = Data("queue fixture".utf8)
        try bytes.write(to: source)
        try bytes.write(to: pending)
        let port = try XCTUnwrap(NWEndpoint.Port(rawValue: UInt16.random(in: 49152...65535)))
        let store = CompressorStore(sessionURL: root.appendingPathComponent("host/session.json"))
        let host = RemoteControl(store: store, directory: root.appendingPathComponent("host/pairs"),
                                 port: port, bindHost: "127.0.0.1")
        let client = RemoteControl(store: CompressorStore(sessionURL: root.appendingPathComponent("client/session.json")),
                                   directory: root.appendingPathComponent("client/pairs"), port: port)
        host.setEnabled(true, sharing: [root])
        defer { host.stop() }
        try await until { host.enabled || host.error != nil }
        let peer = try await client.pair(ip: "127.0.0.1", pin: host.pairingCode)
        _ = try await client.send(RemoteRequest(operation: .scan, path: input.path), to: peer)
        try await until { !store.isScanning }
        let index = try XCTUnwrap(store.jobs.firstIndex { $0.relativePath == source.lastPathComponent })
        store.jobs[index].state = .failed
        store.jobs[index].message = "合成失敗案例"
        let job = store.jobs[index]
        let initial = try await client.send(RemoteRequest(operation: .status), to: peer)
        let queue = try XCTUnwrap(initial.status?.queue)
        XCTAssertEqual(queue.retryable, 1)
        let deselected = try await client.send(RemoteRequest(operation: .selectQueue, selected: false,
                                                            revision: queue.revision, projectId: job.sourceFolderID), to: peer)
        XCTAssertEqual(deselected.status?.queue?.selected, 0)
        do {
            _ = try await client.send(RemoteRequest(operation: .clearQueue, revision: queue.revision), to: peer)
            XCTFail("A stale confirmation cleared a changed queue")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("隊列已變更"))
        }
        let requeued = try await client.send(RemoteRequest(operation: .requeue, revision: deselected.status?.queue?.revision,
                                                          jobIds: [job.id]), to: peer)
        XCTAssertEqual(requeued.status?.queue?.selected, 1)
        XCTAssertEqual(requeued.status?.queue?.retryable, 0)
        XCTAssertEqual(requeued.status?.canStart, true)
        _ = try await client.send(RemoteRequest(operation: .start, recipe: "balanced", revision: requeued.status?.revision), to: peer)
        try await until { !store.isRunning }
        let output = try XCTUnwrap(store.jobs.first { $0.id == job.id }?.outputURL)
        XCTAssertTrue(store.jobs.contains { $0.state == .ready })
        let idle = try await client.send(RemoteRequest(operation: .status), to: peer)
        let cleared = try await client.send(RemoteRequest(operation: .clearQueue, revision: idle.status?.queue?.revision), to: peer)
        XCTAssertEqual(cleared.status?.queue?.jobs, 0)
        XCTAssertEqual(cleared.status?.canScan, true)
        XCTAssertEqual(cleared.status?.showsQueue, false)
        XCTAssertEqual(try Data(contentsOf: source), bytes)
        XCTAssertEqual(try Data(contentsOf: pending), bytes)
        XCTAssertEqual(try Data(contentsOf: output), bytes)
        XCTAssertTrue(store.historyEntries.contains { $0.id == job.id })
    }

    func testBreadcrumbKeepsRemotePathSyntax() {
        XCTAssertEqual(RemotePathComponent.components(of: "/Users/合成/影片").map(\.path),
                       ["/", "/Users", "/Users/合成", "/Users/合成/影片"])
        XCTAssertEqual(RemotePathComponent.components(of: #"C:\測試\影片"#).map(\.path),
                       [#"C:\"#, #"C:\測試"#, #"C:\測試\影片"#])
        XCTAssertEqual(RemotePathComponent.components(of: #"\\主機\共享\影片"#).map(\.path),
                       [#"\\主機\共享"#, #"\\主機\共享\影片"#])
    }

    func testPairingProofIsBoundToTheObservedCertificate() throws {
        let client = try RemotePairing(pin: "012345", server: false)
        let host = try RemotePairing(pin: "012345", server: true)
        let hostProofs = try host.finish(message: client.message, fingerprint: String(repeating: "a", count: 64))
        let clientProofs = try client.finish(message: host.message, fingerprint: String(repeating: "b", count: 64))
        XCTAssertFalse(clientProofs.verify(hostProofs.server, fromServer: true))
        XCTAssertFalse(hostProofs.verify(clientProofs.client, fromServer: false))
    }

    @MainActor
    private func until(_ condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw RemoteFailure.message("等待迴路測試逾時。")
    }
}
