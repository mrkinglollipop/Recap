import CryptoKit
import Foundation
import GRDB

protocol ServerFirstRecapAPI {
    func firstRecapPilotEnabled() async throws -> Bool
    func submitFirstRecap(_ id: UUID, reference: ServerFirstRecapReference) async throws -> ServerProcessingWire.FirstRecapJob
    func lookupFirstRecap(_ id: UUID) async throws -> ServerProcessingWire.FirstRecapJob?
    func putFirstRecapRequest(_ id: UUID, part: Int, envelope: Data) async throws
    func completeFirstRecapUpload(_ id: UUID, parts: Int) async throws
    func approveFirstRecapAccount(_ id: UUID, approval: ServerProcessingWire.FirstRecapJob.Approval) async throws
    func firstRecapReply(_ id: UUID, part: Int) async throws -> ServerProcessingWire.FirstRecapReply?
    func acknowledgeFirstRecap(_ id: UUID) async throws
    func cancelFirstRecap(_ id: UUID) async throws -> ServerProcessingWire.FirstRecapJob
    /// Whether the server may have bought a first recap for this conversation (`library` nil: in any library).
    func firstRecapPurchased(conversation: Int64, library: String?) async throws -> Bool
}

extension ServerFirstRecapAPI {
    /// No proof unless the client can ask: a purchase is assumed.
    func firstRecapPurchased(conversation: Int64, library: String?) async throws -> Bool { true }
}

extension ServerProcessingClient: ServerFirstRecapAPI {}

/// Drives one durable handoff at a time. A wake does one pass through the jobs; it need not wait for a worker.
/// The caller supplies a signed-in account, the phone-built requests and the current policy for that account.
actor ServerFirstRecapDelivery {
    struct Wire {
        let body: Data
        let envelope: Data
        let envelopeAuthenticationCode: Data
        let credential: ServerFirstRecapHandoff.Credential
        let alternateCredentials: [ServerFirstRecapHandoff.Credential]

        init(request: URLRequest, provider: ProcessingProvider, account: String?, secrets: ServerFirstRecapSecretStore = .init(),
             alternates: [ServerFirstRecapRequest.AccountWire] = []) throws {
            guard let body = request.httpBody else { throw DeliveryError.changed }
            self.body = body
            envelope = try ServerFirstRecapRequest.envelope(request, provider: provider, account: account, alternates: alternates)
            let secret = try secrets.loadOrCreate()
            let key = ServerFirstRecapSecretStore.authenticationKey(secret, for: .envelope)
            envelopeAuthenticationCode = Data(HMAC<SHA256>.authenticationCode(for: envelope, using: key))
            credential = try .init(request: request, provider: provider, account: account, secret: secret)
            alternateCredentials = try alternates.map {
                try .init(request: $0.request, provider: provider, account: $0.account, secret: secret)
            }
        }
    }

    enum State: Equatable {
        case waiting, saved, needsCancellation, cancelled(beforeSend: Bool), failed(ServerFirstRecapHandoff.Failure)
    }
    enum DeliveryError: Error { case changed, invalidReply }

    private let queue: ProcessingQueue
    private let pauses: ProcessingPausing
    private let secrets: ServerFirstRecapSecretStore
    private let defaults: AccountSettings
    private var busy: Set<UUID> = []

    init(queue: ProcessingQueue, pauses: ProcessingPausing, secrets: ServerFirstRecapSecretStore = .init(), defaults: AccountSettings = .standard) {
        self.queue = queue; self.pauses = pauses; self.secrets = secrets; self.defaults = defaults
    }

    func cancelRestored(accountID: String, api: ServerFirstRecapAPI) async {
        guard let pending = try? queue.restoredServerRecapCancellations(account: accountID) else { return }
        for id in pending where !Task.isCancelled {
            guard busy.insert(id).inserted else { continue }
            defer { busy.remove(id) }
            if let job = try? await api.cancelFirstRecap(id), job.jobId == id.uuidString.lowercased(),
               job.state == "cancelled" || job.state == "applied" {
                try? await queue.store.database.queue.write { db in
                    try ServerFirstRecapCancellation.remove(db, id: id, account: accountID)
                }
            }
        }
    }

    func reserve(accountID: String, job: ProcessingQueue.Job, prepared: [ProcessingQueue.Prepared],
                 wires: [Wire]) throws -> ServerFirstRecapHandoff? {
        let alternates = wires.first.map(\.alternateCredentials) ?? []
        return try queue.store.database.queue.write { db in
            guard let entry = try ServerFirstRecapHandoff.reserve(db, accountID: accountID, job: job, prepared: prepared,
                                                                 requestBodies: wires.map(\.body), envelopeAuthenticationCodes: wires.map(\.envelopeAuthenticationCode),
                                                                 credentials: wires.map(\.credential),
                                                                 alternateCredentials: alternates.isEmpty ? nil : alternates) else { return nil }
            guard try queue.serverRecapAdmitted(db, entry) else { throw DeliveryError.changed }
            return entry
        }
    }

    /// The caller authenticates the exact wire envelopes before this method runs.
    /// The server's sealed part count is the durable upload receipt, including when the POST reply was lost.
    func upload(_ entry: ServerFirstRecapHandoff, accountID: String, envelopes: [Data], api: ServerFirstRecapAPI,
                accountsUsable: () -> Bool = { true }, sendingAllowed: () -> Bool = { true }) async throws -> State {
        guard accountID == entry.accountID else { throw DeliveryError.changed }
        guard busy.insert(entry.id).inserted else { return .waiting }
        defer { busy.remove(entry.id) }
        if let settled = try await settle(entry, accountID: accountID, api: api) { return settled }
        guard let secret = try secrets.read(), entry.matchesEnvelopes(envelopes, secret: secret) else { throw DeliveryError.changed }
        let job: ServerProcessingWire.FirstRecapJob
        if let existing = try await api.lookupFirstRecap(entry.id) {
            job = existing
        } else {
            if try sealStarted(entry) { return try holdMissingReceipt(entry) }
            guard sendingAllowed() else { return .waiting }
            job = try await api.submitFirstRecap(entry.id, reference: entry.reference)
        }
        if job.state == "cancelled" { return try cancelled(entry, job) }
        guard identifies(entry, job) else { throw DeliveryError.invalidReply }
        if let count = job.requestParts {
            guard count == envelopes.count else { throw DeliveryError.invalidReply }
            if let approval = job.accountApproval {
                guard job.state == "queued", approval.part > 0, approval.part <= entry.parts.count, approval.attempt > 0,
                      approval.attempt <= (entry.alternateCredentials ?? []).count else { throw DeliveryError.invalidReply }
                if let settled = try await settle(entry, accountID: accountID, api: api) { return settled }
                guard sendingAllowed() else { return .waiting }
                guard accountsUsable() else { return try await cancel(entry, api: api) }
                try await api.approveFirstRecapAccount(entry.id, approval: approval)
            }
            return .waiting
        }
        guard job.state == "queued" else { return .waiting }
        // Unsealed on the server: every part goes up again before the seal, even after an interrupted seal. The
        // server drops parts of an unsealed upload after an hour (they hold a provider key), and a part it still
        // has with the same bytes is accepted as already stored, so re-sending is always safe.
        for (offset, envelope) in envelopes.enumerated() {
            try Task.checkCancellation()
            if let settled = try await settle(entry, accountID: accountID, api: api) { return settled }
            guard sendingAllowed() else { return .waiting }
            if !accountsUsable() { return try await cancel(entry, api: api) }
            do {
                try await api.putFirstRecapRequest(entry.id, part: offset + 1, envelope: envelope)
            } catch ServerProcessingError.answer(let status, let code) where status == 422 && code == "text-only" {
                return try await refusedAsNotText(entry, api: api)
            }
        }
        try Task.checkCancellation()
        if let settled = try await settle(entry, accountID: accountID, api: api) { return settled }
        guard sendingAllowed() else { return .waiting }
        if !accountsUsable() { return try await cancel(entry, api: api) }
        try await queue.store.database.queue.write { db in
            try db.execute(sql: "UPDATE server_first_recap_handoff SET seal_started=1 WHERE id=?", arguments: [entry.id.uuidString])
            guard db.changesCount == 1 else { throw DeliveryError.changed }
        }
        try await api.completeFirstRecapUpload(entry.id, parts: envelopes.count)
        return try await settle(entry, accountID: accountID, api: api) ?? .waiting
    }

    /// The job can be found by its unchanged ID on a later foreground, push or background wake.
    func collect(_ entry: ServerFirstRecapHandoff, accountID: String, api: ServerFirstRecapAPI,
                 settings: (() -> ConversationBuilder.JobSettings)? = nil, deferCancellation: Bool = false) async throws -> State {
        guard accountID == entry.accountID else { throw DeliveryError.changed }
        guard busy.insert(entry.id).inserted else { return .waiting }
        defer { busy.remove(entry.id) }
        let current = try disposition(entry, accountID: accountID)
        if current == .acknowledge {
            return try await settle(entry, accountID: accountID, api: api) ?? .waiting
        }
        if current == .cancel {
            if deferCancellation { return .needsCancellation }
            return try await cancel(entry, api: api)
        }
        guard let job = try await api.lookupFirstRecap(entry.id) else {
            if try sealStarted(entry) { return try holdMissingReceipt(entry) }
            return .waiting
        }
        if job.state == "cancelled" { return try cancelled(entry, job) }
        guard identifies(entry, job) else { throw DeliveryError.invalidReply }
        guard job.state == "ready" else { return .waiting }
        guard job.requestParts == entry.parts.count else { throw DeliveryError.invalidReply }
        var replies: [ServerProcessingWire.FirstRecapReply] = []
        for part in entry.parts.indices {
            guard let reply = try await api.firstRecapReply(entry.id, part: part + 1) else { return .waiting }
            replies.append(reply)
        }
        try Task.checkCancellation()
        let photosMatch = try await queue.serverRecapPhotosStillMatch(entry)
        if !photosMatch {
            try queue.failServerRecap(entry, reason: .unconfirmed, keepHandoff: true)
            return .failed(.unconfirmed)
        }
        try save(entry, job: job, replies: replies, accountID: accountID, settings: settings)
        return try await settle(entry, accountID: accountID, api: api) ?? .waiting
    }

    private func save(_ entry: ServerFirstRecapHandoff, job: ServerProcessingWire.FirstRecapJob,
                      replies: [ServerProcessingWire.FirstRecapReply], accountID: String,
                      settings: (() -> ConversationBuilder.JobSettings)?) throws {
        for (part, reply) in zip(entry.parts, replies) {
            guard let prepared = try queue.store.database.queue.read({ try queue.serverRecapPrepared($0, part) }) else { return }
            let feedback = try accountFeedback(entry: entry, reply: reply, provider: prepared.provider)
            let receipt = try queue.receive(prepared, .response(status: reply.status, data: reply.body, headers: reply.headers),
                                            pauses: pauses, serverRefusal: job.providerRefused == true && feedback != nil) { db in
                try entry.accepts(db, job, accountID: accountID) && self.queue.serverRecapAdmitted(db, entry)
            }
            if receipt != .ignored, let feedback {
                ClaudeAccounts(defaults: defaults, vendor: prepared.provider)
                    .recordServerReply(account: feedback.account, previous: feedback.previous, status: reply.status, data: reply.body)
            }
        }
        try queue.applyReady(settings: settings, checkedServerPhotos: entry.id)
    }

    private func accountFeedback(entry: ServerFirstRecapHandoff, reply: ServerProcessingWire.FirstRecapReply,
                                 provider: ProcessingProvider) throws -> (account: String, previous: [(String, ClaudeAccountStatus)])? {
        guard provider.hasAccounts, let first = entry.credentials?.first?.account else { return nil }
        func header(_ name: String) -> String? {
            reply.headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
        }
        let order = [first] + (entry.alternateCredentials ?? []).compactMap(\.account)
        guard let final = header("X-Recap-Account"), let index = order.firstIndex(of: final),
              header("X-Recap-Provider") == provider.rawValue else { throw DeliveryError.invalidReply }
        let trace = try header("X-Recap-Previous-Accounts").map {
            try JSONDecoder().decode([[String]].self, from: Data($0.utf8))
        } ?? []
        guard trace.count == index else { throw DeliveryError.invalidReply }
        let previous = try zip(order.prefix(index), trace).map { account, fields in
            guard fields.count == 2, fields[0] == account, let status = ClaudeAccountStatus(rawValue: fields[1]), status.failed
            else { throw DeliveryError.invalidReply }
            return (account, status)
        }
        return (final, previous)
    }

    private func identifies(_ entry: ServerFirstRecapHandoff, _ job: ServerProcessingWire.FirstRecapJob) -> Bool {
        job.jobId == entry.id.uuidString.lowercased() && job.libraryId == entry.reference.libraryID &&
            job.conversationId == entry.reference.conversationID && job.inputSha256 == entry.reference.inputSHA256
    }

    private func cancelled(_ entry: ServerFirstRecapHandoff, _ job: ServerProcessingWire.FirstRecapJob) throws -> State {
        let tombstone = job.libraryId == nil && job.conversationId == nil && job.inputSha256 == nil
        guard job.jobId == entry.id.uuidString.lowercased(), job.state == "cancelled", tombstone || identifies(entry, job) else {
            throw DeliveryError.invalidReply
        }
        if job.cancelledBeforeSend == true && job.resolution == nil {
            if job.requestParts == nil, try sealStarted(entry) { return try holdMissingReceipt(entry) }
            if job.writerChangedBeforeSend == true {
                try queue.releaseUnsentServerRecap(entry, terminal: .writerChanged)
                return .failed(.writerChanged)
            }
            return .cancelled(beforeSend: true)
        }
        try queue.failServerRecap(entry, reason: .unconfirmed)
        return .failed(.unconfirmed)
    }

    private func disposition(_ entry: ServerFirstRecapHandoff, accountID: String) throws -> ServerFirstRecapHandoff.Disposition {
        try queue.store.database.queue.read { db in
            let disposition = try entry.disposition(db, accountID: accountID)
            return try disposition == .waiting && !queue.serverRecapAdmitted(db, entry) ? .cancel : disposition
        }
    }

    private func settle(_ entry: ServerFirstRecapHandoff, accountID: String, api: ServerFirstRecapAPI) async throws -> State? {
        switch try disposition(entry, accountID: accountID) {
        case .waiting: return nil
        case .cancel:
            return try await cancel(entry, api: api)
        case .acknowledge:
            try await api.acknowledgeFirstRecap(entry.id)
            try remove(entry)
            return .saved
        }
    }

    func stopSending(_ entry: ServerFirstRecapHandoff, api: ServerFirstRecapAPI, releaseUnsent: Bool) async throws -> State {
        guard busy.insert(entry.id).inserted else { return .waiting }
        defer { busy.remove(entry.id) }
        return try await cancel(entry, api: api, releaseUnsent: releaseUnsent)
    }

    private func cancel(_ entry: ServerFirstRecapHandoff, api: ServerFirstRecapAPI, releaseUnsent: Bool = true) async throws -> State {
        let job = try await api.cancelFirstRecap(entry.id)
        if identifies(entry, job), job.state == "ready", try obsolete(entry) {
            return try await settleObsolete(entry, job: job, api: api)
        }
        // The acknowledgement committed but its answer was lost: finish removing the handoff.
        if identifies(entry, job), job.state == "applied", try obsolete(entry), try settledLocally(entry) {
            try remove(entry)
            return .saved
        }
        if identifies(entry, job), ["sending", "uncertain", "ready"].contains(job.state) { return .waiting }
        let receipt = try cancelled(entry, job)
        if releaseUnsent, receipt == .cancelled(beforeSend: true) { try queue.releaseUnsentServerRecap(entry) }
        return receipt
    }

    /// The server takes text only and refused this request, which no retry changes. Once the server proves it
    /// unsent, the recap goes to this phone once (durably, like an envelope too large for the server) when the
    /// owner allows phone writing, else it fails now instead of coming back to the server.
    private func refusedAsNotText(_ entry: ServerFirstRecapHandoff, api: ServerFirstRecapAPI) async throws -> State {
        let state = try await cancel(entry, api: api, releaseUnsent: false)
        guard state == .cancelled(beforeSend: true) else { return state }
        try await queue.store.database.queue.write { db in
            let generations = Set(try entry.parts.compactMap { try String.fetchOne(db, sql: "SELECT generation FROM job WHERE id=?", arguments: [$0.jobID]) })
            for generation in generations { try ServerFirstRecapPolicy.recordPhoneOwnership(db, generation: generation) }
        }
        let phone = try await queue.store.database.queue.read { try ServerFirstRecapPolicy.allowsPhoneFallback($0, state: state) }
        if phone { try queue.releaseUnsentServerRecap(entry) }
        else { try queue.releaseUnsentServerRecap(entry, terminal: .notText) }
        return phone ? state : .failed(.notText)
    }

    /// Every part's generation was replaced (late audio): its reply can never be shown.
    private func obsolete(_ entry: ServerFirstRecapHandoff) throws -> Bool {
        try queue.store.database.queue.read { db in
            try !entry.parts.isEmpty && entry.parts.allSatisfy { part in
                try Bool.fetchOne(db, sql: "SELECT desired=0 FROM job WHERE id=?", arguments: [part.jobID]) == true
            }
        }
    }

    private func attemptClosed(_ part: ServerFirstRecapHandoff.Part) throws -> Bool {
        try queue.store.database.queue.read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM job_attempt WHERE id=? AND job_id=? AND ended_at IS NOT NULL)",
                              arguments: [part.attemptID, part.jobID]) == true
        }
    }

    /// Every part's attempt is closed with its result recorded on this phone.
    private func settledLocally(_ entry: ServerFirstRecapHandoff) throws -> Bool {
        try queue.store.database.queue.read { db in
            for part in entry.parts {
                guard try Bool.fetchOne(db, sql: """
                    SELECT EXISTS(SELECT 1 FROM job_attempt WHERE id=? AND job_id=? AND ended_at IS NOT NULL)
                    """, arguments: [part.attemptID, part.jobID]) == true else { return false }
            }
            return !entry.parts.isEmpty
        }
    }

    /// A paid reply for a replaced generation settles the purchase: its cost is recorded against
    /// the old attempt, which the queue retires without publishing, and only then does the server
    /// drop the reply. If any part cannot be recorded, or the generation is wanted again before
    /// its receipt commits, nothing is acknowledged and the handoff stays for the normal path.
    private func settleObsolete(_ entry: ServerFirstRecapHandoff, job: ServerProcessingWire.FirstRecapJob,
                                api: ServerFirstRecapAPI) async throws -> State {
        guard job.requestParts == entry.parts.count else { throw DeliveryError.invalidReply }
        if try !settledLocally(entry) {
            // #942 item 7: a part whose reply was already recorded (an earlier pass, killed before the
            // rest) is skipped, so a retired part's cleared body never blocks the parts after it.
            var replies: [(ServerFirstRecapHandoff.Part, ServerProcessingWire.FirstRecapReply)] = []
            for (index, part) in entry.parts.enumerated() where try !attemptClosed(part) {
                guard let reply = try await api.firstRecapReply(entry.id, part: index + 1) else { return .waiting }
                replies.append((part, reply))
            }
            for (part, reply) in replies {
                guard let prepared = try await queue.store.database.queue.read({ try queue.serverRecapPrepared($0, part) }) else {
                    // Forget clears the stored bodies up front: the reply can't be parsed against its
                    // request, so the purchase closes as cost unknown and the reply is retired unread.
                    guard try queue.closeObsoleteWithoutBody(part, target: String(entry.reference.conversationID)) else { return .waiting }
                    continue
                }
                _ = try queue.receive(prepared, .response(status: reply.status, data: reply.body, headers: reply.headers),
                                      pauses: pauses) { db in
                    try Bool.fetchOne(db, sql: "SELECT desired=0 FROM job WHERE id=?", arguments: [part.jobID]) == true
                }
            }
            guard try obsolete(entry), try settledLocally(entry) else { return .waiting }
        }
        try await api.acknowledgeFirstRecap(entry.id)
        try remove(entry)
        return .saved
    }

    private func sealStarted(_ entry: ServerFirstRecapHandoff) throws -> Bool {
        try queue.store.database.queue.read { db in
            try Bool.fetchOne(db, sql: "SELECT seal_started FROM server_first_recap_handoff WHERE id=?",
                              arguments: [entry.id.uuidString]) == true
        }
    }

    private func holdMissingReceipt(_ entry: ServerFirstRecapHandoff) throws -> State {
        try queue.failServerRecap(entry, reason: .unconfirmed, keepHandoff: true)
        return .failed(.unconfirmed)
    }

    private func remove(_ entry: ServerFirstRecapHandoff) throws {
        try queue.store.database.queue.write { try entry.remove($0) }
    }
}
