import Foundation

/// Anti-downgrade floor (docs/vault-protocol-spec.md §4B.4): the highest envelope format this
/// device has decrypted or written for a user. Reads below it are rejected; writes never go below it.
/// The floor is not secret.
public protocol VaultEnvelopeFloorStoring: Sendable {
    func floor(forUserId userId: String) -> VaultEnvelopeFormat?
    func raiseFloor(to format: VaultEnvelopeFormat, forUserId userId: String)
}

/// Process-local floor, used by default and in tests.
public final class InMemoryVaultEnvelopeFloorStore: VaultEnvelopeFloorStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var floors: [String: VaultEnvelopeFormat] = [:]

    public init() {}

    public func floor(forUserId userId: String) -> VaultEnvelopeFormat? {
        lock.lock()
        defer { lock.unlock() }
        return floors[userId]
    }

    public func raiseFloor(to format: VaultEnvelopeFormat, forUserId userId: String) {
        lock.lock()
        defer { lock.unlock() }
        if let current = floors[userId], current >= format {
            return
        }
        floors[userId] = format
    }
}

/// Persistent floor for the app (survives relaunches). Key: `safebox.vault.envelope-floor.<userId>`.
public struct UserDefaultsVaultEnvelopeFloorStore: VaultEnvelopeFloorStoring, @unchecked Sendable {
    private let defaults: UserDefaults
    private static let keyPrefix = "safebox.vault.envelope-floor."

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func floor(forUserId userId: String) -> VaultEnvelopeFormat? {
        let raw = defaults.integer(forKey: Self.keyPrefix + userId)
        return VaultEnvelopeFormat(rawValue: raw)
    }

    public func raiseFloor(to format: VaultEnvelopeFormat, forUserId userId: String) {
        if let current = floor(forUserId: userId), current >= format {
            return
        }
        defaults.set(format.rawValue, forKey: Self.keyPrefix + userId)
    }
}
