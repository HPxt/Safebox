import Crypto
import Foundation

public struct VaultEnvelopeCodec: Sendable {
    public init() {}

    public func encrypt(plaintextUTF8: Data, key: Data, nonce12: Data) throws -> VaultSnapshotV2Envelope {
        guard nonce12.count == 12 else {
            throw VaultCryptoError.invalidNonceLength
        }
        let symmetricKey = SymmetricKey(data: key)
        let nonce = try AES.GCM.Nonce(data: nonce12)
        let sealed = try AES.GCM.seal(plaintextUTF8, using: symmetricKey, nonce: nonce)
        let webCryptoPayload = sealed.ciphertext + sealed.tag

        return VaultSnapshotV2Envelope(
            nonce: nonce12.base64EncodedString(),
            encrypted: webCryptoPayload.base64EncodedString()
        )
    }

    public func decrypt(envelope: VaultSnapshotV2Envelope, key: Data) throws -> Data {
        guard envelope.version == "vault-snapshot-v2" else {
            throw VaultCryptoError.invalidEnvelopeVersion
        }
        guard let nonceData = Data(base64Encoded: envelope.nonce),
              nonceData.count == 12,
              let encryptedData = Data(base64Encoded: envelope.encrypted) else {
            throw VaultCryptoError.invalidBase64
        }

        let symmetricKey = SymmetricKey(data: key)
        let nonce = try AES.GCM.Nonce(data: nonceData)
        guard encryptedData.count >= 16 else {
            throw VaultCryptoError.invalidCiphertext
        }
        let tagStart = encryptedData.count - 16
        let ciphertext = encryptedData.prefix(tagStart)
        let tag = encryptedData.suffix(16)
        let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
        return try AES.GCM.open(box, using: symmetricKey)
    }

    public func canonicalEnvelopeJSON(envelope: VaultSnapshotV2Envelope) throws -> Data {
        // Fixed order must remain exactly: version, nonce, encrypted.
        let json = "{\"version\":\"\(escapeJSON(envelope.version))\",\"nonce\":\"\(escapeJSON(envelope.nonce))\",\"encrypted\":\"\(escapeJSON(envelope.encrypted))\"}"
        return Data(json.utf8)
    }

    public func dataHashHexLower(envelope: VaultSnapshotV2Envelope) throws -> String {
        let canonical = try canonicalEnvelopeJSON(envelope: envelope)
        return Data(SHA256.hash(data: canonical)).map { String(format: "%02x", $0) }.joined()
    }

    public func dataHashHexLower(envelopeJSON: String) -> String {
        Data(SHA256.hash(data: Data(envelopeJSON.utf8))).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - vault-snapshot-v3 (docs/vault-protocol-spec.md §4A)

    public static let aadContext = "safebox/vault-aad/v1"

    /// Spec §4A.3 rule 4: lowercase, then require the canonical 8-4-4-4-12 hex UUID.
    public static func canonicalUserId(_ userId: String) throws -> String {
        let lowered = userId.lowercased()
        let bytes = Array(lowered.utf8)
        guard bytes.count == 36 else {
            throw VaultCryptoError.invalidUserId
        }
        for (index, byte) in bytes.enumerated() {
            if index == 8 || index == 13 || index == 18 || index == 23 {
                guard byte == UInt8(ascii: "-") else { throw VaultCryptoError.invalidUserId }
            } else {
                let isDigit = byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")
                let isHexLetter = byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "f")
                guard isDigit || isHexLetter else { throw VaultCryptoError.invalidUserId }
            }
        }
        return lowered
    }

    /// AAD = LP(context) || LP(version) || LP(alg) || LP(kdf) || LP(userId),
    /// LP(x) = uint32 big-endian byte length || UTF-8 bytes.
    public func additionalData(version: String, alg: String, kdf: String, userId: String) throws -> Data {
        let fields = [Self.aadContext, version, alg, kdf, try Self.canonicalUserId(userId)]
        var aad = Data()
        for field in fields {
            let bytes = Data(field.utf8)
            let length = UInt32(bytes.count)
            aad.append(contentsOf: [
                UInt8((length >> 24) & 0xff),
                UInt8((length >> 16) & 0xff),
                UInt8((length >> 8) & 0xff),
                UInt8(length & 0xff),
            ])
            aad.append(bytes)
        }
        return aad
    }

    public func encryptV3(plaintextUTF8: Data, key: Data, nonce12: Data, userId: String) throws -> VaultSnapshotV3Envelope {
        guard nonce12.count == 12 else {
            throw VaultCryptoError.invalidNonceLength
        }
        guard key.count == 32 else {
            throw VaultCryptoError.invalidKeyLength
        }
        let aad = try additionalData(
            version: VaultSnapshotV3Envelope.versionValue,
            alg: VaultSnapshotV3Envelope.algA256GCM,
            kdf: VaultSnapshotV3Envelope.kdfPBKDF2Argon2id,
            userId: userId
        )
        let sealed = try AES.GCM.seal(
            plaintextUTF8,
            using: SymmetricKey(data: key),
            nonce: try AES.GCM.Nonce(data: nonce12),
            authenticating: aad
        )
        let webCryptoPayload = sealed.ciphertext + sealed.tag
        return VaultSnapshotV3Envelope(
            nonce: nonce12.base64EncodedString(),
            encrypted: webCryptoPayload.base64EncodedString()
        )
    }

    /// The AAD is rebuilt from the envelope fields and the session userId (never from the payload).
    public func decrypt(envelope: VaultSnapshotV3Envelope, key: Data, userId: String) throws -> Data {
        guard envelope.version == VaultSnapshotV3Envelope.versionValue else {
            throw VaultCryptoError.invalidEnvelopeVersion
        }
        guard envelope.alg == VaultSnapshotV3Envelope.algA256GCM,
              envelope.kdf == VaultSnapshotV3Envelope.kdfPBKDF2Argon2id else {
            throw VaultCryptoError.unsupportedEnvelopeAlgorithm
        }
        guard let nonceData = Data(base64Encoded: envelope.nonce),
              nonceData.count == 12,
              let encryptedData = Data(base64Encoded: envelope.encrypted) else {
            throw VaultCryptoError.invalidBase64
        }
        guard encryptedData.count >= 16 else {
            throw VaultCryptoError.invalidCiphertext
        }
        let aad = try additionalData(version: envelope.version, alg: envelope.alg, kdf: envelope.kdf, userId: userId)
        let tagStart = encryptedData.count - 16
        let box = try AES.GCM.SealedBox(
            nonce: try AES.GCM.Nonce(data: nonceData),
            ciphertext: encryptedData.prefix(tagStart),
            tag: encryptedData.suffix(16)
        )
        return try AES.GCM.open(box, using: SymmetricKey(data: key), authenticating: aad)
    }

    public func canonicalEnvelopeJSON(envelope: VaultSnapshotV3Envelope) throws -> Data {
        // Fixed order must remain exactly: version, alg, kdf, nonce, encrypted.
        let json = "{\"version\":\"\(escapeJSON(envelope.version))\",\"alg\":\"\(escapeJSON(envelope.alg))\",\"kdf\":\"\(escapeJSON(envelope.kdf))\",\"nonce\":\"\(escapeJSON(envelope.nonce))\",\"encrypted\":\"\(escapeJSON(envelope.encrypted))\"}"
        return Data(json.utf8)
    }

    public func dataHashHexLower(envelope: VaultSnapshotV3Envelope) throws -> String {
        let canonical = try canonicalEnvelopeJSON(envelope: envelope)
        return Data(SHA256.hash(data: canonical)).map { String(format: "%02x", $0) }.joined()
    }

    public func canonicalEnvelopeJSON(envelope: VaultEnvelope) throws -> Data {
        switch envelope {
        case .v2(let v2):
            return try canonicalEnvelopeJSON(envelope: v2)
        case .v3(let v3):
            return try canonicalEnvelopeJSON(envelope: v3)
        }
    }

    /// Spec §4B.1 for iOS: v2 and v3 (legacy arrays are not supported on iOS yet).
    public func parseEnvelope(json: String) throws -> VaultEnvelope {
        try JSONDecoder().decode(VaultEnvelope.self, from: Data(json.utf8))
    }

    private func escapeJSON(_ value: String) -> String {
        var escaped = ""
        escaped.reserveCapacity(value.count)
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"":
                escaped.append("\\\"")
            case "\\":
                escaped.append("\\\\")
            case "\u{08}":
                escaped.append("\\b")
            case "\u{0C}":
                escaped.append("\\f")
            case "\n":
                escaped.append("\\n")
            case "\r":
                escaped.append("\\r")
            case "\t":
                escaped.append("\\t")
            default:
                if scalar.value < 0x20 {
                    escaped.append(String(format: "\\u%04x", scalar.value))
                } else {
                    escaped.append(String(scalar))
                }
            }
        }
        return escaped
    }
}
