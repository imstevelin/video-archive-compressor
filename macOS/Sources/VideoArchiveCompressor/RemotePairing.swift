import Foundation

/// One SPAKE2 exchange. The library never sends the PIN over the connection.
final class RemotePairing {
    private typealias Start = @convention(c) (UInt8, UnsafePointer<UInt8>, UnsafeMutablePointer<UInt8>) -> OpaquePointer?
    private typealias Finish = @convention(c) (OpaquePointer, UnsafePointer<UInt8>, UnsafePointer<UInt8>, UnsafeMutablePointer<UInt8>) -> UInt8
    private typealias Verify = @convention(c) (UnsafePointer<UInt8>, UnsafePointer<UInt8>) -> UInt8
    private typealias Drop = @convention(c) (OpaquePointer) -> Void

    private struct Library {
        let start: Start
        let finish: Finish
        let verify: Verify
        let drop: Drop

        init?() {
            let bundled = Bundle.main.privateFrameworksURL?.appendingPathComponent("libarchive_pairing.dylib").path
            let developer = ProcessInfo.processInfo.environment["ARCHIVE_PAIRING_LIBRARY"]
            guard let path = [bundled, developer].compactMap({ $0 }).first(where: {
                FileManager.default.fileExists(atPath: $0)
            }), let handle = dlopen(path, RTLD_NOW | RTLD_LOCAL) else { return nil }
            guard let start = dlsym(handle, "archive_pair_start"), let finish = dlsym(handle, "archive_pair_finish"),
                  let verify = dlsym(handle, "archive_pair_verify"), let drop = dlsym(handle, "archive_pair_drop") else {
                dlclose(handle)
                return nil
            }
            self.start = unsafeBitCast(start, to: Start.self)
            self.finish = unsafeBitCast(finish, to: Finish.self)
            self.verify = unsafeBitCast(verify, to: Verify.self)
            self.drop = unsafeBitCast(drop, to: Drop.self)
        }
    }

    struct Proofs {
        let client: Data
        let server: Data

        func verify(_ proof: Data, fromServer: Bool) -> Bool {
            guard let library = RemotePairing.library, proof.count == 32 else { return false }
            return library.verify(Array(fromServer ? server : client), Array(proof)) == 1
        }
    }

    private static let library = Library()
    private let implementation: Library
    private var session: OpaquePointer?
    let message: Data

    init(pin: String, server: Bool) throws {
        guard let library = Self.library else {
            throw RemoteFailure.message("缺少配對元件。請確認使用完整的應用程式。")
        }
        var message = [UInt8](repeating: 0, count: 33)
        let password = Array(pin.utf8)
        guard password.count == 6, let session = library.start(server ? 1 : 0, password, &message) else {
            throw RemoteFailure.message("請輸入六位數 PIN 碼。")
        }
        implementation = library
        self.session = session
        self.message = Data(message)
    }

    func finish(message: Data, fingerprint: String) throws -> Proofs {
        let certificate = Array(fingerprint.utf8)
        guard let session, message.count == 33, certificate.count == 64 else { throw RemoteFailure.invalidResponse }
        self.session = nil
        var proofs = [UInt8](repeating: 0, count: 64)
        guard implementation.finish(session, Array(message), certificate, &proofs) == 1 else {
            throw RemoteFailure.invalidResponse
        }
        return Proofs(client: Data(proofs.prefix(32)), server: Data(proofs.suffix(32)))
    }

    deinit {
        if let session { implementation.drop(session) }
    }
}

final class RemoteCertificateObservation: @unchecked Sendable {
    private let lock = NSLock()
    private var fingerprint: String?
    func record(_ value: String) { lock.withLock { fingerprint = value } }
    func observed() -> String? { lock.withLock { fingerprint } }
}
