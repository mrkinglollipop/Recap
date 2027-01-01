import Foundation
import GRDB

/// Connects the existing live queue to the durable handoff. The normal transport still owns job selection.
struct ServerFirstRecapRuntime {
    var queue: ProcessingQueue
    var pauses: ProcessingPausing
    var keys: ProviderKeyStoring
    var delivery: ServerFirstRecapDelivery
    var secrets = ServerFirstRecapSecretStore()
    var defaults: AccountSettings = .standard
    var session: () throws -> AccountSession? = { try AccountConfiguration.ordinarySession() }
    var api: (AccountSession) -> ServerFirstRecapAPI = { ServerProcessingClient(token: $0.token) }
    var pilot: ServerFirstRecapPilot?
    var recordProofError: (String, Error) -> Void = { operation, error in ServerFirstRecapRuntime.recordFenceProofError(operation, error) }

    func owns(_ job: ProcessingQueue.Job) throws -> Bool {
        try queue.store.database.queue.read { try owns($0, job) } && liveRoute(job) != nil
    }

    private struct LiveRoute {
        let provider: ProcessingProvider
        let session: AccountSession
        let primary: ServerFirstRecapRequest.AccountWire
        let alternates: [ServerFirstRecapRequest.AccountWire]
    }

    private func liveRoute(_ job: ProcessingQueue.Job) -> LiveRoute? {
        guard let provider = ProcessingProvider(rawValue: job.provider),
              job.route != "batch" || queue.batchRouteLive(provider),
              let session = try? session(),
              pilot?.permits(session) != false,
              let wires = try? accountWires(provider: provider), let primary = wires.first else { return nil }
        let alternates = Array(wires.dropFirst())
        // Check routing metadata before reserving an attempt. The expanded body is checked again at upload.
        var probe = primary.request
        probe.httpBody = Data("{}".utf8)
        guard (try? ServerFirstRecapRequest.envelope(probe, provider: provider, account: primary.account, alternates: alternates)) != nil else { return nil }
        return LiveRoute(provider: provider, session: session, primary: primary, alternates: alternates)
    }

    private func accountWires(provider: ProcessingProvider) throws -> [ServerFirstRecapRequest.AccountWire] {
        guard provider.hasAccounts else {
            guard let key = try keys.read(for: provider) else { return [] }
            return [try accountWire(provider: provider, account: nil, key: key)]
        }
        let accounts = ClaudeAccounts(defaults: defaults, keys: keys, vendor: provider)
        // The optional cross-provider backup has its own rewritten body. Keep its existing phone route.
        if accounts.fallbackEnabled, try keys.read(for: .openrouter) != nil { return [] }
        return try accounts.sendOrder.compactMap { account in
            guard !accounts.status(account).failed,
                  let key = try keys.readAccountKey(account: account, vendor: provider) else { return nil }
            return try accountWire(provider: provider, account: account, key: key)
        }
    }

    private func accountWire(provider: ProcessingProvider, account: String?, key: String) throws -> ServerFirstRecapRequest.AccountWire {
        .init(account: account, request: try ProcessingWire.request(provider: provider, key: key))
    }

    private func owns(_ db: Database, _ job: ProcessingQueue.Job) throws -> Bool {
        try ServerFirstRecapPolicy.dispatchEnabled(db) && ServerFirstRecapReference.isEligible(db, job: job)
            && !ServerFirstRecapPolicy.chosePhone(db, generation: job.generation)
    }

    /// False leaves the job with the existing phone path. After reserving it, even an upload error
    /// belongs to this path until reconciliation can say whether the provider was contacted.
    func submit(_ picked: ProcessingQueue.Job, settings: (() -> ConversationBuilder.JobSettings)?) async throws -> Bool {
        guard let route = liveRoute(picked) else { return false }
        let session = route.session
        guard let (job, parts) = try queue.prepareServerFirstRecap(picked, gate: { db in
            try owns(db, picked) && !ServerProcessingMode.onDeviceOnly(db) && (settings.map { ProcessingQueue.matches(picked, $0()) } ?? true)
        }) else { return false }

        let entry: ServerFirstRecapHandoff
        let wires: [ServerFirstRecapDelivery.Wire]
        do {
            wires = try await makeWires(parts, request: route.primary.request, provider: route.provider,
                                        account: route.primary.account, alternates: route.alternates)
            try Task.checkCancellation()
            guard let reserved = try await delivery.reserve(accountID: session.accountID, job: job, prepared: parts, wires: wires) else {
                throw ServerFirstRecapDelivery.DeliveryError.changed
            }
            entry = reserved
        } catch WireError.invalidLength {
            // This request cannot fit the server framing. No bytes have left the phone.
            for part in parts { _ = try queue.receive(part, .notSent, pauses: pauses) }
            let stamp = queue.currentTime()
            try await queue.store.database.queue.write { db in
                try ServerFirstRecapPolicy.recordPhoneOwnership(db, generation: job.generation)
                try db.execute(sql: "UPDATE job SET next_attempt_at=? WHERE generation=? AND desired=1 AND state='queued'",
                               arguments: [stamp, job.generation])
            }
            return true
        } catch {
            // Nothing has gone to Recap's server. The original attempts and their purchase slots can be released.
            for part in parts { _ = try queue.receive(part, .notSent, pauses: pauses) }
            throw error
        }
        // Once reserved, errors leave the same job ID for the next wake.
        let state = try await delivery.upload(entry, accountID: session.accountID, envelopes: wires.map(\.envelope), api: api(session),
                                              accountsUsable: { accountsUsable(entry, provider: route.provider) },
                                              sendingAllowed: { dispatchEnabled(for: session) })
        try maybeFallBack(entry, state: state)
        return true
    }

    func reconcile(settings: (() -> ConversationBuilder.JobSettings)?) async {
        let sessionRevision = pilot?.sessionRevision
        guard let session = try? session() else { return }
        let client = api(session)
        let stored: (entries: [ServerFirstRecapHandoff], needsCleanup: Bool, serverOnly: Bool)
        do {
            stored = try await queue.store.database.queue.read { db in
                let entries = try ServerFirstRecapHandoff.all(db)
                let needsCleanup = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM server_first_recap_cancellation)") == true
                let serverOnly = try ServerProcessingEngine.modeInForce(db, session: { session }) == .serverOnly
                return (entries, needsCleanup, serverOnly)
            }
        } catch {
            BackgroundRetryDiagnostics.record("server_recap_handoffs", error)
            return
        }
        if stored.serverOnly, let pilot, !Task.isCancelled {
            await pilot.refresh(for: session, sessionRevision: sessionRevision) { try await client.firstRecapPilotEnabled() }
        }
        if !Task.isCancelled { await liftUnsentFences(client: client) }
        guard !stored.entries.isEmpty || stored.needsCleanup else { return }
        var pending: [(ServerFirstRecapHandoff, ServerFirstRecapDelivery.State)] = []
        for entry in stored.entries where entry.accountID == session.accountID && !Task.isCancelled {
            do {
                let state = try await delivery.collect(entry, accountID: session.accountID, api: client, settings: settings,
                                                       deferCancellation: true)
                pending.append((entry, state))
            } catch ServerProcessingError.answer(let status, let code) where status == 409 && code == "not-writer" {
                try? queue.failServerRecap(entry, reason: .writerUnconfirmed, keepHandoff: true)
            } catch {
                // Preserve the reservation when the server cannot answer. Reconnect on the next wake.
                BackgroundRetryDiagnostics.record("server_recap_collect", error)
            }
        }
        await delivery.cancelRestored(accountID: session.accountID, api: client)
        for (entry, state) in pending where !Task.isCancelled {
            do {
                let admission = try await queue.store.database.queue.read { try ServerFirstRecapPolicy.pilotAdmission($0) }
                // Definitive off drains completed replies above, then stops open work. Offline
                // with no fresh grant holds the reservation until the server can settle it.
                if admission == .off, state == .cancelled(beforeSend: true) {
                    try queue.releaseUnsentServerRecap(entry)
                    continue
                }
                try maybeFallBack(entry, state: state)
                if state == .waiting {
                    if admission == .off {
                        _ = try await delivery.stopSending(entry, api: client, releaseUnsent: true)
                    } else if admission == .on || !stored.serverOnly {
                        try await resumeUpload(entry, session: session, api: client)
                    }
                } else if state == .needsCancellation {
                    _ = try await delivery.stopSending(entry, api: client, releaseUnsent: true)
                }
            } catch ServerProcessingError.answer(let status, let code) where status == 409 && code == "not-writer" {
                try? queue.failServerRecap(entry, reason: .writerUnconfirmed, keepHandoff: true)
            } catch {
                // A job that cannot be reached should not block the others.
                BackgroundRetryDiagnostics.record("server_recap_resume", error)
            }
        }
    }

    /// A fenced conversation whose recap the server never bought is not an unsettled purchase. Ask the
    /// server, and lift the fence on its proof (`ServerFirstRecapPolicy.liftUnsentFence`), so the recap is
    /// written again on its own with no tap. Any doubt (no answer, an older server, a purchase) keeps the fence.
    /// Offline, timeout and 5xx proof failures (`.unreachable`) defer for 15 minutes without reporting to Sentry;
    /// malformed, database and unexpected HTTP errors stay reported with sanitized codes.
    func liftUnsentFences(client: ServerFirstRecapAPI) async {
        let database = queue.store.database
        let found: (conversations: [Int64], library: String?)
        let now = queue.timestamp()
        do {
            found = try await database.queue.read { db in
                (try ServerFirstRecapPolicy.fencedForProof(db, now: now), try ServerFirstRecapReference.purchaseLibrary(db))
            }
        } catch {
            BackgroundRetryDiagnostics.record("server_recap_fence_proof", error)
            return
        }
        for conversation in found.conversations where !Task.isCancelled {
            let asked = queue.timestamp()
            var retry = ServerFirstRecapPolicy.proofAfterPurchase
            do {
                let purchased = try await client.firstRecapPurchased(conversation: conversation, library: found.library)
                if !purchased {
                    let lifted = try await database.queue.write { db in
                        try ServerFirstRecapPolicy.liftUnsentFence(db, conversation: conversation, asked: asked)
                    }
                    if lifted { continue }
                }
            } catch is CancellationError {
                return
            } catch ServerProcessingError.unreachable {
                retry = ServerFirstRecapPolicy.proofAfterError
            } catch {
                retry = ServerFirstRecapPolicy.proofAfterError
                recordProofError("server_recap_fence_proof", error)
            }
            try? await database.queue.write { db in
                try ServerFirstRecapPolicy.deferProof(db, conversation: conversation, until: asked + retry)
            }
        }
    }

    static func recordFenceProofError(_ operation: String, _ error: Error) {
        if case ServerProcessingError.malformed = error {
            BackgroundRetryDiagnostics.recordMalformedResponse(operation)
        } else {
            BackgroundRetryDiagnostics.record(operation, error, dataErrorsOnly: false)
        }
    }

    private func resumeUpload(_ entry: ServerFirstRecapHandoff, session: AccountSession, api: ServerFirstRecapAPI) async throws {
        let parts = try await queue.store.database.queue.read { db in
            try entry.parts.compactMap { try queue.serverRecapPrepared(db, $0) }
        }
        guard parts.count == entry.parts.count, let provider = parts.first?.provider,
              let first = entry.credentials?.first else { return }
        if !dispatchEnabled(for: session) || !accountsUsable(entry, provider: provider) {
            let stop = try await delivery.stopSending(entry, api: api, releaseUnsent: true)
            try maybeFallBack(entry, state: stop)
            return
        }
        if try queue.serverRecapUploadExpired(entry) {
            let stop = try await delivery.stopSending(entry, api: api, releaseUnsent: false)
            try maybeFallBack(entry, state: stop)
            return
        }
        let route = try ([first] + (entry.alternateCredentials ?? [])).compactMap { credential -> ServerFirstRecapRequest.AccountWire? in
            let key: String?
            if let account = credential.account { key = try keys.readAccountKey(account: account, vendor: provider) }
            else { key = try keys.read(for: provider) }
            return try key.map { try accountWire(provider: provider, account: credential.account, key: $0) }
        }
        guard route.count == 1 + (entry.alternateCredentials?.count ?? 0), let primary = route.first else { return }
        let wires: [ServerFirstRecapDelivery.Wire]
        do {
            wires = try await makeWires(parts, request: primary.request, provider: provider,
                                        account: primary.account, alternates: Array(route.dropFirst()))
            guard let secret = try secrets.read(), entry.matchesEnvelopes(wires.map(\.envelope), secret: secret) else {
                _ = try await delivery.stopSending(entry, api: api, releaseUnsent: true)
                return
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            _ = try await delivery.stopSending(entry, api: api, releaseUnsent: true)
            return
        }
        let state = try await delivery.upload(entry, accountID: session.accountID, envelopes: wires.map(\.envelope), api: api,
                                              accountsUsable: { accountsUsable(entry, provider: provider) },
                                              sendingAllowed: { dispatchEnabled(for: session) })
        try maybeFallBack(entry, state: state)
    }

    private func dispatchEnabled(for session: AccountSession) -> Bool {
        pilot?.permits(session) != false && (try? queue.store.database.queue.read { db in
            try ServerFirstRecapPolicy.dispatchEnabled(db, session: { session })
        }) == true
    }

    private func accountsUsable(_ entry: ServerFirstRecapHandoff, provider: ProcessingProvider) -> Bool {
        guard provider.hasAccounts else { return true }
        guard let current = try? accountWires(provider: provider) else { return false }
        let saved = [entry.credentials?.first?.account] + (entry.alternateCredentials ?? []).map(\.account)
        return current.map(\.account) == saved
    }

    private func maybeFallBack(_ entry: ServerFirstRecapHandoff, state: ServerFirstRecapDelivery.State) throws {
        guard state == .cancelled(beforeSend: true) else { return }
        let allowsFallback = try queue.store.database.queue.read { db in
            try ServerFirstRecapPolicy.dispatchEnabled(db) && ServerFirstRecapPolicy.allowsPhoneFallback(db, state: state)
        }
        if allowsFallback { try queue.releaseUnsentServerRecap(entry, fallback: state) }
        else if try queue.serverRecapUploadExpired(entry) { try queue.releaseUnsentServerRecap(entry, terminal: .expired) }
    }

    func makeWires(_ parts: [ProcessingQueue.Prepared], request: URLRequest, provider: ProcessingProvider,
                   account: String? = nil, alternates: [ServerFirstRecapRequest.AccountWire] = []) async throws -> [ServerFirstRecapDelivery.Wire] {
        var wires: [ServerFirstRecapDelivery.Wire] = []
        for part in parts {
            try Task.checkCancellation()
            var wire = request
            wire.httpBody = ProcessingQueue.serverBody(part.body) // Text only: no photo is read or sent.
            wires.append(try .init(request: wire, provider: provider, account: account, secrets: secrets, alternates: alternates))
        }
        return wires
    }
}
