import CryptoKit
import Foundation
import Network
import Security

enum RemoteFailure: LocalizedError {
    case message(String)
    case invalidResponse
    case connection

    var errorDescription: String? {
        switch self {
        case .message(let message): return message
        case .invalidResponse: return "遠端裝置回傳了無法讀取的資料。"
        case .connection: return "無法連線。請確認 IP 及遠端裝置的連線設定。"
        }
    }
}

enum RemoteTransport {
    static let port = NWEndpoint.Port(rawValue: 47826)!
    private static let maxFrame = 512 * 1024
    private static let queue = DispatchQueue(label: "archive.remote.transport")

    static func server(identity: SecIdentity, port: NWEndpoint.Port, bindHost: NWEndpoint.Host?) throws -> NWListener {
        let tls = NWProtocolTLS.Options()
        guard let networkIdentity = sec_identity_create(identity) else { throw RemoteFailure.connection }
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, networkIdentity)
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv13)
        let parameters = NWParameters(tls: tls)
        if let bindHost {
            parameters.requiredLocalEndpoint = .hostPort(host: bindHost, port: port)
            return try NWListener(using: parameters)
        }
        return try NWListener(using: parameters, on: port)
    }

    static func client(ip: String, fingerprint: String? = nil, observation: RemoteCertificateObservation? = nil,
                       port: NWEndpoint.Port) -> NWConnection {
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv13)
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, trust, complete in
            let trust = sec_trust_copy_ref(trust).takeRetainedValue()
            let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate]
            guard let certificate = chain?.first else { complete(false); return }
            let digest = hash(SecCertificateCopyData(certificate) as Data)
            observation?.record(digest)
            complete(fingerprint == digest || (fingerprint == nil && observation != nil))
        }, queue)
        return NWConnection(host: NWEndpoint.Host(ip), port: port, using: NWParameters(tls: tls))
    }

    static func start(_ connection: NWConnection) {
        connection.start(queue: queue)
    }

    static func start(_ listener: NWListener) {
        listener.start(queue: queue)
    }

    static func receive<T: Decodable>(_ type: T.Type, from connection: NWConnection) async throws -> T {
        let header = try await read(4, from: connection)
        let length = header.reduce(0) { ($0 << 8) | Int($1) }
        guard (1...maxFrame).contains(length) else { throw RemoteFailure.invalidResponse }
        let data = try await read(length, from: connection)
        return try JSONDecoder().decode(type, from: data)
    }

    static func send<T: Encodable>(_ value: T, to connection: NWConnection) async throws {
        let body = try JSONEncoder().encode(value)
        guard body.count <= maxFrame else { throw RemoteFailure.invalidResponse }
        var length = UInt32(body.count).bigEndian
        var packet = withUnsafeBytes(of: &length) { Data($0) }
        packet.append(body)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: packet, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            })
        }
    }

    static func exchange<Request: Encodable, Reply: Decodable>(
        _ request: Request, with connection: NWConnection, reply: Reply.Type
    ) async throws -> Reply {
        let deadline = closeAfterDeadline(connection)
        defer { deadline.cancel(); connection.cancel() }
        return try await withTaskCancellationHandler {
            start(connection)
            try await send(request, to: connection)
            return try await receive(reply, from: connection)
        } onCancel: {
            connection.cancel()
        }
    }

    static func closeAfterDeadline(_ connection: NWConnection) -> Task<Void, Never> {
        Task.detached {
            do {
                try await Task.sleep(for: .seconds(10))
                connection.cancel()
            } catch {}
        }
    }

    static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func normalizedIP(_ value: String) -> String? {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        var ipv4 = in_addr()
        var ipv6 = in6_addr()
        guard inet_pton(AF_INET, value, &ipv4) == 1 || inet_pton(AF_INET6, value, &ipv6) == 1 else {
            return nil
        }
        return value
    }

    private static func read(_ count: Int, from connection: NWConnection) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                if let error { continuation.resume(throwing: error) }
                else if let data, data.count == count { continuation.resume(returning: data) }
                else { continuation.resume(throwing: RemoteFailure.connection) }
            }
        }
    }
}

/// A persistent P-256 identity used only by the pinned remote-control TLS listener.
struct RemoteIdentity: Codable {
    let privateKey: Data
    let certificate: Data

    func securityIdentity() throws -> SecIdentity {
        let attributes: [String: Any] = [
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256
        ]
        guard let key = SecKeyCreateWithData(privateKey as CFData, attributes as CFDictionary, nil),
              let certificate = SecCertificateCreateWithData(nil, certificate as CFData),
              let identity = SecIdentityCreate(nil, certificate, key) else {
            throw RemoteFailure.message("無法讀取遠端連線憑證。")
        }
        return identity
    }

    static func make(now: Date = Date()) throws -> Self {
        let key = P256.Signing.PrivateKey()
        let signatureAlgorithm = der(0x30, Data([0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02]))
        let name = der(0x30, der(0x31, der(0x30,
            Data([0x06, 0x03, 0x55, 0x04, 0x03]) + der(0x0c, Data("Media Archive Remote".utf8))
        )))
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMddHHmmss'Z'"
        let from = der(0x18, Data(formatter.string(from: now.addingTimeInterval(-86_400)).utf8))
        let to = der(0x18, Data(formatter.string(from: now.addingTimeInterval(10 * 365 * 86_400)).utf8))
        // SubjectPublicKeyInfo uses id-ecPublicKey and prime256v1.
        let keyAlgorithm = der(0x30, Data([
            0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01,
            0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07
        ]))
        let publicKey = der(0x30, keyAlgorithm + der(0x03, Data([0]) + key.publicKey.x963Representation))
        let serial = Data([1]) + Data((0..<15).map { _ in UInt8.random(in: .min ... .max) })
        let body = der(0x30, der(0x02, serial) + signatureAlgorithm + name + der(0x30, from + to) + name + publicKey)
        let signature = try key.signature(for: body).derRepresentation
        return Self(privateKey: key.x963Representation,
                    certificate: der(0x30, body + signatureAlgorithm + der(0x03, Data([0]) + signature)))
    }

    private static func der(_ tag: UInt8, _ contents: Data) -> Data {
        let count = contents.count
        let length: [UInt8]
        switch count {
        case 0..<128: length = [UInt8(count)]
        case 128..<256: length = [0x81, UInt8(count)]
        default: length = [0x82, UInt8(count >> 8), UInt8(count & 255)]
        }
        return Data([tag] + length) + contents
    }
}
