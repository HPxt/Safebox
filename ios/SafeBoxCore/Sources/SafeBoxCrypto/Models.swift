import Foundation

public struct KDFParams: Codable, Sendable, Equatable {
    public let algorithm: String
    public let level: String
    public let memorySize: Int
    public let iterations: Int
    public let parallelism: Int
    public let hashLength: Int

    public init(
        algorithm: String,
        level: String,
        memorySize: Int,
        iterations: Int,
        parallelism: Int,
        hashLength: Int
    ) {
        self.algorithm = algorithm
        self.level = level
        self.memorySize = memorySize
        self.iterations = iterations
        self.parallelism = parallelism
        self.hashLength = hashLength
    }
}

public struct VaultSnapshotV2Envelope: Codable, Sendable, Equatable {
    public let version: String
    public let nonce: String
    public let encrypted: String

    public init(version: String = "vault-snapshot-v2", nonce: String, encrypted: String) {
        self.version = version
        self.nonce = nonce
        self.encrypted = encrypted
    }
}

/// vault-snapshot-v3 (docs/vault-protocol-spec.md §4A). Key order on the wire:
/// version, alg, kdf, nonce, encrypted.
public struct VaultSnapshotV3Envelope: Codable, Sendable, Equatable {
    public static let versionValue = "vault-snapshot-v3"
    public static let algA256GCM = "A256GCM"
    public static let kdfPBKDF2Argon2id = "pbkdf2-sha256+argon2id"

    public let version: String
    public let alg: String
    public let kdf: String
    public let nonce: String
    public let encrypted: String

    public init(
        version: String = VaultSnapshotV3Envelope.versionValue,
        alg: String = VaultSnapshotV3Envelope.algA256GCM,
        kdf: String = VaultSnapshotV3Envelope.kdfPBKDF2Argon2id,
        nonce: String,
        encrypted: String
    ) {
        self.version = version
        self.alg = alg
        self.kdf = kdf
        self.nonce = nonce
        self.encrypted = encrypted
    }
}

/// Envelope format ranks (spec §4B.1): legacy = 1, v2 = 2, v3 = 3.
public enum VaultEnvelopeFormat: Int, Sendable, Equatable, Comparable, Codable {
    case legacy = 1
    case v2 = 2
    case v3 = 3

    public static func < (lhs: VaultEnvelopeFormat, rhs: VaultEnvelopeFormat) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// A parsed vault envelope. Decoding dispatches on `version` and fails closed on
/// unknown versions or unregistered v3 algorithms.
public enum VaultEnvelope: Sendable, Equatable, Decodable {
    case v2(VaultSnapshotV2Envelope)
    case v3(VaultSnapshotV3Envelope)

    public var format: VaultEnvelopeFormat {
        switch self {
        case .v2: return .v2
        case .v3: return .v3
        }
    }

    private enum CodingKeys: String, CodingKey {
        case version
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decode(String.self, forKey: .version)
        switch version {
        case "vault-snapshot-v2":
            self = .v2(try VaultSnapshotV2Envelope(from: decoder))
        case VaultSnapshotV3Envelope.versionValue:
            let envelope = try VaultSnapshotV3Envelope(from: decoder)
            guard envelope.alg == VaultSnapshotV3Envelope.algA256GCM,
                  envelope.kdf == VaultSnapshotV3Envelope.kdfPBKDF2Argon2id else {
                throw VaultCryptoError.unsupportedEnvelopeAlgorithm
            }
            self = .v3(envelope)
        default:
            throw VaultCryptoError.invalidEnvelopeVersion
        }
    }
}

/// Coordinated v3 write switch (spec §4B.2). Stays false until web and iOS both
/// read v3 in production; it is flipped in the same release as REACT_APP_VAULT_WRITE_V3.
public enum VaultEnvelopeWritePolicy {
    public static let writeV3Enabled = false
}

public enum VaultCryptoError: Error, Equatable {
    case invalidBase64
    case invalidSaltLength
    case invalidNonceLength
    case invalidKeyLength
    case invalidCiphertext
    case invalidEnvelopeVersion
    case unsupportedEnvelopeAlgorithm
    case invalidUserId
    case unsupportedKDFAlgorithm
    case argon2Failure(String)
    case kdfPolicyFailure(MobileKDFPolicyState)
    case masterPasswordPolicyFailure(MasterPasswordPolicyViolation)
    case invalidMasterPassword
    case keyRotationDetected
    case randomGenerationFailed
}
