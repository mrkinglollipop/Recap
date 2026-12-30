import Foundation
import GRDB

/// The same stored recap the phone presents; the server replaces this complete document.
enum MirrorDocument {
    static let semanticOptInKey = "semantic_search_allowed"
    static let calendarKey = "calendar"
    static let serverAudioKey = "server_audio"
    private static let semanticSearchAllowedSQL = """
        \(ConversationOperations.shownSQL) AND NOT \(RuleProcessingIntervals.privateConversationSQL)
        AND (c.import_id IS NULL OR EXISTS(SELECT 1 FROM outside_import WHERE id=c.import_id AND kind='audio' AND timing IS NOT 'estimated'))
        """
    static let librarySelectionSQL = """
        SELECT c.*, \(ConversationBookmarks.effectiveSQL) AS bookmarked, (\(semanticSearchAllowedSQL)) AS semantic_opt_in
        FROM conversation c WHERE state!='merged'
        """
    /// The strongest overlapping rule excludes a recap altogether. Claude's local receipt
    /// commits first, and its recap is eligible only after acknowledgement succeeds.
    static let librarySQL = """
        \(librarySelectionSQL)
        AND NOT EXISTS(SELECT 1 FROM rule_processing_interval rp
          WHERE rp.private_level='\(RulePrivateLevel.noCloudAIOrClaude.rawValue)'
          AND rp.start_time<=c.end_time AND (rp.end_time IS NULL OR rp.end_time>c.start_time))
        AND (c.import_id IS NULL OR c.import_id NOT IN
          (SELECT import_id FROM claude_feed_application WHERE acknowledged=0 AND import_id IS NOT NULL))
        ORDER BY id
        """
    struct Snapshot: Equatable {
        var documents: [String: Data] = [:]
        var processed: Set<String> = []
        /// Local wall-clock ranges of opted-in transcripts that extend outside their recap.
        var extendedSemanticRanges: [String: ClosedRange<Int64>] = [:]
        var audio: [String: MirrorAudio.Recording] = [:]
        var audioFingerprints: [String: String] = [:]
        /// SRVAUD1: conversations whose audio the Recap server plays from its own recordings (`server_audio` in the
        /// document). The phone makes no copy of these.
        var serverAudio: Set<String> = []
        /// PRF1 slice 5: person and pet documents, by person id (`MirrorProfiles`).
        var profiles: [String: Data] = [:]
        /// Complete account-wide data, uploaded even when no conversation is eligible to carry it.
        var accountProjection: Data?
        /// When this read began: the generation the server orders account projections by. Kept out of the
        /// documents so an unchanged library reads back byte-for-byte; the uploader adds it on the wire.
        var projectionGeneration: Int64 = 0
    }
    /// Capture and transcription bookkeeping that `readAll` never reads, so writing it can't change a document.
    static let unreadTables: Set<String> = ["capture_progress", "capture_overflow", "capture_pause", "pendant_backlog", "transcription_progress",
                                            "transcription_checkpoint", "transcription_attempt", "connection_event", "job_attempt", "change_seq",
                                            // Conversation ending, stage 0: phone-local minute labels, never mirrored.
                                            "boundary_observation",
                                            // SPK4: when a held first recap's speaker labels could first run.
                                            "speaker_hold", "speaker_hold_job_span",
                                            // Cloud stage 1: Recap server states, the forget outbox and the library id; no content.
                                            // SRVAUD1 reads server_processing to tell whether the server holds a
                                            // recap's audio, but a segment's upload always lands before its words, and
                                            // those wake the read, so its own state changes need not.
                                            "server_processing", "server_forget_outbox", "server_library",
                                            // LCL2: which offline audio still goes to Cloud; no content.
                                            "cloud_offline_retry",
                                            // MIC1: when the pendant's mic slept, for conversation edges. The pendant
                                            // updates the open span even while Recap sits idle.
                                            "mic1_sleep_span",
                                            // SCAN1: which days and weeks the rollup scan should look at; each pass writes it.
                                            "rollup_touch",
                                            // Footnote voices: which person a voice named in Footnote belongs to; sent on
                                            // its own route (`FootnotePeople`), never in a mirror document.
                                            "footnote_link"]
    /// Where a commit may change what `readAll` returns: every other table, including ones a later migration adds.
    static let changeRegion = AnyDatabaseRegionConvertible { (db: Database) throws -> DatabaseRegion in
        var region = DatabaseRegion()
        for name in try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'")
        where !MirrorDocument.unreadTables.contains(name) {
            try region.formUnion(Table(name).databaseRegion(db))
        }
        return region
    }
    /// The connector's recap sections after Key details: one per heading (the item's topic, else Key points for a fact and
    /// Decisions for a decision), facts before decisions inside it. Headings that read the same (`RecapTemplates.normalized`)
    /// share one section, so a topic holding both a fact and a decision is never sent twice. Headings are sorted, other
    /// kinds (commitments) are left out.
    static func topicSections(_ items: [(kind: String, topic: String?, text: String)]) -> [[String: Any]] {
        var headings: [String: String] = [:], bodies: [String: [String]] = [:]
        for kind in ["fact", "decision"] {
            for item in items where item.kind == kind {
                let heading = item.topic ?? (kind == "fact" ? RecapTemplates.keyPoints : "Decisions")
                let key = RecapTemplates.normalized(heading)
                if headings[key] == nil { headings[key] = heading }
                bodies[key, default: []].append(item.text)
            }
        }
        return headings.sorted { ($0.value, $0.key) < ($1.value, $1.key) }
            .map { key, heading in ["heading": heading, "body": bodies[key, default: []].joined(separator: "\n")] }
    }
    /// Release review L2: `readAll`'s per-recap exclusions, for one recap, as a cheap check right before an upload. A recap
    /// that was deleted, merged away, made private (no cloud AI or Claude) or is waiting on Claude's acknowledgement must not
    /// upload, even when the read that drops it has not been applied yet.
    static func shareable(_ db: Database, conversationID: Int64) throws -> Bool {
        guard let row = try Row.fetchOne(db, sql: "SELECT start_time,end_time,import_id FROM conversation WHERE id=? AND state!='merged'",
                                         arguments: [conversationID]) else { return false }
        let start: Int64 = row["start_time"], end: Int64 = row["end_time"], importID: Int64? = row["import_id"]
        if try RuleProcessingIntervals.policy(db, start: start, end: end).privateLevel == .noCloudAIOrClaude { return false }
        if try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM claude_feed_application WHERE import_id=? AND acknowledged=0)",
                             arguments: [importID]) == true { return false }
        return true
    }
    /// The audio `readAll` would hold for one recap right now: nil when it would hold no document for that recap
    /// (`shareable`'s exclusions, or no transcript lines) or no audio. One recap's read, for the check before each
    /// audio chunk is sent; `MirrorAudioTests` holds it to `readAll`'s answer.
    static func mirroredAudio(_ db: Database, conversationID: Int64, store: ProcessingStore, audioRoot: URL) throws -> MirrorAudio.Recording? {
        guard try shareable(db, conversationID: conversationID),
              let row = try Row.fetchOne(db, sql: "SELECT start_time,end_time,import_id FROM conversation WHERE id=?", arguments: [conversationID]),
              let transcript = try ConversationTranscript.read(db, conversationID: conversationID, store: store),
              !transcript.lines.isEmpty else { return nil }
        return try MirrorAudio.read(db, start: row["start_time"], end: row["end_time"], importID: row["import_id"], root: audioRoot)
    }
    static func semanticSearchAllowed(_ db: Database, conversationID: Int64, extendedRange: ClosedRange<Int64>?) throws -> Bool {
        guard try Bool.fetchOne(db, sql: """
            SELECT 1 FROM conversation c WHERE c.id=? AND c.state!='merged' AND (\(semanticSearchAllowedSQL))
            """, arguments: [conversationID]) == true else { return false }
        guard let extendedRange else { return true }
        return try !RuleProcessingIntervals.policy(db, start: extendedRange.lowerBound, end: extendedRange.upperBound).isKeptPrivate
    }
    static func offsets(of line: ProcessingStore.TranscriptLine, from conversationStart: Int64) -> (start: Int64, end: Int64) {
        (max(0, line.startTime - conversationStart), max(0, line.endTime - conversationStart))
    }
    static func speakerAndText(_ line: ProcessingStore.TranscriptLine) -> (speaker: String?, text: String) {
        let label = line.speaker == nil ? SpeakerLabels.splitLabel(line.text) : nil
        return (line.speaker ?? label?.name, label?.rest ?? line.text)
    }
    /// BAT3: what the last read built for each recap, so a change-triggered read rebuilds only the recaps a commit
    /// may have changed (`MirrorDirty`) and reuses the rest. The cost of a full read grows with the library.
    /// Values only: no database handle, no row object.
    struct Cache: Equatable {
        struct Entry: Equatable {
            /// The recap's `librarySQL` values (every conversation column, bookmark and opt-in): any change rebuilds it.
            var row: [DatabaseValue]
            var processed: Bool
            /// nil: the recap has no transcript lines, so no document.
            var built: Built?
        }
        struct Built: Equatable {
            var document: Data
            var audio: MirrorAudio.Recording?
            /// The same fingerprint as the upload receipt, computed once when this entry is built.
            var audioFingerprint: String?
            var serverAudio: Bool
            var extendedSemanticRange: ClosedRange<Int64>?
            var mirrored: MirrorProfiles.Conversation
            var named: Set<Int64>
            /// The document carries the complete account-wide sets (`account_projection`), read at the time it was built.
            var carriesAccountSets: Bool
        }
        /// By conversation id; only recaps that passed the exclusions on that read.
        var entries: [Int64: Entry] = [:]
        var accountProjection: Data?
    }
    /// `readAllRecordingRegion`'s answer. `rebuilt` counts the recaps it built (all of them on a whole-library read).
    struct RecordedRead {
        var snapshot: Snapshot
        var region: DatabaseRegion
        /// BAT4: the SQL behind `region`, so the change journal can rebuild it after a relaunch.
        var statements: Set<String>
        var cache: Cache
        var rebuilt: Int
    }
    /// BAT2: `readAll`, and the region it selected (tables and columns), from the statements it ran. The change
    /// observation then wakes a read only for a commit inside it (`MirrorChangeTables`). What the read selects
    /// depends only on what it read, so a commit outside the region can't change the next read's answer.
    /// `onStatement` is the database's own statement hook (`RecapDatabase.onStatement`), kept running meanwhile.
    /// BAT3: with `previous` and `changed`, only the recaps `changed` touches are rebuilt (`read`); that region is only
    /// part of the library's, so the caller widens the region in force with it instead of replacing it.
    static func readAllRecordingRegion(_ db: Database, store: ProcessingStore, audioRoot: URL? = nil,
                                       previous: Cache? = nil, changed: MirrorDirty? = nil,
                                       onStatement: ((String) -> Void)? = nil) throws -> RecordedRead {
        var statements = Set<String>()
        db.trace { event in
            onStatement?(event.description)
            // Trigger bodies are reported as "-- ..." comments; their statements are not reads of this request.
            guard case let .statement(statement) = event else { return }
            let sql = statement.sql
            if !sql.hasPrefix("--") { statements.insert(sql) }
        }
        defer {
            db.trace()
            if let onStatement { db.trace { onStatement($0.description) } }
        }
        let result = try read(db, store: store, audioRoot: audioRoot, previous: previous, changed: changed)
        var region = DatabaseRegion()
        for sql in statements { try region.formUnion(db.makeStatement(sql: sql).databaseRegion) }
        return RecordedRead(snapshot: result.snapshot, region: region, statements: statements, cache: result.cache, rebuilt: result.rebuilt)
    }
    static func readAll(_ db: Database, store: ProcessingStore, audioRoot: URL? = nil) throws -> Snapshot {
        try read(db, store: store, audioRoot: audioRoot).snapshot
    }
    /// The library as `readAll` returns it. BAT3: with `previous` (the last read's cache) and `changed` (what commits since
    /// may have touched), a recap is rebuilt only when it is new, its `librarySQL` values differ, `changed` touches it,
    /// or it gained, lost or carries changed account sets. Every other recap reuses its cached document. The
    /// library list, the exclusions (private by rule, waiting on Claude's acknowledgement), the account sets and the
    /// profiles are read in full on every read, so a recap leaves the snapshot only when a full read would drop it too
    /// (SYN-1: a delete never reconciles against a partial snapshot). `rebuilt` counts the recaps built, for tests.
    static func read(_ db: Database, store: ProcessingStore, audioRoot: URL? = nil, previous: Cache? = nil,
                     changed: MirrorDirty? = nil, loadLibrary: (Database) throws -> [Row] = {
                         try Row.fetchAll($0, sql: MirrorDocument.librarySQL)
                     }) throws -> (snapshot: Snapshot, cache: Cache, rebuilt: Int) {
        var snapshot = Snapshot(), cache = Cache(), rebuilt = 0
        var mirrored: [Int64: MirrorProfiles.Conversation] = [:], named: Set<Int64> = []
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        snapshot.projectionGeneration = now
        let (folders, askFiles, intervals, accountProjection) = try HeatActivity.measure("mirror_account_read") {
            let folders = try MirrorCollections.catalog(db)
            let askFiles = try MirrorAskFiles.files(db)
            let intervals = try MirrorRules.intervals(db, now: now)
            // Health reads connection events and clock-based ages on its own schedule.
            let projection = try JSONSerialization.data(withJSONObject: [
                "folder_catalog": folders, "ask_files": askFiles, "rules": [],
                "rule_intervals": intervals, "health": NSNull()
            ], options: [.sortedKeys])
            return (folders, askFiles, intervals, projection)
        }
        snapshot.accountProjection = accountProjection
        cache.accountProjection = accountProjection
        // A partial read only with both a cache and a full account of the commits since it; never from a `full` one.
        let reuse = changed.flatMap { $0.full ? nil : previous }
        let accountProjectionChanged = reuse?.accountProjection != accountProjection
        var sentAccountProjection = false
        let (rows, boundaryStarts) = try HeatActivity.measure("mirror_library_list") {
            let rows = try loadLibrary(db)
            // All nonmerged pendant starts (including excluded/private rows), matching `ConversationTranscript.pendantEndExclusive`.
            let starts = try Int64.fetchAll(db, sql: """
                SELECT DISTINCT start_time FROM conversation
                WHERE import_id IS NULL AND state!='merged' ORDER BY start_time
                """)
            return (rows, starts)
        }
        let documentsStarted = HeatActivity.begin()
        for row in rows {
            let id: Int64 = row["id"], start: Int64 = row["start_time"], end: Int64 = row["end_time"], importID: Int64? = row["import_id"]
            var values = Array(row.databaseValues)
            let boundary: DatabaseValue = importID == nil
                ? Self.pendantEndExclusive(start: start, end: end, in: boundaryStarts).databaseValue
                : .null
            values.append(boundary)
            let carriesAccountSets = !sentAccountProjection
            let entry: Cache.Entry
            if let cached = reuse?.entries[id], let changed, cached.row == values,
               !changed.touches(id: id, start: start, end: end, importID: importID),
               cached.built.map({ $0.carriesAccountSets == carriesAccountSets && (!carriesAccountSets || !accountProjectionChanged) }) ?? true {
                entry = cached
            } else {
                entry = try build(db, row: row, libraryValues: values, store: store, audioRoot: audioRoot,
                                  carriesAccountSets: carriesAccountSets, folderCatalog: folders, askFiles: askFiles, intervals: intervals)
                rebuilt += 1
            }
            cache.entries[id] = entry
            if entry.processed { snapshot.processed.insert(String(id)) }
            guard let built = entry.built else { continue }
            sentAccountProjection = true
            let key = String(id)
            snapshot.documents[key] = built.document
            if let audio = built.audio, let fingerprint = built.audioFingerprint {
                snapshot.audio[key] = audio
                snapshot.audioFingerprints[key] = fingerprint
            }
            if built.serverAudio { snapshot.serverAudio.insert(key) }
            if let range = built.extendedSemanticRange { snapshot.extendedSemanticRanges[key] = range }
            mirrored[id] = built.mirrored
            named.formUnion(built.named)
        }
        HeatActivity.end("mirror_document_pass", documentsStarted, scheduleFlush: false)
        snapshot.profiles = try HeatActivity.measure("mirror_profiles_read") {
            try MirrorProfiles.read(db, conversations: mirrored, people: named)
        }
        return (snapshot, cache, rebuilt)
    }
    /// Matches `ConversationTranscript.pendantEndExclusive` over distinct sorted nonmerged pendant start times.
    private static func pendantEndExclusive(start: Int64, end: Int64, in sortedStarts: [Int64]) -> Int64 {
        var low = 0, high = sortedStarts.count
        while low < high {
            let mid = low + (high - low) / 2
            if sortedStarts[mid] <= start { low = mid + 1 } else { high = mid }
        }
        if low < sortedStarts.count, sortedStarts[low] <= end { return sortedStarts[low] }
        return end + 1
    }
    /// One recap's part of `readAll`, after its exclusions.
    private static func build(_ db: Database, row: Row, libraryValues: [DatabaseValue], store: ProcessingStore, audioRoot: URL?,
                              carriesAccountSets accountProjection: Bool, folderCatalog: [[String: Any]],
                              askFiles: [[String: Any]], intervals: [[String: Any]]) throws -> Cache.Entry {
        let id: Int64 = row["id"], start: Int64 = row["start_time"], end: Int64 = row["end_time"]
        let content = try store.recapContent(db, conversationID: id)
        let fromClaude = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM claude_feed_application WHERE import_id=?)", arguments: [row["import_id"] as Int64?]) == true
        // Backfill includes every existing conversation with text. New conversations wait for processing.
        let processed = (row["run_id"] as Int64?) != nil || content.title != nil || content.gist != nil || fromClaude
        guard let transcript = try ConversationTranscript.read(db, conversationID: id, store: store), !transcript.lines.isEmpty else {
            return Cache.Entry(row: libraryValues, processed: processed, built: nil)
        }
        var serverAudio: [String: Any]?, phoneAudio: MirrorAudio.Recording?
        if let audioRoot, let recording = try MirrorAudio.read(db, start: start, end: end, importID: row["import_id"], root: audioRoot) {
            switch try MirrorAudio.holder(db, recording) {
            case .server(let descriptor): serverAudio = descriptor
            case .uploading: break
            case .phone: phoneAudio = recording
            }
        }
        let items = content.items.filter { $0.ownerState != "dropped" && $0.dupOf == nil }
        var sections: [[String: Any]] = []
        // Key details: the connector's list_key_details reads this entry; the server stores
        // summary_sections as free-form JSON, so no server change is needed to send it.
        let keyItems = items.filter { $0.kind != "promise" && content.layout?.notes?[$0.uid]?.key == true }
        if !keyItems.isEmpty {
            sections.append(["heading": RecapSummaryContent.keyDetails, "body": keyItems.map(\.text).joined(separator: "\n"),
                             "key_details": keyItems.map { item -> [String: Any] in
                                 ["id": item.uid, "text": item.text, "kind": item.kind,
                                  "person": item.personID.map { String($0) as Any } ?? NSNull(),
                                  "person_name": item.personName.map { $0 as Any } ?? NSNull(),
                                  "quote": item.evidence,
                                  "start_ms": item.sources.map(\.startTime).min().map { max(0, $0 - start) as Any } ?? NSNull()]
                             }])
        }
        sections += Self.topicSections(items.map { (kind: $0.kind, topic: $0.threadTitle, text: $0.text) })
        let people = try Row.fetchAll(db, sql: """
            SELECT DISTINCT p.id,p.name,p.aliases FROM person p WHERE p.id IN
            (SELECT person_id FROM conversation_person WHERE conversation_id=? UNION SELECT person_id FROM item WHERE conversation_id=? AND owner_state!='dropped' AND dup_of IS NULL) ORDER BY p.id
            """, arguments: [id,id]).map { p -> [String: Any] in
                let aliases = (p["aliases"] as String).data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String] ?? []
                return ["id": String(p["id"] as Int64), "name": p["name"] as String, "aliases": aliases]
            }
        let topics = try Row.fetchAll(db, sql: """
            SELECT DISTINCT t.id,t.title,t.group_name FROM thread t WHERE t.id IN
            (SELECT thread_id FROM conversation_thread WHERE conversation_id=? UNION SELECT thread_id FROM item WHERE conversation_id=? AND owner_state!='dropped' AND dup_of IS NULL) ORDER BY t.id
            """, arguments: [id,id]).map { row -> [String: Any] in
                // TGRP1: the topic's parent group, sent only once the owner has organized topics.
                var topic: [String: Any] = ["id": String(row["id"] as Int64), "name": row["title"] as String]
                if let group = row["group_name"] as String? { topic["group_name"] = group }
                return topic
            }
        let estimated: Bool
        if let importID = transcript.importID {
            estimated = try String.fetchOne(db, sql: "SELECT timing FROM outside_import WHERE id=?", arguments: [importID]) == "estimated"
        } else { estimated = false }
        let transcriptTiming = estimated ? "none" : transcript.source?.timeKnown == false ? "offset" : "clock"
        var semanticOptIn = (row["semantic_opt_in"] as Bool) && transcriptTiming != "none"
        var extendedSemanticRange: ClosedRange<Int64>?
        if semanticOptIn {
            // The wire clamps offsets to the recap start, but a line's audio and words can
            // extend into a private interval outside that recap.
            let firstLineStart = min(start, transcript.lines.lazy.map(\.startTime).min() ?? start)
            let lastLineEnd = max(end, transcript.lines.lazy.map(\.endTime).max() ?? end)
            if firstLineStart < start || lastLineEnd > end {
                semanticOptIn = try !RuleProcessingIntervals.policy(db, start: firstLineStart, end: lastLineEnd).isKeptPrivate
                if semanticOptIn { extendedSemanticRange = firstLineStart...lastLineEnd }
            }
        }
        let lines = transcript.lines.enumerated().map { index, line -> [String: Any] in
            let local = speakerAndText(line)
            let offsets = offsets(of: line, from: start)
            return ["idx": index, "start_ms": offsets.start, "end_ms": offsets.end,
                    "speaker": local.speaker.map { $0 as Any } ?? NSNull(), "text": local.text]
        }
        let followUps = items.filter { $0.kind == "promise" }.map { item -> [String: Any] in
            ["id": item.uid, "text": item.text, "owner": item.followUpOwner.map { $0 as Any } ?? (item.direction == "i_owe" ? "Me" as Any : (item.direction == "owed_to_me" ? item.personName as Any? ?? NSNull() : NSNull())),
             "person": item.personID.map { String($0) as Any } ?? NSNull(), "due": item.dueDate.isEmpty ? NSNull() : item.dueDate as Any, "status": item.followUpStatus,
             // AGT1: where it was said and whose it is, so an agent can quote it and tell mine from theirs.
             "quote": item.evidence, "direction": item.direction,
             "start_ms": item.sources.map(\.startTime).min().map { max(0, $0 - start) as Any } ?? NSNull()]
        }
        var lineIndex: [String: Int] = [:]
        for (index, line) in transcript.lines.enumerated() where lineIndex[MirrorProfiles.Conversation.lineKey(line)] == nil {
            lineIndex[MirrorProfiles.Conversation.lineKey(line)] = index
        }
        let mirrored = MirrorProfiles.Conversation(start: start, lines: lineIndex)
        var named: Set<Int64> = []
        for person in people { if let value = (person["id"] as? String).flatMap(Int64.init) { named.insert(value) } }
        let summarySections: Any = try content.summarySections.map {
            try JSONSerialization.jsonObject(with: JSONEncoder().encode($0))
        } ?? sections
        var fields: [String: Any] = try [
            "started_at": start, "ended_at": end, "transcript_timing": transcriptTiming,
            "title": content.title ?? "Conversation", "gist": content.gist ?? "",
            semanticOptInKey: semanticOptIn,
            "bookmarked": row["bookmarked"] as Bool, "summary_sections": summarySections,
            "follow_ups": followUps, "people": people, "topics": topics, "lines": lines,
            "folders": try MirrorCollections.folders(db, conversationID: id),
            "place": try MirrorPlaces.place(db, conversationID: id) as Any,
            // Only this explicitly marked document may replace complete account-wide sets.
            "account_projection": accountProjection,
            "folder_catalog": accountProjection ? folderCatalog : [],
            "ask_files": accountProjection ? askFiles : [], "rules": [],
            "rule_intervals": accountProjection ? intervals : [],
            "health": NSNull()
        ]
        // IMP1: the owner's importance mark, only when there is one, so an unmarked document's bytes are as before.
        // A mark a filing routine set is left out, so recap-eval scores prompts only on the owner's own marks. (It
        // must not go under a new key: the server takes only fields it knows and would turn the whole recap down.)
        if let mark = row["owner_signal"] as String?, try !RoutineFiling.markIsFromRoutine(db, conversation: id) {
            fields["owner_signal"] = mark
        }
        // CALU3: the calendar meeting linked to this recap (Settings › Sources › Use Calendar), only when there is
        // one, so other documents' bytes are as before. Invitees are context for Claude, never voice labels.
        if let meeting = try MirrorCalendar.meeting(db, conversationID: id) { fields["calendar"] = meeting }
        // SRVAUD1: only when the server holds this audio, so other documents' bytes are as before.
        if let serverAudio { fields[serverAudioKey] = serverAudio }
        let document = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
        return Cache.Entry(row: libraryValues, processed: processed, built: Cache.Built(
            document: document, audio: phoneAudio, audioFingerprint: phoneAudio?.fingerprint,
            serverAudio: serverAudio != nil, extendedSemanticRange: extendedSemanticRange,
            mirrored: mirrored, named: named, carriesAccountSets: accountProjection))
    }
}
