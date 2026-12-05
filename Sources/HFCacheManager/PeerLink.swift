import Foundation
import Network
import Security

struct PeerID: Hashable {
    let fingerprint: String
    let displayName: String

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.fingerprint == rhs.fingerprint }
    func hash(into hasher: inout Hasher) { hasher.combine(fingerprint) }
}

struct LocalNetworkDenied: LocalizedError {
    var errorDescription: String? {
        "Allow HF Cache Manager under System Settings → Privacy & Security → Local Network."
    }
}

@MainActor
final class PeerLink {
    private enum Kind: UInt8 { case message = 1, archive = 2 }

    struct Archive: Codable {
        let name: String
        let size: UInt64
        var source: String?
        var move: Bool?
    }

    private struct OutgoingArchive {
        let file: URL
        let name: String
        let source: String
        let move: Bool
        let progress: (Int) -> Void
        let completion: (Error?) -> Void
    }

    private enum Output {
        case message(Data, inventory: Bool)
        case archive(OutgoingArchive)
    }

    private static let chunk = 1_048_576
    private static let maxMessage = 4_000_000
    let connection: NWConnection
    var ready: ((String) -> Void)?
    var closed: ((Error) -> Void)?
    var message: ((Data) throws -> Void)?
    var acceptsArchive: ((String) -> Bool)?
    var archiveProgress: ((Archive, Int) -> Void)?
    var archiveReceived: ((URL, String) -> Void)?
    private var outputs: [Output] = []
    private var sending = false
    private var open = false
    private var finished = false

    init(connection: NWConnection) { self.connection = connection }

    static func parameters(_ identity: PeerIdentity, expected: String? = nil) throws -> NWParameters {
        guard let credential = sec_identity_create(identity.identity) else {
            throw AppError("Could not prepare the local peer certificate.")
        }
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        sec_protocol_options_set_local_identity(options, credential)
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_set_peer_authentication_required(options, true)
        sec_protocol_options_set_verify_block(options, { _, trust, reply in
            let peerTrust = sec_trust_copy_ref(trust).takeRetainedValue()
            let certificates = SecTrustCopyCertificateChain(peerTrust) as? [SecCertificate]
            let fingerprint = certificates?.first.map(PeerIdentity.fingerprint(of:))
            reply(fingerprint != nil && (expected == nil || fingerprint == expected))
        }, .global(qos: .userInitiated))
        let tcp = NWProtocolTCP.Options()
        tcp.enableKeepalive = true
        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.includePeerToPeer = false
        return parameters
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self else { return }
                switch state {
                case .ready: self.didBecomeReady()
                case .waiting:
                    if let path = self.connection.currentPath { self.checkPermission(on: path) }
                case .failed(let error): self.close(error)
                case .cancelled: self.close()
                default: break
                }
            }
        }
        connection.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in self?.checkPermission(on: path) }
        }
        connection.start(queue: .main)
    }

    private func checkPermission(on path: NWPath) {
        if path.status == .unsatisfied, path.unsatisfiedReason == .localNetworkDenied {
            close(LocalNetworkDenied())
        }
    }

    private func didBecomeReady() {
        guard !finished, !open else { return }
        let tls = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata
        var fingerprint: String?
        if let tls {
            sec_protocol_metadata_access_peer_certificate_chain(tls.securityProtocolMetadata) { certificate in
                if fingerprint == nil {
                    fingerprint = PeerIdentity.fingerprint(of: sec_certificate_copy_ref(certificate).takeRetainedValue())
                }
            }
        }
        guard let fingerprint else {
            close(AppError("The peer did not provide a certificate."))
            return
        }
        open = true
        ready?(fingerprint)
        Task { await readMessages() }
    }

    func send(_ data: Data, inventory: Bool = false) throws {
        guard open, !finished else { throw AppError("The peer disconnected.") }
        guard data.count <= Self.maxMessage else { throw AppError("The peer message is too large.") }
        if inventory {
            outputs.removeAll {
                if case .message(_, inventory: true) = $0 { return true }
                return false
            }
        }
        outputs.append(.message(data, inventory: inventory))
        drain()
    }

    func sendArchive(_ file: URL, name: String, source: String, move: Bool,
                     progress: @escaping (Int) -> Void, completion: @escaping (Error?) -> Void) {
        guard open, !finished else {
            completion(AppError("The peer disconnected."))
            return
        }
        outputs.append(.archive(OutgoingArchive(file: file, name: name, source: source, move: move,
                                                progress: progress, completion: completion)))
        drain()
    }

    func close(_ error: Error = AppError("The peer disconnected.")) {
        guard !finished else { return }
        finished = true
        connection.stateUpdateHandler = nil
        connection.pathUpdateHandler = nil
        connection.cancel()
        let queued = outputs
        outputs = []
        for output in queued {
            if case .archive(let archive) = output { archive.completion(error) }
        }
        closed?(error)
    }

    private func drain() {
        guard !sending else { return }
        sending = true
        Task {
            defer { sending = false }
            while !finished, !outputs.isEmpty {
                let output = outputs.removeFirst()
                do {
                    switch output {
                    case .message(let data, _):
                        try await writeFrame(.message, data)
                    case .archive(let archive):
                        do {
                            try await writeArchive(archive)
                            archive.completion(nil)
                        } catch {
                            archive.completion(error)
                            throw error
                        }
                    }
                } catch {
                    close(error)
                }
            }
        }
    }

    private func writeFrame(_ kind: Kind, _ payload: Data) async throws {
        var header = Data([kind.rawValue])
        var length = UInt64(payload.count).bigEndian
        withUnsafeBytes(of: &length) { header.append(contentsOf: $0) }
        try await write(header + payload)
    }

    private func writeArchive(_ archive: OutgoingArchive) async throws {
        let handle = try FileHandle(forReadingFrom: archive.file)
        defer { try? handle.close() }
        let total = try handle.seekToEnd()
        var left = total
        var lastPercent = 0
        let header = try JSONEncoder().encode(Archive(name: archive.name, size: total, source: archive.source, move: archive.move))
        try handle.seek(toOffset: 0)
        try await writeFrame(.archive, header)
        while left > 0 {
            let count = Int(min(left, UInt64(Self.chunk)))
            guard let data = try handle.read(upToCount: count), data.count == count else {
                throw AppError("The outgoing archive changed during transfer.")
            }
            try await write(data)
            left -= UInt64(count)
            let percent = Self.percent(remaining: left, total: total)
            if percent != lastPercent {
                lastPercent = percent
                archive.progress(percent)
            }
        }
    }

    private static func percent(remaining: UInt64, total: UInt64) -> Int {
        min(99, Int(100 * Double(total - remaining) / Double(total)))
    }

    private func readMessages() async {
        do {
            while !finished {
                let header = try await read(9)
                guard let kind = Kind(rawValue: header[0]) else { throw AppError("Unknown peer message.") }
                let length = header.dropFirst().reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
                let limit = kind == .archive ? 1_024 : Self.maxMessage
                guard length > 0, length <= limit else { throw AppError("Invalid peer message length.") }
                let data = try await read(Int(length))
                switch kind {
                case .message: try message?(data)
                case .archive: try await readArchive(JSONDecoder().decode(Archive.self, from: data))
                }
            }
        } catch {
            close(error)
        }
    }

    private func readArchive(_ archive: Archive) async throws {
        guard archive.size > 0, acceptsArchive?(archive.name) == true else {
            throw AppError("The destination could not accept the archive.")
        }
        archiveProgress?(archive, 0)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        guard FileManager.default.createFile(atPath: file.path, contents: nil) else {
            throw AppError("Could not create the temporary archive.")
        }
        var delivered = false
        defer { if !delivered { try? FileManager.default.removeItem(at: file) } }
        let handle = try FileHandle(forWritingTo: file)
        var left = archive.size
        var lastPercent = 0
        do {
            while left > 0 {
                let data = try await read(Int(min(left, UInt64(Self.chunk))))
                try handle.write(contentsOf: data)
                left -= UInt64(data.count)
                let percent = Self.percent(remaining: left, total: archive.size)
                if percent != lastPercent {
                    lastPercent = percent
                    archiveProgress?(archive, percent)
                }
            }
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }
        guard let receiver = archiveReceived else { return }
        delivered = true
        receiver(file, archive.name)
    }

    private func write(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            })
        }
    }

    private func read(_ count: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                if let error { continuation.resume(throwing: error) }
                else if let data, data.count == count { continuation.resume(returning: data) }
                else { continuation.resume(throwing: AppError("The peer closed the connection.")) }
            }
        }
    }
}
