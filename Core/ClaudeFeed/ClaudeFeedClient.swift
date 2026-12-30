import Foundation
import Combine

@MainActor final class ClaudeFeedClient: ObservableObject {
    @Published private(set) var activity: [ClaudeActivity] = []
    @Published private(set) var message: String?
    @Published private(set) var busy = false
    private let transport: any ClaudeFeedTransport
    let applier: ClaudeFeedApplier
    private let pushEnvironment: () -> String
    private let enabled: () -> Bool
    private let changed: () async -> Void
    private let activityReader: (ClaudeFeedStore, String) throws -> [ClaudeActivity]
    private var session: AccountSession?
    private var worker: Task<Bool,Never>?
    private var retiringWorker: Task<Bool, Never>?
    private var activityTask: Task<[ClaudeActivity], Error>?
    private var generation = 0
    private var activityGeneration = 0
    private var binding = false
    private var pushToken: String?
    private var tokenReceipt: String?
    init(
        transport: any ClaudeFeedTransport,
        applier: ClaudeFeedApplier,
        enabled: @escaping () -> Bool = { true },
        pushEnvironment: @escaping () -> String = { Bundle.main.object(forInfoDictionaryKey:"RecapAPNsEnvironment") as? String ?? "production" },
        changed: @escaping () async -> Void = {},
        activityReader: ((ClaudeFeedStore, String) throws -> [ClaudeActivity])? = nil
    ) {
        self.pushEnvironment = pushEnvironment; self.transport = transport; self.applier = applier; self.enabled = enabled; self.changed = changed
        self.activityReader = activityReader ?? { store, account in
            try store.activity(account: account)
        }
    }
    func bind(_ next: AccountSession?) async {
        guard session != next || binding else { await reloadActivity(); return }
        generation += 1; let attempt = generation
        cancelActivityReload()
        if let worker {
            retiringWorker = worker
            self.worker = nil
        }
        let previous = retiringWorker
        busy = false; session = nil; tokenReceipt = nil; message = nil; activity = []
        binding = true
        previous?.cancel()
        _ = await previous?.value
        guard attempt == generation else { return }
        retiringWorker = nil; binding = false; session = next; tokenReceipt = nil
        await reloadActivity(for: next, attempt: attempt)
    }
    func cancel() {
        worker?.cancel()
        retiringWorker?.cancel()
        cancelActivityReload()
    }
    func receivedPushToken(_ token: Data) async {
        pushToken = token.map { String(format:"%02x",$0) }.joined()
        _ = await refresh()
    }
    private func cancelActivityReload() {
        activityGeneration += 1
        activityTask?.cancel()
        activityTask = nil
    }
    private func finishActivityReload(
        _ result: Result<[ClaudeActivity], Error>,
        for targetSession: AccountSession,
        attempt: Int,
        activityAttempt: Int
    ) {
        guard attempt == generation,
              activityAttempt == activityGeneration,
              session == targetSession else {
            return
        }
        activityTask = nil
        switch result {
        case .success(let loaded):
            guard !Task.isCancelled else { return }
            activity = loaded
        case .failure(is CancellationError):
            return
        case .failure:
            guard !Task.isCancelled else { return }
            message = "Claude activity couldn’t be loaded. Try again."
        }
    }
    private func beginActivityReload(
        for targetSession: AccountSession,
        attempt: Int
    ) -> (task: Task<[ClaudeActivity], Error>, activityAttempt: Int)? {
        guard attempt == generation, session == targetSession else { return nil }
        let store = applier.store
        let reader = activityReader
        let accountID = targetSession.accountID
        activityGeneration += 1
        let activityAttempt = activityGeneration
        activityTask?.cancel()
        let task = Task.detached(priority: .userInitiated) {
            try reader(store, accountID)
        }
        activityTask = task
        return (task, activityAttempt)
    }
    private func startActivityReload(for targetSession: AccountSession, attempt: Int) {
        guard !Task.isCancelled, let pending = beginActivityReload(for: targetSession, attempt: attempt) else { return }
        let task = pending.task
        let activityAttempt = pending.activityAttempt
        Task { @MainActor [weak self] in
            let result = await task.result
            self?.finishActivityReload(result, for: targetSession, attempt: attempt, activityAttempt: activityAttempt)
        }
    }
    private func reloadActivity(for expectedSession: AccountSession? = nil, attempt: Int? = nil) async {
        let targetSession = expectedSession ?? session
        let targetAttempt = attempt ?? generation
        guard targetAttempt == generation, session == targetSession else { return }
        guard let targetSession else {
            cancelActivityReload()
            activity = []
            return
        }
        guard let pending = beginActivityReload(for: targetSession, attempt: targetAttempt) else { return }
        let task = pending.task
        let activityAttempt = pending.activityAttempt
        let result = await withTaskCancellationHandler {
            await task.result
        } onCancel: {
            task.cancel()
        }
        finishActivityReload(result, for: targetSession, attempt: targetAttempt, activityAttempt: activityAttempt)
    }
    @discardableResult func refresh() async -> Bool {
        guard enabled(), let session else { return true }
        if let worker {
            return await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
        }
        guard !busy else { return false }
        let attempt = generation
        busy = true
        let work = Task { await self.drain(session,attempt:attempt) }
        worker = work
        let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
        if attempt == generation { worker = nil; busy = false; await reloadActivity(for: session, attempt: attempt) }
        return result
    }
    private func drain(_ session: AccountSession, attempt: Int) async -> Bool {
        do {
            // ACK outbox also recovers a server-committed ACK whose response was lost (no pending feed row remains).
            for receipt in try applier.store.pendingAcknowledgements(account:session.accountID) {
                try Task.checkCancellation()
                guard attempt == generation, enabled() else { throw CancellationError() }
                try await transport.acknowledge(id:receipt.id,state:receipt.state,reason:receipt.reason,session:session)
                try applier.store.advance(account:session.accountID,id:receipt.id)
                await changed()
            }
            // Pull new rows after the durable cursor, but first recover any older pending ACKs.
            // This mandatory zero-based recovery scan prevents a stored cursor from hiding lower IDs.
            let stored = try applier.store.cursor(account:session.accountID)
            if stored > 0 { try await scan(session,attempt:attempt,after:0,through:stored) }
            try await scan(session,attempt:attempt,after:stored,through:nil)
            if enabled(), attempt == generation, let token = pushToken, tokenReceipt != token {
                try await transport.register(token:token,environment:pushEnvironment(),session:session)
                guard attempt == generation, self.session == session, !Task.isCancelled else { throw CancellationError() }
                tokenReceipt = token
            }
            guard attempt == generation, self.session == session else { throw CancellationError() }
            message = nil; return true
        } catch is CancellationError { return false }
        catch {
            if attempt == generation {
                BackgroundRetryDiagnostics.record("claude_feed_refresh", error)
                switch error {
                case ClaudeFeedError.writer: message = "Only the writer iPhone can receive changes from Claude."
                case ClaudeFeedError.signedOut: message = "Sign in again to receive changes from Claude."
                case ClaudeFeedError.unsupportedKind: message = "Update Recap to receive this change from Claude."
                default: message = "Claude’s changes couldn’t finish. Try again or reopen Recap."
                }
            }
            return false
        }
    }
    private func scan(_ session: AccountSession, attempt: Int, after initial: Int64, through: Int64?) async throws {
        var after = initial
        while enabled(), attempt == generation {
            try Task.checkCancellation()
            let page = try await transport.pull(after:after,session:session)
            guard attempt == generation, enabled() else { throw CancellationError() }
            var previous = after
            for item in page.items {
                guard item.id > previous else { throw ClaudeFeedError.invalidPage }
                previous = item.id
                if let through, item.id > through { return }
                try Task.checkCancellation()
                guard attempt == generation, enabled() else { throw CancellationError() }
                do { try await applier.apply(item,account:session.accountID) }
                catch let rejection as ClaudeFeedRejection {
                    try await applier.store.database.queue.write { try ClaudeFeedStore.record($0,account:session.accountID,item:item,importID:nil,state:"rejected",reason:rejection.reason) }
                }
                // The addition and receipt commit before the ACK; the cursor never skips a failed apply.
                guard let outcome = try applier.store.outcome(account:session.accountID,id:item.id) else { throw ClaudeFeedError.response }
                guard attempt == generation, enabled() else { throw CancellationError() }
                try await transport.acknowledge(id:item.id,state:outcome.state,reason:outcome.reason,session:session)
                try applier.store.advance(account:session.accountID,id:item.id)
                await changed()
                startActivityReload(for: session, attempt: attempt)
            }
            guard !page.has_more || (!page.items.isEmpty && page.next_after == previous && page.next_after > after) else { throw ClaudeFeedError.invalidPage }
            if !page.has_more || through.map({ previous >= $0 }) == true { return }
            after = page.next_after
        }
        throw CancellationError()
    }
    func undo(_ item: ClaudeActivity) async {
        guard let session, !busy else { return }
        let attempt = generation
        busy = true
        do {
            try await applier.undo(item, account: session.accountID)
            await changed()
            if attempt == generation { message = nil }
        } catch {
            if attempt == generation { message = "This change couldn’t be undone. Try Undo again." }
        }
        if attempt == generation {
            busy = false
            await reloadActivity(for: session, attempt: attempt)
        }
    }
}
