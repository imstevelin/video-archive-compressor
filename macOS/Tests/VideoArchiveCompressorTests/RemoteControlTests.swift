import Foundation
import Network
import XCTest
@testable import VideoArchiveCompressor

final class RemoteControlTests: XCTestCase {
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
        host.setEnabled(true)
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
        let directory = try await client.send(RemoteRequest(operation: .browse, path: input.path), to: peer).directory
        XCTAssertEqual(directory?.entries.map(\.name), ["附件.txt"])
        let other = root.appendingPathComponent("第二個專案")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try bytes.write(to: other.appendingPathComponent("第二個附件.txt"))
        let scan = try await client.send(RemoteRequest(operation: .scan, paths: [input.path, other.path]), to: peer)
        XCTAssertEqual(scan.status?.phase, "掃描中")
        try await until { !store.isScanning }
        let status = try await client.send(RemoteRequest(operation: .status), to: peer).status
        XCTAssertEqual(status?.jobs.count, 2)
        let job = try XCTUnwrap(status?.jobs.first { $0.name == "附件.txt" })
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
        restoredHost.setEnabled(true)
        defer { restoredHost.stop() }
        try await until { restoredHost.enabled || restoredHost.error != nil }
        let savedPeer = try XCTUnwrap(restoredClient.peers.first)
        XCTAssertEqual(savedPeer.name, "測試工作站")
        XCTAssertEqual(restoredHost.fingerprint, peer.fingerprint)
        XCTAssertEqual(restoredHost.deviceName, "測試工作站")
        _ = try await restoredClient.send(RemoteRequest(operation: .status), to: savedPeer)

        restoredHost.revoke(try XCTUnwrap(restoredHost.clients.first))
        do {
            _ = try await restoredClient.send(RemoteRequest(operation: .status), to: savedPeer)
            XCTFail("Revoked peer retained access")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("移除"))
        }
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
