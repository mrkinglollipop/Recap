import SwiftUI
import AuthenticationServices

/// Explicit hosted-only erasure. The ordinary account, session, library and personal keys are never touched here.
@MainActor final class HostedDeletionModel: ObservableObject {
    enum Phase: Equatable {
        case idle
        case working
        case needsProof
        case deleting
        case deleted(finishedAt: Int64)
        case expired
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var hasStoredReceipt = false
    private let membershipStore: HostedCloudMembershipStore
    private let receipts: HostedDeletionReceiptStore
    private let apple: any AppleAccountAuthorizing
    private let http: any AccountHTTPTransport
    private let now: () -> Date
    private let newReceipt: () throws -> String
    var membershipChanged: @MainActor () -> Void
    /// While "Deleting hosted data…" is on screen, check gently so a finished deletion shows without a tap.
    static let pollInterval: Duration = .seconds(5)
    private var busy = false

    init(membershipStore: HostedCloudMembershipStore = HostedCloudMembershipStore(),
         receipts: HostedDeletionReceiptStore = HostedDeletionReceiptStore(),
         apple: (any AppleAccountAuthorizing)? = nil,
         http: any AccountHTTPTransport = AccountURLSession(timeout: 20),
         now: @escaping () -> Date = Date.init,
         newReceipt: @escaping () throws -> String = { try HostedDeletionClient.newReceipt() },
         membershipChanged: @escaping @MainActor () -> Void = {}) {
        self.membershipStore = membershipStore; self.receipts = receipts; self.apple = apple ?? AppleAccountAuthorization()
        self.http = http; self.now = now; self.newReceipt = newReceipt; self.membershipChanged = membershipChanged
    }

    func enrollmentSaved() {
        if case .deleted = phase { phase = .idle }
    }

    private var nowMs: Int64 { Int64(now().timeIntervalSince1970 * 1000) }

    /// Re-read the stored receipt only while the screen is open and the server still reports deleting.
    /// Cancellation (leaving the screen) stops polling; receipt recovery semantics stay in `refresh()`.
    func pollWhileDeleting(interval: Duration = HostedDeletionModel.pollInterval) async {
        while !Task.isCancelled, phase == .deleting {
            do { try await Task.sleep(for: interval) } catch { return }
            guard !Task.isCancelled, phase == .deleting else { return }
            await refresh(quiet: true)
        }
    }

    /// On opening or relaunching, follow a saved receipt with its secret before any further PUT is considered.
    func refresh(quiet: Bool = false) async {
        guard !busy else { return }
        busy = true; defer { busy = false }
        guard let record = try? receipts.read() else {
            hasStoredReceipt = false
            if let deleted = try? membershipStore.deletedEnrollment() { phase = .deleted(finishedAt: deleted.finishedAt) }
            else if case .deleted = phase { phase = .idle }
            return
        }
        hasStoredReceipt = true
        // A crash after the atomic membership replacement may leave the now-unneeded receipt behind.
        if let deleted = try? membershipStore.deletedEnrollment(), deleted.origin == record.origin,
           deleted.accountID == record.accountID {
            try? receipts.remove()
            hasStoredReceipt = (try? receipts.read()) != nil
            phase = .deleted(finishedAt: deleted.finishedAt)
            return
        }
        // Once erasure may have been submitted, stop treating hosted work as active on this iPhone.
        try? membershipStore.leave(); membershipChanged()
        guard let membership = try? membershipStore.read(), membership.session.accountID == record.accountID,
              membership.origin == record.origin else { phase = .failed("Sign in to the account that joined Recap Cloud to check its deletion."); return }
        let client = HostedDeletionClient(origin: record.origin, http: http)
        do {
            if let status = try await client.status(receipt: record.secret) {
                try await apply(status, record: record)
            } else if record.mayRetry(at: nowMs) {
                let status = try await client.submit(token: membership.session.token, receipt: record.secret)
                try await apply(status, record: record)
            } else {
                phase = .expired
            }
        } catch HostedDeletionFailure.proofNeeded {
            phase = .needsProof
        } catch HostedDeletionFailure.signedOut {
            phase = .failed("Sign in to your Recap account again, then try deleting hosted data.")
        } catch {
            // A transient scheduled check says nothing about an accepted deletion. A manual
            // check still reports its failure, and an explicit refusal above still needs action.
            if !quiet, !Task.isCancelled { phase = .failed("Couldn’t check hosted deletion. Try again when connected.") }
        }
    }

    /// The person confirms with Apple immediately before the first scoped hosted deletion request.
    func delete(anchor: UIWindow) async {
        guard !busy else { return }
        busy = true; defer { busy = false }
        guard let membership = try? membershipStore.read() else { phase = .failed("No Recap Cloud account is on this iPhone."); return }
        let client = HostedDeletionClient(origin: membership.origin, http: http)
        var record = try? receipts.read()
        do {
            if let existing = record {
                if let status = try await client.status(receipt: existing.secret) {
                    try await apply(status, record: existing); return
                }
                guard existing.mayRetry(at: nowMs) else { phase = .expired; return }
                guard existing.origin == membership.origin, existing.accountID == membership.session.accountID else {
                    phase = .failed("Sign in to the account that joined Recap Cloud to finish deleting hosted data."); return
                }
            }
            phase = .working
            try await proveFresh(membership: membership, client: client, anchor: anchor)
            if record == nil {
                let receipt = HostedDeletionReceipt(secret: try newReceipt(), origin: membership.origin,
                                                    accountID: membership.session.accountID, firstSubmittedAt: nowMs)
                // The secret is stored before it can reach the network; a lost reply recovers with this same receipt.
                try receipts.save(receipt)
                record = receipt; hasStoredReceipt = true
            }
            guard let record else { phase = .failed("Couldn’t start hosted deletion."); return }
            // Deletion fences hosted access at acceptance. Stop routing here even if the reply is lost.
            try? membershipStore.leave(); membershipChanged()
            phase = .working
            let status = try await client.submit(token: membership.session.token, receipt: record.secret)
            try await apply(status, record: record)
        } catch AccountError.cancelled {
            if record == nil { phase = .idle }
        } catch HostedDeletionFailure.proofNeeded {
            phase = record == nil ? .failed("Confirm with Apple again to delete hosted data.") : .needsProof
        } catch HostedDeletionFailure.signedOut {
            phase = .failed("Sign in to your Recap account again, then try deleting hosted data.")
        } catch HostedDeletionFailure.deletionInProgress {
            phase = .failed("Another deletion is already in progress for this hosted account.")
        } catch HostedDeletionFailure.notEnrolled {
            phase = .failed("This account isn’t enrolled in Recap Cloud.")
        } catch HostedDeletionFailure.invalidResponse {
            phase = .failed("Couldn’t confirm hosted deletion. Try again to check its status.")
        } catch {
            if record != nil {
                phase = .failed("Couldn’t confirm the deletion reply. Try again to check its status before resubmitting.")
            } else {
                phase = .failed("Couldn’t delete hosted data. Check your connection and try again.")
            }
        }
    }

    /// Retry a receipt the server may already know with fresh Apple proof, or check its state.
    func confirmStoredDeletion(anchor: UIWindow) async {
        guard !busy, let record = try? receipts.read() else { return }
        busy = true; defer { busy = false }
        guard let membership = try? membershipStore.read(), membership.session.accountID == record.accountID,
              membership.origin == record.origin else { phase = .failed("Sign in to the account that joined Recap Cloud to finish deleting hosted data."); return }
        let client = HostedDeletionClient(origin: record.origin, http: http)
        do {
            if let status = try await client.status(receipt: record.secret) {
                try await apply(status, record: record); return
            }
            guard record.mayRetry(at: nowMs) else { phase = .expired; return }
            try await proveFresh(membership: membership, client: client, anchor: anchor)
            let status = try await client.submit(token: membership.session.token, receipt: record.secret)
            try await apply(status, record: record)
        } catch AccountError.cancelled {
            // Keep the stored receipt and its current phase.
        } catch HostedDeletionFailure.proofNeeded {
            phase = .needsProof
        } catch {
            phase = .failed("Couldn’t check hosted deletion. Try again when connected.")
        }
    }

    private func proveFresh(membership: HostedCloudMembership, client: HostedDeletionClient, anchor: UIWindow) async throws {
        let nonce = try await client.proofNonce(token: membership.session.token)
        guard nonce.expiresAt > nowMs else { throw AccountError.expiredNonce }
        let credential = try await apple.authorize(nonce: nonce.nonce, anchor: anchor)
        guard membership.session.appleUser.isEmpty || credential.user == membership.session.appleUser else {
            throw AccountError.differentAccount
        }
        guard nonce.expiresAt > nowMs else { throw AccountError.expiredNonce }
        try await client.prove(token: membership.session.token, identityToken: credential.identityToken,
                               nonce: nonce.nonce, user: credential.user)
    }

    private func apply(_ status: HostedDeletionStatus, record: HostedDeletionReceipt) async throws {
        switch status.state {
        case .deleting:
            phase = .deleting
        case .deleted:
            let finishedAt = status.finishedAtMs ?? nowMs
            if let membership = try membershipStore.read(), membership.origin == record.origin,
               membership.session.accountID == record.accountID {
                // Replace the hosted bearer with the original binding; ordinary account and library stay.
                try membershipStore.recordDeletion(HostedCloudDeletedEnrollment(
                    origin: record.origin, accountID: record.accountID, finishedAt: finishedAt))
                membershipChanged()
            }
            try receipts.remove()
            hasStoredReceipt = false
            phase = .deleted(finishedAt: finishedAt)
        }
    }
}
