import Foundation
import GRDB

/// TPL-A: a recap template is a name and a short plain-text outline of headings
/// (docs/design/templates-scope.md). It is owner-authored formatting, never evidence: it orders
/// and groups extracted items, and cannot add facts, statuses or citations.
struct RecapTemplate: Equatable, Identifiable, Codable {
    enum Role: String, CaseIterable, Codable { case conversation, day }
    let uid: String
    var name: String
    var outline: String
    let role: Role?
    var id: String { uid }

    var builtInOutline: String? { role.map(RecapTemplates.builtIn) }
    var headings: [String] { RecapTemplates.headings(outline) }
}

enum RecapTemplates {
    static let conversationOutline = "Decisions · Key points · Follow-ups"
    static let nightlyOutline = "Highlights · Decisions · People"
    static let conversationName = "Conversation recap"
    static let nightlyName = "Nightly recap"
    /// LAY1: the built-in conversation outline means Auto: no TEMPLATE line is sent and each recap
    /// chooses headings that fit it. Any other outline is the owner's and is followed as before.
    static func isAuto(_ outline: String?) -> Bool {
        guard let outline else { return true }
        // Whole entries, so the built-in headings with the owner's emphasis notes stay a template.
        // TPLCTX: a context note alone keeps Auto; it is sent on its own line.
        let own = entries(outline).filter { !isContext($0) }
        return own.isEmpty || own.map(normalized) == entries(conversationOutline).map(normalized)
    }
    static let autoDescription = "Auto: headings fit each recording"
    static func builtIn(_ role: RecapTemplate.Role) -> String { role == .conversation ? conversationOutline : nightlyOutline }
    static func defaultName(_ role: RecapTemplate.Role) -> String { role == .conversation ? conversationName : nightlyName }
    static func uid(_ role: RecapTemplate.Role) -> String { "default-" + role.rawValue }

    static let maxOutlineScalars = 400
    static let maxOutlineBytes = 512
    static let maxHeadings = 5
    static let maxHeadingScalars = 40
    static let maxNameScalars = 40
    /// The heading unmatched retained items go under.
    static let keyPoints = "Key points"

    enum Invalid: Error, Equatable {
        case empty, tooLong, tooManyBytes, tooManyHeadings, headingTooLong, nameEmpty, nameTooLong
        var message: String {
            switch self {
            case .empty: return "Add at least one heading."
            case .tooLong: return "Use at most \(RecapTemplates.maxOutlineScalars) characters."
            case .tooManyBytes: return "Use at most \(RecapTemplates.maxOutlineBytes) UTF-8 bytes. Emoji and some letters use more than one byte."
            case .tooManyHeadings: return "Use at most \(RecapTemplates.maxHeadings) headings."
            case .headingTooLong: return "Keep each heading to \(RecapTemplates.maxHeadingScalars) characters."
            case .nameEmpty: return "Add a name."
            case .nameTooLong: return "Keep the name to \(RecapTemplates.maxNameScalars) characters."
            }
        }
    }

    /// Entries separated by new lines or `·`. An entry is a heading, optionally followed by a
    /// colon and a short note ("Follow-ups: keep them brief") that guides emphasis.
    static func entries(_ outline: String) -> [String] {
        outline.split(whereSeparator: { $0 == "\n" || $0 == "\r" || $0 == "·" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }
    static func heading(_ entry: String) -> String {
        guard let colon = entry.firstIndex(of: ":") else { return entry }
        return entry[..<colon].trimmingCharacters(in: .whitespacesAndNewlines)
    }
    /// The outline's headings in order, without notes or duplicates. Not validated: callers that
    /// read stored outlines get at most `maxHeadings`, each cut to `maxHeadingScalars`.
    static func headings(_ outline: String) -> [String] {
        var seen = Set<String>(), result: [String] = []
        for entry in entries(outline) where !isContext(entry) {
            let heading = String(heading(entry).unicodeScalars.prefix(maxHeadingScalars))
            guard !heading.isEmpty, seen.insert(normalized(heading)).inserted else { continue }
            result.append(heading)
            if result.count == maxHeadings { break }
        }
        return result
    }

    /// Save rejects an overflow; it never cuts the owner's text.
    static func validate(outline: String) throws {
        let trimmed = outline.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw Invalid.empty }
        guard outline.unicodeScalars.count <= maxOutlineScalars else { throw Invalid.tooLong }
        guard outline.utf8.count <= maxOutlineBytes else { throw Invalid.tooManyBytes }
        // TPLCTX: a "Context: …" entry is the owner's note, not a heading; an outline may be only that.
        let entries = entries(outline).filter { !isContext($0) }
        guard !entries.isEmpty || context(outline) != nil else { throw Invalid.empty }
        guard entries.isEmpty || entries.contains(where: { !heading($0).isEmpty }) else { throw Invalid.empty }
        guard entries.count <= maxHeadings else { throw Invalid.tooManyHeadings }
        guard entries.allSatisfy({ !heading($0).isEmpty && heading($0).unicodeScalars.count <= maxHeadingScalars }) else { throw Invalid.headingTooLong }
    }
    static func validate(name: String) throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw Invalid.nameEmpty }
        guard name.unicodeScalars.count <= maxNameScalars else { throw Invalid.nameTooLong }
    }

    // MARK: - TPLCTX context

    /// The heading that marks the owner's free-text note about these recordings.
    static let contextHeading = "Context"
    static func isContext(_ entry: String) -> Bool {
        entry.contains(":") && normalized(heading(entry)) == normalized(contextHeading)
    }
    /// The owner's note ("Context: Project planning; focus on next steps"), or nil.
    static func context(_ outline: String?) -> String? {
        guard let outline else { return nil }
        let notes = entries(outline).filter(isContext).compactMap { entry -> String? in
            guard let colon = entry.firstIndex(of: ":") else { return nil }
            let note = entry[entry.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
            return note.isEmpty ? nil : note
        }
        return notes.isEmpty ? nil : notes.joined(separator: " ")
    }
    /// The outline without its context entries (headings and their notes only).
    static func withoutContext(_ outline: String) -> String {
        outline.components(separatedBy: .newlines).map { line in
            line.split(separator: "·", omittingEmptySubsequences: false).map(String.init)
                .filter { !isContext($0.trimmingCharacters(in: .whitespaces)) }.joined(separator: "·")
        }.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.joined(separator: "\n")
    }
    /// Headings text plus a context note as one stored outline. The note is kept to one entry:
    /// line breaks and `·` (the entry separators) become spaces and commas.
    static func compose(headings: String, context: String) -> String {
        let note = context.components(separatedBy: .newlines).joined(separator: " ")
            .replacingOccurrences(of: "·", with: ",").trimmingCharacters(in: .whitespaces)
        let base = withoutContext(headings).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !note.isEmpty else { return base }
        return (base.isEmpty ? "" : base + "\n") + contextHeading + ": " + note
    }
    static let contextLabel = "CONTEXT (the owner's note on these recordings; guidance only, never evidence): "
    /// One input line for the note, escaped like the TEMPLATE line.
    static func contextLine(_ note: String) -> String { contextLabel + escaped(note) }

    /// Case, punctuation and spacing folded: "Follow-ups" and "follow ups" are one heading.
    static func normalized(_ heading: String) -> String {
        let folded = heading.lowercased(with: Locale(identifier: "en_US_POSIX"))
        let kept = folded.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : " " }
        return String(kept).split(separator: " ").joined(separator: " ")
    }

    // MARK: - Request text

    static let promptLabel = "TEMPLATE (the owner's recap headings in order; formatting only, never evidence): "
    /// One input line, escaped like every other context field so it stays one line.
    /// TPLCTX: context entries go on their own CONTEXT line, never in TEMPLATE.
    static func promptLine(_ outline: String) -> String {
        // Byte-identical to before for an outline with no note, so no request or fingerprint moves.
        promptLabel + escaped(context(outline) == nil ? outline : withoutContext(outline))
    }
    static func escaped(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\r", with: "\\r").replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }
    /// The largest line any valid outline can render: every byte escaped to two. Reserved before
    /// windowing whatever the outline, so a longer outline never adds a part, window or call.
    static let allowanceLine = promptLabel + "\n" + contextLabel + String(repeating: "\\\"", count: maxOutlineBytes)

    // MARK: - Storage

    static let tables: [String] = ["recap_template"]

    /// Creates the table and seeds the two permanent rows; freezes the conversation default into
    /// every conversation at creation (a trigger, so splits, imports and replays all freeze).
    /// Day templates are frozen at first day generation (`rollup_input`). `summary.layout` is the
    /// validated section order of one recap; it goes with its summary row (Forget, delete).
    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE recap_template(
              id INTEGER PRIMARY KEY AUTOINCREMENT, uid TEXT NOT NULL UNIQUE,
              name TEXT NOT NULL, outline TEXT NOT NULL,
              default_role TEXT UNIQUE CHECK(default_role IS NULL OR default_role IN ('conversation','day')),
              updated_at INTEGER NOT NULL DEFAULT 0);
            ALTER TABLE conversation ADD COLUMN template_name TEXT;
            ALTER TABLE conversation ADD COLUMN template_outline TEXT;
            ALTER TABLE rollup_input ADD COLUMN template_name TEXT;
            ALTER TABLE rollup_input ADD COLUMN template_outline TEXT;
            ALTER TABLE summary ADD COLUMN layout TEXT;
            """)
        for role in RecapTemplate.Role.allCases {
            try db.execute(sql: "INSERT INTO recap_template(uid,name,outline,default_role) VALUES(?,?,?,?)",
                           arguments: [uid(role), defaultName(role), builtIn(role), role.rawValue])
        }
        // Existing conversations keep NULL (no change_seq tick, no snapshot) and today's rendering
        // until something rebuilds them; a rebuild reads the built-in outline (`conversationOutline`).
        try db.execute(sql: """
            CREATE TRIGGER conversation_template_freeze AFTER INSERT ON conversation WHEN NEW.template_outline IS NULL BEGIN
              UPDATE conversation SET
                template_name=COALESCE((SELECT name FROM recap_template WHERE default_role='conversation'),'\(conversationName)'),
                template_outline=COALESCE((SELECT outline FROM recap_template WHERE default_role='conversation'),'\(conversationOutline)')
              WHERE id=NEW.id;
            END
            """)
        for table in tables {
            for (suffix, action) in [("i", "INSERT"), ("u", "UPDATE"), ("d", "DELETE")] {
                try db.execute(sql: "CREATE TRIGGER \(table)_seq_\(suffix) AFTER \(action) ON \(table) BEGIN UPDATE change_seq SET value=value+1 WHERE id=1; END")
            }
        }
    }

    /// Extend RUL's existing interval table (including its CHECK and change-sequence triggers).
    /// Selection uses the conversation's first retained speech timestamp, never a later edge.
    static func migrateRuleTemplates(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE rule_processing_interval_tplb(
              id INTEGER PRIMARY KEY AUTOINCREMENT, rule_id TEXT NOT NULL,
              start_time INTEGER NOT NULL CHECK(start_time>=0), end_time INTEGER CHECK(end_time>=start_time),
              private_level TEXT CHECK(private_level IN ('noCloudAI','noCloudAIOrClaude')),
              transcriber TEXT, priority INTEGER NOT NULL, until_conversation_end INTEGER NOT NULL DEFAULT 0,
              template_uid TEXT,
              CHECK(private_level IS NOT NULL OR transcriber IS NOT NULL OR template_uid IS NOT NULL));
            INSERT INTO rule_processing_interval_tplb(id,rule_id,start_time,end_time,private_level,transcriber,priority,until_conversation_end)
              SELECT id,rule_id,start_time,end_time,private_level,transcriber,priority,until_conversation_end FROM rule_processing_interval;
            DROP TABLE rule_processing_interval;
            ALTER TABLE rule_processing_interval_tplb RENAME TO rule_processing_interval;
            CREATE INDEX rule_processing_overlap ON rule_processing_interval(start_time,end_time);
            CREATE UNIQUE INDEX rule_processing_open ON rule_processing_interval(rule_id) WHERE end_time IS NULL;
            DROP TRIGGER conversation_template_freeze;
            CREATE TRIGGER conversation_template_freeze AFTER INSERT ON conversation WHEN NEW.template_outline IS NULL BEGIN
              UPDATE conversation SET
                template_name=COALESCE(
                  (SELECT name FROM recap_template WHERE default_role IS NULL AND uid=(
                    SELECT template_uid FROM rule_processing_interval WHERE template_uid IS NOT NULL
                      AND start_time<=NEW.start_time AND (end_time IS NULL OR end_time>NEW.start_time)
                    ORDER BY priority,id LIMIT 1)),
                  (SELECT name FROM recap_template WHERE default_role='conversation'),'\(conversationName)'),
                template_outline=COALESCE(
                  (SELECT outline FROM recap_template WHERE default_role IS NULL AND uid=(
                    SELECT template_uid FROM rule_processing_interval WHERE template_uid IS NOT NULL
                      AND start_time<=NEW.start_time AND (end_time IS NULL OR end_time>NEW.start_time)
                    ORDER BY priority,id LIMIT 1)),
                  (SELECT outline FROM recap_template WHERE default_role='conversation'),'\(conversationOutline)')
              WHERE id=NEW.id;
            END;
            """)
        for (suffix, action) in [("ai", "INSERT"), ("au", "UPDATE"), ("ad", "DELETE")] {
            try db.execute(sql: "CREATE TRIGGER rule_processing_interval_seq_\(suffix) AFTER \(action) ON rule_processing_interval BEGIN UPDATE change_seq SET value=value+1 WHERE id=1; END")
        }
    }

    /// TPL3 is deliberately prospective. Rows already present when this migration lands are not
    /// eligible for an automatic template result. The live conversation builder explicitly marks
    /// new on-device captures; synced, restored, imported, and fixture-created rows retain zero.
    /// Eligibility is consumed at the first final recap even when "No Default" is selected, so
    /// selecting a default later cannot backfill. No device-local conversation id is synced.
    static func migrateManagement(_ db: Database) throws {
        try db.execute(sql: """
            ALTER TABLE recap_template ADD COLUMN list_order INTEGER NOT NULL DEFAULT 0;
            ALTER TABLE recap_template ADD COLUMN write_default INTEGER NOT NULL DEFAULT 0 CHECK(write_default IN (0,1));
            ALTER TABLE conversation ADD COLUMN automatic_template_eligible INTEGER NOT NULL DEFAULT 0 CHECK(automatic_template_eligible IN (0,1));
            ALTER TABLE conversation ADD COLUMN automatic_template_retry_rev INTEGER;
            CREATE UNIQUE INDEX recap_template_write_default ON recap_template(write_default) WHERE write_default=1;
            """)
        let named = try String.fetchAll(db, sql: "SELECT uid FROM recap_template WHERE default_role IS NULL ORDER BY name COLLATE NOCASE,uid")
        for (index, uid) in named.enumerated() {
            try db.execute(sql: "UPDATE recap_template SET list_order=? WHERE uid=?", arguments: [index, uid])
        }
    }

    /// TPL4: A new conversation's recap uses the routine's template, then the chosen default (`write_default`),
    /// then Conversation recap, in that order. Nothing writes a second automatic version.
    /// Only new rows take it (the trigger is AFTER INSERT), so existing recaps keep their format.
    static func migrateDefaultIsTheFormat(_ db: Database) throws {
        try db.execute(sql: """
            DROP TRIGGER IF EXISTS conversation_template_freeze;
            CREATE TRIGGER conversation_template_freeze AFTER INSERT ON conversation WHEN NEW.template_outline IS NULL BEGIN
              UPDATE conversation SET
                template_name=COALESCE(
                  (SELECT name FROM recap_template WHERE default_role IS NULL AND uid=(
                    SELECT template_uid FROM rule_processing_interval WHERE template_uid IS NOT NULL
                      AND start_time<=NEW.start_time AND (end_time IS NULL OR end_time>NEW.start_time)
                    ORDER BY priority,id LIMIT 1)),
                  (SELECT name FROM recap_template WHERE write_default=1),
                  (SELECT name FROM recap_template WHERE default_role='conversation'),'\(conversationName)'),
                template_outline=COALESCE(
                  (SELECT outline FROM recap_template WHERE default_role IS NULL AND uid=(
                    SELECT template_uid FROM rule_processing_interval WHERE template_uid IS NOT NULL
                      AND start_time<=NEW.start_time AND (end_time IS NULL OR end_time>NEW.start_time)
                    ORDER BY priority,id LIMIT 1)),
                  (SELECT outline FROM recap_template WHERE write_default=1),
                  (SELECT outline FROM recap_template WHERE default_role='conversation'),'\(conversationOutline)')
              WHERE id=NEW.id;
            END;
            """)
    }

    /// The conversation's frozen outline; the built-in one for a row with none.
    static func conversationOutline(_ db: Database, id: Int64) throws -> String {
        let stored = try String.fetchOne(db, sql: "SELECT template_outline FROM conversation WHERE id=?", arguments: [id])
        return stored.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 } ?? conversationOutline
    }

    /// The day's nightly outline, copied from the current nightly default at its first generation
    /// and reused by every later refresh and retry of that day. Week rollups have none.
    static func dayOutline(_ db: Database, key: String) throws -> String {
        if let stored = try String.fetchOne(db, sql: "SELECT template_outline FROM rollup_input WHERE scope_key=?", arguments: [key]), !stored.isEmpty {
            return stored
        }
        let current = try Row.fetchOne(db, sql: "SELECT name,outline FROM recap_template WHERE default_role='day'")
        let name: String = current?["name"] ?? nightlyName, outline: String = current?["outline"] ?? nightlyOutline
        try db.execute(sql: "UPDATE rollup_input SET template_name=?, template_outline=? WHERE scope_key=? AND template_outline IS NULL",
                       arguments: [name, outline, key])
        return outline
    }
}

/// The permanent defaults the Settings editor reads and writes. Edits change future selections
/// only: nothing here enqueues a job, bumps a revision or touches a stored recap.
struct RecapTemplateStore {
    enum MutationError: LocalizedError {
        case changed, permanentName
        var errorDescription: String? {
            self == .changed ? "This template changed. Review it again." : "Keep the permanent template's name; edit its outline instead."
        }
    }
    let database: RecapDatabase
    var now: () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }

    func defaults() throws -> [RecapTemplate] {
        try database.queue.read { db in
            try RecapTemplate.Role.allCases.map { role in
                let row = try Row.fetchOne(db, sql: "SELECT uid,name,outline FROM recap_template WHERE default_role=?", arguments: [role.rawValue])
                return RecapTemplate(uid: row?["uid"] ?? RecapTemplates.uid(role), name: row?["name"] ?? RecapTemplates.defaultName(role),
                                     outline: row?["outline"] ?? RecapTemplates.builtIn(role), role: role)
            }
        }
    }

    func template(_ role: RecapTemplate.Role) throws -> RecapTemplate {
        try defaults().first { $0.role == role }!
    }

    /// Validates, then saves the outline exactly as typed.
    func save(_ role: RecapTemplate.Role, outline: String) throws {
        try database.queue.write { db in
            try save(db, uid: RecapTemplates.uid(role), name: RecapTemplates.defaultName(role), outline: outline,
                     creating: try template(db, uid: RecapTemplates.uid(role)) == nil, role: role)
        }
    }

    enum StoreError: Error { case missing, permanent }

    func all() throws -> [RecapTemplate] {
        let permanent = try defaults()
        let named = try database.queue.read { db in
            try Row.fetchAll(db, sql: "SELECT uid,name,outline FROM recap_template WHERE default_role IS NULL ORDER BY list_order,id").map {
                RecapTemplate(uid: $0["uid"], name: $0["name"], outline: $0["outline"], role: nil)
            }
        }
        return permanent + named
    }

    func writeDefault() throws -> RecapTemplate? {
        try database.queue.read { db in
            guard let uid = try String.fetchOne(db, sql: "SELECT uid FROM recap_template WHERE write_default=1") else { return nil }
            return try template(db, uid: uid)
        }
    }

    /// Passing nil is the durable, synced "No Default" choice. Prospective eligibility belongs
    /// to the local conversation row, never to a device-local id on this synced template row.
    func setWriteDefault(_ uid: String?) throws {
        try database.queue.write { db in
            if let uid, try template(db, uid: uid) == nil { throw StoreError.missing }
            try db.execute(sql: "UPDATE recap_template SET write_default=0 WHERE write_default=1")
            if let uid {
                try db.execute(sql: "UPDATE recap_template SET write_default=1 WHERE uid=?", arguments: [uid])
            }
        }
    }

    func moveNamed(fromOffsets: IndexSet, toOffset: Int) throws {
        var named = try all().filter { $0.role == nil }
        let moving = fromOffsets.sorted().map { named[$0] }
        for index in fromOffsets.sorted(by: >) { named.remove(at: index) }
        let removedBefore = fromOffsets.filter { $0 < toOffset }.count
        named.insert(contentsOf: moving, at: min(named.count, toOffset - removedBefore))
        try database.queue.write { db in
            for (index, template) in named.enumerated() {
                try db.execute(sql: "UPDATE recap_template SET list_order=? WHERE uid=?", arguments: [index, template.uid])
            }
        }
    }

    @discardableResult func duplicate(_ template: RecapTemplate) throws -> RecapTemplate {
        try create(name: template.name + " Copy", outline: template.outline)
    }

    @discardableResult
    func create(name: String, outline: String) throws -> RecapTemplate {
        try RecapTemplates.validate(name: name)
        try RecapTemplates.validate(outline: outline)
        let template = RecapTemplate(uid: UUID().uuidString, name: name.trimmingCharacters(in: .whitespacesAndNewlines), outline: outline, role: nil)
        try database.queue.write { db in
            try db.execute(sql: """
                INSERT INTO recap_template(uid,name,outline,updated_at,list_order)
                VALUES(?,?,?,?,COALESCE((SELECT MAX(list_order)+1 FROM recap_template WHERE default_role IS NULL),0))
                """, arguments: [template.uid, template.name, outline, now()])
        }
        return template
    }

    func save(uid: String, name: String, outline: String) throws {
        try RecapTemplates.validate(name: name)
        try RecapTemplates.validate(outline: outline)
        try database.queue.write { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT default_role FROM recap_template WHERE uid=?", arguments: [uid]) else { throw StoreError.missing }
            let role: String? = row["default_role"]
            if let role {
                guard name == RecapTemplate.Role(rawValue: role).map(RecapTemplates.defaultName) else { throw StoreError.permanent }
            }
            try db.execute(sql: "UPDATE recap_template SET name=?,outline=?,updated_at=? WHERE uid=? AND (name IS NOT ? OR outline IS NOT ?)",
                           arguments: [name.trimmingCharacters(in: .whitespacesAndNewlines), outline, now(), uid, name.trimmingCharacters(in: .whitespacesAndNewlines), outline])
        }
    }

    /// One deletion operation also clears phone-local rule references. Historical intervals can
    /// retain the deleted uid: selection deliberately falls back to the conversation default.
    /// The database transaction completes before publishing rule changes to its controller.
    func delete(uid: String, rules: RecordingRuleStore) throws {
        try database.queue.write { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT default_role FROM recap_template WHERE uid=?", arguments: [uid]) else { throw StoreError.missing }
            guard (row["default_role"] as String?) == nil else { throw StoreError.permanent }
            RecapDatabase.checkpointAfterCommit(db)
            try db.execute(sql: "DELETE FROM recap_template WHERE uid=?", arguments: [uid])
        }
        rules.clearRecapTemplate(uid)
    }

    func template(_ db: Database, uid: String) throws -> RecapTemplate? {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM recap_template WHERE uid=?", arguments: [uid]) else { return nil }
        return RecapTemplate(uid: row["uid"], name: row["name"], outline: row["outline"],
                             role: (row["default_role"] as String?).flatMap(RecapTemplate.Role.init(rawValue:)))
    }

    /// Settings and Ask share validation and the same local mutation, within the caller's receipt transaction.
    func save(_ db: Database, uid: String, name: String, outline: String, creating: Bool, role: RecapTemplate.Role? = nil) throws {
        try RecapTemplates.validate(name: name)
        try RecapTemplates.validate(outline: outline)
        let existing = try template(db, uid: uid)
        guard creating ? existing == nil : existing != nil else { throw MutationError.changed }
        if let permanent = existing?.role ?? role, name != RecapTemplates.defaultName(permanent) {
            throw MutationError.permanentName
        }
        if creating {
            try db.execute(sql: "INSERT INTO recap_template(uid,name,outline,default_role,updated_at) VALUES(?,?,?,?,?)",
                           arguments: [uid, name, outline, role?.rawValue, now()])
        } else if existing?.name != name || existing?.outline != outline {
            try db.execute(sql: "UPDATE recap_template SET name=?,outline=?,updated_at=MAX(updated_at+1,?) WHERE uid=?",
                           arguments: [name, outline, now(), uid])
        }
    }

    /// Used to undo a newly created named template; permanent defaults cannot be removed.
    func removeCreated(_ db: Database, uid: String) throws {
        RecapDatabase.checkpointAfterCommit(db)
        try db.execute(sql: "DELETE FROM recap_template WHERE uid=? AND default_role IS NULL", arguments: [uid])
    }

    func reset(_ role: RecapTemplate.Role) throws { try save(role, outline: RecapTemplates.builtIn(role)) }
}

/// The validated order of one recap's items: template headings, each with item uids. Stored
/// beside the summary (`summary.layout`), never in the Claude JSON path.
struct RecapLayout: Codable, Equatable {
    struct Group: Codable, Equatable {
        let heading: String
        let items: [String]
        /// FMT1: the section as prose citing its items as `[[uid]]` (`RecapProse`); absent in older layouts and when the
        /// writer gave none, and then the section is drawn as a list.
        var body: String? = nil
        /// FMT2: `body` with `{voice:…}` tokens where it reads "someone" for a person on a line (`VoiceFill`); absent when
        /// it names no line. `VoiceFill.refresh` draws `body` again from it as voices are named, as it does an item's text.
        var bodyTemplate: String? = nil
    }
    /// LAY1: an item's optional bold lead-in and sub-lines, by item uid.
    struct Note: Codable, Equatable {
        var label: String? = nil
        var subpoints: [String]? = nil
        /// Key details (prompt 33): true for a detail the recap lists under Key details; absent otherwise.
        var key: Bool? = nil
        /// Prompt 34: a key detail's kind (`RecapSignal.detailTypes`), for sorting and agents, never shown; absent otherwise.
        var type: String? = nil
    }
    /// LAY1: the most sections a reply may give (template recaps still use at most
    /// `RecapTemplates.maxHeadings` of them).
    static let maxSections = 8
    /// The heading the model gives side moments; leftovers go before it.
    static let also = "Also"
    let groups: [Group]
    /// LAY1: true when the headings are the model's own (no template); absent in older layouts.
    var auto: Bool? = nil
    var notes: [String: Note]? = nil
    /// Prompt 34: how much the recap matters; absent for older and on-device recaps, which never fold.
    var signal: RecapSignal? = nil

    func encoded() -> String { String(decoding: (try? JSONEncoder().encode(self)) ?? Data("{\"groups\":[]}".utf8), as: UTF8.self) }
    static func decode(_ text: String?) -> RecapLayout? {
        guard let text, let data = text.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(RecapLayout.self, from: data)
    }

    /// Model groups (heading, positions into `uids`) placed in template order. A heading the
    /// template does not name is ignored, an item is placed once (first group wins), positions
    /// out of range or with no retained item are skipped, and everything left goes under Key
    /// points (the template's own, or one added at the end). Empty groups are omitted.
    /// LAY1: with no template headings the model's own headings are kept in its order (at most
    /// `maxSections`, duplicates merged), leftovers go under Key points before a final Also, and
    /// `notes` (by position) carry each placed item's label and sub-lines.
    /// FMT1: `bodies` are each model group's prose by its index in `groups`, citing positions as `[[k]]`. A body that
    /// cites an item with no uid here (not kept, or in another part of a split) is dropped whole, so prose never speaks
    /// for an item the recap does not hold; bodies of groups that land under one heading are joined. FMT2: a body may carry
    /// `{voice:…}` tokens (`ExtractionValidator.sectionBodies`), stored as the group's `bodyTemplate`.
    static func make(headings: [String], groups: [(heading: String, items: [Int])], uids: [String?],
                     notes: [Int: Note] = [:], signal: RecapSignal? = nil, bodies: [Int: String] = [:]) -> RecapLayout {
        let auto = headings.isEmpty
        var titles = headings
        if auto {
            var seen = Set<String>()
            for group in groups {
                let heading = String(group.heading.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars.prefix(RecapTemplates.maxHeadingScalars))
                guard !heading.isEmpty, titles.count < maxSections, seen.insert(RecapTemplates.normalized(heading)).inserted else { continue }
                titles.append(heading)
            }
        }
        let order = titles.map(RecapTemplates.normalized)
        var buckets = [[String]](repeating: [], count: titles.count)
        var placed = Set<String>()
        var kept: [String: Note] = [:]
        for (position, note) in notes where uids.indices.contains(position) {
            guard let uid = uids[position], note.label?.isEmpty == false || note.subpoints?.isEmpty == false || note.key == true else { continue }
            kept[uid] = kept[uid] ?? note
        }
        var prose = [[String]](repeating: [], count: titles.count)
        for (position, group) in groups.enumerated() {
            guard let index = order.firstIndex(of: RecapTemplates.normalized(group.heading)) else { continue }
            if let body = bodies[position], let resolved = RecapProse.resolved(body, uids: uids) { prose[index].append(resolved) }
            for position in group.items where uids.indices.contains(position) {
                guard let uid = uids[position], placed.insert(uid).inserted else { continue }
                buckets[index].append(uid)
            }
        }
        // FMT2: a body may hold `{voice:…}` tokens; it is stored reading "someone" there, with the tokens kept as its template.
        var result = titles.indices.map { index -> Group in
            guard !prose[index].isEmpty else { return Group(heading: titles[index], items: buckets[index]) }
            let template = prose[index].joined(separator: "\n\n")
            let named = !VoiceFill.lines(in: template).isEmpty
            return Group(heading: titles[index], items: buckets[index], body: VoiceFill.render(template) { _ in .someone },
                         bodyTemplate: named ? template : nil)
        }
        // Side moments close the recap, even when a later part's headings came after an earlier "Also".
        if auto, let index = order.firstIndex(of: RecapTemplates.normalized(also)), index != result.count - 1 {
            result.append(result.remove(at: index))
        }
        let placedOrder = result.map { RecapTemplates.normalized($0.heading) }
        let rest = uids.compactMap { $0 }.filter { !placed.contains($0) }
        var seen = Set<String>(), leftovers: [String] = []
        for uid in rest where seen.insert(uid).inserted { leftovers.append(uid) }
        if !leftovers.isEmpty {
            if let index = placedOrder.firstIndex(of: RecapTemplates.normalized(RecapTemplates.keyPoints)) {
                result[index] = Group(heading: result[index].heading, items: result[index].items + leftovers, body: result[index].body,
                                      bodyTemplate: result[index].bodyTemplate)
            } else if auto, let last = placedOrder.indices.last, placedOrder[last] == RecapTemplates.normalized(also) {
                result.insert(Group(heading: RecapTemplates.keyPoints, items: leftovers), at: last)
            } else {
                result.append(Group(heading: RecapTemplates.keyPoints, items: leftovers))
            }
        }
        return RecapLayout(groups: result.filter { !$0.items.isEmpty }, auto: auto ? true : nil, notes: kept.isEmpty ? nil : kept,
                           signal: signal)
    }
}

/// Prompt 34: how much one recap matters to the owner (high, normal or low) and how sure the model was. Written once with
/// the recap and stored in its layout, never shown as a badge. Only a low with high or medium confidence may later fold
/// a conversation on Today (`folds`). Since prompt 47 a commitment no longer lifts a low (QN1).
struct RecapSignal: Codable, Equatable {
    static let levels = ["low", "normal", "high"]
    static let confidences = ["low", "medium", "high"]
    /// Quiet Today: a low rating folds at high or medium confidence, never at low confidence.
    static let foldConfidences = ["high", "medium"]
    /// The same rule over a stored layout column, for queries.
    static func foldsSQL(_ layout: String) -> String {
        "(json_extract(\(layout),'$.signal.level')='low' AND json_extract(\(layout),'$.signal.confidence') IN ("
            + foldConfidences.map { "'\($0)'" }.joined(separator: ",") + "))"
    }
    /// QT2: a short talk with nothing kept also folds, so brief splits do not clutter Today.
    static let briefLength: Int64 = 180_000
    /// Quiet Today over a conversation row `c` and its stored layout: a recap that rated itself clearly noise
    /// (`foldsSQL`), or QT2's brief talk that kept nothing: under `briefLength`, rated by the recap (prompt 34 or later,
    /// so older recaps still never fold) but not high, with no key detail and no current commitment. Its title is
    /// available after opening the quiet line.
    static func quietSQL(conversation c: String, layout: String) -> String {
        "(\(foldsSQL(layout)) OR (\(c).end_time-\(c).start_time<\(briefLength)"
            + " AND json_extract(\(layout),'$.signal.level') IN ('low','normal')"
            + " AND NOT EXISTS(SELECT 1 FROM json_each(\(layout),'$.notes') n WHERE json_extract(n.value,'$.key')=1)"
            + " AND NOT EXISTS(SELECT 1 FROM item i WHERE i.conversation_id=\(c).id AND i.kind='promise' AND i.dup_of IS NULL"
            + " AND i.owner_state!='dropped')))"
    }
    static let detailTypes = ["date", "amount", "decision", "change", "person", "place", "instruction", "other"]
    var level: String
    var confidence: String
    /// The recap rated itself clearly noise: it may fold under the quiet line.
    var folds: Bool { level == "low" && Self.foldConfidences.contains(confidence) }

    /// One recap read in several windows: the highest level any window gave, at the least confidence of the windows
    /// that gave it, so a window that mattered is never outvoted. Nil when no window has a signal.
    static func combined(_ signals: [RecapSignal?]) -> RecapSignal? {
        let present = signals.compactMap { $0 }
        guard let top = present.map({ levels.firstIndex(of: $0.level) ?? 1 }).max() else { return nil }
        let atTop = present.filter { (levels.firstIndex(of: $0.level) ?? 1) == top }
        let confidence = atTop.map { confidences.firstIndex(of: $0.confidence) ?? 0 }.min() ?? 0
        return RecapSignal(level: levels[top], confidence: confidences[confidence])
    }
}
