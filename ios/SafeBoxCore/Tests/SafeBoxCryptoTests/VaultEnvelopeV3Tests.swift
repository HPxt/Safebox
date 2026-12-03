import Foundation
import XCTest
@testable import SafeBoxCrypto

/// vault-snapshot-v3 (docs/vault-protocol-spec.md §4A/§4B). Golden values come from the shared
/// fixture (`aeadV3Vectors`), which is a byte-identical copy of the web test vectors.
final class VaultEnvelopeV3Tests: XCTestCase {
    private let codec = VaultEnvelopeCodec()

    // MARK: - Parity with the web vectors

    func testAADMatchesAllV3Vectors() throws {
        for vector in try V3VectorsLoader.load().aeadV3Vectors {
            let aad = try codec.additionalData(version: vector.version, alg: vector.alg, kdf: vector.kdf, userId: vector.userId)
            XCTAssertEqual(aad.hexLower, vector.aadHex, "AAD mismatch for \(vector.name)")
        }
    }

    func testEncryptV3MatchesCiphertextCanonicalJSONAndDataHash() throws {
        let file = try V3VectorsLoader.load()
        for vector in file.aeadV3Vectors {
            let key = try file.key(for: vector)
            let envelope = try codec.encryptV3(
                plaintextUTF8: Data(vector.plaintextJsonUtf8.utf8),
                key: key,
                nonce12: try XCTUnwrap(Data(base64Encoded: vector.nonceBase64)),
                userId: vector.userId
            )
            XCTAssertEqual(envelope.encrypted, vector.encryptedBase64, "Ciphertext mismatch for \(vector.name)")
            XCTAssertEqual(
                String(decoding: try codec.canonicalEnvelopeJSON(envelope: envelope), as: UTF8.self),
                vector.canonicalEnvelopeJsonUtf8,
                "Canonical JSON mismatch for \(vector.name)"
            )
            XCTAssertEqual(try codec.dataHashHexLower(envelope: envelope), vector.dataHashHexLower)
        }
    }

    func testDecryptV3RecoversPlaintextForAllVectors() throws {
        let file = try V3VectorsLoader.load()
        for vector in file.aeadV3Vectors {
            guard case .v3(let envelope) = try codec.parseEnvelope(json: vector.canonicalEnvelopeJsonUtf8) else {
                return XCTFail("Expected v3 for \(vector.name)")
            }
            let plaintext = try codec.decrypt(envelope: envelope, key: try file.key(for: vector), userId: vector.userId)
            XCTAssertEqual(String(decoding: plaintext, as: UTF8.self), vector.plaintextJsonUtf8)
        }
    }

    // MARK: - Security properties

    func testV3DoesNotDecryptForAnotherUser() throws {
        let file = try V3VectorsLoader.load()
        let vector = file.aeadV3Vectors[0]
        guard case .v3(let envelope) = try codec.parseEnvelope(json: vector.canonicalEnvelopeJsonUtf8) else {
            return XCTFail("Expected v3")
        }
        XCTAssertThrowsError(try codec.decrypt(envelope: envelope, key: try file.key(for: vector), userId: vector.otherUserId))
    }

    func testV3CiphertextRelabelledAsV2FailsDecryption() throws {
        let file = try V3VectorsLoader.load()
        let vector = file.aeadV3Vectors[0]
        let relabelled = VaultSnapshotV2Envelope(nonce: vector.nonceBase64, encrypted: vector.encryptedBase64)
        XCTAssertThrowsError(try codec.decrypt(envelope: relabelled, key: try file.key(for: vector)))
    }

    func testTamperedAlgOrKdfIsRejectedByTheParser() throws {
        let vector = try V3VectorsLoader.load().aeadV3Vectors[0]
        let tamperedAlg = vector.canonicalEnvelopeJsonUtf8.replacingOccurrences(of: "\"alg\":\"A256GCM\"", with: "\"alg\":\"A128GCM\"")
        let tamperedKdf = vector.canonicalEnvelopeJsonUtf8.replacingOccurrences(of: "\"kdf\":\"pbkdf2-sha256+argon2id\"", with: "\"kdf\":\"argon2id\"")
        for json in [tamperedAlg, tamperedKdf] {
            XCTAssertThrowsError(try codec.parseEnvelope(json: json)) { error in
                XCTAssertEqual(error as? VaultCryptoError, .unsupportedEnvelopeAlgorithm)
            }
        }
    }

    func testUnknownVersionIsRejected() throws {
        let vector = try V3VectorsLoader.load().aeadV3Vectors[0]
        let unknown = vector.canonicalEnvelopeJsonUtf8.replacingOccurrences(of: "vault-snapshot-v3", with: "vault-snapshot-v4")
        XCTAssertThrowsError(try codec.parseEnvelope(json: unknown)) { error in
            XCTAssertEqual(error as? VaultCryptoError, .invalidEnvelopeVersion)
        }
    }

    func testEveryHeaderFieldChangesTheAAD() throws {
        let vector = try V3VectorsLoader.load().aeadV3Vectors[0]
        let base = try codec.additionalData(version: vector.version, alg: vector.alg, kdf: vector.kdf, userId: vector.userId)
        let variants = [
            try codec.additionalData(version: "vault-snapshot-v4", alg: vector.alg, kdf: vector.kdf, userId: vector.userId),
            try codec.additionalData(version: vector.version, alg: "A128GCM", kdf: vector.kdf, userId: vector.userId),
            try codec.additionalData(version: vector.version, alg: vector.alg, kdf: "argon2id", userId: vector.userId),
            try codec.additionalData(version: vector.version, alg: vector.alg, kdf: vector.kdf, userId: vector.otherUserId),
        ]
        for variant in variants {
            XCTAssertNotEqual(variant, base)
        }
    }

    func testLengthPrefixesRemoveSeparatorAmbiguity() throws {
        let userId = try V3VectorsLoader.load().aeadV3Vectors[0].userId
        let first = try codec.additionalData(version: "ab", alg: "c", kdf: "k", userId: userId)
        let second = try codec.additionalData(version: "a", alg: "bc", kdf: "k", userId: userId)
        XCTAssertNotEqual(first, second)
    }

    func testCanonicalUserIdLowercasesAndRejectsMalformedValues() throws {
        let vector = try V3VectorsLoader.load().aeadV3Vectors[0]
        XCTAssertEqual(try VaultEnvelopeCodec.canonicalUserId(vector.userId.uppercased()), vector.userId)
        let upperAAD = try codec.additionalData(version: vector.version, alg: vector.alg, kdf: vector.kdf, userId: vector.userId.uppercased())
        XCTAssertEqual(upperAAD.hexLower, vector.aadHex)
        for bad in ["", "user-uuid-0001", "3f2b8c1e9a4d4e6b8c7f1a2b3c4d5e6f", " 3f2b8c1e-9a4d-4e6b-8c7f-1a2b3c4d5e6f"] {
            XCTAssertThrowsError(try VaultEnvelopeCodec.canonicalUserId(bad)) { error in
                XCTAssertEqual(error as? VaultCryptoError, .invalidUserId)
            }
        }
    }

    func testReorderedV3FromJSONBIsRecanonicalized() throws {
        // The legacy `vaults` table is JSONB, which reorders keys. LegacyVaultRow decodes a VaultEnvelope
        // and re-emits the canonical JSON before the dataHash check.
        let vector = try V3VectorsLoader.load().aeadV3Vectors[0]
        let reordered = "{\"kdf\":\"\(vector.kdf)\",\"alg\":\"\(vector.alg)\",\"nonce\":\"\(vector.nonceBase64)\",\"version\":\"\(vector.version)\",\"encrypted\":\"\(vector.encryptedBase64)\"}"
        let envelope = try codec.parseEnvelope(json: reordered)
        XCTAssertEqual(envelope.format, .v3)
        XCTAssertEqual(String(decoding: try codec.canonicalEnvelopeJSON(envelope: envelope), as: UTF8.self), vector.canonicalEnvelopeJsonUtf8)
    }

    // MARK: - Sync service: switch, lazy migration, downgrade

    func testSyncReadsV3VectorAndReportsFormat() async throws {
        let file = try V3VectorsLoader.load()
        let vector = file.aeadV3Vectors[0]
        let store = SingleRecordStore(record: VaultRecord(
            encryptedData: vector.canonicalEnvelopeJsonUtf8,
            dataHash: vector.dataHashHexLower,
            version: 9,
            source: .backend
        ))
        let result = try await VaultSyncService(remoteStore: store).readVault(key: try file.key(for: vector), userId: vector.userId)
        XCTAssertEqual(result.format, .v3)
        XCTAssertEqual(result.plaintext.utf8String, vector.plaintextJsonUtf8)
    }

    func testSyncWritesV2WithSwitchOffAndV3WithSwitchOn() async throws {
        let file = try V3VectorsLoader.load()
        let vector = file.aeadV3Vectors[0]
        let payload = try VaultPlaintextPayload(jsonString: "[]")

        let v2Store = SingleRecordStore(record: nil)
        _ = try await VaultSyncService(remoteStore: v2Store, writeV3Enabled: false)
            .writeVault(plaintext: payload, key: try file.key(for: vector), userId: vector.userId, expectedVersion: nil)
        XCTAssertEqual(try v2Store.storedEnvelopeFormat(), .v2)

        let v3Store = SingleRecordStore(record: nil)
        let written = try await VaultSyncService(remoteStore: v3Store, writeV3Enabled: true)
            .writeVault(plaintext: payload, key: try file.key(for: vector), userId: vector.userId, expectedVersion: nil)
        XCTAssertEqual(try v3Store.storedEnvelopeFormat(), .v3)

        let roundTrip = try await VaultSyncService(remoteStore: SingleRecordStore(record: written))
            .readVault(key: try file.key(for: vector), userId: vector.userId)
        XCTAssertEqual(roundTrip.format, .v3)
        XCTAssertEqual(roundTrip.plaintext.utf8String, "[]")
    }

    func testSyncKeepsWritingV3WhenTheVaultIsAlreadyV3() async throws {
        let file = try V3VectorsLoader.load()
        let vector = file.aeadV3Vectors[0]
        let store = SingleRecordStore(record: nil)
        _ = try await VaultSyncService(remoteStore: store, writeV3Enabled: false).writeVault(
            plaintext: try VaultPlaintextPayload(jsonString: "[]"),
            key: try file.key(for: vector),
            userId: vector.userId,
            expectedVersion: 4,
            currentFormat: .v3
        )
        XCTAssertEqual(try store.storedEnvelopeFormat(), .v3)
    }

    func testSyncRejectsV2AfterThisDeviceSawV3() async throws {
        let file = try V3VectorsLoader.load()
        let v3Vector = file.aeadV3Vectors[0]
        let v2Vector = try XCTUnwrap(file.aeadVectors.first { $0.name == "aead-envelope-v2" })
        let floor = InMemoryVaultEnvelopeFloorStore()
        let key = try file.key(for: v3Vector)

        let v3Store = SingleRecordStore(record: VaultRecord(
            encryptedData: v3Vector.canonicalEnvelopeJsonUtf8, dataHash: v3Vector.dataHashHexLower, version: 9, source: .backend
        ))
        _ = try await VaultSyncService(remoteStore: v3Store, floorStore: floor).readVault(key: key, userId: v3Vector.userId)

        let v2Store = SingleRecordStore(record: VaultRecord(
            encryptedData: v2Vector.canonicalEnvelopeJsonUtf8, dataHash: v2Vector.dataHashHexLower, version: 10, source: .backend
        ))
        do {
            _ = try await VaultSyncService(remoteStore: v2Store, floorStore: floor).readVault(key: key, userId: v3Vector.userId)
            XCTFail("Expected envelopeDowngrade")
        } catch {
            XCTAssertEqual(error as? VaultSyncError, .envelopeDowngrade)
        }

        // The floor is per user: another account on the same device still reads v2.
        XCTAssertNil(floor.floor(forUserId: v3Vector.otherUserId))
    }

    func testSyncRejectsTamperedV3EnvelopeAsUnsupported() async throws {
        let vector = try V3VectorsLoader.load().aeadV3Vectors[0]
        let tampered = vector.canonicalEnvelopeJsonUtf8.replacingOccurrences(of: "\"alg\":\"A256GCM\"", with: "\"alg\":\"A128GCM\"")
        let store = SingleRecordStore(record: VaultRecord(
            encryptedData: tampered,
            dataHash: VaultEnvelopeCodec().dataHashHexLower(envelopeJSON: tampered),
            version: 1,
            source: .backend
        ))
        do {
            _ = try await VaultSyncService(remoteStore: store).readVault(key: Data(repeating: 0, count: 32), userId: vector.userId)
            XCTFail("Expected unsupportedEnvelope")
        } catch {
            XCTAssertEqual(error as? VaultSyncError, .unsupportedEnvelope)
        }
    }

    func testFloorStoresOnlyGoUp() {
        let store = InMemoryVaultEnvelopeFloorStore()
        store.raiseFloor(to: .v3, forUserId: "u")
        store.raiseFloor(to: .v2, forUserId: "u")
        XCTAssertEqual(store.floor(forUserId: "u"), .v3)

        let suiteName = "safebox.tests.floor.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("UserDefaults suite unavailable")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let persistent = UserDefaultsVaultEnvelopeFloorStore(defaults: defaults)
        XCTAssertNil(persistent.floor(forUserId: "u"))
        persistent.raiseFloor(to: .v3, forUserId: "u")
        persistent.raiseFloor(to: .v2, forUserId: "u")
        XCTAssertEqual(persistent.floor(forUserId: "u"), .v3)
    }

    func testWriteSwitchIsOffByDefault() {
        XCTAssertFalse(VaultEnvelopeWritePolicy.writeV3Enabled)
    }
}

// MARK: - Helpers

private final class SingleRecordStore: VaultRemoteStoring, @unchecked Sendable {
    private var record: VaultRecord?

    init(record: VaultRecord?) {
        self.record = record
    }

    func storedEnvelopeFormat() throws -> VaultEnvelopeFormat {
        let json = try XCTUnwrap(record?.encryptedData)
        return try VaultEnvelopeCodec().parseEnvelope(json: json).format
    }

    func fetchVault() async throws -> VaultRecord? {
        record
    }

    func createVault(_ payload: VaultWritePayload) async throws -> VaultRecord {
        let created = VaultRecord(encryptedData: payload.encryptedData, dataHash: payload.dataHash, version: 1, source: .backend)
        record = created
        return created
    }

    func updateVault(_ payload: VaultWritePayload) async throws -> VaultRecord {
        let updated = VaultRecord(
            encryptedData: payload.encryptedData,
            dataHash: payload.dataHash,
            version: (payload.expectedVersion ?? 0) + 1,
            source: .backend
        )
        record = updated
        return updated
    }

    func fetchFolders() async throws -> [FolderSummary] {
        []
    }
}

private struct V3VectorsFile: Decodable {
    let kdfVectors: [V3KDFVector]
    let aeadVectors: [V3AEADv2Vector]
    let aeadV3Vectors: [V3AEADVector]

    func key(for vector: V3AEADVector) throws -> Data {
        let kdf = try XCTUnwrap(kdfVectors.first { $0.name == vector.kdfVectorRef })
        return try XCTUnwrap(Data(hex: kdf.derivedKeyHex))
    }
}

private struct V3KDFVector: Decodable {
    let name: String
    let derivedKeyHex: String
}

private struct V3AEADv2Vector: Decodable {
    let name: String
    let canonicalEnvelopeJsonUtf8: String
    let dataHashHexLower: String
}

private struct V3AEADVector: Decodable {
    let name: String
    let kdfVectorRef: String
    let userId: String
    let otherUserId: String
    let version: String
    let alg: String
    let kdf: String
    let nonceBase64: String
    let plaintextJsonUtf8: String
    let aadHex: String
    let encryptedBase64: String
    let canonicalEnvelopeJsonUtf8: String
    let dataHashHexLower: String
}

private enum V3VectorsLoader {
    static func load() throws -> V3VectorsFile {
        let fileURL = try XCTUnwrap(Bundle.module.url(forResource: "test-vectors", withExtension: "json"))
        return try JSONDecoder().decode(V3VectorsFile.self, from: Data(contentsOf: fileURL))
    }
}

private extension Data {
    var hexLower: String {
        map { String(format: "%02x", $0) }.joined()
    }
}
