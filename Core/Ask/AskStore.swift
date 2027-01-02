import Foundation
import GRDB

/// Ask's database boundary (ask-and-files.md, Data model and flows 1 to 3). Times are wall-clock
/// milliseconds (R10). Sources are time anchors (R1); anything journaled names a segment by its uid (R11).
///
/// The exchange and made-item writes run on the caller's connection, because flow 1 steps 3 and 6 build
/// the context and write these rows in one transaction. Each of them refuses to run outside a transaction
/// and runs inside a savepoint of its own, so a failure leaves the caller's transaction as it was.
/// Rename and delete are owner actions: each is one `queue.write` with its journal row (flow 3).
/// Creating a thread, an exchange or a made item is not journaled (owner question 1).
final class AskStore {
    enum StoreError: Error, Equatable { case transactionRequired, notFound, invalidInput, missingSegmentUID }

    /// The scope an exchange was asked in. The store writes `scope_kind` and the scope columns from it,
    /// so a scope with a stray column cannot be built.
    enum Scope: Equatable {
        case everything
        case conversation(start: Int64, end: Int64)
        case topic(id: Int64)
        case person(id: Int64)
    }
    enum MadeKind: String, Equatable, CaseIterable { case document, sheet, chart, diagram, file }
    enum AttemptOutcome: String, Equatable { case ok, incomplete, error, unknown, cancelled }

    /// A cited line, as the context map holds it. Its ref is given by the store, in order.
    struct Anchor: Equatable, Codable, Sendable {
        var segmentID: Int64
        var startTime: Int64
        var endTime: Int64
        var quote: String
    }

    struct Thread: Equatable {
        let id: Int64
        let title: String
        let createdAt: Int64
        let updatedAt: Int64
    }
    struct Source: Equatable {
        let ref: String
        let segmentID: Int64
        let segmentUID: String
        let startTime: Int64
        let endTime: Int64
        let quote: String
        var conversationID: Int64? = nil
        var conversationTitle: String? = nil
        var conversationStart: Int64? = nil
        var timeKnown = true
        var estimated = false
        var citationLabel: String? {
            guard conversationID != nil, let conversationStart else { return nil }
            let title = conversationTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let cuts = [title.range(of: ":")?.lowerBound, title.range(of: " and ", options: .caseInsensitive)?.lowerBound].compactMap { $0 }
            let short = String(title[..<(cuts.min() ?? title.endIndex)]).trimmingCharacters(in: .whitespacesAndNewlines)
            let seconds = max(0, (startTime - conversationStart) / 1000)
            let heading = Self.shortHeading(short.isEmpty ? "Conversation" : short)
            if estimated { return heading }
            let time = timeKnown ? TranscriptTimestamp.clock(Date(timeIntervalSince1970: Double(startTime) / 1000))
                : "\(seconds / 60):\(String(format: "%02d", seconds % 60))"
            return "\(heading) · \(time)"
        }
        /// Shortens a citation title at whole-word boundaries so chips never cut mid-word.
        static func shortHeading(_ text: String, limit: Int = 16) -> String {
            guard text.count > limit else { return text }
            var kept = ""
            for word in text.split(whereSeparator: \.isWhitespace) {
                let next = kept.isEmpty ? String(word) : "\(kept) \(word)"
                if next.count > limit - 1 { break }
                kept = next
            }
            if kept.isEmpty { return String(text.prefix(max(1, limit - 1))) + "…" }
            let cleaned = kept.trimmingCharacters(in: CharacterSet(charactersIn: ",;:-–—").union(.whitespaces))
            return (cleaned.isEmpty ? kept : cleaned) + "…"
        }
    }
    struct Exchange: Equatable {
        let id: Int64
        let uid: String
        let threadID: Int64
        let scopeKind: String
        let scopeStart: Int64?
        let scopeEnd: Int64?
        let scopeTopicID: Int64?
        let scopePersonID: Int64?
        let scopeLabel: String
        let question: String
        let answer: String
        let state: String
        let engine: String
        /// Written through Recap Cloud (engine is still 'cloud'; old libraries default to 0).
        var hosted: Bool = false
        var ownModelSelection: String? = nil
        let sentLines: Int
        let askedAt: Int64
        let answeredAt: Int64?
        let sources: [Source]
        var attachments: [AskAttachment] = []
        var answeringModel: String? = nil
        var answeringProvider: ProcessingProvider? = nil
        var errorDetail: String? = nil
        /// The same exchange with a newer streamed answer and its sources (ASK-2).
        func streamed(answer: String, sources: [Source]) -> Exchange {
            Exchange(id: id, uid: uid, threadID: threadID, scopeKind: scopeKind, scopeStart: scopeStart, scopeEnd: scopeEnd,
                     scopeTopicID: scopeTopicID, scopePersonID: scopePersonID, scopeLabel: scopeLabel, question: question,
                     answer: answer, state: state, engine: engine, hosted: hosted, ownModelSelection: ownModelSelection, sentLines: sentLines, askedAt: askedAt, answeredAt: answeredAt,
                     sources: sources, attachments: attachments, answeringModel: answeringModel,
                     answeringProvider: answeringProvider, errorDetail: errorDetail)
        }
        var providerError: (type: String, message: String)? {
            guard let errorDetail, let bytes = errorDetail.data(using: .utf8),
                  let value = try? JSONSerialization.jsonObject(with: bytes) as? [String: String] else { return nil }
            return (value["type"] ?? "", value["message"] ?? "")
        }
        var isForgetNotice: Bool {
            !hosted && (answer == AskStore.removedAnswer || answer == AskStore.interruptedByForget)
        }
        var ownModelFailureReason: String? {
            guard let errorDetail, let bytes = errorDetail.data(using: .utf8),
                  let value = try? JSONDecoder().decode([String: String].self, from: bytes),
                  value["type"] == "own_model" else { return nil }
            return value["reason"] ?? "other"
        }
        /// One plain line for a failed answer. The provider's own wording stays in the log only.
        var plainError: String? {
            guard let error = providerError else { return nil }
            switch error.type {
            case "refusal": return nil
            case "overloaded_error", "api_error", "timeout_error": return "Claude is busy right now. Try again in a minute."
            case "rate_limit_error": return "Too many requests at once. Try again in a minute."
            case "authentication_error", "permission_error":
                if let provider = answeringProvider {
                    let name = provider == .google ? "Gemini" : provider.title
                    return "Check the \(name) key in Settings › AI."
                }
                return "Check your AI key in Settings › AI."
            case "billing_error": return "The Claude account is out of credit."
            case "request_too_large": return "This question needs more than Claude can read at once. Ask about a shorter span."
            case "invalid_request_error":
                let message = error.message.lowercased()
                if message.contains("credit balance") { return "The Claude account is out of credit." }
                if message.contains("too long") || message.contains("context") { return "This question needs more than Claude can read at once. Ask about a shorter span." }
                return "Recap sent a request Claude couldn't accept. This is a Recap problem, not your question."
            case "own_model": return error.message.isEmpty ? nil : error.message
            case "hosted": return error.message.isEmpty ? nil : error.message
            case "": return error.message.isEmpty ? nil : "Something went wrong reaching Claude. Try again."
            default: return "Something went wrong reaching Claude. Try again."
            }
        }
        var modelLabel: String {
            if hosted { return "Recap Cloud" }
            if engine == "device" { return "On this iPhone" }
            if ownModelSelection != nil { return "Your Own Model" }
            guard let model = answeringModel else { return "Cloud model" }
            if let index = ClaudeAPI.models.firstIndex(of: model.components(separatedBy: "/").last ?? model) {
                return "Claude " + ClaudeAPI.titles[index]
            }
            // SO-B's OpenRouter backup sends the same Claude model ("anthropic/claude-opus-5.5").
            if let index = ClaudeAPI.openRouterModels.firstIndex(of: model) { return "Claude " + ClaudeAPI.titles[index] }
            if ["grok-4.7", "x-ai/grok-4.7"].contains(model) { return "Grok 4.7" }
            return model
        }
        /// Nil when a topic or person scope's entity has since been deleted (its column is SET NULL).
        var scope: Scope? {
            switch scopeKind {
            case "everything": return .everything
            case "conversation": return scopeStart.flatMap { start in scopeEnd.map { .conversation(start: start, end: $0) } }
            case "topic": return scopeTopicID.map { .topic(id: $0) }
            case "person": return scopePersonID.map { .person(id: $0) }
            default: return nil
            }
        }
    }
    struct MadeItem: Equatable {
        let id: Int64
        let uid: String
        let kind: MadeKind
        let title: String
        let spec: String
        let specVersion: Int
        let format: String
        let filename: String
        let content: Data?
        let exchangeID: Int64?
        let originTopicID: Int64?
        let originPersonID: Int64?
        let createdAt: Int64
        let renamedAt: Int64?
        let sources: [Source]
    }
    struct Purge: Equatable {
        let path: String
        let requestedAt: Int64
    }

    /// The answer schema's title limit (F6's field enforces it too).
    static let titleLimit = 80

    let database: RecapDatabase
    private let now: () -> Int64
    private let makeUID: () -> String

    init(database: RecapDatabase,
         now: @escaping () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1000).rounded()) },
         makeUID: @escaping () -> String = { UUID().uuidString.lowercased() }) {
        self.database = database
        self.now = now
        self.makeUID = makeUID
    }

    /// Trimmed, then cut to 80 `Character`s in Swift (never SQLite `substr`). A new thread's title is its
    /// question cut this way, and so is a made item's title; F4's retitle should use it too.
    static func cutTitle(_ text: String) -> String {
        String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(titleLimit))
    }

    /// The two directories a deleted made item leaves behind, relative to the storage root (flow 3).
    static func purgePaths(uid: String) throws -> [String] {
        guard isSafeUID(uid) else { throw StoreError.invalidInput }
        return ["made/\(uid)/", "tmp/made-share/\(uid)/"]
    }

    // MARK: - Writes on the caller's transaction (flows 1 and 2)

    /// Flow 1 step 3: the thread on its first question, the exchange (`asking`) and its inputs.
    func beginExchange(_ db: Database, threadID: Int64?, question: String, scope: Scope, scopeLabel: String,
                       engine: String = "", attachments: [AskAttachment] = [], hosted: Bool = false,
                       ownModelSelection: UUID? = nil) throws -> (threadID: Int64, exchangeID: Int64, exchangeUID: String) {
        try atomically(db) {
            let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !question.isEmpty, ["", "cloud", "device"].contains(engine),
                  !hosted || engine == "cloud",
                  ownModelSelection == nil || (engine == "cloud" && !hosted) else { throw StoreError.invalidInput }
            let columns = try Self.columns(of: scope)
            let at = now()
            let uid = makeUID()
            guard !uid.isEmpty else { throw StoreError.invalidInput }
            let thread: Int64
            if let threadID {
                guard try Bool.fetchOne(db, sql: "SELECT 1 FROM ask_thread WHERE id=?", arguments: [threadID]) == true else { throw StoreError.notFound }
                thread = threadID
            } else {
                try db.execute(sql: "INSERT INTO ask_thread(title,created_at,updated_at) VALUES(?,?,?)",
                               arguments: [Self.cutTitle(question), at, at])
                thread = db.lastInsertedRowID
            }
            try db.execute(sql: """
                INSERT INTO ask_exchange(uid,thread_id,scope_kind,scope_start,scope_end,scope_topic_id,scope_person_id,scope_label,
                  question,engine,hosted,own_model_selection,asked_at) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)
                """, arguments: [uid, thread, columns.kind, columns.start, columns.end, columns.topic, columns.person, scopeLabel,
                                 question, engine, hosted ? 1 : 0, ownModelSelection?.uuidString, at])
            let exchange = db.lastInsertedRowID
            if hosted { try db.execute(sql: "UPDATE ask_exchange SET hosted=1 WHERE id=?", arguments: [exchange]) }
            for (position, attachment) in attachments.enumerated() {
                try db.execute(sql: "INSERT INTO ask_attachment(exchange_id,position,uid,name,mime_type,bytes) VALUES(?,?,?,?,?,?)",
                               arguments: [exchange, position, attachment.id, attachment.name, attachment.mimeType, attachment.bytes])
            }
            return (thread, exchange, uid)
        }
    }

    /// An attempt row with no outcome, inserted before the request is sent (Spend).
    func beginAttempt(_ db: Database, exchangeID: Int64, exchangeUID: String, provider: String, model: String) throws -> Int64 {
        try atomically(db) {
            guard try exchangeExists(db, exchangeID, uid: exchangeUID) else { throw StoreError.notFound }
            try db.execute(sql: "INSERT INTO ask_attempt(exchange_id,provider,model,started_at) VALUES(?,?,?,?)",
                           arguments: [exchangeID, provider, model, now()])
            return db.lastInsertedRowID
        }
    }

    /// Closes an attempt once, as `ProcessingQueue` closes `job_attempt`; a second close changes nothing.
    @discardableResult
    func closeAttempt(_ db: Database, attemptID: Int64, outcome: AttemptOutcome, usage: ProviderUsage,
                      cost: ProviderCost, responseID: String?, errorDetail: String? = nil) throws -> Bool {
        try atomically(db) {
            try db.execute(sql: """
                UPDATE ask_attempt SET ended_at=?, outcome=?, input_tokens=?, cached_tokens=?, output_tokens=?, reasoning_tokens=?,
                  cost_microusd=?, cost_source=?, response_id=?, error_detail=? WHERE id=? AND ended_at IS NULL
                """, arguments: [now(), outcome.rawValue, usage.inputTokens, usage.cachedTokens, usage.outputTokens, usage.reasoningTokens,
                                 cost.microUSD, cost.source.rawValue, responseID, errorDetail, attemptID])
            let changed = db.changesCount > 0
            if changed { try ClaudeLedger.record(db, table: "ask_attempt", id: attemptID, usage: usage) }
            return changed
        }
    }

    /// Flow 1 step 6. Re-reads the exchange by id and uid first (R130 a): when a forget deleted it, or it is
    /// no longer `asking`, nothing is written and the result is false. The caller has already rewritten `[sN]` to `[aN]`
    /// in the order of `sources`; the Nth anchor gets ref `aN`.
    @discardableResult
    func finishExchange(_ db: Database, exchangeID: Int64, exchangeUID: String, answer: String, sources: [Anchor], engine: String) throws -> Bool {
        try atomically(db) {
            guard engine == "cloud" || engine == "device" else { throw StoreError.invalidInput }
            try sources.forEach(Self.validateAnchor)
            guard let row = try Row.fetchOne(db, sql: "SELECT thread_id,state FROM ask_exchange WHERE id=? AND uid=?", arguments: [exchangeID, exchangeUID]),
                  row["state"] as String == "asking" else { return false }
            try insertSources(db, table: "ask_exchange_source", owner: "exchange_id", id: exchangeID, sources: sources)
            let at = now()
            try db.execute(sql: "UPDATE ask_exchange SET answer=?,engine=?,state='answered',answered_at=? WHERE id=? AND uid=? AND state='asking'",
                           arguments: [answer, engine, at, exchangeID, exchangeUID])
            try db.execute(sql: "UPDATE ask_thread SET updated_at=? WHERE id=?", arguments: [at, row["thread_id"] as Int64])
            return true
        }
    }

    /// `asking` to `failed`; any other state, or a missing exchange, writes nothing and returns false.
    @discardableResult
    func failExchange(_ db: Database, exchangeID: Int64, exchangeUID: String) throws -> Bool {
        try atomically(db) {
            try db.execute(sql: "UPDATE ask_exchange SET state='failed' WHERE id=? AND uid=? AND state='asking'", arguments: [exchangeID, exchangeUID])
            return db.changesCount > 0
        }
    }

    /// Flow 2 steps 1 and 2: the made item, its sources (`a1..aN`, numbered afresh) and a copy of its
    /// exchange's inputs. Checking the spec's contents is the validator's job (F2); here it must be a JSON object.
    func addMadeItem(_ db: Database, exchangeID: Int64, exchangeUID: String, kind: MadeKind, title: String, spec: String, specVersion: Int,
                     sources: [Anchor], format: String = "", filename: String = "", content: Data? = nil) throws -> String {
        try atomically(db) {
            guard [1, 2].contains(specVersion), kind != .file || (content != nil && !filename.isEmpty && filename == URL(fileURLWithPath: filename).lastPathComponent && filename != "." && filename != "..") else { throw StoreError.invalidInput }
            try sources.forEach(Self.validateAnchor)
            guard let exchange = try Row.fetchOne(db, sql: "SELECT scope_kind,scope_topic_id,scope_person_id FROM ask_exchange WHERE id=? AND uid=? AND forget_pending IS NULL", arguments: [exchangeID, exchangeUID]) else { throw StoreError.notFound }
            let uid = makeUID()
            guard Self.isSafeUID(uid) else { throw StoreError.invalidInput }
            let cut = Self.cutTitle(title)
            let scopeKind: String = exchange["scope_kind"]
            let topic: Int64? = scopeKind == "topic" ? exchange["scope_topic_id"] : nil
            let person: Int64? = scopeKind == "person" ? exchange["scope_person_id"] : nil
            try db.execute(sql: """
                INSERT INTO made_item(uid,kind,title,spec,spec_version,exchange_id,origin_topic_id,origin_person_id,created_at,format,filename,content)
                VALUES(?,?,?,?,?,?,?,?,?,?,?,?)
                """, arguments: [uid, kind.rawValue, cut.isEmpty ? "Untitled \(kind.rawValue)" : cut, spec, specVersion, exchangeID, topic, person, now(), format, filename, content])
            let made = db.lastInsertedRowID
            try insertSources(db, table: "made_item_source", owner: "made_item_id", id: made, sources: sources)
            return uid
        }
    }

    /// Store the proposal's inputs, not whatever the exchange has learned since.
    /// The marker distinguishes a known empty set from a pre-snapshot file.
    static func recordFileInputs(_ db: Database, uid: String, inputs: [AskContextInput]) throws {
        guard let id = try Int64.fetchOne(db, sql: """
            SELECT m.id FROM made_item m JOIN ask_exchange e ON e.id=m.exchange_id WHERE m.uid=? AND e.hosted=0
            """, arguments: [uid]) else { return }
        try db.execute(sql: "UPDATE made_item SET inputs_recorded=1 WHERE id=?", arguments: [id])
        var seen = Set<AskContextInput>()
        for input in inputs where seen.insert(input).inserted {
            try db.execute(sql: """
                INSERT INTO made_item_input(made_item_id,start_time,end_time,segment_id,person_id,topic_id)
                SELECT :file,:start,:end,:segment,:person,:topic
                WHERE (:segment IS NULL OR EXISTS(SELECT 1 FROM segment WHERE id=:segment))
                  AND (:person IS NULL OR EXISTS(SELECT 1 FROM person WHERE id=:person))
                  AND (:topic IS NULL OR EXISTS(SELECT 1 FROM thread WHERE id=:topic))
                """, arguments: ["file": id, "start": input.startTime, "end": input.endTime, "segment": input.segmentID,
                                 "person": input.personID, "topic": input.topicID])
        }
    }

    @discardableResult
    func cancelExchange(_ db: Database, exchangeID: Int64, exchangeUID: String) throws -> Bool {
        try setState(db, id: exchangeID, uid: exchangeUID, state: "cancelled")
    }
    @discardableResult
    func markIncomplete(_ db: Database, exchangeID: Int64, exchangeUID: String) throws -> Bool {
        try setState(db, id: exchangeID, uid: exchangeUID, state: "incomplete")
    }
    private func setState(_ db: Database, id: Int64, uid: String, state: String) throws -> Bool {
        try atomically(db) {
            try db.execute(sql: "UPDATE ask_exchange SET state=? WHERE id=? AND uid=? AND state='asking'", arguments: [state, id, uid])
            return db.changesCount > 0
        }
    }

    // MARK: - Owner actions (flow 3), each one transaction with its journal row

    /// Sets the title and `renamed_at` and journals a `made-rename`. A rename to the current title is a
    /// no-op that returns false and writes nothing. The payload carries the item's citation anchors and its
    /// input dependencies (R51 c, d), so Forget can find this row by either, even after the item is deleted.
    @discardableResult
    func rename(uid: String, title: String) throws -> Bool {
        return try database.queue.write { try rename($0, uid: uid, title: title) }
    }

    @discardableResult
    func rename(_ db: Database, uid: String, title: String) throws -> Bool {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title.count <= Self.titleLimit else { throw StoreError.invalidInput }
        guard let row = try Row.fetchOne(db, sql: "SELECT id,title FROM made_item WHERE uid=? AND retained_until IS NULL", arguments: [uid]) else { throw StoreError.notFound }
        guard (row["title"] as String).trimmingCharacters(in: .whitespacesAndNewlines) != title else { return false }
        let id: Int64 = row["id"], at = now()
        try db.execute(sql: "UPDATE made_item SET title=?,renamed_at=? WHERE id=?", arguments: [title, at, id])
        let sources = try readSources(db, table: "made_item_source", owner: "made_item_id", id: id)
        try journal(db, kind: "made-rename", at: at, payload: ["made_uid": uid, "title": title, "sources": Self.anchors(sources)])
        return true
    }

    /// Marks the two directories for purge, deletes the made item (its sources and inputs cascade; its
    /// exchange keeps its answer) and journals a `made-delete` with no text. The payload keeps the item's inputs,
    /// read before the cascade removes them, so a later Forget still ties its earlier renames to what it carried.
    /// Files are F3's and F4's.
    func delete(uid: String) throws {
        try database.queue.write { try delete($0, uid: uid) }
    }

    func delete(_ db: Database, uid: String) throws {
        RecapDatabase.checkpointAfterCommit(db)
        guard let id = try Int64.fetchOne(db, sql: "SELECT id FROM made_item WHERE uid=?", arguments: [uid]) else { throw StoreError.notFound }
        let at = now()
        for path in try Self.purgePaths(uid: uid) {
            try db.execute(sql: "INSERT OR IGNORE INTO made_purge(path,requested_at) VALUES(?,?)", arguments: [path, at])
        }
        let sources = try readSources(db, table: "made_item_source", owner: "made_item_id", id: id)
        try db.execute(sql: "DELETE FROM made_item WHERE id=?", arguments: [id])
        try journal(db, kind: "made-delete", at: at, payload: ["made_uid": uid, "sources": Self.anchors(sources)])
    }

    /// Removes one purge row once its directory is gone (F3, F4). Deletes no file.
    @discardableResult
    func clearPurge(path: String) throws -> Bool {
        try database.queue.write { db in
            try db.execute(sql: "DELETE FROM made_purge WHERE path=?", arguments: [path])
            return db.changesCount > 0
        }
    }

    static let removedAnswer = "This answer was removed because it used a conversation you deleted."
    static let interruptedByForget = "This answer was stopped because a conversation was deleted."

    /// Any citation or recorded input tied to a segment lane. When one exists, the wall-clock
    /// scope bounds cannot prove that the exchange used an overlapping pendant conversation.
    static let hasSegmentLaneEvidence = """
        (EXISTS(SELECT 1 FROM main.ask_exchange_source s WHERE s.exchange_id=e.id)
          OR EXISTS(SELECT 1 FROM main.ask_exchange_input i WHERE i.exchange_id=e.id AND i.segment_id IS NOT NULL))
        """

    /// An older scope records no lane. If the same time could have named an
    /// imported conversation, it cannot prove use of a pendant recording.
    static let scopeOverlapsImport = """
        EXISTS(SELECT 1 FROM main.conversation c WHERE c.import_id IS NOT NULL AND c.state!='merged'
          AND c.start_time<MAX(e.scope_end,e.scope_start+1) AND e.scope_start<MAX(c.end_time,c.start_time+1))
        """

    private static let scopeFallback = """
        (e.scope_start < f.end_time AND f.start_time < MAX(e.scope_end,e.scope_start+1)
          AND NOT \(hasSegmentLaneEvidence) AND NOT \(scopeOverlapsImport))
        """

    static let fileHasOwnEvidence = """
        (m.inputs_recorded=1
          OR EXISTS(SELECT 1 FROM main.made_item_source s WHERE s.made_item_id=m.id)
          OR EXISTS(SELECT 1 FROM main.made_item_input i WHERE i.made_item_id=m.id))
        """

    /// `f` holds the forgotten capture range. Explicitly recorded inputs are
    /// independent of the older conversation-scope fallback.
    private static let usedForgottenRange = """
        (EXISTS(SELECT 1 FROM main.ask_exchange_source s WHERE s.exchange_id=e.id AND s.segment_id=f.segment_id
                 AND s.start_time<f.end_time AND f.start_time<MAX(s.end_time,s.start_time+1))
          OR EXISTS(SELECT 1 FROM main.ask_exchange_input i WHERE i.exchange_id=e.id
                 AND (i.segment_id IS NULL OR i.segment_id=f.segment_id)
                 AND i.start_time<f.end_time AND f.start_time<MAX(i.end_time,i.start_time+1)))
        """

    private static let madeUsesForgottenRange = """
        (EXISTS(SELECT 1 FROM main.made_item_source s WHERE s.made_item_id=m.id AND s.segment_id=f.segment_id
                 AND s.start_time<f.end_time AND f.start_time<MAX(s.end_time,s.start_time+1))
          OR EXISTS(SELECT 1 FROM main.made_item_input i WHERE i.made_item_id=m.id
                 AND (i.segment_id IS NULL OR i.segment_id=f.segment_id)
                 AND i.start_time<f.end_time AND f.start_time<MAX(i.end_time,i.start_time+1)))
        """

    /// Marks hold only forgotten-range ids. Undoing one of two pending deletes
    /// of the same answer must not reveal it while the other is still pending.
    static let madeAvailableDuringForget = "m.forget_pending IS NULL"

    static func awaitingForget(_ db: Database, exchangeID: Int64) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT forget_pending IS NOT NULL FROM ask_exchange WHERE id=?", arguments: [exchangeID]) == true
    }

    static func markForForget(_ db: Database, scope: ForgetScope) throws {
        guard let mark = scope.ranges.first?.id else { return }
        var exchanges = Set<Int64>()
        var fallbackExchanges = Set<Int64>()
        var files = Set<Int64>()
        for range in scope.ranges {
            let arguments: StatementArguments = [range.segmentID, range.start, range.end]
            try exchanges.formUnion(Int64.fetchAll(db, sql: """
                WITH f(segment_id,start_time,end_time) AS (VALUES(?,?,?))
                SELECT e.id FROM ask_exchange e,f WHERE e.hosted=0 AND \(usedForgottenRange)
                """, arguments: arguments))
            try fallbackExchanges.formUnion(Int64.fetchAll(db, sql: """
                WITH f(segment_id,start_time,end_time) AS (VALUES(?,?,?))
                SELECT e.id FROM ask_exchange e,f WHERE e.hosted=0 AND \(scopeFallback)
                """, arguments: arguments))
            try files.formUnion(Int64.fetchAll(db, sql: """
                WITH f(segment_id,start_time,end_time) AS (VALUES(?,?,?))
                SELECT m.id FROM made_item m,f WHERE \(madeUsesForgottenRange)
                """, arguments: arguments))
        }
        if !scope.people.isEmpty || !scope.threads.isEmpty {
            let entities: StatementArguments = [ForgetSteps.jsonArray(Set(scope.people)), ForgetSteps.jsonArray(Set(scope.threads))]
            try exchanges.formUnion(Int64.fetchAll(db, sql: """
                WITH p AS (SELECT value AS id FROM json_each(?)), t AS (SELECT value AS id FROM json_each(?))
                SELECT e.id FROM ask_exchange e WHERE e.hosted=0
                  AND (e.scope_person_id IN p OR e.scope_topic_id IN t
                    OR EXISTS(SELECT 1 FROM ask_exchange_input i WHERE i.exchange_id=e.id
                              AND (i.person_id IN p OR i.topic_id IN t)))
                """, arguments: entities))
            try files.formUnion(Int64.fetchAll(db, sql: """
                WITH p AS (SELECT value AS id FROM json_each(?)), t AS (SELECT value AS id FROM json_each(?))
                SELECT m.id FROM made_item m
                WHERE (NOT \(fileHasOwnEvidence) AND (m.origin_person_id IN p OR m.origin_topic_id IN t))
                   OR EXISTS(SELECT 1 FROM made_item_input i WHERE i.made_item_id=m.id
                             AND (i.person_id IN p OR i.topic_id IN t))
                """, arguments: entities))
        }

        let affectedExchanges = ForgetSteps.jsonArray(exchanges.union(fallbackExchanges))
        try db.execute(sql: """
            UPDATE ask_exchange SET forget_pending=json_insert(COALESCE(forget_pending,'[]'),'$[#]',?)
            WHERE id IN (SELECT value FROM json_each(?))
            """, arguments: [mark, affectedExchanges])
        try db.execute(sql: """
            UPDATE made_item AS m SET forget_pending=json_insert(COALESCE(forget_pending,'[]'),'$[#]',?)
            WHERE (id IN (SELECT value FROM json_each(?))
                OR (exchange_id IN (SELECT value FROM json_each(?)) AND NOT \(fileHasOwnEvidence)))
              AND NOT EXISTS(SELECT 1 FROM ask_exchange e WHERE e.id=m.exchange_id AND e.hosted=1)
            """, arguments: [mark, ForgetSteps.jsonArray(files), affectedExchanges])
    }

    /// The connector's Undo restores the original forgotten-range rows in its transaction.
    static func clearUndoneForgetMarks(_ db: Database) throws {
        for table in ["ask_exchange", "made_item"] {
            try db.execute(sql: """
                UPDATE \(table) SET forget_pending=(
                    SELECT NULLIF(json_group_array(j.value),'[]') FROM json_each(\(table).forget_pending) j
                    JOIN forgotten_range f ON f.id=j.value)
                WHERE forget_pending IS NOT NULL
                """)
        }
    }

    /// In-flight requests can have inputs in memory that aren't recorded yet. Stop
    /// them in the same transaction and leave their questions for a fresh retry.
    static func stopWritingForForget(_ db: Database) throws {
        let writing = try Int64.fetchAll(db, sql: "SELECT id FROM ask_exchange WHERE hosted=0 AND state='asking'")
        for id in writing {
            try db.execute(sql: """
                UPDATE ask_exchange SET answer=?,state='answered',sent_lines=0,scope_label='' WHERE id=?
                """, arguments: [interruptedByForget, id])
            try clearDerivedExchangeRows(db, id: id)
        }
    }

    /// Use marks, not the now-deleted source or entity links, for the final scrub.
    @discardableResult
    static func finishForget(_ db: Database, rangeIDs: [Int64], at: Int64) throws -> [String] {
        guard !rangeIDs.isEmpty else { return [] }
        let marks = ForgetSteps.jsonArray(Set(rangeIDs))
        let match = "EXISTS(SELECT 1 FROM json_each(forget_pending) WHERE value IN (SELECT value FROM json_each(?)))"
        let made = try String.fetchAll(db, sql: "SELECT uid FROM made_item WHERE \(match) ORDER BY uid", arguments: [marks])
        for uid in made {
            for path in try purgePaths(uid: uid) {
                try db.execute(sql: "INSERT OR IGNORE INTO made_purge(path,requested_at) VALUES(?,?)", arguments: [path, at])
            }
            try db.execute(sql: "DELETE FROM made_item WHERE uid=?", arguments: [uid])
        }
        let exchanges = try Int64.fetchAll(db, sql: "SELECT id FROM ask_exchange WHERE \(match) ORDER BY id", arguments: [marks])
        for id in exchanges {
            try db.execute(sql: """
                UPDATE ask_exchange SET answer=?,state='answered',sent_lines=0,scope_label='',forget_pending=NULL WHERE id=?
                """, arguments: [removedAnswer, id])
            try clearDerivedExchangeRows(db, id: id)
        }
        return made
    }

    private static func clearDerivedExchangeRows(_ db: Database, id: Int64) throws {
        for table in ["ask_exchange_source", "ask_exchange_input", "ask_action"] {
            try db.execute(sql: "DELETE FROM \(table) WHERE exchange_id=?", arguments: [id])
        }
    }

    // MARK: - Reads (fixed tie-breaks: tests run on a constant clock)

    func threads(limit: Int) throws -> [Thread] {
        try database.queue.read { db in try threads(db, limit: limit) }
    }
    func threads(_ db: Database, limit: Int) throws -> [Thread] {
        try Row.fetchAll(db, sql: "SELECT * FROM ask_thread ORDER BY updated_at DESC,id DESC LIMIT ?", arguments: [max(0, limit)]).map {
            Thread(id: $0["id"], title: $0["title"], createdAt: $0["created_at"], updatedAt: $0["updated_at"])
        }
    }

    func exchanges(threadID: Int64) throws -> [Exchange] {
        try database.queue.read { db in try exchanges(db, threadID: threadID) }
    }
    /// ASK-2: one exchange's answer and sources, for a streaming progress tick. Reads no other row and no attachments.
    func streamedAnswer(uid: String) throws -> (answer: String, sources: [Source])? {
        try database.queue.read { db -> (answer: String, sources: [Source])? in
            guard let row = try Row.fetchOne(db, sql: "SELECT id,answer,hosted FROM ask_exchange WHERE uid=?", arguments: [uid]) else { return nil }
            let id: Int64 = row["id"], answer: String = row["answer"]
            if (row["hosted"] as Int64) == 0, try Self.awaitingForget(db, exchangeID: id) { return (Self.removedAnswer, []) }
            let sources = try readSources(db, table: "ask_exchange_source", owner: "exchange_id", id: id)
            return (answer, sources)
        }
    }
    func exchanges(_ db: Database, threadID: Int64) throws -> [Exchange] {
        try Row.fetchAll(db, sql: "SELECT * FROM ask_exchange WHERE thread_id=? ORDER BY asked_at,id", arguments: [threadID]).map { row in
            let id: Int64 = row["id"]
            let attempt = try Row.fetchOne(db, sql: "SELECT provider, model, error_detail FROM ask_attempt WHERE exchange_id=? ORDER BY id DESC LIMIT 1",
                                           arguments: [id])
            let provider: String? = attempt?["provider"]
            let hosted = row.hasColumn("hosted") && (row["hosted"] as Int64) == 1
            let withheld = try !hosted && Self.awaitingForget(db, exchangeID: id)
            return Exchange(id: id, uid: row["uid"], threadID: row["thread_id"], scopeKind: row["scope_kind"], scopeStart: row["scope_start"], scopeEnd: row["scope_end"],
                            scopeTopicID: row["scope_topic_id"], scopePersonID: row["scope_person_id"], scopeLabel: withheld ? "" : row["scope_label"],
                            question: row["question"], answer: withheld ? Self.removedAnswer : row["answer"],
                            state: withheld ? "answered" : row["state"], engine: row["engine"],
                            hosted: hosted,
                            ownModelSelection: row.hasColumn("own_model_selection") ? row["own_model_selection"] : nil,
                            sentLines: row["sent_lines"], askedAt: row["asked_at"], answeredAt: row["answered_at"],
                            sources: withheld ? [] : try readSources(db, table: "ask_exchange_source", owner: "exchange_id", id: id),
                            attachments: try attachments(db, exchangeID: id),
                            answeringModel: attempt?["model"], answeringProvider: provider.flatMap(ProcessingProvider.init(rawValue:)),
                            errorDetail: attempt?["error_detail"])
        }
    }

    func attachments(_ db: Database, exchangeID: Int64) throws -> [AskAttachment] {
        try Row.fetchAll(db, sql: "SELECT * FROM ask_attachment WHERE exchange_id=? ORDER BY position", arguments: [exchangeID]).map {
            AskAttachment(id: $0["uid"], name: $0["name"], mimeType: $0["mime_type"], bytes: $0["bytes"])
        }
    }

    func madeItem(uid: String) throws -> MadeItem? {
        try database.queue.read { db in try madeItem(db, uid: uid) }
    }
    func madeItem(_ db: Database, uid: String) throws -> MadeItem? {
        try Row.fetchOne(db, sql: "SELECT m.* FROM made_item m WHERE uid=? AND retained_until IS NULL AND \(Self.madeAvailableDuringForget)", arguments: [uid]).map { try readMadeItem(db, $0) }
    }

    /// Newest first; `kind` nil lists every kind.
    func madeItems(kind: MadeKind? = nil) throws -> [MadeItem] {
        try database.queue.read { db in
            let sql = "SELECT m.* FROM made_item m WHERE retained_until IS NULL AND \(Self.madeAvailableDuringForget)" + (kind == nil ? "" : " AND kind=?") + " ORDER BY created_at DESC,id DESC"
            let arguments: StatementArguments = kind.map { [$0.rawValue] } ?? []
            return try Row.fetchAll(db, sql: sql, arguments: arguments).map { try readMadeItem(db, $0) }
        }
    }

    func pendingPurges() throws -> [Purge] {
        try database.queue.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM made_purge ORDER BY requested_at,path").map { Purge(path: $0["path"], requestedAt: $0["requested_at"]) }
        }
    }

    // MARK: - Private

    private func atomically<T>(_ db: Database, _ body: () throws -> T) throws -> T {
        guard db.isInsideTransaction else { throw StoreError.transactionRequired }
        var result: T?
        try db.inSavepoint { result = try body(); return .commit }
        guard let result else { throw StoreError.invalidInput }
        return result
    }

    private func exchangeExists(_ db: Database, _ id: Int64) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT 1 FROM ask_exchange WHERE id=?", arguments: [id]) == true
    }
    private func exchangeExists(_ db: Database, _ id: Int64, uid: String) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT 1 FROM ask_exchange WHERE id=? AND uid=?", arguments: [id, uid]) == true
    }

    private static func columns(of scope: Scope) throws -> (kind: String, start: Int64?, end: Int64?, topic: Int64?, person: Int64?) {
        switch scope {
        case .everything: return ("everything", nil, nil, nil, nil)
        case .conversation(let start, let end):
            guard start <= end else { throw StoreError.invalidInput }
            return ("conversation", start, end, nil, nil)
        case .topic(let id): return ("topic", nil, nil, id, nil)
        case .person(let id): return ("person", nil, nil, nil, id)
        }
    }

    private static func validateAnchor(_ anchor: Anchor) throws {
        guard anchor.startTime <= anchor.endTime else { throw StoreError.invalidInput }
    }

    /// Lowercase UUIDs in practice; anything that could leave `made/` as a path component is refused.
    private static func isSafeUID(_ uid: String) -> Bool {
        !uid.isEmpty && uid != "." && uid != ".." && uid.unicodeScalars.allSatisfy {
            ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0) || $0 == "-" || $0 == "_"
        }
    }

    private func insertSources(_ db: Database, table: String, owner: String, id: Int64, sources: [Anchor]) throws {
        for (index, anchor) in sources.enumerated() {
            try db.execute(sql: "INSERT INTO \(table)(\(owner),ref,segment_id,start_time,end_time,quote) VALUES(?,?,?,?,?,?)",
                           arguments: [id, "a\(index + 1)", anchor.segmentID, anchor.startTime, anchor.endTime, anchor.quote])
        }
    }

    /// `ProcessingStore.readItem`'s order: start, end, segment uid (then ref, so equal anchors stay stable).
    private func readSources(_ db: Database, table: String, owner: String, id: Int64) throws -> [Source] {
        let processing = ProcessingStore(database: database)
        return try Row.fetchAll(db, sql: """
            SELECT src.*,s.uid AS segment_uid FROM \(table) src JOIN segment s ON s.id=src.segment_id
            WHERE src.\(owner)=? ORDER BY src.start_time,src.end_time,s.uid,src.ref
            """, arguments: [id]).map { row in
                guard let segmentUID: String = row["segment_uid"], !segmentUID.isEmpty else { throw StoreError.missingSegmentUID }
                let start: Int64 = row["start_time"], end: Int64 = row["end_time"], segment: Int64 = row["segment_id"]
                let quote: String = row["quote"]
                let latestStart = end > start ? end - 1 : start
                // Match the segment's import lane first, as SourceLabeler does for exported files.
                let candidates = try Row.fetchAll(db, sql: """
                    SELECT c.id,c.start_time,su.body,o.time_known,o.timing,seg.import_id IS NOT NULL AS is_import
                    FROM segment seg JOIN conversation c ON c.import_id IS seg.import_id
                    LEFT JOIN outside_import o ON o.id=seg.import_id
                    LEFT JOIN summary su ON su.scope='conversation' AND su.scope_key=CAST(c.id AS TEXT)
                    WHERE seg.id=? AND c.state!='merged'
                      AND (seg.import_id IS NOT NULL OR (c.start_time<=? AND c.end_time>=?))
                    ORDER BY c.start_time,c.id
                    """, arguments: [segment, latestStart, start])
                // An opening line can start before the recap that owns it, for example after a
                // Separate that left a whole chunk on the right. Keep its true playback bounds.
                let opening = candidates.first { candidate in
                    guard !(candidate["is_import"] as Bool), (candidate["start_time"] as Int64) > start,
                          let transcript = try? ConversationTranscript.read(db, conversationID: candidate["id"], store: processing) else { return false }
                    return transcript.lines.contains {
                        $0.segmentID == segment && $0.startTime == start && $0.endTime == end && $0.text == quote
                    }
                }
                let conversation = opening ?? candidates.first { ($0["is_import"] as Bool) || ($0["start_time"] as Int64) <= start }
                let body: String? = conversation?["body"]
                return Source(ref: row["ref"], segmentID: segment, segmentUID: segmentUID, startTime: start, endTime: end, quote: quote,
                              conversationID: conversation?["id"], conversationTitle: body.flatMap(SearchTitle.summaryTitle(body:)), conversationStart: conversation?["start_time"], timeKnown: (conversation?["time_known"] as Int? ?? 1) != 0, estimated: (conversation?["timing"] as String?) == "estimated")
            }
    }

    private func readMadeItem(_ db: Database, _ row: Row) throws -> MadeItem {
        guard let kind = MadeKind(rawValue: row["kind"]) else { throw StoreError.invalidInput }
        let id: Int64 = row["id"]
        return MadeItem(id: id, uid: row["uid"], kind: kind, title: row["title"], spec: row["spec"], specVersion: row["spec_version"], format: row["format"], filename: row["filename"], content: row["content"],
                        exchangeID: row["exchange_id"], originTopicID: row["origin_topic_id"], originPersonID: row["origin_person_id"],
                        createdAt: row["created_at"], renamedAt: row["renamed_at"],
                        sources: try readSources(db, table: "made_item_source", owner: "made_item_id", id: id))
    }

    /// The journal's source shape, as every other row writes it: objects with no quote.
    private static func anchors(_ sources: [Source]) -> [[String: Any]] {
        sources.map { ["segment_uid": $0.segmentUID, "start_time": $0.startTime, "end_time": $0.endTime] }
    }

    /// Local actions are already applied, so `replayed_at = at`; `uploaded_at` is the archive uploader's (R13).
    private func journal(_ db: Database, kind: String, at: Int64, payload: [String: Any]) throws {
        let json = String(decoding: try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]), as: UTF8.self)
        try db.execute(sql: "INSERT INTO owner_action(uid,kind,at,item_uid,payload,replayed_at) VALUES(?,?,?,NULL,?,?)",
                       arguments: [makeUID(), kind, at, json, at])
    }
}
