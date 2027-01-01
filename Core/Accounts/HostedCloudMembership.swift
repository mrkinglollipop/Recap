import Foundation
import Security

/// This is an overlay on the existing setup, not a second way to write its settings. The phone's
/// route, library, and personal keys are never copied into or out of this record.
struct HostedCloudMembership: Codable, Equatable {
    let origin: URL
    let session: AccountSession
    /// Milliseconds since the epoch on this iPhone, in the same clock domain as conversation start times.
    /// Turning hosted processing back on moves this forward so recordings made while it was off stay off it.
    let joinedAt: Int64
    var active: Bool

    func authorizedSession(configuration: HostedCloudConfiguration?, startedAt: Int64,
                           isPrivate: Bool, onDeviceOnly: Bool) -> AccountSession? {
        guard configuration?.origin == origin, active, startedAt > joinedAt,
              !isPrivate, !onDeviceOnly else { return nil }
        return session
    }
}

enum HostedCloudJoinFailure: Error, Equatable {
    case existingSetup, invalidInvitation, cancelled, deletionInProgress, differentAccount, unavailable
}

enum HostedCloudRejoinFailure: Error, Equatable {
    case notEnrolled, serverConnected, cancelled, differentAccount, unavailable
}

/// Proof of a completed deletion on this phone. Keep only the original binding, never a bearer or receipt.
struct HostedCloudDeletedEnrollment: Codable, Equatable {
    let origin: URL
    let accountID: String
    let finishedAt: Int64
}

/// One device-only item, separate from the normal account and provider keys. Keep the hosted credential
/// after leaving for a separately requested account deletion; the active flag stops processing immediately.
struct HostedCloudMembershipStore {
    let items: any ArchiveSecItemAccess
    init(items: any ArchiveSecItemAccess = SystemArchiveSecItems()) { self.items = items }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "recap.hosted",
         kSecAttrAccount as String: "membership", kSecAttrSynchronizable as String: false]
    }

    // The two formats are mutually exclusive and replacing one with the other is one Keychain write.
    private struct DeletionMarker: Codable { let deletedEnrollment: HostedCloudDeletedEnrollment }

    func read() throws -> HostedCloudMembership? {
        guard let data = try readData(), (try? JSONDecoder().decode(DeletionMarker.self, from: data)) == nil else { return nil }
        return try JSONDecoder().decode(HostedCloudMembership.self, from: data)
    }

    func deletedEnrollment() throws -> HostedCloudDeletedEnrollment? {
        guard let data = try readData() else { return nil }
        return (try? JSONDecoder().decode(DeletionMarker.self, from: data))?.deletedEnrollment
    }

    func recordDeletion(_ enrollment: HostedCloudDeletedEnrollment) throws {
        try saveData(JSONEncoder().encode(DeletionMarker(deletedEnrollment: enrollment)))
    }

    private func readData() throws -> Data? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = items.copyMatching(request, result: &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw ArchiveKeychainError.status(status) }
        guard let data = result as? Data else { throw ArchiveKeychainError.invalidData }
        return data
    }

    func save(_ membership: HostedCloudMembership) throws {
        try saveData(JSONEncoder().encode(membership))
    }

    private func saveData(_ data: Data) throws {
        let values: [String: Any] = [kSecValueData as String: data,
                                     kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        var status = items.update(query, attributes: values)
        if status == errSecItemNotFound { status = items.add(query.merging(values) { _, new in new }) }
        guard status == errSecSuccess else { throw ArchiveKeychainError.status(status) }
    }

    func leave() throws {
        guard var membership = try read(), membership.active else { return }
        membership.active = false
        try save(membership)
    }

    func remove() throws {
        let status = items.delete([
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "recap.hosted",
            kSecAttrAccount as String: "membership", kSecAttrSynchronizable as String: false
        ])
        guard status == errSecSuccess || status == errSecItemNotFound else { throw ArchiveKeychainError.status(status) }
    }
}
