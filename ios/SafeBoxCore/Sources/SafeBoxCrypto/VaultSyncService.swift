import Foundation
#if canImport(Security)
import Security
#endif

public struct VaultSyncService: Sendable {
    private let remoteStore: VaultRemoteStoring
    private let codec: VaultEnvelopeCodec
    private let floorStore: VaultEnvelopeFloorStoring
    private let writeV3Enabled: Bool

    public init(
        remoteStore: VaultRemoteStoring,
        codec: VaultEnvelopeCodec = VaultEnvelopeCodec(),
        floorStore: VaultEnvelopeFloorStoring = InMemoryVaultEnvelopeFloorStore(),
        writeV3Enabled: Bool = VaultEnvelopeWritePolicy.writeV3Enabled
    ) {
        self.remoteStore = remoteStore
        self.codec = codec
        self.floorStore = floorStore
        self.writeV3Enabled = writeV3Enabled
    }

    /// Reads v2 and v3 (spec §4B.1). `userId` is the authenticated session user; it binds the v3 AAD
    /// and keys the anti-downgrade floor (§4B.4).
    public func readVault(key: Data, userId: String) async throws -> VaultReadResult {
        let canonicalUserId = try VaultEnvelopeCodec.canonicalUserId(userId)
        guard let record = try await remoteStore.fetchVault() else {
            throw VaultSyncError.emptyVault
        }

        try verifyDataHash(record: record)
        let envelope = try decodeEnvelope(from: record.encryptedData)
        if let floor = floorStore.floor(forUserId: canonicalUserId), envelope.format < floor {
            throw VaultSyncError.envelopeDowngrade
        }

        let plaintextData: Data
        switch envelope {
        case .v2(let v2):
            plaintextData = try codec.decrypt(envelope: v2, key: key)
        case .v3(let v3):
            plaintextData = try codec.decrypt(envelope: v3, key: key, userId: canonicalUserId)
        }
        let plaintext = try VaultPlaintextPayload(rawJSON: plaintextData)
        floorStore.raiseFloor(to: envelope.format, forUserId: canonicalUserId)
        let folders = try await remoteStore.fetchFolders()
        return VaultReadResult(record: record, plaintext: plaintext, folders: folders, format: envelope.format)
    }

    /// Writes v3 when the coordinated switch is on, or when the vault is already v3 (current format or
    /// floor). Otherwise writes v2, as in spec 1.0. Never writes below the floor (§4B.2, §4B.4).
    public func writeVault(
        plaintext: VaultPlaintextPayload,
        key: Data,
        userId: String,
        expectedVersion: Int?,
        currentFormat: VaultEnvelopeFormat? = nil,
        nonce12: Data? = nil
    ) async throws -> VaultRecord {
        let canonicalUserId = try VaultEnvelopeCodec.canonicalUserId(userId)
        let nonce: Data
        if let nonce12 {
            nonce = nonce12
        } else {
            nonce = try randomNonce12()
        }
        let encryptedPayload = try plaintext.dataForWrite(strippingVersionFields: true)
        let format = writeFormat(userId: canonicalUserId, currentFormat: currentFormat)
        let encryptedData: String
        let dataHash: String
        switch format {
        case .v3:
            let envelope = try codec.encryptV3(
                plaintextUTF8: encryptedPayload,
                key: key,
                nonce12: nonce,
                userId: canonicalUserId
            )
            encryptedData = String(decoding: try codec.canonicalEnvelopeJSON(envelope: envelope), as: UTF8.self)
            dataHash = try codec.dataHashHexLower(envelope: envelope)
        case .v2, .legacy:
            let envelope = try codec.encrypt(plaintextUTF8: encryptedPayload, key: key, nonce12: nonce)
            encryptedData = String(decoding: try codec.canonicalEnvelopeJSON(envelope: envelope), as: UTF8.self)
            dataHash = try codec.dataHashHexLower(envelope: envelope)
        }
        let payload = VaultWritePayload(
            encryptedData: encryptedData,
            dataHash: dataHash,
            expectedVersion: expectedVersion
        )

        let written: VaultRecord
        if expectedVersion == nil {
            written = try await remoteStore.createVault(payload)
        } else {
            written = try await remoteStore.updateVault(payload)
        }
        floorStore.raiseFloor(to: format, forUserId: canonicalUserId)
        return written
    }

    func writeFormat(userId: String, currentFormat: VaultEnvelopeFormat?) -> VaultEnvelopeFormat {
        let floor = max(
            floorStore.floor(forUserId: userId) ?? .legacy,
            currentFormat ?? .legacy
        )
        return writeV3Enabled || floor >= .v3 ? .v3 : .v2
    }

    public func handleWriteError(_ error: Error) throws {
        if let syncError = error as? VaultSyncError, syncError == .versionConflict {
            throw VaultSyncError.versionConflict
        }
        throw error
    }

    private func verifyDataHash(record: VaultRecord) throws {
        let computed = codec.dataHashHexLower(envelopeJSON: record.encryptedData)
        guard computed == record.dataHash else {
            throw VaultSyncError.tamperDetected
        }
    }

    private func decodeEnvelope(from encryptedData: String) throws -> VaultEnvelope {
        do {
            return try codec.parseEnvelope(json: encryptedData)
        } catch VaultCryptoError.invalidEnvelopeVersion {
            throw VaultSyncError.unsupportedEnvelope
        } catch VaultCryptoError.unsupportedEnvelopeAlgorithm {
            throw VaultSyncError.unsupportedEnvelope
        }
    }

    private func randomNonce12() throws -> Data {
        var nonce = Data(count: 12)
        try nonce.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else {
                throw VaultCryptoError.invalidNonceLength
            }
            #if canImport(Security)
            let status = SecRandomCopyBytes(kSecRandomDefault, 12, base)
            guard status == errSecSuccess else {
                throw VaultCryptoError.randomGenerationFailed
            }
            #else
            let bytes = (0..<12).map { _ in UInt8.random(in: UInt8.min...UInt8.max) }
            buffer.copyBytes(from: bytes)
            #endif
        }
        return nonce
    }
}
