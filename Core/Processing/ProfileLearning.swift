import Foundation
import GRDB
import OSLog

/// PRF1 slice 4: learning profile details after a recap commits.
///
/// One durable job per conversation (`profile_learning_job`), enqueued after its recap commits when it has
/// candidates: the named people linked to it and the pets its transcript names. The job runs on its own,
/// after the recap and the Related links, so a failure never delays or changes the recap: it never calls the
/// recap writer, never changes a summary or its revision and never queues a Redo. Its only write is
/// `ProfileStore.applyLearned`, keyed by conversation and transcript revision, so a repeated completion
/// changes nothing.
///
/// The request is the profile-extraction contract (`ProfileExtractionContract`): a structured request with no
/// tools to the chosen AI (Claude or ChatGPT), under the same settings that already gate cloud processing
/// (On-device only off, the conversation not kept private by a recording rule, the spending limit and the
/// unchanged-input guard), with its spend in the Ask ledger as `profile`. With On-device only on, nothing is
/// learned: no on-device model has passed the profile precision gate, and nothing may leave the phone in that
/// mode. Jobs stay queued and run once it is turned off.
///
/// A new transcript revision (Combine, Separate, Forget, a transcript fix) or an owner's voice re-tag
/// invalidates the conversation's learning run and evidence through `ProfileStore.forget`, and queues the
/// job again for the current revision. `catchUp` queues earlier recaps without a job, newest first, a batch per
/// pass. `refreshPending` sends the newest first, so a new recap never waits behind the history. Learning only
/// adds details with their sources; it never touches a recap, and the order does not matter to a profile
/// (every source keeps its own date).
enum ProfileLearning {
    /// A claimed send older than this is treated as lost and may be sent again.
    static let claimTimeout: Int64 = 1_200_000
    /// The wait before a failed job is tried again.
    static let retryDelay: Int64 = 600_000
    static let log = Logger(subsystem: RecapIdentity.logSubsystem, category: "Profiles")

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE profile_learning_job (
              conversation_id INTEGER PRIMARY KEY REFERENCES conversation(id) ON DELETE CASCADE,
              transcript_rev INTEGER NOT NULL,                     -- the revision the job reads; a newer one invalidates it
              generation INTEGER NOT NULL DEFAULT 1,               -- bumped by each invalidation; a reply for an older one is dropped
              state TEXT NOT NULL CHECK(state IN ('queued','done','skipped','failed')),  -- skipped: no candidates or no lines
              attempts INTEGER NOT NULL DEFAULT 0, attempted_at INTEGER,
              claim TEXT, started_at INTEGER,                      -- the send in flight
              created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL);
            CREATE INDEX profile_learning_job_state ON profile_learning_job(state);
            """)
    }

    // MARK: - Queue

    /// After a recap commits. A conversation with no candidates gets a `skipped` row, so it is not looked at
    /// again until an invalidation (a voice re-tag can link a person) queues it. A conversation already queued
    /// or learned at its current revision is left alone, so Redo never buys another read.
    static func enqueue(_ db: Database, database: RecapDatabase, conversationID id: Int64, now: Int64, timeZone: TimeZone = .current) throws {
        guard let conversation = try Row.fetchOne(db, sql: """
            SELECT c.transcript_rev FROM conversation c
            WHERE c.id=? AND c.state!='merged' AND \(ConversationOperations.shownSQL) AND EXISTS(SELECT 1 FROM summary s WHERE s.scope='conversation' AND s.scope_key=CAST(c.id AS TEXT))
            """, arguments: [id]) else { return }
        let rev: Int64 = conversation["transcript_rev"]
        if let queued = try Int64.fetchOne(db, sql: "SELECT transcript_rev FROM profile_learning_job WHERE conversation_id=?", arguments: [id]) {
            if queued != rev { try invalidate(db, conversationID: id, now: now) }
            return
        }
        // VF1: learning waits for the phone to say who spoke, with no cap (the recap's wait, `SpeakerHold`, ends at its
        // limit): it needs the names to know whom a detail is about. No job yet, so `catchUp` queues it once diarization
        // has covered the audio.
        if try SpeakerHold.waiting(db, conversation: id, now: now) { return }
        let hasCandidates = try input(db, database: database, conversationID: id, timeZone: timeZone).map { !$0.candidates.isEmpty } ?? false
        try db.execute(sql: """
            INSERT INTO profile_learning_job(conversation_id,transcript_rev,state,created_at,updated_at) VALUES(?,?,?,?,?)
            """, arguments: [id, rev, hasCandidates ? "queued" : "skipped", now, now])
    }

    /// The transcript changed under this conversation's learning: its sentences and learning runs go (with any
    /// learned detail they alone supported), and the job is queued again for the current revision. A reply for
    /// the old generation still in flight is dropped. A conversation merged into another loses its job; the
    /// conversation it joined is queued by its own revision change.
    static func invalidate(_ db: Database, conversationID id: Int64, now: Int64) throws {
        guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM profile_learning_job WHERE conversation_id=?)", arguments: [id]) == true else { return }
        try ProfileStore.forget(db, conversationID: id)
        try PetSuggestions.forget(db, conversationID: id)
        guard let rev = try Int64.fetchOne(db, sql: "SELECT transcript_rev FROM conversation WHERE id=? AND state!='merged'", arguments: [id]) else {
            try db.execute(sql: "DELETE FROM profile_learning_job WHERE conversation_id=?", arguments: [id])
            return
        }
        try db.execute(sql: """
            UPDATE profile_learning_job SET transcript_rev=?,generation=generation+1,state='queued',attempts=0,attempted_at=NULL,
              claim=NULL,started_at=NULL,reread=0,updated_at=? WHERE conversation_id=?
            """, arguments: [rev, now, id])
    }

    /// PRF3: read a finished conversation again (a pet it named was just added) without taking back what it taught:
    /// its details stay until the new reply replaces them in one write (`learn`), and stay for good while sending is off.
    static func reread(_ db: Database, conversationID id: Int64, now: Int64) throws {
        try db.execute(sql: """
            UPDATE profile_learning_job SET reread=1,generation=generation+1,state='queued',attempts=0,attempted_at=NULL,
              claim=NULL,started_at=NULL,updated_at=? WHERE conversation_id=? AND state='done'
            """, arguments: [now, id])
    }

    /// A voice edit relabeled this conversation. Its job is marked stale (a revision no conversation has), so the
    /// next `reconcile` invalidates it in its own transaction, and a reply in flight is dropped (new generation).
    /// Nothing profile-related is deleted here: a label edit's Undo receipt must hold only the edit's own rows.
    static func markRelabeled(_ db: Database, conversationID id: Int64) throws {
        try db.execute(sql: "UPDATE profile_learning_job SET transcript_rev=-1,generation=generation+1 WHERE conversation_id=?", arguments: [id])
    }

    /// Every job whose conversation moved to a new transcript revision, or was merged away, is invalidated.
    static func reconcile(_ db: Database, now: Int64) throws {
        let moved = try Int64.fetchAll(db, sql: """
            SELECT j.conversation_id FROM profile_learning_job j JOIN conversation c ON c.id=j.conversation_id
            WHERE c.state='merged' OR c.transcript_rev!=j.transcript_rev ORDER BY j.conversation_id
            """)
        for id in moved { try invalidate(db, conversationID: id, now: now) }
        // TRV1: a conversation hidden as not a conversation loses its job and what it alone taught; showing it
        // again lets `catchUp` queue it. A job already invalidated above is left to its own transaction.
        let hidden = try Int64.fetchAll(db, sql: """
            SELECT j.conversation_id FROM profile_learning_job j JOIN conversation c ON c.id=j.conversation_id
            WHERE c.state!='merged' AND NOT \(ConversationOperations.shownSQL) ORDER BY j.conversation_id
            """)
        for id in hidden {
            try ProfileStore.forget(db, conversationID: id)
            try PetSuggestions.forget(db, conversationID: id)
            try db.execute(sql: "DELETE FROM profile_learning_job WHERE conversation_id=?", arguments: [id])
        }
    }

    /// Every recapped conversation without a job is queued here, newest first, `limit` a pass: the earlier recaps
    /// (the one-time backfill) and any recap whose post-commit enqueue never ran (the app was killed in between).
    /// VF1: a conversation still waiting for diarization gets no job yet (`enqueue`), so it does not use up the pass's
    /// `limit`: the scan goes on past it, through at most `scanPages` pages of `limit`.
    static let scanPages = 4
    static func catchUp(_ db: Database, database: RecapDatabase, now: Int64, timeZone: TimeZone = .current, limit: Int = 50) throws {
        var queued = 0, after: (start: Int64, id: Int64)? = nil
        for _ in 0..<scanPages where queued < limit {
            let page = try Row.fetchAll(db, sql: missingSQL + """
                 AND (? IS NULL OR c.start_time<? OR (c.start_time=? AND c.id<?)) ORDER BY c.start_time DESC,c.id DESC LIMIT ?
                """, arguments: [after?.start, after?.start, after?.start, after?.id, limit])
            for row in page where queued < limit {
                let id: Int64 = row["id"]
                try enqueue(db, database: database, conversationID: id, now: now, timeZone: timeZone)
                if try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM profile_learning_job WHERE conversation_id=?)", arguments: [id]) == true {
                    queued += 1
                }
            }
            guard page.count == limit, let last = page.last else { break }
            after = (start: last["start_time"] as Int64, id: last["id"] as Int64)
        }
    }

    private static let eligibleSQL = """
        FROM conversation c WHERE c.state!='merged' AND \(ConversationOperations.shownSQL)
          AND EXISTS(SELECT 1 FROM summary s WHERE s.scope='conversation' AND s.scope_key=CAST(c.id AS TEXT))
        """
    private static let missingSQL = "SELECT c.id,c.start_time " + eligibleSQL + " AND NOT EXISTS(SELECT 1 FROM profile_learning_job j WHERE j.conversation_id=c.id)"

    /// How far learning has read the recaps, for the People list: `read` of `total` recapped conversations. A
    /// conversation is read once its job is done, skipped (no one to learn about) or failed for good, or when a
    /// recording rule keeps it private (it is never sent).
    struct Progress: Equatable, Sendable {
        var read: Int
        var total: Int
        var remaining: Int { total - read }
    }

    static func progress(_ db: Database) throws -> Progress {
        let total = try Int.fetchOne(db, sql: "SELECT count(*) " + eligibleSQL) ?? 0
        let missing = try Int.fetchOne(db, sql: "SELECT count(*) FROM (" + missingSQL + ")") ?? 0
        let queued = try Int64.fetchAll(db, sql: """
            SELECT j.conversation_id FROM profile_learning_job j WHERE j.state='queued' AND j.conversation_id IN (SELECT c.id \(eligibleSQL))
            """)
        var waiting = 0
        for id in queued where try !RuleProcessingIntervals.conversation(db, id: id).isKeptPrivate { waiting += 1 }
        return Progress(read: max(total - missing - waiting, 0), total: total)
    }

    // MARK: - Request

    /// What one request sends: the user message, its candidates, and its lines in `c1`, `c2`, ... order.
    struct Input {
        let text: String
        let candidates: [ProfileExtractionContract.Candidate]
        let lines: [ProcessingStore.TranscriptLine]
    }

    /// nil when the conversation is gone or has no transcript lines. Lines and speaker labels come from the
    /// same reader the recap uses (`ConversationTranscript.read`).
    static func input(_ db: Database, database: RecapDatabase, conversationID id: Int64, timeZone: TimeZone,
                      hosted: HostedConversationEligibility? = nil) throws -> Input? {
        guard let conversation = try Row.fetchOne(db, sql: "SELECT start_time,end_time FROM conversation WHERE id=? AND state!='merged'", arguments: [id]),
              let transcript = try ConversationTranscript.read(db, conversationID: id, store: ProcessingStore(database: database)),
              !transcript.lines.isEmpty else { return nil }
        let lines = transcript.lines
        var candidates = try candidates(db, conversationID: id, lines: lines)
        if let hosted {
            guard (conversation["start_time"] as Int64) > hosted.joinedAt else {
                throw HostedSummaryError(message: HostedConversationEligibility.beforeJoinNotice, unsent: true)
            }
            guard try hosted.includes(db, conversation: id),
                  try lines.allSatisfy({ try hosted.safeSpan(db, start: $0.startTime, end: $0.endTime, segment: $0.segmentID) }) else {
                throw HostedSummaryError(message: HostedConversationEligibility.privateNotice, unsent: true)
            }
            let corpus = " " + lines.map { PeopleTopicsStore.key($0.text) }.joined(separator: " ") + " "
            let speakerNames = Set(lines.filter { $0.nonPersonReason == nil }.compactMap(\.speaker))
            candidates = candidates.compactMap { candidate in
                let name = PeopleTopicsStore.key(candidate.name)
                let named = !name.isEmpty && corpus.contains(" " + name + " ")
                // The owner's current speaker names on the eligible lines may identify a candidate even when
                // the transcript text does not repeat the name. No other historical aliases are added here.
                let speaks = !candidate.isPet && speakerNames.contains(candidate.name)
                guard named || speaks else { return nil }
                return .init(id: candidate.id, name: candidate.name, aliases: [], isPet: candidate.isPet)
            }
        }
        let sent = lines.map { line -> ProfileExtractionContract.Line in
            // As in the recap request: a line the owner marked as not a person says so, with no speaker.
            if let reason = line.nonPersonReason { return .init(speaker: nil, text: "[non-person \(reason.rawValue)] \(line.text)") }
            return .init(speaker: line.speaker, text: line.text)
        }
        let start = Date(timeIntervalSince1970: Double(conversation["start_time"] as Int64) / 1000)
        let end = Date(timeIntervalSince1970: Double(conversation["end_time"] as Int64) / 1000)
        let text = ProfileExtractionContract.input(start: start, end: end, timeZone: timeZone, candidates: candidates, lines: sent)
        return Input(text: text, candidates: candidates, lines: lines)
    }

    /// The named people linked to the conversation (by the recap or by voice) and the pets a line names.
    /// The owner is never a candidate. Ids and names only.
    static func candidates(_ db: Database, conversationID id: Int64, lines: [ProcessingStore.TranscriptLine]) throws -> [ProfileExtractionContract.Candidate] {
        func aliases(_ json: String) -> [String] { (try? JSONDecoder().decode([String].self, from: Data(json.utf8))) ?? [] }
        let people = try Row.fetchAll(db, sql: """
            SELECT p.id,p.name,p.aliases FROM person p JOIN conversation c ON c.id=?
            WHERE p.is_self=0 AND p.kind='person' AND \(PersonConversationLinks.any()) ORDER BY p.id
            """, arguments: [id]).map { row in
            ProfileExtractionContract.Candidate(id: row["id"], name: row["name"], aliases: aliases(row["aliases"]), isPet: false)
        }
        let spoken = lines.filter { $0.nonPersonReason == nil }.map { " " + PeopleTopicsStore.key($0.text) + " " }
        let pets = try Row.fetchAll(db, sql: "SELECT id,name,aliases FROM person WHERE kind='pet' AND is_self=0 ORDER BY id").compactMap { row -> ProfileExtractionContract.Candidate? in
            let names = [row["name"] as String] + aliases(row["aliases"])
            let named = names.contains { name in
                let key = PeopleTopicsStore.key(name)
                return !key.isEmpty && spoken.contains { $0.contains(" " + key + " ") }
            }
            return named ? .init(id: row["id"], name: row["name"], aliases: aliases(row["aliases"]), isPet: true) : nil
        }
        return people.filter { !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } + pets
    }

    static let schema: ProviderJSON = (try? JSONDecoder().decode(ProviderJSON.self, from: Data(ProfileExtractionContract.schema.utf8))) ?? .null

    /// The structured request: the contract's prompt and schema, medium effort unless the owner picked another level,
    /// and no tools.
    static func request(model: String, provider: ProcessingProvider = .anthropic, input: Input, effort: ProcessingEffort = .medium) -> StructuredRequest {
        var request = StructuredRequest(model: model, system: ProfileExtractionContract.prompt, input: input.text,
                                        schemaName: "profile_facts", schema: schema)
        request.schemaText = ProfileExtractionContract.schema
        request.promptVersion = ProfileExtractionContract.promptVersion
        request.schemaVersion = ProfileExtractionContract.schemaVersion
        request.effort = effort
        request.outputCap = ProfileExtractionContract.outputCap
        request.provider = provider
        return request
    }

    // MARK: - Reply

    /// What the local check kept, and how many facts it dropped for each reason.
    struct Validated: Equatable {
        var candidates: [ProfileStore.Candidate] = []
        /// PRF3: animals named in the conversation with no profile, each backed by a line that names it.
        var pets: [PetSuggestions.Mention] = []
        var dropped: [String: Int] = [:]
        var droppedCount: Int { dropped.values.reduce(0, +) }
    }

    /// nil when the reply has no `facts` list at all (a malformed reply, retried). A fact that does not decode
    /// (an unknown field, a missing key) is dropped on its own; the others still count.
    static func facts(_ json: ProviderJSON?) -> (facts: [ProfileExtractionContract.Fact], undecodable: Int)? {
        guard let json else { return nil }
        if let data = try? JSONEncoder().encode(json), let reply = try? JSONDecoder().decode(ProfileExtractionContract.Reply.self, from: data) {
            return (reply.facts, 0)
        }
        guard let items = json["facts"]?.array else { return nil }
        var facts: [ProfileExtractionContract.Fact] = [], undecodable = 0
        for item in items {
            if let data = try? JSONEncoder().encode(item), let fact = try? JSONDecoder().decode(ProfileExtractionContract.Fact.self, from: data) {
                facts.append(fact)
            } else {
                undecodable += 1
            }
        }
        return (facts, undecodable)
    }

    /// Fields that describe only a pet, and only a person.
    private static let petFields: Set<ProfileExtractionContract.Field> = [.petSpecies, .petBreed, .petFood, .petVet, .petMedicine, .petRoutine]
    private static let personFields: Set<ProfileExtractionContract.Field> = [.work, .school]

    /// The local check before anything is stored: the subject is one of the request's candidates, the line is
    /// one it sent, the quote is in that line, and the field fits the subject. Everything else is dropped.
    static func validate(_ facts: [ProfileExtractionContract.Fact], input: Input, conversationID: Int64, transcriptRev: Int64) -> Validated {
        var result = Validated()
        let subjects = Dictionary(input.candidates.map { ("p\($0.id)", $0) }, uniquingKeysWith: { first, _ in first })
        func squeeze(_ text: String) -> String { text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        for fact in facts {
            let ref = fact.subject.trimmingCharacters(in: CharacterSet(charactersIn: "[] ")).lowercased()
            guard let subject = subjects[ref] else { result.dropped["subject", default: 0] += 1; continue }
            let lineRef = fact.line.trimmingCharacters(in: CharacterSet(charactersIn: "[] ")).lowercased()
            guard lineRef.hasPrefix("c"), let number = Int(lineRef.dropFirst()), number >= 1, number <= input.lines.count else {
                result.dropped["line", default: 0] += 1; continue
            }
            let line = input.lines[number - 1]
            let quote = squeeze(fact.quote)
            guard !quote.isEmpty, squeeze(line.text).contains(quote) else { result.dropped["quote", default: 0] += 1; continue }
            let allowed = subject.isPet ? !personFields.contains(fact.field) : !petFields.contains(fact.field)
            guard allowed else { result.dropped["field", default: 0] += 1; continue }
            guard !squeeze(fact.value).isEmpty else { result.dropped["value", default: 0] += 1; continue }
            let source = ProfileStore.Source(conversationID: conversationID, transcriptRev: transcriptRev, segmentID: line.segmentID,
                                             start: line.startTime, end: line.endTime, lineKey: "\(line.segmentUID)@\(line.startTime)",
                                             sentence: quote, speakerLabel: line.speaker)
            result.candidates.append(ProfileStore.Candidate(personID: subject.id, field: fact.field.rawValue, displayValue: fact.value,
                                                            normalizedValue: nil, unit: nil, observedOn: nil, observedPrecision: nil, source: source))
        }
        return result
    }

    /// PRF3: the reply's `pets`, each kept only when its line exists, the quote is in it and the quote says the name.
    /// A pet already among the candidates (it has a profile) is left out.
    static func pets(_ json: ProviderJSON?, input: Input) -> [PetSuggestions.Mention] {
        guard let items = json?["pets"]?.array else { return [] }
        func squeeze(_ text: String) -> String { text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        let known = Set(input.candidates.flatMap { [$0.name] + $0.aliases }.map(PeopleTopicsStore.key))
        var out: [PetSuggestions.Mention] = [], seen = Set<String>()
        for item in items {
            guard let data = try? JSONEncoder().encode(item),
                  let pet = try? JSONDecoder().decode(ProfileExtractionContract.Pet.self, from: data) else { continue }
            let key = PeopleTopicsStore.key(pet.name)
            let lineRef = pet.line.trimmingCharacters(in: CharacterSet(charactersIn: "[] ")).lowercased()
            guard !key.isEmpty, !known.contains(key), seen.insert(key).inserted,
                  lineRef.hasPrefix("c"), let number = Int(lineRef.dropFirst()), number >= 1, number <= input.lines.count else { continue }
            let quote = squeeze(pet.quote)
            guard !quote.isEmpty, squeeze(input.lines[number - 1].text).contains(quote),
                  (" " + PeopleTopicsStore.key(quote) + " ").contains(" " + key + " ") else { continue }
            out.append(PetSuggestions.Mention(name: squeeze(pet.name), species: pet.species))
        }
        return out
    }
}

/// Runs the profile jobs in the background, after recaps and Related links, on the AI chosen in AI › Model.
actor ProfileLearningService {
    enum Failure: Error { case invalidReply }
    /// At most this many requests per pass.
    static let perPass = 20
    /// Set false to stop profile learning without touching anything else.
    static let released = true
    let database: RecapDatabase
    let defaults: AccountSettings
    let client: TopicSummaryClient
    let now: () -> Int64
    let timeZone: TimeZone
    /// Whether learning is released; the runtime passes `released`.
    let isEnabled: () -> Bool
    init(database: RecapDatabase, defaults: AccountSettings, client: TopicSummaryClient = CloudTopicSummaryClient(),
         now: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }, timeZone: TimeZone = .current,
         isEnabled: @escaping () -> Bool = { true }) {
        self.database = database; self.defaults = defaults; self.client = client; self.now = now; self.timeZone = timeZone; self.isEnabled = isEnabled
    }

    // A synchronous GRDB call, as RelatedLinksService does: inside an actor a bare trailing closure
    // would pick GRDB's async overload.
    private func write<T>(_ body: (Database) throws -> T) throws -> T { try database.queue.write(body) }

    /// Checked at each send and again before the write, not only once a pass.
    private var cloudAllowed: Bool {
        isEnabled() && !defaults.bool(forKey: "processing.onDeviceOnly")
    }

    /// The post-commit hook: queues the conversation. Never sends and never throws into the recap's apply.
    func recapCommitted(conversationID id: Int64) {
        do {
            try write { db in try ProfileLearning.enqueue(db, database: database, conversationID: id, now: now(), timeZone: timeZone) }
        } catch {
            ProfileLearning.log.error("Profile job not queued for conversation \(id, privacy: .public): \(String(describing: error), privacy: .public)")
        }
    }

    /// Invalidates jobs whose transcript moved on, queues any missed new recap, then sends what is due.
    func refreshPending() async {
        let stamp = now()
        // VF1: names given to voices since the last pass reach recent recaps, in a write of their own.
        do { try write { db in try VoiceFill.refreshRecent(db, speakers: SpeakerStore(database: database), now: stamp) } }
        catch { ProfileLearning.log.error("Voice names not filled in: \(String(describing: error), privacy: .public)") }
        let ids: [Int64]
        do {
            ids = try write { db -> [Int64] in
                try ProfileLearning.reconcile(db, now: stamp)
                try ProfileLearning.catchUp(db, database: database, now: stamp, timeZone: timeZone)
                // Newest first: a new recap is read before the history behind it.
                return try Int64.fetchAll(db, sql: """
                    SELECT j.conversation_id FROM profile_learning_job j JOIN conversation c ON c.id=j.conversation_id
                    WHERE j.state='queued' ORDER BY c.start_time DESC,j.conversation_id DESC
                    """)
            }
        } catch {
            ProfileLearning.log.error("Profile jobs not reconciled: \(String(describing: error), privacy: .public)")
            return
        }
        guard cloudAllowed else { return }
        var sent = 0
        for id in ids where sent < Self.perPass {
            if Task.isCancelled { return }
            let didSend: Bool
            do { didSend = try await learn(conversationID: id) } catch { didSend = true }
            if didSend { sent += 1 }
        }
    }

    private struct Claimed {
        let input: ProfileLearning.Input
        let rev: Int64
        let generation: Int64
        let attempt: Int64
        let fingerprint: String
    }

    /// One conversation. true: a request was sent, whatever came back.
    @discardableResult func learn(conversationID id: Int64) async throws -> Bool {
        let stamp = now(), claim = UUID().uuidString
        // AI › Other Uses › People, Claude or ChatGPT.
        let model = AIPreferences.model(for: .people, defaults)
        guard cloudAllowed, let provider = AIModels.vendor(of: model) else { return false }
        let item = "profile:\(id)"
        let route = client.claimSummaryRoute(schemaName: "profile_facts")
        let hosted: HostedConversationEligibility?
        if case .hosted(let membership) = route { hosted = .init(joinedAt: membership.joinedAt) } else { hosted = nil }
        let claimed: Claimed? = try write { db in
            guard let job = try Row.fetchOne(db, sql: "SELECT * FROM profile_learning_job WHERE conversation_id=? AND state='queued'", arguments: [id]),
                  let current = try Int64.fetchOne(db, sql: "SELECT transcript_rev FROM conversation WHERE id=? AND state!='merged'", arguments: [id]) else { return nil }
            guard try !RecapRecovery.gatesConversation(db, id: id) else { return nil }   // FGT7: the recovery gate; stays queued
            let rev: Int64 = job["transcript_rev"]
            guard current == rev else { try ProfileLearning.invalidate(db, conversationID: id, now: stamp); return nil }
            if let started: Int64 = job["started_at"], started > stamp - ProfileLearning.claimTimeout { return nil }
            let attempts: Int = job["attempts"]
            guard attempts < ProcessingQueue.maxAttempts else {
                try db.execute(sql: "UPDATE profile_learning_job SET state='failed',updated_at=? WHERE conversation_id=?", arguments: [stamp, id])
                return nil
            }
            if attempts > 0, let last: Int64 = job["attempted_at"], stamp - last < ProfileLearning.retryDelay { return nil }
            guard try !RuleProcessingIntervals.conversation(db, id: id).isKeptPrivate else { return nil }
            guard let input = try ProfileLearning.input(db, database: database, conversationID: id, timeZone: timeZone, hosted: hosted), !input.candidates.isEmpty else {
                try db.execute(sql: "UPDATE profile_learning_job SET state='skipped',updated_at=? WHERE conversation_id=?", arguments: [stamp, id])
                return nil
            }
            if !route.usesHostedAllowance, try SpendLedger.over(db, now: stamp, timeZone: timeZone, threshold: SpendThreshold(defaults: defaults).microUSD,
                                             reserved: SpendHolds.inFlight(db)) { return nil }
            let fingerprint = RefreshInputs.hash(model + "\nprofile-prompt-v\(ProfileExtractionContract.promptVersion)\n" + input.text)
            guard try RefreshInputs.purchase(db, item: item, fingerprint: fingerprint, now: stamp) else { return nil }
            try db.execute(sql: """
                UPDATE profile_learning_job SET claim=?,started_at=?,attempted_at=?,attempts=attempts+1,updated_at=? WHERE conversation_id=?
                """, arguments: [claim, stamp, stamp, stamp, id])
            try db.execute(sql: "INSERT INTO ask_attempt(provider,model,started_at,purpose) VALUES(?,?,?,'profile')", arguments: [provider.rawValue, model, stamp])
            return Claimed(input: input, rev: rev, generation: job["generation"], attempt: db.lastInsertedRowID, fingerprint: fingerprint)
        }
        guard let claimed else { return false }
        var request = ProfileLearning.request(model: model, provider: provider, input: claimed.input,
                                              effort: AIPreferences.effortChoice(.people, defaults) ?? .medium)
        request.hostedSourceCheck = { [database, timeZone] eligibility in
            let current = try database.queue.read { db in
                try ProfileLearning.input(db, database: database, conversationID: id, timeZone: timeZone, hosted: eligibility)
            }
            guard current?.text == claimed.input.text else { throw HostedSummaryError.unverifiableSource }
        }
        request.hostedWorkID = item
        request.hostedSummaryValidation = { ProfileLearning.facts($0) != nil }
        var result: StructuredResult?
        do {
            let reply = try await client.summarize(request, route: route)
            result = reply
            guard reply.outcome == .completed, let decoded = ProfileLearning.facts(reply.json) else { throw Failure.invalidReply }
            var validated = ProfileLearning.validate(decoded.facts, input: claimed.input, conversationID: id, transcriptRev: claimed.rev)
            if decoded.undecodable > 0 { validated.dropped["undecodable", default: 0] += decoded.undecodable }
            validated.pets = ProfileLearning.pets(reply.json, input: claimed.input)
            let allowed = cloudAllowed
            try write { db in
                try Self.finish(db, attempt: claimed.attempt, outcome: "ok", cost: reply.cost, usage: reply.usage, responseID: reply.responseID, at: now())
                // Owned by this send, for this generation; the owner's rules may have changed meanwhile.
                guard let job = try Row.fetchOne(db, sql: "SELECT generation,claim,reread FROM profile_learning_job WHERE conversation_id=?", arguments: [id]),
                      (job["generation"] as Int64) == claimed.generation, (job["claim"] as String?) == claim else {
                    ProfileLearning.log.info("Profile reply for conversation \(id, privacy: .public) dropped: the transcript changed while it was read")
                    return
                }
                try db.execute(sql: "UPDATE profile_learning_job SET claim=NULL,started_at=NULL,updated_at=? WHERE conversation_id=?", arguments: [now(), id])
                guard allowed, try !RuleProcessingIntervals.conversation(db, id: id).isKeptPrivate else { return }
                // A re-read (`reread`) swaps what the conversation taught for the new reply in this one write.
                if (job["reread"] as Int64) == 1 {
                    try ProfileStore.forget(db, conversationID: id)
                    try db.execute(sql: "UPDATE profile_learning_job SET reread=0 WHERE conversation_id=?", arguments: [id])
                }
                let outcome = try ProfileStore(database: database, now: now).applyLearned(db, conversationID: id, transcriptRev: claimed.rev, candidates: validated.candidates)
                // A stale revision is invalidated by the next reconcile, which queues the job again.
                guard !outcome.stale else { return }
                try db.execute(sql: "UPDATE profile_learning_job SET state='done',updated_at=? WHERE conversation_id=?", arguments: [now(), id])
                try PetSuggestions.record(db, conversationID: id, mentions: validated.pets)
                // Invalid facts are dropped silently; only their counts are logged, never their words.
                let dropped = validated.dropped.keys.sorted().map { "\($0)=\(validated.dropped[$0] ?? 0)" }.joined(separator: ",")
                let summary = "added \(outcome.added.count) supported \(outcome.supported.count) blocked \(outcome.blocked) pinned \(outcome.pinned) "
                    + "skipped \(outcome.skipped) already \(outcome.alreadyApplied) dropped \(validated.droppedCount) [\(dropped)]"
                ProfileLearning.log.info("Profile job \(id, privacy: .public): \(summary, privacy: .public)")
            }
            await client.didSaveSummary(reply, route: route)
            return true
        } catch {
            let paid = error as? ProviderFailure
            // Only a failure that clearly happens before the request leaves the phone is rolled back (the recap queue's
            // `.offline`: no connection, no host, DNS). A timeout or a dropped connection may come after Claude read
            // and charged the request, so it stays a counted attempt with unknown cost, as the recap queue's `.lost`;
            // otherwise repeated timeouts could buy the same read again and again.
            let unsent = (paid?.error ?? error as? ProviderError) == .authentication
                || HostedSummaryError.releaseWriterClaim(error)
                || (error is URLError && ProcessingTransport.classify(error, cancelled: false) == .offline)
            do {
                try write { db in
                    if unsent && result == nil {
                        // Nothing reached Claude (no key, or offline before sending): not a purchase, no charge, no attempt.
                        try db.execute(sql: "DELETE FROM ask_attempt WHERE id=?", arguments: [claimed.attempt])
                        try RefreshInputs.unsent(db, item: item, fingerprint: claimed.fingerprint)
                        try db.execute(sql: "UPDATE profile_learning_job SET attempts=MAX(attempts-1,0) WHERE conversation_id=? AND claim=?", arguments: [id, claim])
                    } else {
                        try Self.finish(db, attempt: claimed.attempt, outcome: result?.outcome == .incomplete ? "incomplete" : "error",
                                        cost: result?.cost ?? paid?.cost ?? .unknown, usage: result?.usage ?? paid?.usage ?? ProviderUsage(),
                                        responseID: result?.responseID ?? paid?.responseID, at: now())
                    }
                    // The job stays queued for a later pass (after `retryDelay`), until `maxAttempts`.
                    try db.execute(sql: "UPDATE profile_learning_job SET claim=NULL,started_at=NULL,updated_at=? WHERE conversation_id=? AND claim=?",
                                   arguments: [now(), id, claim])
                }
            } catch {
                ProfileLearning.log.error("Profile job \(id, privacy: .public) not released: \(String(describing: error), privacy: .public)")
            }
            ProfileLearning.log.error("Profile job \(id, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            throw error
        }
    }

    private static func finish(_ db: Database, attempt: Int64, outcome: String, cost: ProviderCost, usage: ProviderUsage, responseID: String?, at stamp: Int64) throws {
        try db.execute(sql: """
            UPDATE ask_attempt SET ended_at=?,outcome=?,input_tokens=?,cached_tokens=?,output_tokens=?,cost_microusd=?,cost_source=?,response_id=? WHERE id=?
            """, arguments: [stamp, outcome, usage.inputTokens, usage.cachedTokens, usage.outputTokens, cost.microUSD, cost.source.rawValue, responseID, attempt])
        try ClaudeLedger.record(db, table: "ask_attempt", id: attempt, usage: usage)
    }
}
