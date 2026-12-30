import Foundation
import GRDB

/// PRF1: what Recap knows about a person or a pet, each detail tied to the sentences it came from.
///
/// - A detail is a row in `profile_fact`: a field ("coffee"), the value as shown ("Oat milk") and its
///   normalized form ("oatmilk"), written by the owner or learned from conversations. Learned details keep
///   every supporting sentence in `profile_fact_evidence`; a learned detail left with no sentence is
///   removed by the database itself (a deleted or forgotten conversation takes its learned details with it).
///   Owner details stay until the owner removes them.
/// - The owner's corrections are rules in `profile_owner_rule`, so a later conversation never brings back a
///   value the owner removed or moved elsewhere, nor learns a field the owner stopped. An owner value pins its
///   field: learning only adds sources to it.
/// - `profile_learning_run` makes the learning job idempotent per conversation and transcript revision.
/// - Profile data follows the conversation data everywhere: in snapshots, the plain export and deletion.
///
/// Every owner operation returns a `Receipt` whose Undo restores exactly the rows it changed, and refuses
/// when any of them changed since.
final class ProfileStore {
    enum Kind: String, Codable { case person, pet }
    enum Author: String, Codable { case learned, owner }
    enum ProfileError: Error, Equatable {
        case notFound, emptyValue, isSelf, sameEntity
        /// A pet has no voice: never enrolled, matched, carried over or suggested.
        case petHasNoVoice
        /// A person and a pet cannot be merged; the owner aligns their types first.
        case kindsDiffer
        /// Undo found a row changed after the operation; newer changes are kept.
        case changed
    }

    /// One sentence a detail came from.
    struct Source: Equatable {
        var conversationID: Int64
        var transcriptRev: Int64
        var segmentID: Int64?
        /// Wall-clock milliseconds of the line.
        var start: Int64?
        var end: Int64?
        /// The line's stable reference within the conversation (segment uid and line start, or an import line).
        var lineKey: String
        /// The exact sentence or substring that states the detail.
        var sentence: String
        var speakerLabel: String?
    }

    struct Fact: Equatable, Identifiable {
        let id: Int64
        let personID: Int64
        let field: String
        let displayValue: String
        let normalizedValue: String
        let unit: String?
        let author: Author
        let observedOn: String?
        let observedPrecision: String?
        /// When a source first and last said it, from the sources; nil for a typed-only detail.
        let firstSeen: Int64?
        let lastSeen: Int64?
        let createdAt: Int64
        let updatedAt: Int64
        let supersededAt: Int64?
        let supersededBy: Int64?
        var sources: [Source]
        var isCurrent: Bool { supersededAt == nil }
    }

    /// What the learning job proposes: one detail about one person, with the sentence that states it.
    struct Candidate: Equatable {
        var personID: Int64
        var field: String
        var displayValue: String
        /// The learner's own normalized form; nil uses `normalize(displayValue)`.
        var normalizedValue: String?
        var unit: String?
        var observedOn: String?
        var observedPrecision: String?
        var source: Source
    }

    struct LearnOutcome: Equatable {
        /// New learned details.
        var added: [Int64] = []
        /// Existing details (learned or the owner's) that gained a source.
        var supported: [Int64] = []
        /// Removed, moved or stopped by the owner.
        var blocked = 0
        /// The owner pinned another value for the field.
        var pinned = 0
        /// Not usable: unknown person, empty value, no line reference, or a source from another conversation.
        var skipped = 0
        /// This conversation revision was applied before; nothing changed.
        var alreadyApplied = false
        /// The conversation is gone or its transcript moved on; nothing changed.
        var stale = false
    }

    /// Restores exactly the rows an owner operation changed.
    struct Receipt: Codable {
        /// The detail the operation produced or kept, when there is one.
        let factID: Int64?
        let changes: [PeopleVoiceActionState.Change]
        /// The operation also changed voices (marking a voice-tagged person as a pet).
        let voice: Bool
    }

    static let tables: [String] = ["profile_fact", "profile_fact_evidence", "profile_owner_rule", "profile_learning_run"]
    /// Parents before children when restoring.
    private static let restoreOrder = ["person", "profile_fact", "profile_fact_evidence", "profile_owner_rule"]

    let database: RecapDatabase
    private let now: () -> Int64
    init(database: RecapDatabase, now: @escaping () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1000).rounded()) }) {
        self.database = database
        self.now = now
    }

    // MARK: - Schema

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            ALTER TABLE person ADD COLUMN kind TEXT NOT NULL DEFAULT 'person' CHECK(kind IN ('person','pet'));
            CREATE TABLE profile_fact (
              id INTEGER PRIMARY KEY,
              person_id INTEGER NOT NULL REFERENCES person(id) ON DELETE CASCADE,
              field TEXT NOT NULL,                                         -- controlled key: 'coffee', 'employer', 'breed'
              display_value TEXT NOT NULL,                                 -- as shown: 'Oat milk'
              normalized_value TEXT NOT NULL,                              -- ProfileStore.normalize: 'oatmilk'
              unit TEXT,                                                   -- 'lb', 'kg'; NULL when the value has none
              author TEXT NOT NULL CHECK(author IN ('learned','owner')),   -- owner: typed or edited by the owner, pins the field
              observed_on TEXT,                                            -- the date the source gives: '2026-11-16', '2026-11', '--11-16'
              observed_precision TEXT CHECK(observed_precision IS NULL OR observed_precision IN ('year','month','day','month_day')),
              first_seen INTEGER, last_seen INTEGER,                       -- first and last source line, wall-clock ms; NULL for typed-only
              created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL,
              superseded_at INTEGER,                                       -- history: an owner edit replaced this value
              superseded_by INTEGER);                                      -- the detail that replaced it (no FK: history may outlive it)
            CREATE INDEX profile_fact_person ON profile_fact(person_id, field);
            CREATE UNIQUE INDEX profile_fact_current ON profile_fact(person_id, field, normalized_value, COALESCE(unit,'')) WHERE superseded_at IS NULL;
            CREATE TABLE profile_fact_evidence (
              id INTEGER PRIMARY KEY,
              fact_id INTEGER NOT NULL REFERENCES profile_fact(id) ON DELETE CASCADE,
              conversation_id INTEGER NOT NULL REFERENCES conversation(id) ON DELETE CASCADE,
              transcript_rev INTEGER NOT NULL,                             -- the revision the sentence was read from
              segment_id INTEGER,                                          -- no FK: a citation never blocks a segment change
              start_time INTEGER, end_time INTEGER,                        -- the line, wall-clock ms
              line_key TEXT NOT NULL,                                      -- the line's stable reference in the conversation
              sentence TEXT NOT NULL,                                      -- the exact sentence that states the detail
              speaker_label TEXT,
              created_at INTEGER NOT NULL,
              UNIQUE(fact_id, conversation_id, line_key));
            CREATE INDEX profile_fact_evidence_conversation ON profile_fact_evidence(conversation_id);
            CREATE TABLE profile_owner_rule (
              id INTEGER PRIMARY KEY,
              person_id INTEGER NOT NULL REFERENCES person(id) ON DELETE CASCADE,
              field TEXT NOT NULL,
              normalized_value TEXT,                                       -- NULL: the whole field
              kind TEXT NOT NULL CHECK(kind IN ('remove','stop_learning','moved')),
              created_at INTEGER NOT NULL,
              CHECK((kind='stop_learning') = (normalized_value IS NULL)));
            CREATE UNIQUE INDEX profile_owner_rule_key ON profile_owner_rule(person_id, field, COALESCE(normalized_value,''), kind);
            CREATE TABLE profile_learning_run (
              conversation_id INTEGER NOT NULL REFERENCES conversation(id) ON DELETE CASCADE,
              transcript_rev INTEGER NOT NULL,
              applied_at INTEGER NOT NULL,
              PRIMARY KEY(conversation_id, transcript_rev));
            -- A learned detail lives only while a sentence supports it; the owner's details stay, and every
            -- remaining detail's first and last seen come from the sources it still has.
            CREATE TRIGGER profile_fact_unsupported AFTER DELETE ON profile_fact_evidence BEGIN
              DELETE FROM profile_fact WHERE id=old.fact_id AND author='learned'
                AND NOT EXISTS(SELECT 1 FROM profile_fact_evidence WHERE fact_id=old.fact_id);
              UPDATE profile_fact SET
                first_seen=(SELECT MIN(COALESCE(e.start_time,c.start_time)) FROM profile_fact_evidence e JOIN conversation c ON c.id=e.conversation_id WHERE e.fact_id=old.fact_id),
                last_seen=(SELECT MAX(COALESCE(e.start_time,c.start_time)) FROM profile_fact_evidence e JOIN conversation c ON c.id=e.conversation_id WHERE e.fact_id=old.fact_id)
                WHERE id=old.fact_id;
            END;
            """)
        // Account snapshots follow these tables like the other content tables (`accountSnapshotTables`).
        for table in tables {
            for (suffix, action) in [("i", "INSERT"), ("u", "UPDATE"), ("d", "DELETE")] {
                try db.execute(sql: "CREATE TRIGGER \(table)_seq_\(suffix) AFTER \(action) ON \(table) BEGIN UPDATE change_seq SET value=value+1 WHERE id=1; END")
            }
        }
    }

    // MARK: - Keys

    /// The comparison form of a value: case, accents, punctuation, spacing and a leading article do not
    /// matter, so "Oat milk.", "oat-milk" and "the oatmilk" are one claim. A number keeps its decimal point and
    /// its minus sign, so "1.5" is not "15" and "-5" is not "5".
    static func normalize(_ text: String) -> String {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        // Mark the number punctuation with private-use characters, which the key keeps as letters.
        let decimalMark: Unicode.Scalar = "\u{E000}", minusMark: Unicode.Scalar = "\u{E001}"
        let scalars = Array(folded.unicodeScalars)
        var marked = String.UnicodeScalarView()
        for (index, scalar) in scalars.enumerated() {
            let digitBefore = index > 0 && CharacterSet.decimalDigits.contains(scalars[index - 1])
            let wordBefore = index > 0 && CharacterSet.alphanumerics.contains(scalars[index - 1])
            let digitAfter = index + 1 < scalars.count && CharacterSet.decimalDigits.contains(scalars[index + 1])
            if scalar == "." && digitBefore && digitAfter {
                marked.append(decimalMark)
            } else if (scalar == "-" || scalar == "\u{2212}") && digitAfter && !wordBefore {
                marked.append(minusMark)
            } else {
                marked.append(scalar)
            }
        }
        var words = PeopleTopicsStore.key(String(marked)).split(separator: " ").map(String.init)
        while words.count > 1, ["a", "an", "the"].contains(words[0]) { words.removeFirst() }
        return words.joined()
            .replacingOccurrences(of: String(Character(decimalMark)), with: ".")
            .replacingOccurrences(of: String(Character(minusMark)), with: "-")
    }
    static func fieldKey(_ text: String) -> String {
        PeopleTopicsStore.key(text).split(separator: " ").joined(separator: "_")
    }
    private static func unitKey(_ text: String?) -> String? {
        guard let text else { return nil }
        let key = PeopleTopicsStore.key(text)
        return key.isEmpty ? nil : key
    }
    private static func clean(_ text: String) -> String { text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }

    // MARK: - Kind and voice

    static func kind(_ db: Database, person id: Int64) throws -> Kind? {
        try String.fetchOne(db, sql: "SELECT kind FROM person WHERE id=?", arguments: [id]).flatMap(Kind.init(rawValue:))
    }
    static func isPet(_ db: Database, _ id: Int64) throws -> Bool { try kind(db, person: id) == .pet }

    /// The store-boundary guard for voice enrollment and owner voice tags.
    static func requireVoiceEligible(_ db: Database, personID: Int64) throws {
        if try isPet(db, personID) { throw ProfileError.petHasNoVoice }
    }

    /// The person a restored voice line or profile may name: nil when the person is gone or is a pet, so every
    /// voice Undo (dismissed voices, Mixed voices, voice review and tag toasts) brings the line back as unassigned
    /// speech instead of re-tagging a pet.
    static func voiceEligiblePerson(_ db: Database, _ id: Int64?) throws -> Int64? {
        guard let id else { return nil }
        return try Int64.fetchOne(db, sql: "SELECT id FROM person WHERE id=? AND kind<>'pet'", arguments: [id])
    }

    /// Whether any pet holds a voice (a speaker tag or a voice profile). An exact receipt's Undo checks this after
    /// restoring and refuses, so it never leaves a voice-tagged pet.
    static func petHoldsVoice(_ db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM person p WHERE p.kind='pet' AND (EXISTS(SELECT 1 FROM speaker_turn t WHERE t.person_id=p.id)
              OR EXISTS(SELECT 1 FROM voice_profile v WHERE v.person_id=p.id) OR EXISTS(SELECT 1 FROM footnote_link f WHERE f.person_id=p.id)))
            """) == true
    }

    static func requireSameKind(_ db: Database, _ one: Int64, _ two: Int64) throws {
        guard let a = try kind(db, person: one), let b = try kind(db, person: two) else { throw ProfileError.notFound }
        guard a == b else { throw ProfileError.kindsDiffer }
    }

    /// "Mark as pet" or "Mark as person". A pet keeps no voice: its speaker tags become unassigned speech and its
    /// voice profile and samples go, in the same transaction, and Undo brings them back. A later "Mark as person"
    /// starts with no voice and permits fresh enrollment.
    /// Audit F6: `assistant` marks a person as an assistant (Grok, Siri). They keep their voice but stay out of
    /// Today's people and the people list's main section. A pet is never an assistant. `assistant: nil` keeps the
    /// current mark (Claude's `set_kind` "person" must not clear an assistant the owner marked).
    @discardableResult func setKind(person id: Int64, _ kind: Kind, assistant: Bool? = nil) throws -> Receipt {
        let receipt = try database.queue.write { db in try setKind(db, person: id, kind, assistant: assistant) }
        // Cloud stage 1: a pet's enrollment recordings went with its voice profile and queued their forgets; send them now.
        if receipt.voice { ServerProcessingEngine.current?.forgetQueued() }
        return receipt
    }

    static let assistantMigration = "ast1-person-assistant"

    func setKind(_ db: Database, person id: Int64, _ kind: Kind, assistant: Bool? = nil) throws -> Receipt {
        guard let row = try Row.fetchOne(db, sql: "SELECT kind,is_self,assistant FROM person WHERE id=?", arguments: [id]) else { throw ProfileError.notFound }
        let assistant = kind == .person && (assistant ?? (row["assistant"] as Bool))
        if (row["is_self"] as Bool) && (kind == .pet || assistant) { throw ProfileError.isSelf }
        guard (row["kind"] as String) != kind.rawValue || (row["assistant"] as Bool) != assistant else {
            return Receipt(factID: nil, changes: [], voice: false)
        }
        guard kind == .pet else {
            return try ownerEdit(db, people: [id]) { db in
                try db.execute(sql: "UPDATE person SET kind='person',assistant=?,owner_named=1 WHERE id=?", arguments: [assistant, id])
                return nil
            }
        }
        let speakers = SpeakerStore(database: database, now: now)
        let before = try PeopleVoiceActionState.capture(db)
        try speakers.changingLabels(db) {
            try db.execute(sql: "UPDATE person SET kind='pet',assistant=0,owner_named=1 WHERE id=?", arguments: [id])
            // Samples cascade with the profile. The lines stay, as unassigned speech under the usual voice rules.
            try db.execute(sql: "DELETE FROM voice_profile WHERE person_id=?", arguments: [id])
            try db.execute(sql: "DELETE FROM voice_rejection WHERE person_id=?", arguments: [id])
            // A voice named in Footnote goes too: the next pass lets it go on the server (`FootnotePeople`).
            try db.execute(sql: "DELETE FROM footnote_link WHERE person_id=?", arguments: [id])
            try db.execute(sql: "UPDATE speaker_turn SET person_id=NULL,assignment='none',owner_confirmed=0,confidence=NULL WHERE person_id=?", arguments: [id])
            // Saved voice states (Dismiss, TV/background, Mixed voices) stop naming the pet, so undoing one later
            // brings the line back unassigned. Undo of this kind change restores them with the rest.
            try speakers.remapSavedVoices(db, from: id, to: nil)
            try speakers.assignPendingClusters(db)
        }
        let changes = before.changes(to: try PeopleVoiceActionState.capture(db))
        return Receipt(factID: nil, changes: changes, voice: true)
    }

    // MARK: - Reading

    /// The person's details with their sources, newest source first. History (values an owner edit replaced)
    /// only when asked.
    func facts(person id: Int64, includeHistory: Bool = false) throws -> [Fact] {
        try database.queue.read { db in try Self.facts(db, person: id, includeHistory: includeHistory) }
    }

    static func facts(_ db: Database, person id: Int64, includeHistory: Bool = false) throws -> [Fact] {
        let sources = Dictionary(grouping: try Row.fetchAll(db, sql: """
            SELECT e.* FROM profile_fact_evidence e JOIN profile_fact f ON f.id=e.fact_id
            WHERE f.person_id=? ORDER BY COALESCE(e.start_time,0) DESC,e.id DESC
            """, arguments: [id]), by: { $0["fact_id"] as Int64 })
        return try Row.fetchAll(db, sql: """
            SELECT * FROM profile_fact WHERE person_id=? \(includeHistory ? "" : "AND superseded_at IS NULL")
            ORDER BY field,superseded_at IS NOT NULL,COALESCE(last_seen,updated_at) DESC,id
            """, arguments: [id]).map { row in
            let factID: Int64 = row["id"]
            return Fact(id: factID, personID: row["person_id"], field: row["field"], displayValue: row["display_value"],
                        normalizedValue: row["normalized_value"], unit: row["unit"],
                        author: Author(rawValue: row["author"]) ?? .learned,
                        observedOn: row["observed_on"], observedPrecision: row["observed_precision"],
                        firstSeen: row["first_seen"], lastSeen: row["last_seen"],
                        createdAt: row["created_at"], updatedAt: row["updated_at"],
                        supersededAt: row["superseded_at"], supersededBy: row["superseded_by"],
                        sources: (sources[factID] ?? []).map(Self.source))
        }
    }

    private static func source(_ row: Row) -> Source {
        Source(conversationID: row["conversation_id"], transcriptRev: row["transcript_rev"], segmentID: row["segment_id"],
               start: row["start_time"], end: row["end_time"], lineKey: row["line_key"], sentence: row["sentence"],
               speakerLabel: row["speaker_label"])
    }

    /// A field key as the page shows it: "coffee" → "Coffee", "life_stage" → "Life stage".
    static func label(_ field: String) -> String {
        let words = field.replacingOccurrences(of: "_", with: " ")
        return words.prefix(1).uppercased() + words.dropFirst()
    }

    /// The conversation a source sentence came from: its recap title and start.
    struct SourceConversation: Equatable {
        let id: Int64
        let title: String
        let start: Int64
    }

    func sourceConversations(_ ids: [Int64]) throws -> [Int64: SourceConversation] {
        let unique = Array(Set(ids)).sorted()
        guard !unique.isEmpty else { return [:] }
        return try database.queue.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT c.id,c.start_time,CASE WHEN json_valid(s.body) THEN json_extract(s.body,'$.title') END AS title FROM conversation c
                LEFT JOIN summary s ON s.scope='conversation' AND s.scope_key=CAST(c.id AS TEXT)
                WHERE c.id IN (\(unique.map { _ in "?" }.joined(separator: ",")))
                """, arguments: StatementArguments(unique))
            return Dictionary(uniqueKeysWithValues: rows.map { row in
                let id: Int64 = row["id"]
                return (id, SourceConversation(id: id, title: (row["title"] as String?) ?? "", start: row["start_time"]))
            })
        }
    }

    /// The person's tagged voice lines, which "Mark as pet" clears (Undo brings them back).
    func voiceTagCount(person id: Int64) throws -> Int {
        try database.queue.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM speaker_turn WHERE person_id=?", arguments: [id]) ?? 0
        }
    }

    // MARK: - Owner operations

    /// The single line from Add detail. "Work: Designer at Acme" keeps its label; a line without one is a Note,
    /// as in Contacts. Nil when nothing was typed.
    static func ownerEntry(_ text: String) -> (field: String, value: String)? {
        let line = clean(text)
        if let colon = line.firstIndex(of: ":") {
            let label = clean(String(line[..<colon])), value = clean(String(line[line.index(after: colon)...]))
            // A short word label only ("Work", "Favorite food"); "Met at 3:30" stays one note.
            if !value.isEmpty, !fieldKey(label).isEmpty, label.split(separator: " ").count <= 2,
               label.unicodeScalars.allSatisfy({ CharacterSet.letters.contains($0) || $0 == " " }) { return (label, value) }
        }
        let value = line.trimmingCharacters(in: CharacterSet(charactersIn: ":").union(.whitespaces))
        return normalize(value).isEmpty ? nil : ("note", value)
    }

    /// "Add detail": the owner's value pins the field. The same value already learned becomes the owner's and
    /// keeps its sources. An earlier remove or move of exactly this value is lifted; a stopped field stays stopped
    /// for learning (the owner can still type it).
    @discardableResult func addOwnerFact(person id: Int64, field: String, value: String, unit: String? = nil,
                                         observedOn: String? = nil, observedPrecision: String? = nil) throws -> Receipt {
        try database.queue.write { db in
            try addOwnerFact(db, person: id, field: field, value: value, unit: unit, observedOn: observedOn, observedPrecision: observedPrecision)
        }
    }

    /// "Add detail" in the caller's transaction (Ask applies it inside its own action write).
    func addOwnerFact(_ db: Database, person id: Int64, field: String, value: String, unit: String? = nil,
                      observedOn: String? = nil, observedPrecision: String? = nil) throws -> Receipt {
        try ownerEdit(db, people: [id]) { db in
            try insertOwnerFact(db, person: id, field: field, value: value, unit: unit, observedOn: observedOn, observedPrecision: observedPrecision)
        }
    }

    private func insertOwnerFact(_ db: Database, person id: Int64, field raw: String, value: String, unit rawUnit: String?,
                                 observedOn: String?, observedPrecision: String?) throws -> Int64 {
        guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM person WHERE id=?)", arguments: [id]) == true else { throw ProfileError.notFound }
        let field = Self.fieldKey(raw), display = Self.clean(value), normalized = Self.normalize(value), unit = Self.unitKey(rawUnit)
        guard !field.isEmpty, !normalized.isEmpty else { throw ProfileError.emptyValue }
        try db.execute(sql: "UPDATE person SET owner_named=1 WHERE id=?", arguments: [id])
        try db.execute(sql: "DELETE FROM profile_owner_rule WHERE person_id=? AND field=? AND normalized_value=? AND kind IN ('remove','moved')",
                       arguments: [id, field, normalized])
        if let existing = try Self.current(db, person: id, field: field, normalized: normalized, unit: unit) {
            try db.execute(sql: """
                UPDATE profile_fact SET author='owner',display_value=?,observed_on=COALESCE(?,observed_on),
                  observed_precision=COALESCE(?,observed_precision),updated_at=? WHERE id=?
                """, arguments: [display, observedOn, observedPrecision, now(), existing])
            return existing
        }
        try db.execute(sql: """
            INSERT INTO profile_fact(person_id,field,display_value,normalized_value,unit,author,observed_on,observed_precision,created_at,updated_at)
            VALUES(?,?,?,?,?,'owner',?,?,?,?)
            """, arguments: [id, field, display, normalized, unit, observedOn, observedPrecision, now(), now()])
        return db.lastInsertedRowID
    }

    /// "Correct detail". The same value (another spelling) stays one row and becomes the owner's. A different
    /// value replaces it: the old row stays as history with its sources, so a quote is never shown as proof of
    /// the new value, and the new value pins the field. A nil `unit`, `observedOn` or `observedPrecision` keeps the
    /// detail's own; no caller clears them.
    @discardableResult func editFact(id: Int64, value: String, unit: String? = nil,
                                     observedOn: String? = nil, observedPrecision: String? = nil) throws -> Receipt {
        try database.queue.write { db in
            try editFact(db, id: id, value: value, unit: unit, observedOn: observedOn, observedPrecision: observedPrecision)
        }
    }

    func editFact(_ db: Database, id: Int64, value: String, unit: String? = nil,
                  observedOn: String? = nil, observedPrecision: String? = nil) throws -> Receipt {
        guard let person = try Int64.fetchOne(db, sql: "SELECT person_id FROM profile_fact WHERE id=? AND superseded_at IS NULL", arguments: [id]) else {
            throw ProfileError.notFound
        }
        return try ownerEdit(db, people: [person]) { db in
            guard let fact = try Row.fetchOne(db, sql: "SELECT * FROM profile_fact WHERE id=?", arguments: [id]) else { throw ProfileError.notFound }
            let normalized = Self.normalize(value)
            guard !normalized.isEmpty else { throw ProfileError.emptyValue }
            let field: String = fact["field"]
            // A nil unit or observation means "keep what the detail has": correcting "12 kg" to "13" is still kg.
            let keptUnit: String? = fact["unit"], keptOn: String? = fact["observed_on"], keptPrecision: String? = fact["observed_precision"]
            let unit = unit ?? keptUnit, observedOn = observedOn ?? keptOn, observedPrecision = observedPrecision ?? keptPrecision
            let unitKey = Self.unitKey(unit)
            if normalized == (fact["normalized_value"] as String) && unitKey == (fact["unit"] as String?) {
                try db.execute(sql: """
                    UPDATE profile_fact SET author='owner',display_value=?,observed_on=COALESCE(?,observed_on),
                      observed_precision=COALESCE(?,observed_precision),updated_at=? WHERE id=?
                    """, arguments: [Self.clean(value), observedOn, observedPrecision, now(), id])
                try db.execute(sql: "UPDATE person SET owner_named=1 WHERE id=?", arguments: [person])
                return id
            }
            try db.execute(sql: "UPDATE profile_fact SET superseded_at=?,updated_at=? WHERE id=?", arguments: [now(), now(), id])
            let replacement = try insertOwnerFact(db, person: person, field: field, value: value, unit: unit,
                                                  observedOn: observedOn, observedPrecision: observedPrecision)
            try db.execute(sql: "UPDATE profile_fact SET superseded_by=? WHERE id=?", arguments: [replacement, id])
            return replacement
        }
    }

    /// "Remove detail": the claim goes for this person in every phrasing and source, and never comes back from a
    /// later conversation. Other values of the field stay learnable.
    @discardableResult func removeFact(id: Int64) throws -> Receipt {
        try database.queue.write { db in try removeFact(db, id: id) }
    }

    func removeFact(_ db: Database, id: Int64) throws -> Receipt {
        guard let fact = try Row.fetchOne(db, sql: "SELECT person_id,field,normalized_value FROM profile_fact WHERE id=?", arguments: [id]) else {
            throw ProfileError.notFound
        }
        let person: Int64 = fact["person_id"], field: String = fact["field"], normalized: String = fact["normalized_value"]
        return try ownerEdit(db, people: [person]) { db in
            try db.execute(sql: "DELETE FROM profile_fact WHERE person_id=? AND field=? AND normalized_value=?", arguments: [person, field, normalized])
            try Self.addRule(db, person: person, field: field, normalized: normalized, kind: "remove", at: now())
            return nil
        }
    }

    /// "Not about this person": the detail and its sources go to `target`, joining the same detail there if it has
    /// it, and the old person never learns this claim again. Transcripts and speaker tags are untouched.
    @discardableResult func moveFact(id: Int64, to target: Int64) throws -> Receipt {
        try database.queue.write { db in try moveFact(db, id: id, to: target) }
    }

    func moveFact(_ db: Database, id: Int64, to target: Int64) throws -> Receipt {
        guard let fact = try Row.fetchOne(db, sql: "SELECT * FROM profile_fact WHERE id=? AND superseded_at IS NULL", arguments: [id]) else {
            throw ProfileError.notFound
        }
        let person: Int64 = fact["person_id"]
        guard person != target else { throw ProfileError.sameEntity }
        guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM person WHERE id=?)", arguments: [target]) == true else { throw ProfileError.notFound }
        return try ownerEdit(db, people: [person, target]) { db in
            let field: String = fact["field"], normalized: String = fact["normalized_value"]
            try Self.addRule(db, person: person, field: field, normalized: normalized, kind: "moved", at: now())
            try db.execute(sql: "DELETE FROM profile_owner_rule WHERE person_id=? AND field=? AND normalized_value=? AND kind IN ('remove','moved')",
                           arguments: [target, field, normalized])
            try db.execute(sql: "UPDATE person SET owner_named=1 WHERE id=?", arguments: [target])
            return try Self.reassign(db, fact: fact, to: target, at: now())
        }
    }

    /// "Never learn this again" for a whole field: learned values go, the owner's stay, and no later conversation
    /// writes the field. The owner can still type a value.
    @discardableResult func stopLearning(person id: Int64, field raw: String) throws -> Receipt {
        try database.queue.write { db in try stopLearning(db, person: id, field: raw) }
    }

    func stopLearning(_ db: Database, person id: Int64, field raw: String) throws -> Receipt {
        guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM person WHERE id=?)", arguments: [id]) == true else { throw ProfileError.notFound }
        let field = Self.fieldKey(raw)
        guard !field.isEmpty else { throw ProfileError.emptyValue }
        return try ownerEdit(db, people: [id]) { db in
            try db.execute(sql: "DELETE FROM profile_fact WHERE person_id=? AND field=? AND author='learned'", arguments: [id, field])
            try Self.addRule(db, person: id, field: field, normalized: nil, kind: "stop_learning", at: now())
            return nil
        }
    }

    func undo(_ receipt: Receipt) throws {
        try database.queue.write { db in try undo(db, receipt) }
    }

    func undo(_ db: Database, _ receipt: Receipt) throws {
        guard !receipt.changes.isEmpty else { return }
        if receipt.voice {
            try PeopleTopicsStore(database: database, now: now).undoPeopleVoiceAction(db, changes: receipt.changes, speakers: SpeakerStore(database: database, now: now))
            return
        }
        for change in receipt.changes {
            let row = change.after ?? change.before!
            guard try row.current(db) == change.after else { throw ProfileError.changed }
            // Undoing "Mark as person" never leaves a pet with a voice: voice tags or enrollment since refuse it.
            if let before = change.before, let after = change.after, before.table == "person",
               Self.value(before, "kind") == .text(Kind.pet.rawValue), Self.value(after, "kind") == .text(Kind.person.rawValue),
               let person = Self.value(before, "id")?.sql {
                guard try Bool.fetchOne(db, sql: """
                    SELECT EXISTS(SELECT 1 FROM voice_profile WHERE person_id=?) OR EXISTS(SELECT 1 FROM speaker_turn WHERE person_id=?)
                      OR EXISTS(SELECT 1 FROM footnote_link WHERE person_id=?)
                    """, arguments: [person, person, person]) == false else { throw ProfileError.changed }
            }
        }
        guard try Self.restorableEvidence(db, changes: receipt.changes) else { throw ProfileError.changed }
        // Rows the operation created go first (children before parents), then every earlier row comes back,
        // parents first, so no unique value or reference is ever held by both.
        for change in receipt.changes.reversed() where change.before == nil {
            let row = change.after!
            try db.execute(sql: "DELETE FROM \(row.table) WHERE \(row.predicate)", arguments: StatementArguments(row.identity.map(\.sql)))
        }
        let restored = receipt.changes.enumerated().filter { $0.element.before != nil }.sorted { a, b in
            let left = Self.restoreOrder.firstIndex(of: a.element.before!.table) ?? 99, right = Self.restoreOrder.firstIndex(of: b.element.before!.table) ?? 99
            return (left, a.offset) < (right, b.offset)
        }
        for change in restored { try change.element.before!.put(db) }
    }

    private static func value(_ record: PeopleVoiceActionState.Record, _ column: String) -> PeopleVoiceActionState.Value? {
        record.columns.firstIndex(of: column).map { record.values[$0] }
    }

    /// Whether a profile source may come back. A sentence comes back only while its words do: Forget (or deleting
    /// the conversation) clears the conversation's learning runs, so a source whose run is gone quotes words that
    /// no longer exist. Every path that restores profile rows asks this and refuses as stale when it is false:
    /// profile Undo, person-deletion Undo (People and Ask), merge Undo, Ask people receipts and Mark-as-pet Undo.
    static func restorableEvidence(_ db: Database, conversationID: Int64?, transcriptRev: Int64?) throws -> Bool {
        guard let conversationID, let transcriptRev else { return false }
        return try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM profile_learning_run WHERE conversation_id=? AND transcript_rev=?)",
                                 arguments: [conversationID, transcriptRev]) == true
    }

    /// The same check over an exact receipt: every source it would bring back (a row it removed) must be restorable.
    static func restorableEvidence(_ db: Database, changes: [PeopleVoiceActionState.Change]) throws -> Bool {
        for change in changes {
            guard let before = change.before, change.after == nil, before.table == "profile_fact_evidence" else { continue }
            guard case .integer(let conversation)? = value(before, "conversation_id"), case .integer(let rev)? = value(before, "transcript_rev"),
                  try restorableEvidence(db, conversationID: conversation, transcriptRev: rev) else { return false }
        }
        return true
    }

    /// Captures the involved people's profile rows around `body`, in the caller's transaction.
    private func ownerEdit(_ db: Database, people: [Int64], _ body: (Database) throws -> Int64?) throws -> Receipt {
        let before = try Self.capture(db, people: people)
        let factID = try body(db)
        return Receipt(factID: factID, changes: before.changes(to: try Self.capture(db, people: people)), voice: false)
    }

    private static func capture(_ db: Database, people: [Int64]) throws -> PeopleVoiceActionState {
        let ids = Set(people).sorted().map(String.init).joined(separator: ",")
        let facts = "SELECT id FROM profile_fact WHERE person_id IN (\(ids))"
        return PeopleVoiceActionState(rows:
            try PeopleVoiceActionState.records(db, "person", columns: "id,kind,owner_named,assistant", keys: ["id"], where: "id IN (\(ids))")
            + PeopleVoiceActionState.records(db, "profile_fact", columns: "*", keys: ["id"], where: "person_id IN (\(ids))")
            + PeopleVoiceActionState.records(db, "profile_fact_evidence", columns: "*", keys: ["id"], where: "fact_id IN (\(facts))")
            + PeopleVoiceActionState.records(db, "profile_owner_rule", columns: "*", keys: ["id"], where: "person_id IN (\(ids))"))
    }

    // MARK: - Learning

    /// The learning job's only write. In one transaction: checks the conversation is still at `transcriptRev`,
    /// applies each candidate unless the owner removed, moved or stopped it, leaves a field the owner pinned alone
    /// except to add the sentence to the owner's own value, adds the sentence to the same detail when it exists,
    /// and records the revision so a repeated completion changes nothing. Never touches a recap.
    @discardableResult func applyLearned(conversationID: Int64, transcriptRev: Int64, candidates: [Candidate]) throws -> LearnOutcome {
        try database.queue.write { db in try applyLearned(db, conversationID: conversationID, transcriptRev: transcriptRev, candidates: candidates) }
    }

    func applyLearned(_ db: Database, conversationID: Int64, transcriptRev: Int64, candidates: [Candidate]) throws -> LearnOutcome {
        var outcome = LearnOutcome()
        guard let rev = try Int64.fetchOne(db, sql: "SELECT transcript_rev FROM conversation WHERE id=? AND state!='merged'", arguments: [conversationID]),
              rev == transcriptRev else { outcome.stale = true; return outcome }
        guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM profile_learning_run WHERE conversation_id=? AND transcript_rev=?)",
                                arguments: [conversationID, transcriptRev]) == false else { outcome.alreadyApplied = true; return outcome }
        let stamp = now()
        for candidate in candidates {
            let field = Self.fieldKey(candidate.field), display = Self.clean(candidate.displayValue)
            let normalized = Self.normalize(candidate.normalizedValue ?? candidate.displayValue), unit = Self.unitKey(candidate.unit)
            let source = candidate.source
            guard !field.isEmpty, !normalized.isEmpty, !display.isEmpty, source.conversationID == conversationID,
                  !source.lineKey.isEmpty, !source.sentence.isEmpty,
                  try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM person WHERE id=?)", arguments: [candidate.personID]) == true else {
                outcome.skipped += 1; continue
            }
            guard try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM profile_owner_rule WHERE person_id=? AND field=?
                  AND (kind='stop_learning' OR normalized_value=?))
                """, arguments: [candidate.personID, field, normalized]) == false else { outcome.blocked += 1; continue }
            let existing = try Self.current(db, person: candidate.personID, field: field, normalized: normalized, unit: unit)
            // The field pin comes first: once the owner holds a value, learning only adds sources to the owner's
            // own value, never to a learned alternative left in the table.
            let pins = try Int64.fetchAll(db, sql: "SELECT id FROM profile_fact WHERE person_id=? AND field=? AND author='owner' AND superseded_at IS NULL",
                                          arguments: [candidate.personID, field])
            if !pins.isEmpty {
                guard let existing, pins.contains(existing) else { outcome.pinned += 1; continue }
            }
            let fact: Int64
            if let existing {
                fact = existing
                outcome.supported.append(existing)
            } else {
                try db.execute(sql: """
                    INSERT INTO profile_fact(person_id,field,display_value,normalized_value,unit,author,observed_on,observed_precision,created_at,updated_at)
                    VALUES(?,?,?,?,?,'learned',?,?,?,?)
                    """, arguments: [candidate.personID, field, display, normalized, unit, candidate.observedOn, candidate.observedPrecision, stamp, stamp])
                fact = db.lastInsertedRowID
                outcome.added.append(fact)
            }
            try Self.addEvidence(db, fact: fact, source: source, at: stamp)
            try Self.refreshSeen(db, fact: fact)
        }
        try db.execute(sql: "INSERT INTO profile_learning_run(conversation_id,transcript_rev,applied_at) VALUES(?,?,?)",
                       arguments: [conversationID, transcriptRev, stamp])
        return outcome
    }

    // MARK: - Lifecycle

    /// Forget took words from this conversation (or one merged into it): its sentences go, and with them every
    /// learned detail they alone supported. The owner's details stay.
    static func forget(_ db: Database, conversationID: Int64) throws {
        // PRF2: a section paragraph may repeat the forgotten words; it goes, and is written again from what is left.
        let people = try Int64.fetchAll(db, sql: RecapVersionStore.lineageSQL + """
             SELECT DISTINCT f.person_id FROM profile_fact_evidence e JOIN profile_fact f ON f.id=e.fact_id
             WHERE e.conversation_id IN (SELECT id FROM lineage)
            """, arguments: [conversationID])
        try ProfileSummaries.forget(db, people: people)
        try db.execute(sql: RecapVersionStore.lineageSQL + " DELETE FROM profile_fact_evidence WHERE conversation_id IN (SELECT id FROM lineage)", arguments: [conversationID])
        try db.execute(sql: RecapVersionStore.lineageSQL + " DELETE FROM profile_learning_run WHERE conversation_id IN (SELECT id FROM lineage)", arguments: [conversationID])
    }

    /// Person merge: `remove`'s details, sources and rules join `keep`'s before `remove` is deleted. The same
    /// detail on both becomes one row with every source (the owner's if either was). Two different owner values
    /// both stay until the owner chooses. A rule on either person applies to the merged person, except a move
    /// rule for a value the merged person now holds.
    static func mergeProfiles(_ db: Database, keep: Int64, remove: Int64, at stamp: Int64) throws {
        guard keep != remove else { throw ProfileError.sameEntity }
        try requireSameKind(db, keep, remove)
        for fact in try Row.fetchAll(db, sql: "SELECT * FROM profile_fact WHERE person_id=? ORDER BY id", arguments: [remove]) {
            if (fact["superseded_at"] as Int64?) != nil {
                try db.execute(sql: "UPDATE profile_fact SET person_id=? WHERE id=?", arguments: [keep, fact["id"] as Int64])
            } else {
                _ = try reassign(db, fact: fact, to: keep, at: stamp)
            }
        }
        try db.execute(sql: """
            INSERT OR IGNORE INTO profile_owner_rule(person_id,field,normalized_value,kind,created_at)
            SELECT ?,field,normalized_value,kind,created_at FROM profile_owner_rule WHERE person_id=? ORDER BY id
            """, arguments: [keep, remove])
        try db.execute(sql: "DELETE FROM profile_owner_rule WHERE person_id=?", arguments: [remove])
        try db.execute(sql: """
            DELETE FROM profile_fact WHERE person_id=? AND author='learned' AND EXISTS(SELECT 1 FROM profile_owner_rule r
              WHERE r.person_id=profile_fact.person_id AND r.field=profile_fact.field
                AND (r.kind='stop_learning' OR (r.kind='remove' AND r.normalized_value=profile_fact.normalized_value)))
            """, arguments: [keep])
        // A move between the two people is now a move to oneself: whichever person the rule came from, it no
        // longer blocks a value the merged person holds, so later learning can add sources to it.
        try db.execute(sql: """
            DELETE FROM profile_owner_rule WHERE person_id=? AND kind='moved' AND EXISTS(SELECT 1 FROM profile_fact f
              WHERE f.person_id=profile_owner_rule.person_id AND f.field=profile_owner_rule.field
                AND f.normalized_value=profile_owner_rule.normalized_value AND f.superseded_at IS NULL)
            """, arguments: [keep])
    }

    /// `person` and its children, for the person-deletion receipt (parents first).
    static func deletionScopes(person id: Int64) -> [(String, String)] {
        [("profile_fact", "person_id=\(id)"),
         ("profile_fact_evidence", "fact_id IN (SELECT id FROM profile_fact WHERE person_id=\(id))"),
         ("profile_owner_rule", "person_id=\(id)")]
    }

    // MARK: - Helpers

    private static func current(_ db: Database, person: Int64, field: String, normalized: String, unit: String?) throws -> Int64? {
        try Int64.fetchOne(db, sql: """
            SELECT id FROM profile_fact WHERE person_id=? AND field=? AND normalized_value=? AND COALESCE(unit,'')=? AND superseded_at IS NULL
            """, arguments: [person, field, normalized, unit ?? ""])
    }

    private static func addRule(_ db: Database, person: Int64, field: String, normalized: String?, kind: String, at stamp: Int64) throws {
        try db.execute(sql: "INSERT OR IGNORE INTO profile_owner_rule(person_id,field,normalized_value,kind,created_at) VALUES(?,?,?,?,?)",
                       arguments: [person, field, normalized, kind, stamp])
    }

    private static func addEvidence(_ db: Database, fact: Int64, source: Source, at stamp: Int64) throws {
        try db.execute(sql: """
            INSERT OR IGNORE INTO profile_fact_evidence(fact_id,conversation_id,transcript_rev,segment_id,start_time,end_time,line_key,sentence,speaker_label,created_at)
            VALUES(?,?,?,?,?,?,?,?,?,?)
            """, arguments: [fact, source.conversationID, source.transcriptRev, source.segmentID, source.start, source.end,
                             source.lineKey, source.sentence, source.speakerLabel, stamp])
    }

    /// First and last seen come from the sources: the line's time, or its conversation's start.
    private static func refreshSeen(_ db: Database, fact: Int64) throws {
        let seen = "SELECT %@(COALESCE(e.start_time,c.start_time)) FROM profile_fact_evidence e JOIN conversation c ON c.id=e.conversation_id WHERE e.fact_id=profile_fact.id"
        try db.execute(sql: "UPDATE profile_fact SET first_seen=(\(seen.replacingOccurrences(of: "%@", with: "MIN"))),last_seen=(\(seen.replacingOccurrences(of: "%@", with: "MAX"))) WHERE id=?",
                       arguments: [fact])
    }

    /// Moves one current detail to `target`, joining the same detail there when it exists. Returns the detail's id.
    private static func reassign(_ db: Database, fact: Row, to target: Int64, at stamp: Int64) throws -> Int64 {
        let id: Int64 = fact["id"]
        guard let existing = try current(db, person: target, field: fact["field"], normalized: fact["normalized_value"], unit: fact["unit"]) else {
            try db.execute(sql: "UPDATE profile_fact SET person_id=?,updated_at=? WHERE id=?", arguments: [target, stamp, id])
            return id
        }
        try db.execute(sql: """
            INSERT OR IGNORE INTO profile_fact_evidence(fact_id,conversation_id,transcript_rev,segment_id,start_time,end_time,line_key,sentence,speaker_label,created_at)
            SELECT ?,conversation_id,transcript_rev,segment_id,start_time,end_time,line_key,sentence,speaker_label,created_at
            FROM profile_fact_evidence WHERE fact_id=? ORDER BY id
            """, arguments: [existing, id])
        if (fact["author"] as String) == Author.owner.rawValue {
            try db.execute(sql: "UPDATE profile_fact SET author='owner',updated_at=? WHERE id=?", arguments: [stamp, existing])
        }
        try refreshSeen(db, fact: existing)
        try db.execute(sql: "DELETE FROM profile_fact WHERE id=?", arguments: [id])
        return existing
    }
}
