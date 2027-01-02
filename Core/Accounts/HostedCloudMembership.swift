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
    /// The end of the free month advertised by the server, in Unix milliseconds. Nil means no end.
    var endsAt: Int64? = nil
    /// Features the server last said it offers; nil until a usage reply without a stop has been read.
    var offeredFeatures: Set<String>? = nil

    static func nowMilliseconds(_ date: Date = Date()) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }

    /// Exactly at the end instant the free month is over.
    func ended(at now: Int64) -> Bool {
        guard let endsAt else { return false }
        return now >= endsAt
    }

    /// True only for new hosted work this feature may carry right now.
    func offers(_ feature: HostedCloudFeature, at now: Int64) -> Bool {
        guard active, !ended(at: now) else { return false }
        guard let offeredFeatures else { return true }
        return offeredFeatures.contains(feature.rawValue)
    }

    /// Route identity only: cached server facts (end instant, offers) do not change the account or session binding.
    static func == (lhs: HostedCloudMembership, rhs: HostedCloudMembership) -> Bool {
        lhs.origin == rhs.origin && lhs.session == rhs.session && lhs.joinedAt == rhs.joinedAt && lhs.active == rhs.active
    }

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
/// Every read-change-save shares one process-wide lock, because store values are copied across the app.
struct HostedCloudMembershipStore {
    private static let lock = NSLock()
    let items: any ArchiveSecItemAccess
    init(items: any ArchiveSecItemAccess = SystemArchiveSecItems()) { self.items = items }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "recap.hosted",
         kSecAttrAccount as String: "membership", kSecAttrSynchronizable as String: false]
    }

    // The two formats are mutually exclusive and replacing one with the other is one Keychain write.
    private struct DeletionMarker: Codable { let deletedEnrollment: HostedCloudDeletedEnrollment }

    func read() throws -> HostedCloudMembership? {
        Self.lock.lock(); defer { Self.lock.unlock() }
        return try readUnlocked()
    }

    private func readUnlocked() throws -> HostedCloudMembership? {
        guard let data = try readData(), (try? JSONDecoder().decode(DeletionMarker.self, from: data)) == nil else { return nil }
        return try JSONDecoder().decode(HostedCloudMembership.self, from: data)
    }

    func deletedEnrollment() throws -> HostedCloudDeletedEnrollment? {
        Self.lock.lock(); defer { Self.lock.unlock() }
        guard let data = try readData() else { return nil }
        return (try? JSONDecoder().decode(DeletionMarker.self, from: data))?.deletedEnrollment
    }

    func recordDeletion(_ enrollment: HostedCloudDeletedEnrollment) throws {
        Self.lock.lock(); defer { Self.lock.unlock() }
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
        Self.lock.lock(); defer { Self.lock.unlock() }
        try saveUnlocked(membership)
    }

    private func saveUnlocked(_ membership: HostedCloudMembership) throws {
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
        Self.lock.lock(); defer { Self.lock.unlock() }
        guard var membership = try readUnlocked(), membership.active else { return }
        membership.active = false
        try saveUnlocked(membership)
    }

    /// Change the record atomically under the shared lock; the caller sees only the stored account and origin.
    /// Returns the saved record, or nil when none matches or the change made no difference.
    @discardableResult
    func update(origin: URL, accountID: String,
                _ change: (inout HostedCloudMembership) -> Void) -> HostedCloudMembership? {
        Self.lock.lock(); defer { Self.lock.unlock() }
        guard var member = try? readUnlocked(), member.origin == origin,
              member.session.accountID == accountID else { return nil }
        let old = member
        change(&member)
        let unchanged = member.origin == old.origin && member.session == old.session
            && member.joinedAt == old.joinedAt && member.active == old.active
            && member.endsAt == old.endsAt && member.offeredFeatures == old.offeredFeatures
        if unchanged { return member }
        do { try saveUnlocked(member) } catch { return nil }
        return member
    }

    /// Remember what the server's usage reply says about this enrollment's end and offers.
    /// A reply with a stop reason keeps the last known offers; every reply records the end date.
    /// Returns the updated record, or nil when the stored record is for another account or could not be read.
    @discardableResult
    func record(_ usage: HostedCloudUsage, origin: URL, accountID: String, now: Int64) -> HostedCloudMembership? {
        Self.lock.lock(); defer { Self.lock.unlock() }
        guard var member = try? readUnlocked(), member.origin == origin,
              member.session.accountID == accountID else { return nil }
        let oldEnds = member.endsAt, oldOffers = member.offeredFeatures
        if usage.membershipEnded {
            member.endsAt = min(member.endsAt ?? now, now)
        } else {
            member.endsAt = usage.membershipEndsAt
        }
        if !usage.stopped {
            member.offeredFeatures = usage.features
        }
        guard member.endsAt != oldEnds || member.offeredFeatures != oldOffers else { return member }
        do { try saveUnlocked(member) } catch { return nil }
        Self.postChanged()
        return member
    }

    /// The server refused new work with membership-ended; treat the month as over now even if the local clock lags.
    @discardableResult
    func markEnded(origin: URL, accountID: String, at now: Int64) -> HostedCloudMembership? {
        Self.lock.lock(); defer { Self.lock.unlock() }
        guard var member = try? readUnlocked(), member.origin == origin,
              member.session.accountID == accountID else { return nil }
        let old = member.endsAt
        member.endsAt = min(member.endsAt ?? now, now)
        guard member.endsAt != old else { return member }
        do { try saveUnlocked(member) } catch { return nil }
        Self.postChanged()
        return member
    }

    private static func postChanged() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .hostedMembershipStoreChanged, object: nil)
        }
    }

    func remove() throws {
        Self.lock.lock(); defer { Self.lock.unlock() }
        let status = items.delete([
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "recap.hosted",
            kSecAttrAccount as String: "membership", kSecAttrSynchronizable as String: false
        ])
        guard status == errSecSuccess || status == errSecItemNotFound else { throw ArchiveKeychainError.status(status) }
    }
}

extension Notification.Name {
    /// Same raw name as `hostedMembershipChanged`, posted from the store when cached server facts change.
    static let hostedMembershipStoreChanged = Notification.Name("recap.hosted.membershipChanged")
}
