import Foundation

/// Explicit process-wide ownership. A failed stop retains its token until exit (R29).
actor HeavyModelLease {
    static let shared = HeavyModelLease()
    struct Token: Equatable { fileprivate let id: UUID }
    private var owner: Token?
    private var waiters: [(UUID, CheckedContinuation<Token, Error>)] = []
    /// A `tryAcquire()` found the lease held. The owner should yield at its next safe point.
    private var declined = false
    /// After an owner yields to a declined `tryAcquire()`, the lease stays free for that caller for a short while:
    /// waiting `acquire()` calls queue behind it instead of taking the lease straight back.
    private var reservation: UUID?
    private let reservationNanoseconds: UInt64
    init(reservationSeconds: Double = 10) { reservationNanoseconds = UInt64(max(0, reservationSeconds) * 1_000_000_000) }
    var waitingCount: Int { waiters.count }
    var isHeld: Bool { owner != nil }
    /// Someone wants the lease: a caller blocked in `acquire()`, or a `tryAcquire()` that was refused. A holder that
    /// keeps a model loaded across units of work (the upgrade pass) releases it at its next boundary when this is true.
    var isWanted: Bool { !waiters.isEmpty || declined }
    func acquire() async throws -> Token {
        let id = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let token: Token = try await withCheckedThrowingContinuation { continuation in
                if owner == nil && reservation == nil {
                    let token = Token(id: id); owner = token; continuation.resume(returning: token)
                } else { waiters.append((id, continuation)) }
            }
            if Task.isCancelled { release(token); throw CancellationError() }
            return token
        } onCancel: { Task { await self.cancel(id) } }
    }
    /// Never waits: nil when the lease is held, and the refusal is recorded so the holder yields at its next boundary.
    func tryAcquire() -> Token? {
        guard owner == nil else { declined = true; return nil }
        reservation = nil; declined = false
        let token = Token(id: UUID()); owner = token
        return token
    }
    private func cancel(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.0 == id }) else { return }
        waiters.remove(at: index).1.resume(throwing: CancellationError())
    }
    func release(_ token: Token) {
        guard owner == token else { return }
        owner = nil
        if declined {
            // Hold the lease for the refused caller; if it does not come back in time, the next waiter gets it.
            let id = UUID(); reservation = id
            let delay = reservationNanoseconds
            Task { try? await Task.sleep(nanoseconds: delay); await self.endReservation(id) }
            return
        }
        grantNext()
    }
    private func endReservation(_ id: UUID) {
        guard reservation == id else { return }
        reservation = nil; declined = false
        if owner == nil { grantNext() }
    }
    private func grantNext() {
        guard !waiters.isEmpty else { return }
        let (id, continuation) = waiters.removeFirst()
        let next = Token(id: id); owner = next; continuation.resume(returning: next)
    }
}
