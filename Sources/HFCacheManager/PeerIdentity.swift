import CryptoKit
import Foundation
import Security

struct PeerIdentity {
    let identity: SecIdentity
    let fingerprint: String

    private struct Credentials: Codable {
        let key: Data
        let certificate: Data
    }

    static func load(in directory: URL) throws -> Self {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // Multipeer Connectivity's DTLS handshake rejected our EC identities. Keep
        // this filename distinct so an existing EC record can never be read as RSA.
        let file = directory.appendingPathComponent("rsa-identity.json")
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits as String: 2048
        ]
        let credentials: Credentials
        do {
            credentials = try JSONDecoder().decode(Credentials.self, from: Data(contentsOf: file))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, nil),
                  let keyData = SecKeyCopyExternalRepresentation(key, nil) else {
                throw AppError("Could not generate a peer identity.")
            }
            credentials = Credentials(key: keyData as Data, certificate: try selfSignedCertificate(for: key))
            try JSONEncoder().encode(credentials).write(to: file, options: .atomic)
        }

        var privateAttributes = attributes
        privateAttributes[kSecAttrKeyClass as String] = kSecAttrKeyClassPrivate
        guard let key = SecKeyCreateWithData(credentials.key as CFData, privateAttributes as CFDictionary, nil),
              let certificate = SecCertificateCreateWithData(nil, credentials.certificate as CFData),
              let identity = SecIdentityCreate(nil, certificate, key) else {
            throw AppError("Could not load the peer identity.")
        }
        return Self(identity: identity, fingerprint: fingerprint(of: certificate))
    }

    static func fingerprint(of certificate: SecCertificate) -> String {
        SHA256.hash(data: SecCertificateCopyData(certificate) as Data).map { String(format: "%02x", $0) }.joined()
    }

    static func validFingerprint(_ value: String?) -> String? {
        guard let value, value.utf8.count == 64,
              value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return value
    }

    private static func selfSignedCertificate(for key: SecKey) throws -> Data {
        let rsaOID = Data([0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01])
        let signatureAlgorithm = der(0x30, rsaOID + Data([0x0b, 0x05, 0x00]))
        let keyAlgorithm = der(0x30, rsaOID + Data([0x01, 0x05, 0x00]))
        let commonName = der(0x30, Data([0x06, 0x03, 0x55, 0x04, 0x03]) + der(0x0c, Data("HF Cache Manager".utf8)))
        let name = der(0x30, der(0x31, commonName))
        let validity = der(0x30, der(0x17, Data("200101000000Z".utf8)) + der(0x18, Data("20500101000000Z".utf8)))
        let serial = der(0x02, Data(UUID().uuidString.utf8.prefix(16)))
        guard let publicKey = SecKeyCopyPublicKey(key), let publicBytes = SecKeyCopyExternalRepresentation(publicKey, nil) else {
            throw AppError("Could not export the peer public key.")
        }
        let publicInfo = der(0x30, keyAlgorithm + der(0x03, Data([0]) + (publicBytes as Data)))
        // X.509 v1 certificate used only as an explicitly pinned peer identity.
        let body = der(0x30, serial + signatureAlgorithm + name + validity + name + publicInfo)
        guard let signature = SecKeyCreateSignature(key, .rsaSignatureMessagePKCS1v15SHA256, body as CFData, nil) else {
            throw AppError("Could not sign the peer certificate.")
        }
        return der(0x30, body + signatureAlgorithm + der(0x03, Data([0]) + (signature as Data)))
    }

    private static func der(_ tag: UInt8, _ value: Data) -> Data {
        let count = value.count
        if count < 128 { return Data([tag, UInt8(count)]) + value }
        if count <= 255 { return Data([tag, 0x81, UInt8(count)]) + value }
        return Data([tag, 0x82, UInt8(count >> 8), UInt8(count & 255)]) + value
    }
}
