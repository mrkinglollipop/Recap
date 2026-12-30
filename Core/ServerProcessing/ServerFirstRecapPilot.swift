import Foundation
import GRDB

/// A device-local answer for the signed-in writer. An unavailable endpoint does not
/// revoke a recent grant, but losing contact for two minutes closes admission to new work.
final class ServerFirstRecapPilot: @unchecked Sendable {
    enum Admission: Int, Sendable { case unknown, off, on }

    static let shared = ServerFirstRecapPilot()
    /// How soon to ask again. A grant is renewed well inside its lifetime; a definite "off"
    /// (every phone outside the pilot) is asked rarely, and an unreachable server is not hammered.
    private static let retryAfterOn: TimeInterval = 30
    private static let retryAfterOff: TimeInterval = 15 * 60
    private static let retryAfterError: TimeInterval = 2 * 60
    private static let grantLifetime: TimeInterval = 120
    private let lock = NSLock()
    private let clock: () -> Date
    private var session: AccountSession?
    private var revision: UInt64 = 0
    private var request: UUID?
    private var checkedAt: Date?
    private var retryAfter: TimeInterval = 0
    private var answer: (admission: Admission, at: Date)?

    init(clock: @escaping () -> Date = Date.init) { self.clock = clock }

    var admission: Admission {
        lock.withLock { currentAdmission() }
    }

    func permits(_ session: AccountSession) -> Bool {
        lock.withLock { self.session == session && currentAdmission() == .on }
    }

    private func currentAdmission() -> Admission {
        guard let answer else { return .unknown }
        if answer.admission == .off { return .off }
        let age = clock().timeIntervalSince(answer.at)
        return (0..<Self.grantLifetime).contains(age) ? .on : .unknown
    }

    var sessionRevision: UInt64 { lock.withLock { revision } }

    /// Session changes discard even a pending answer from the old account or writer token.
    func reset() {
        lock.withLock {
            revision &+= 1
            reset(to: nil)
        }
    }

    private func reset(to session: AccountSession?) {
        self.session = session
        request = nil
        checkedAt = nil
        retryAfter = 0
        answer = nil
    }

    func refresh(for session: AccountSession, sessionRevision: UInt64? = nil, fetch: () async throws -> Bool) async {
        let ticket: UUID? = lock.withLock {
            if let sessionRevision, sessionRevision != revision { return nil }
            if self.session != session { reset(to: session) }
            if let checkedAt, (0..<retryAfter).contains(clock().timeIntervalSince(checkedAt)) { return nil }
            guard request == nil else { return nil }
            let ticket = UUID()
            request = ticket
            return ticket
        }
        guard let ticket else { return }
        let admission: Admission?
        do { admission = try await fetch() ? .on : .off }
        catch ServerProcessingError.answer(let status, _) where [401, 403].contains(status) { admission = .off }
        catch { admission = nil }
        lock.withLock {
            guard request == ticket else { return }
            request = nil
            guard !Task.isCancelled else { return }
            let at = clock()
            checkedAt = at
            if let admission { answer = (admission, at) }
            switch admission {
            case .on?: retryAfter = Self.retryAfterOn
            case .off?: retryAfter = Self.retryAfterOff
            default: retryAfter = Self.retryAfterError
            }
        }
    }

    /// The same live answer is available on the GRDB writer and readers. No Keychain
    /// or network access here, and nothing on disk for a backup or Restore to revive.
    static func function(_ admission: @escaping @Sendable () -> Admission) -> DatabaseFunction {
        DatabaseFunction("recap_first_recap_pilot", argumentCount: 0) { _ in admission().rawValue }
    }
}
