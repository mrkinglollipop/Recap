import Foundation
import GRDB

/// PT1a: the owner's edits to people and topics, in one place. The People and Topics screens and Claude's
/// `update_person` and `set_topics` (MCP4p) all call these, so both paths write the same rows.
///
/// Owner edits are sticky. A person or topic the owner renamed, merged, pinned or hid is `owner_named`, so a later run
/// never deletes it; a renamed or merged-away name stays as an alias, so a model that says the old name lands on the kept
/// one; a deleted name goes in `entity_block`, so it is not made again; a conversation the owner moved in or out of a
/// topic is recorded in `topic_membership`, which `ProcessingQueue.apply` re-applies after every run.
final class PeopleTopicsStore {
    enum EditError: Error, Equatable {
        case emptyName, isSelf, notFound, sameEntity
        /// The name is already another person's or topic's id.
        case nameTaken(Int64)
    }
    struct PersonRow: Equatable, Identifiable {
        let id: Int64, name: String, aliases: [String], isSelf: Bool, conversations: Int
        /// PRF1: a person or a pet (a pet has no voice).
        var kind: ProfileStore.Kind = .person
        /// PRF1: the current Relationship detail ("Wife"), the owner's first, for the row's second line.
        var relationship: String? = nil
        /// Footnote voices: someone with a voice named in Footnote (`FootnotePeople`).
        var footnote = false
        /// Audit F6: an assistant (Grok, Siri), listed in its own section after Pets.
        var isAssistant = false
        var isPet: Bool { kind == .pet }
    }
    struct TopicRow: Equatable, Identifiable {
        let id: Int64, title: String, aliases: [String], pinned: Bool, hidden: Bool, conversations: Int, lastSeen: Int64?
        var summary: String = ""
        var summaryUpdating: Bool = false
        /// TGRP1: the parent group it is listed under; nil until topics are organized (or for a topic not yet placed).
        var group: String? = nil
    }
    struct ConversationRow: Equatable, Identifiable {
        let id: Int64, title: String, startTime: Int64, endTime: Int64, day: String
        var gist: String = ""
    }

    /// What a merge or a removal needs to put things back.
    struct Undo {
        fileprivate let restore: (Database) throws -> Void
    }

    let database: RecapDatabase
    private let now: () -> Int64
    init(database: RecapDatabase, now: @escaping () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1000).rounded()) }) {
        self.database = database
        self.now = now
    }

    /// The same normalization the processing queue uses for names.
    static func key(_ text: String) -> String {
        let folded = text.lowercased(with: Locale(identifier: "en_US_POSIX"))
        let kept = folded.unicodeScalars.map { CharacterSet.punctuationCharacters.contains($0) || CharacterSet.symbols.contains($0) ? " " : Character($0) }
        return String(kept).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
    private static func clean(_ text: String) -> String { text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
    private static func decode(_ json: String) -> [String] { (try? JSONDecoder().decode([String].self, from: Data(json.utf8))) ?? [] }
    private static func encode(_ list: [String]) -> String { String(decoding: (try? JSONEncoder().encode(list)) ?? Data("[]".utf8), as: UTF8.self) }
    private static func adding(_ names: [String], to aliases: [String], excluding title: String) -> [String] {
        var out = aliases
        var seen = Set(aliases.map(key)); seen.insert(key(title))
        for name in names where !key(name).isEmpty && seen.insert(key(name)).inserted { out.append(name) }
        return out
    }

    /// The extraction sweep (R57 d). Import deletion restricts it to entities its rows supported.
    /// Even dropped or held items count: clearing an owner's item is not part of this cleanup.
    static func removeUnsupported(_ db: Database, people: [Int64]? = nil, topics: [Int64]? = nil) throws {
        let limitToIDs = "AND id IN (SELECT value FROM json_each(?))"
        let peopleFilter = people == nil ? "" : limitToIDs
        let topicFilter = topics == nil ? "" : limitToIDs
        try db.execute(sql: """
            DELETE FROM person WHERE owner_named=0 AND is_self=0
              AND NOT EXISTS(SELECT 1 FROM conversation_person WHERE person_id=person.id)
              AND NOT EXISTS(SELECT 1 FROM item WHERE person_id=person.id)
              AND NOT EXISTS(SELECT 1 FROM job_input WHERE person_id=person.id)
              AND NOT EXISTS(SELECT 1 FROM speaker_turn WHERE person_id=person.id)
              \(peopleFilter)
            """, arguments: StatementArguments(people.map { [ForgetSteps.jsonArray(Set($0))] } ?? []))
        try db.execute(sql: """
            DELETE FROM thread WHERE owner_named=0
              AND NOT EXISTS(SELECT 1 FROM conversation_thread WHERE thread_id=thread.id)
              AND NOT EXISTS(SELECT 1 FROM item WHERE thread_id=thread.id)
              AND NOT EXISTS(SELECT 1 FROM job_input WHERE thread_id=thread.id)
              \(topicFilter)
            """, arguments: StatementArguments(topics.map { [ForgetSteps.jsonArray(Set($0))] } ?? []))
    }

    // MARK: - Reading

    func people() throws -> [PersonRow] {
        try database.queue.read { db in
            try Row.fetchAll(db, sql: """
                SELECT p.id,p.name,p.aliases,p.is_self,p.kind,p.assistant,
                  (SELECT COUNT(*) FROM conversation c WHERE c.state!='merged' AND \(PersonConversationLinks.any())) AS n,
                  (SELECT f.display_value FROM profile_fact f WHERE f.person_id=p.id AND f.field='relationship' AND f.superseded_at IS NULL
                    ORDER BY f.author='owner' DESC,f.updated_at DESC,f.id DESC LIMIT 1) AS relationship,
                  EXISTS(SELECT 1 FROM footnote_link fl WHERE fl.person_id=p.id) AS footnote
                FROM person p WHERE p.owner_named=1
                  OR EXISTS(SELECT 1 FROM conversation_person cp WHERE cp.person_id=p.id)
                  OR EXISTS(SELECT 1 FROM speaker_turn st WHERE st.person_id=p.id AND st.suppressed_profile_id IS NULL)
                  OR EXISTS(SELECT 1 FROM item i WHERE i.person_id=p.id AND i.owner_state != 'dropped' AND i.dup_of IS NULL)
                ORDER BY p.is_self DESC,n DESC,p.name COLLATE NOCASE,p.id
                """).map { PersonRow(id: $0["id"], name: $0["name"], aliases: Self.decode($0["aliases"]), isSelf: $0["is_self"], conversations: $0["n"],
                                     kind: ProfileStore.Kind(rawValue: $0["kind"]) ?? .person, relationship: $0["relationship"],
                                     footnote: $0["footnote"], isAssistant: $0["assistant"]) }
        }
    }

    /// Topics the owner has not hidden, pinned first, then by title. `hidden: true` lists the hidden ones.
    func topics(hidden: Bool = false) throws -> [TopicRow] {
        try database.queue.read { db in
            try Row.fetchAll(db, sql: """
                SELECT t.id,t.title,t.aliases,t.pinned,t.hidden,t.last_seen,t.topic_summary,t.summary_started_at,t.group_name,
                  (SELECT COUNT(*) FROM conversation_thread ct JOIN conversation c ON c.id=ct.conversation_id WHERE ct.thread_id=t.id AND c.state!='merged') AS n
                FROM thread t WHERE t.hidden=?
                  AND (t.owner_named=1 OR EXISTS(SELECT 1 FROM conversation_thread ct WHERE ct.thread_id=t.id)
                    OR EXISTS(SELECT 1 FROM item i WHERE i.thread_id=t.id AND i.owner_state != 'dropped' AND i.dup_of IS NULL))
                ORDER BY t.pinned DESC,t.title COLLATE NOCASE,t.id
                """, arguments: [hidden]).map {
                    TopicRow(id: $0["id"], title: $0["title"], aliases: Self.decode($0["aliases"]), pinned: $0["pinned"], hidden: $0["hidden"], conversations: $0["n"], lastSeen: $0["last_seen"], summary: $0["topic_summary"], summaryUpdating: ($0["summary_started_at"] as Int64?).map { $0 > now() - 1_200_000 } ?? false,
                               group: ($0["group_name"] as String?).map(TopicGroups.clean).flatMap { $0.isEmpty ? nil : $0 })
                }
        }
    }

    func topic(_ id: Int64) throws -> TopicRow? {
        try (topics(hidden: false) + topics(hidden: true)).first { $0.id == id }
    }

    func conversations(person id: Int64) throws -> [ConversationRow] {
        try database.queue.read { db in
            try Self.rows(db, where: "c.state!='merged' AND \(PersonConversationLinks.any(person: String(id)))")
        }
    }
    func conversations(topic id: Int64) throws -> [ConversationRow] { try conversations(link: "conversation_thread", column: "thread_id", id: id) }
    /// The conversations that can be added to a topic: not merged, not background audio, newest first, with whether they are in it.
    func allConversations(excludingTopic id: Int64? = nil) throws -> [ConversationRow] {
        try database.queue.read { db in
            try Self.rows(db, where: "c.state!='merged' AND c.ambient=0" + (id == nil ? "" : " AND c.id NOT IN (SELECT conversation_id FROM conversation_thread WHERE thread_id=\(id!))"))
        }
    }
    /// Conversations that look like they belong in the topic and are not in it yet (the same match a new topic fills itself with).
    func suggestions(forTopic id: Int64) throws -> [ConversationRow] {
        try database.queue.read { db in
            guard let title = try String.fetchOne(db, sql: "SELECT title FROM thread WHERE id=?", arguments: [id]) else { return [] }
            let matches = Set(try Self.matchingConversations(db, title: title))
            let inside = Set(try Int64.fetchAll(db, sql: "SELECT conversation_id FROM conversation_thread WHERE thread_id=?", arguments: [id]))
            return try Self.rows(db, where: "c.state!='merged' AND c.ambient=0").filter { matches.contains($0.id) && !inside.contains($0.id) }
        }
    }
    /// The topics a conversation is in.
    func topics(conversation id: Int64) throws -> [Int64] {
        try database.queue.read { try Int64.fetchAll($0, sql: "SELECT thread_id FROM conversation_thread WHERE conversation_id=? ORDER BY thread_id", arguments: [id]) }
    }

    private func conversations(link: String, column: String, id: Int64) throws -> [ConversationRow] {
        try database.queue.read { db in
            try Self.rows(db, where: "c.state!='merged' AND c.id IN (SELECT conversation_id FROM \(link) WHERE \(column)=\(id))")
        }
    }
    /// One unreadable recap body must never empty a person's or topic's whole list: `json_extract`
    /// fails the entire query on malformed JSON, so a bad body only loses its own title and gist.
    private static func rows(_ db: Database, where clause: String) throws -> [ConversationRow] {
        try Row.fetchAll(db, sql: """
            SELECT c.id,c.start_time,c.end_time,c.day,
                   CASE WHEN json_valid(s.body) THEN json_extract(s.body,'$.title') END AS title,
                   CASE WHEN json_valid(s.body) THEN json_extract(s.body,'$.gist') END AS gist FROM conversation c
            LEFT JOIN summary s ON s.scope='conversation' AND s.scope_key=CAST(c.id AS TEXT)
            WHERE \(clause) ORDER BY c.start_time DESC,c.id DESC
            """).map { ConversationRow(id: $0["id"], title: ($0["title"] as String?) ?? "", startTime: $0["start_time"], endTime: $0["end_time"], day: $0["day"], gist: RecapEmphasis.plain(($0["gist"] as String?) ?? "")) }
    }

    // MARK: - People

    /// A new person the owner added, or the one already by that name.
    @discardableResult func addPerson(name raw: String) throws -> Int64 {
        try database.queue.write { db in try addPerson(db, name: raw) }
    }

    @discardableResult func addPerson(_ db: Database, name raw: String) throws -> Int64 {
        let name = Self.clean(raw)
        guard !Self.key(name).isEmpty else { throw EditError.emptyName }

        if let existing = try Self.person(db, matching: name) {
            try db.execute(sql: "UPDATE person SET owner_named=1 WHERE id=?", arguments: [existing])
            return existing
        }
        try db.execute(sql: "DELETE FROM entity_block WHERE kind='person' AND key=?", arguments: [Self.key(name)])
        try db.execute(sql: "INSERT INTO person(name,owner_named) VALUES(?,1)", arguments: [name])
        return db.lastInsertedRowID

    }

    /// The old name stays as an alias, so the model's later "Daniel" lands on the renamed person.
    func renamePerson(id: Int64, to raw: String) throws {
        try database.queue.write { db in try renamePerson(db, id: id, to: raw) }
    }

    func renamePerson(_ db: Database, id: Int64, to raw: String, speakers: SpeakerStore? = nil) throws {
        let name = Self.clean(raw)
        guard !Self.key(name).isEmpty else { throw EditError.emptyName }

        try (speakers ?? SpeakerStore(database: database, now: now)).changingLabels(db) {
            guard let row = try Row.fetchOne(db, sql: "SELECT name,aliases,is_self FROM person WHERE id=?", arguments: [id]) else { throw EditError.notFound }
            if (row["is_self"] as Bool) { throw EditError.isSelf }
            if let other = try Self.person(db, matching: name), other != id { throw EditError.nameTaken(other) }
            let oldName: String = row["name"]
            var aliases = Self.adding([oldName], to: Self.decode(row["aliases"]), excluding: name)
                .filter { $0 != name }
            // Keep spelling-only edits too, so links in already-written summaries still resolve.
            if oldName != name && !aliases.contains(oldName) { aliases.append(oldName) }
            try db.execute(sql: "UPDATE person SET name=?,aliases=?,owner_named=1 WHERE id=?", arguments: [name, Self.encode(aliases), id])
            try db.execute(sql: "DELETE FROM entity_block WHERE kind='person' AND key=?", arguments: [Self.key(name)])
        }

    }

    /// Claude's `update_person`: the name and the whole alias list.
    func setPerson(id: Int64, name: String?, aliases: [String]?) throws {
        try database.queue.write { db in try setPerson(db, id: id, name: name, aliases: aliases) }
    }

    func setPerson(_ db: Database, id: Int64, name: String?, aliases: [String]?) throws {
        if let name { try renamePerson(db, id: id, to: name) }
        guard let aliases else { return }

        guard let row = try Row.fetchOne(db, sql: "SELECT name,is_self FROM person WHERE id=?", arguments: [id]) else { throw EditError.notFound }
        let kept = Self.adding(aliases.map(Self.clean), to: [], excluding: row["name"])
        try db.execute(sql: "UPDATE person SET aliases=?,owner_named=1 WHERE id=?", arguments: [Self.encode(kept), id])

    }

    /// Everything of `remove` moves to `keep`; its name and aliases become `keep`'s aliases.
    @discardableResult func mergePeople(keep: Int64, remove: Int64) throws -> Undo {
        let undo = try database.queue.write { db in try mergePeople(db, keep: keep, remove: remove) }
        // Footnote voices: a link that moved goes to the server in the next round, before the removed id can be reused.
        ServerProcessingEngine.current?.kick()
        return undo
    }

    @discardableResult func mergePeople(_ db: Database, keep: Int64, remove: Int64) throws -> Undo {
        let before = try PeopleVoiceActionState.capture(db)
        let speakers = SpeakerStore(database: database, now: now)
        try mergePeoplePreservingVoices(db, keep: keep, remove: remove, speakers: speakers)
        let changes = before.changes(to: try PeopleVoiceActionState.capture(db))
        return Undo { db in try self.undoPeopleVoiceAction(db, changes: changes, speakers: speakers) }
    }

    func mergePeopleRows(_ db: Database, keep: Int64, remove: Int64) throws {
        guard keep != remove else { throw EditError.sameEntity }

        guard let kept = try Row.fetchOne(db, sql: "SELECT * FROM person WHERE id=?", arguments: [keep]),
              let gone = try Row.fetchOne(db, sql: "SELECT * FROM person WHERE id=?", arguments: [remove]) else { throw EditError.notFound }
        if (gone["is_self"] as Bool) { throw EditError.isSelf }
        let keptAliases: String = kept["aliases"]
        let goneName: String = gone["name"], goneAliases: String = gone["aliases"]
        let goneLast: Int64? = gone["last_seen"]

        try db.execute(sql: "INSERT OR IGNORE INTO conversation_person(conversation_id,person_id,run_id,owner_added) SELECT conversation_id,?,run_id,owner_added FROM conversation_person WHERE person_id=?", arguments: [keep, remove])
        // PPL4: a link the owner or Claude added stays theirs on the kept person.
        try db.execute(sql: "UPDATE conversation_person SET owner_added=1 WHERE person_id=? AND owner_added=0 AND conversation_id IN (SELECT conversation_id FROM conversation_person WHERE person_id=? AND owner_added=1)", arguments: [keep, remove])
        try db.execute(sql: "DELETE FROM conversation_person WHERE person_id=?", arguments: [remove])
        try db.execute(sql: "UPDATE item SET person_id=? WHERE person_id=?", arguments: [keep, remove])
        for (table, column) in [("job_input", "person_id"), ("ask_exchange_input", "person_id"), ("made_item_input", "person_id"),
                                ("ask_exchange", "scope_person_id"), ("made_item", "origin_person_id")] {
            try db.execute(sql: "UPDATE OR IGNORE \(table) SET \(column)=? WHERE \(column)=?", arguments: [keep, remove])
        }
        let keptName: String = kept["name"]
        var aliases = Self.adding([goneName] + Self.decode(goneAliases), to: Self.decode(keptAliases), excluding: keptName)
        if goneName != keptName && !aliases.contains(goneName) { aliases.append(goneName) }
        try db.execute(sql: "UPDATE person SET aliases=?,owner_named=1,last_seen=MAX(COALESCE(last_seen,0),COALESCE(?,0)) WHERE id=?", arguments: [Self.encode(aliases), goneLast, keep])
        // PRF1: details, sources and the owner's rules join the kept person before the row (and its cascade) goes.
        try ProfileStore.mergeProfiles(db, keep: keep, remove: remove, at: now())
        // PPH1: the kept person's photo choice stays; with none, the removed person's photo comes along.
        try PersonPhotos.merge(db, keep: keep, remove: remove)
        // Footnote voices: a voice named in Footnote follows its person into the kept one.
        try db.execute(sql: "UPDATE footnote_link SET person_id=? WHERE person_id=?", arguments: [keep, remove])
        try db.execute(sql: "DELETE FROM person WHERE id=?", arguments: [remove])
        // VT1 release review L1: person ids can be reused, so a gone person's settled voice questions go with them.
        try db.execute(sql: "DELETE FROM setting WHERE key IN (?,?)", arguments: [SpeakerStore.settledKey(remove), SpeakerStore.namingOffKey(remove)])
        try ProfileSummaries.forget(db, people: [keep, remove])
    }

    func undo(_ undo: Undo) throws { try database.queue.write { try undo.restore($0) } }

    /// The person's name comes off every conversation; the conversations stay. The name is not made again by a later run.
    /// Returns how many conversations it came off.
    @discardableResult func deletePerson(id: Int64) throws -> Int {
        let count = try database.queue.write { try deletePerson($0, id: id) }
        // Cloud stage 1: the person's enrollment recordings went by cascade and queued their forgets; send them now.
        ServerProcessingEngine.current?.forgetQueued()
        return count
    }

    /// The People screen's Delete: the same byte-exact receipt Ask's delete uses, so Undo brings back the
    /// person with their voice profile, samples, tags and links. A plain delete wiped the voice for good.
    @discardableResult func deletePeople(ids: [Int64]) throws -> Undo {
        let undo = try database.queue.write { db -> Undo in
            var plans: [PersonDeletion] = []
            for id in ids {
                var plan = try Self.planPersonDeletion(db, id: id)
                try applyPersonDeletion(db, plan: &plan)
                plans.append(plan)
            }
            return Undo { db in for plan in plans.reversed() { try self.undoPersonDeletion(db, plan: plan) } }
        }
        // Cloud stage 1: the people's enrollment recordings went by cascade and queued their forgets; send them now.
        ServerProcessingEngine.current?.forgetQueued()
        return undo
    }

    func deletePerson(_ db: Database, id: Int64) throws -> Int {
        RecapDatabase.checkpointAfterCommit(db)
        guard let row = try Row.fetchOne(db, sql: "SELECT name,aliases,is_self FROM person WHERE id=?", arguments: [id]) else { throw EditError.notFound }
        if (row["is_self"] as Bool) { throw EditError.isSelf }
        let count = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM conversation_person WHERE person_id=?", arguments: [id]) ?? 0
        try db.execute(sql: "DELETE FROM conversation_person WHERE person_id=?", arguments: [id])
        try db.execute(sql: "UPDATE item SET person_id=NULL WHERE person_id=?", arguments: [id])
        try db.execute(sql: "DELETE FROM person WHERE id=?", arguments: [id])
        try db.execute(sql: "DELETE FROM setting WHERE key IN (?,?)", arguments: [SpeakerStore.settledKey(id), SpeakerStore.namingOffKey(id)])
        try ProfileSummaries.forget(db, people: [id])
        for name in [row["name"] as String] + Self.decode(row["aliases"]) where !Self.key(name).isEmpty {
            try db.execute(sql: "INSERT OR IGNORE INTO entity_block(kind,key) VALUES('person',?)", arguments: [Self.key(name)])
        }
        return count
    }


    // MARK: - Topics

    /// A topic the owner made. It starts with the past conversations that match its words.
    @discardableResult func createTopic(title raw: String) throws -> Int64 {
        return try database.queue.write { db in try createTopic(db, title: raw) }
    }

    @discardableResult func createTopic(_ db: Database, title raw: String) throws -> Int64 {
        let title = Self.clean(raw)
        guard !Self.key(title).isEmpty else { throw EditError.emptyName }

        if let existing = try Self.topic(db, matching: title) {
            try db.execute(sql: "UPDATE thread SET owner_named=1,hidden=0 WHERE id=?", arguments: [existing])
            return existing
        }
        try db.execute(sql: "DELETE FROM entity_block WHERE kind='topic' AND key=?", arguments: [Self.key(title)])
        try db.execute(sql: "INSERT INTO thread(title,owner_named) VALUES(?,1)", arguments: [title])
        let id = db.lastInsertedRowID
        let run = try Self.ownerRun(db, at: now())
        for conversation in try Self.matchingConversations(db, title: title) {
            try Self.put(db, conversation: conversation, topic: id, state: "in", run: run, at: now())
        }
        if let last = try Int64.fetchOne(db, sql: "SELECT MAX(c.end_time) FROM conversation_thread ct JOIN conversation c ON c.id=ct.conversation_id WHERE ct.thread_id=?", arguments: [id]) {
            try db.execute(sql: "UPDATE thread SET last_seen=? WHERE id=?", arguments: [last, id])
        }
        return id
    }

    func renameTopic(id: Int64, to raw: String) throws {
        try database.queue.write { db in try renameTopic(db, id: id, to: raw) }
    }

    func renameTopic(_ db: Database, id: Int64, to raw: String) throws {
        let title = Self.clean(raw)
        guard !Self.key(title).isEmpty else { throw EditError.emptyName }

        guard let row = try Row.fetchOne(db, sql: "SELECT title,aliases FROM thread WHERE id=?", arguments: [id]) else { throw EditError.notFound }
        if let other = try Self.topic(db, matching: title), other != id { throw EditError.nameTaken(other) }
        let oldTitle: String = row["title"]
        var aliases = Self.adding([oldTitle], to: Self.decode(row["aliases"]), excluding: title)
        // Even a change of case or punctuation keeps the exact earlier title, as a person rename does.
        if oldTitle != title && !aliases.contains(oldTitle) { aliases.append(oldTitle) }
        try db.execute(sql: "UPDATE thread SET title=?,aliases=?,owner_named=1 WHERE id=?", arguments: [title, Self.encode(aliases), id])
        try db.execute(sql: "DELETE FROM entity_block WHERE kind='topic' AND key=?", arguments: [Self.key(title)])
    }

    func setPinned(id: Int64, _ pinned: Bool) throws {
        try database.queue.write { db in try setPinned(db, id: id, pinned) }
    }

    func setPinned(_ db: Database, id: Int64, _ pinned: Bool) throws {

        guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM thread WHERE id=?)", arguments: [id]) == true else { throw EditError.notFound }
        try db.execute(sql: "UPDATE thread SET pinned=?,owner_named=1 WHERE id=?", arguments: [pinned, id])
    }

    /// Hidden: the app stops suggesting the topic to the model and drops it when a run proposes it, until it is shown again.
    func setHidden(id: Int64, _ hidden: Bool) throws {
        try database.queue.write { db in try setHidden(db, id: id, hidden) }
    }

    func setHidden(_ db: Database, id: Int64, _ hidden: Bool) throws {

        guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM thread WHERE id=?)", arguments: [id]) == true else { throw EditError.notFound }
        try db.execute(sql: "UPDATE thread SET hidden=?,pinned=CASE WHEN ? THEN 0 ELSE pinned END,owner_named=1 WHERE id=?", arguments: [hidden, hidden, id])
        // A hidden topic is not offered to a run again, so the conversations it has now stay as the owner's.
        if hidden { try db.execute(sql: "INSERT OR IGNORE INTO topic_membership(conversation_id,thread_id,state,at) SELECT conversation_id,thread_id,'in',? FROM conversation_thread WHERE thread_id=?", arguments: [now(), id]) }
    }

    @discardableResult func mergeTopics(keep: Int64, remove: Int64) throws -> Undo {
        return try database.queue.write { db in try mergeTopics(db, keep: keep, remove: remove) }
    }

    @discardableResult func mergeTopics(_ db: Database, keep: Int64, remove: Int64) throws -> Undo {
        guard keep != remove else { throw EditError.sameEntity }

        guard let kept = try Row.fetchOne(db, sql: "SELECT * FROM thread WHERE id=?", arguments: [keep]),
              let gone = try Row.fetchOne(db, sql: "SELECT * FROM thread WHERE id=?", arguments: [remove]) else { throw EditError.notFound }
        let links = try Row.fetchAll(db, sql: "SELECT conversation_id,run_id FROM conversation_thread WHERE thread_id=?", arguments: [remove])
            .map { (conversation: $0["conversation_id"] as Int64, run: $0["run_id"] as Int64) }
        let memberships = try Row.fetchAll(db, sql: "SELECT conversation_id,state,at FROM topic_membership WHERE thread_id=?", arguments: [remove])
            .map { (conversation: $0["conversation_id"] as Int64, state: $0["state"] as String, at: $0["at"] as Int64) }
        let items = try Int64.fetchAll(db, sql: "SELECT id FROM item WHERE thread_id=?", arguments: [remove])
        let keptAliases: String = kept["aliases"], keptOwned: Bool = kept["owner_named"], keptPinned: Bool = kept["pinned"]
        let keptLast: Int64? = kept["last_seen"]
        let goneTitle: String = gone["title"], goneAliases: String = gone["aliases"], goneRun: Int64? = gone["run_id"], goneLast: Int64? = gone["last_seen"]
        let goneSummary: String = gone["topic_summary"]
        let goneGroup: String? = gone["group_name"], goneGroupOwner: Bool = gone["group_owner"]
        let gonePinned: Bool = gone["pinned"], goneHidden: Bool = gone["hidden"], goneOwned: Bool = gone["owner_named"]
        let keptLinked = Set(try Int64.fetchAll(db, sql: "SELECT conversation_id FROM conversation_thread WHERE thread_id=?", arguments: [keep]))

        try db.execute(sql: "INSERT OR IGNORE INTO conversation_thread(conversation_id,thread_id,run_id) SELECT conversation_id,?,run_id FROM conversation_thread WHERE thread_id=?", arguments: [keep, remove])
        try db.execute(sql: "DELETE FROM conversation_thread WHERE thread_id=?", arguments: [remove])
        // What the owner moved in or out of the merged-away topic carries over to the kept one.
        try db.execute(sql: "INSERT OR IGNORE INTO topic_membership(conversation_id,thread_id,state,at) SELECT conversation_id,?,state,at FROM topic_membership WHERE thread_id=?", arguments: [keep, remove])
        try db.execute(sql: "DELETE FROM topic_membership WHERE thread_id=?", arguments: [remove])
        try db.execute(sql: "UPDATE item SET thread_id=? WHERE thread_id=?", arguments: [keep, remove])
        for (table, column) in [("job_input", "thread_id"), ("ask_exchange_input", "topic_id"), ("made_item_input", "topic_id"),
                                ("ask_exchange", "scope_topic_id"), ("made_item", "origin_topic_id")] {
            try db.execute(sql: "UPDATE OR IGNORE \(table) SET \(column)=? WHERE \(column)=?", arguments: [keep, remove])
        }
        let aliases = Self.adding([goneTitle] + Self.decode(goneAliases), to: Self.decode(keptAliases), excluding: kept["title"])
        try db.execute(sql: "UPDATE thread SET aliases=?,owner_named=1,pinned=?,last_seen=MAX(COALESCE(last_seen,0),COALESCE(?,0)) WHERE id=?",
                       arguments: [Self.encode(aliases), keptPinned || gonePinned, goneLast, keep])
        try db.execute(sql: "DELETE FROM thread WHERE id=?", arguments: [remove])
        return Undo { db in
            try db.execute(sql: "INSERT INTO thread(id,title,owner_named,run_id,last_seen,pinned,hidden,aliases) VALUES(?,?,?,?,?,?,?,?)", arguments: [remove, goneTitle, goneOwned, goneRun, goneLast, gonePinned, goneHidden, goneAliases])
            try db.execute(sql: "UPDATE thread SET topic_summary=?,group_name=?,group_owner=? WHERE id=?", arguments: [goneSummary, goneGroup, goneGroupOwner, remove])
            for link in links {
                try db.execute(sql: "INSERT OR IGNORE INTO conversation_thread(conversation_id,thread_id,run_id) VALUES(?,?,?)", arguments: [link.conversation, remove, link.run])
                if !keptLinked.contains(link.conversation) { try db.execute(sql: "DELETE FROM conversation_thread WHERE conversation_id=? AND thread_id=?", arguments: [link.conversation, keep]) }
            }
            for m in memberships {
                try db.execute(sql: "INSERT OR REPLACE INTO topic_membership(conversation_id,thread_id,state,at) VALUES(?,?,?,?)", arguments: [m.conversation, remove, m.state, m.at])
                try db.execute(sql: "DELETE FROM topic_membership WHERE conversation_id=? AND thread_id=? AND at=? AND state=?", arguments: [m.conversation, keep, m.at, m.state])
            }
            for item in items { try db.execute(sql: "UPDATE item SET thread_id=? WHERE id=?", arguments: [remove, item]) }
            try db.execute(sql: "UPDATE thread SET aliases=?,owner_named=?,pinned=?,last_seen=? WHERE id=?", arguments: [keptAliases, keptOwned, keptPinned, keptLast, keep])
        }
    }

    /// The topic goes; its conversations stay. The title is not suggested again by a later run.
    @discardableResult func deleteTopic(id: Int64) throws -> Int {
        return try database.queue.write { db in try deleteTopic(db, id: id) }
    }

    @discardableResult func deleteTopic(_ db: Database, id: Int64) throws -> Int {
        RecapDatabase.checkpointAfterCommit(db)

        guard let row = try Row.fetchOne(db, sql: "SELECT title,aliases FROM thread WHERE id=?", arguments: [id]) else { throw EditError.notFound }
        let count = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM conversation_thread WHERE thread_id=?", arguments: [id]) ?? 0
        try db.execute(sql: "DELETE FROM conversation_thread WHERE thread_id=?", arguments: [id])
        try db.execute(sql: "UPDATE item SET thread_id=NULL WHERE thread_id=?", arguments: [id])
        try db.execute(sql: "DELETE FROM thread WHERE id=?", arguments: [id])
        for title in [row["title"] as String] + Self.decode(row["aliases"]) where !Self.key(title).isEmpty {
            try db.execute(sql: "INSERT OR IGNORE INTO entity_block(kind,key) VALUES('topic',?)", arguments: [Self.key(title)])
        }
        return count
    }

    // MARK: - Moving a conversation

    func add(conversation: Int64, toTopic topic: Int64) throws {
        try database.queue.write { db in try add(db, conversation: conversation, toTopic: topic) }
    }

    func add(_ db: Database, conversation: Int64, toTopic topic: Int64) throws {

        try Self.requireBoth(db, conversation: conversation, topic: topic)
        try Self.put(db, conversation: conversation, topic: topic, state: "in", run: try Self.ownerRun(db, at: now()), at: now())
        try db.execute(sql: "UPDATE thread SET owner_named=1,last_seen=MAX(COALESCE(last_seen,0),(SELECT end_time FROM conversation WHERE id=?)) WHERE id=?", arguments: [conversation, topic])
    }

    /// A filing routine's Add Topic (`RoutineFiling`): the same link an owner's move makes, stamped `at` so Undo can
    /// take back exactly this one.
    static func routineAdd(_ db: Database, conversation: Int64, toTopic topic: Int64, at: Int64) throws {
        try requireBoth(db, conversation: conversation, topic: topic)
        try put(db, conversation: conversation, topic: topic, state: "in", run: try ownerRun(db, at: at), at: at)
    }

    @discardableResult func remove(conversation: Int64, fromTopic topic: Int64) throws -> Undo {
        return try database.queue.write { db in try remove(db, conversation: conversation, fromTopic: topic) }
    }

    @discardableResult func remove(_ db: Database, conversation: Int64, fromTopic topic: Int64) throws -> Undo {
        try Self.requireBoth(db, conversation: conversation, topic: topic)
        let run = try Int64.fetchOne(db, sql: "SELECT run_id FROM conversation_thread WHERE conversation_id=? AND thread_id=?", arguments: [conversation, topic])
        let before = try Row.fetchOne(db, sql: "SELECT state,at FROM topic_membership WHERE conversation_id=? AND thread_id=?", arguments: [conversation, topic])
        let items = try Int64.fetchAll(db, sql: "SELECT id FROM item WHERE conversation_id=? AND thread_id=?", arguments: [conversation, topic])
        try Self.put(db, conversation: conversation, topic: topic, state: "out", run: nil, at: now())
        try db.execute(sql: "UPDATE thread SET owner_named=1 WHERE id=?", arguments: [topic])
        return Undo { db in
            try db.execute(sql: "DELETE FROM topic_membership WHERE conversation_id=? AND thread_id=?", arguments: [conversation, topic])
            if let before { try db.execute(sql: "INSERT INTO topic_membership(conversation_id,thread_id,state,at) VALUES(?,?,?,?)", arguments: [conversation, topic, before["state"] as String, before["at"] as Int64]) }
            if let run { try db.execute(sql: "INSERT OR IGNORE INTO conversation_thread(conversation_id,thread_id,run_id) VALUES(?,?,?)", arguments: [conversation, topic, run]) }
            for item in items { try db.execute(sql: "UPDATE item SET thread_id=? WHERE id=?", arguments: [topic, item]) }
        }
    }

    /// Claude's `set_topics`: the conversation ends up in exactly these topics.
    func setTopics(conversation: Int64, to topics: [Int64]) throws {
        let wanted = Set(topics)
        let current = Set(try self.topics(conversation: conversation))
        for topic in wanted.subtracting(current).sorted() { try add(conversation: conversation, toTopic: topic) }
        for topic in current.subtracting(wanted).sorted() { try remove(conversation: conversation, fromTopic: topic) }
    }

    // MARK: - Apply's side

    /// Called by `ProcessingQueue.apply` in its transaction, after a run's links are written: puts back every move the
    /// owner made on this conversation, so a rerun cannot undo it.
    static func reapplyMembership(_ db: Database, conversation: Int64, run: Int64) throws {
        for row in try Row.fetchAll(db, sql: "SELECT thread_id,state FROM topic_membership WHERE conversation_id=?", arguments: [conversation]) {
            let topic: Int64 = row["thread_id"]
            if (row["state"] as String) == "in" {
                try db.execute(sql: "INSERT OR IGNORE INTO conversation_thread(conversation_id,thread_id,run_id) VALUES(?,?,?)", arguments: [conversation, topic, run])
            } else {
                try db.execute(sql: "DELETE FROM conversation_thread WHERE conversation_id=? AND thread_id=?", arguments: [conversation, topic])
                try db.execute(sql: "UPDATE item SET thread_id=NULL WHERE conversation_id=? AND thread_id=?", arguments: [conversation, topic])
            }
        }
    }

    /// The person a model's new name means: an existing one by name or alias, or nil.
    static func person(_ db: Database, matching name: String) throws -> Int64? {
        let wanted = key(name)
        for row in try Row.fetchAll(db, sql: "SELECT id,name,aliases FROM person ORDER BY owner_named DESC,id")
        where key(row["name"]) == wanted || decode(row["aliases"]).contains(where: { key($0) == wanted }) { return row["id"] }
        return nil
    }
    /// The topic a model's new title means: an existing one by title or alias, or nil.
    /// `ownerChoicesOnly`: a topic the owner made, renamed, pinned or hid, or any earlier title of one; a run's own topic of the
    /// same title does not count, so ordinary runs keep creating topics as before.
    /// `busiestFirst` (TOP1): among same-title topics, the one with the most conversations wins, so a reused title files
    /// under the shared topic rather than an older one-off copy.
    static func topic(_ db: Database, matching title: String, ownerChoicesOnly: Bool = false, busiestFirst: Bool = false) throws -> Int64? {
        let wanted = key(title)
        let busiest = busiestFirst ? "(SELECT COUNT(*) FROM conversation_thread ct WHERE ct.thread_id=thread.id) DESC," : ""
        for row in try Row.fetchAll(db, sql: "SELECT id,title,aliases,owner_named FROM thread ORDER BY owner_named DESC,\(busiest)id") {
            if decode(row["aliases"]).contains(where: { key($0) == wanted }) { return row["id"] }
            if key(row["title"]) == wanted, !ownerChoicesOnly || (row["owner_named"] as Bool) { return row["id"] }
        }
        return nil
    }
    static func isBlocked(_ db: Database, kind: String, name: String) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM entity_block WHERE kind=? AND key=?)", arguments: [kind, key(name)]) == true
    }

    // MARK: - Internals

    private static func requireBoth(_ db: Database, conversation: Int64, topic: Int64) throws {
        guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM conversation WHERE id=? AND state!='merged')", arguments: [conversation]) == true,
              try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM thread WHERE id=?)", arguments: [topic]) == true else { throw EditError.notFound }
    }

    /// One link and its record of the owner's choice.
    private static func put(_ db: Database, conversation: Int64, topic: Int64, state: String, run: Int64?, at: Int64) throws {
        try db.execute(sql: "INSERT OR REPLACE INTO topic_membership(conversation_id,thread_id,state,at) VALUES(?,?,?,?)", arguments: [conversation, topic, state, at])
        if state == "in", let run {
            try db.execute(sql: "INSERT OR IGNORE INTO conversation_thread(conversation_id,thread_id,run_id) VALUES(?,?,?)", arguments: [conversation, topic, run])
        } else if state == "out" {
            try db.execute(sql: "DELETE FROM conversation_thread WHERE conversation_id=? AND thread_id=?", arguments: [conversation, topic])
            try db.execute(sql: "UPDATE item SET thread_id=NULL WHERE conversation_id=? AND thread_id=?", arguments: [conversation, topic])
        }
    }

    /// The run owner-made links hang on (`conversation_thread.run_id` is required).
    private static func ownerRun(_ db: Database, at: Int64) throws -> Int64 {
        if let id = try Int64.fetchOne(db, sql: "SELECT id FROM run WHERE kind='journal_replay' AND target='owner-edit' ORDER BY id LIMIT 1") { return id }
        try db.execute(sql: """
            INSERT INTO run(job_id,kind,target,input_rev,provider,model,prompt_version,schema_version,effort,origin,via_batch,applied,finished_at)
            VALUES(NULL,'journal_replay','owner-edit',0,'journal','owner',0,0,'','journal',0,1,?)
            """, arguments: [at])
        return db.lastInsertedRowID
    }

    private static let stopwords: Set<String> = ["the", "and", "for", "with", "about", "from", "that", "this", "our", "your", "are", "was", "new"]

    /// Past conversations whose title, gist or items hold every word of the topic's title.
    static func matchingConversations(_ db: Database, title: String) throws -> [Int64] {
        let words = key(title).split(separator: " ").map(String.init).filter { $0.count > 2 && !stopwords.contains($0) }
        let needles = words.isEmpty ? [key(title)] : words
        var matches: [Int64] = []
        for row in try Row.fetchAll(db, sql: """
            SELECT c.id,COALESCE(json_extract(s.body,'$.title'),'') AS title,COALESCE(json_extract(s.body,'$.gist'),'') AS gist,
              COALESCE((SELECT group_concat(i.text,' ') FROM item i WHERE i.conversation_id=c.id AND i.owner_state!='dropped'),'') AS items
            FROM conversation c LEFT JOIN summary s ON s.scope='conversation' AND s.scope_key=CAST(c.id AS TEXT)
            WHERE c.state!='merged' AND c.ambient=0 ORDER BY c.id
            """) {
            let haystack = key((row["title"] as String) + " " + (row["gist"] as String) + " " + (row["items"] as String))
            let tokens = Set(haystack.split(separator: " ").map(String.init))
            // A word matches itself and its plural ("bed" in "beds").
            if needles.allSatisfy({ n in tokens.contains(n) || tokens.contains(n + "s") || (n.hasSuffix("s") && tokens.contains(String(n.dropLast()))) }) { matches.append(row["id"]) }
        }
        return matches
    }
}

// MARK: - TGRP1 topic groups

extension PeopleTopicsStore {
    private typealias GroupState = (id: Int64, name: String?, owner: Bool)
    private static func groupStates(_ db: Database, where clause: String = "1", _ arguments: StatementArguments = []) throws -> [GroupState] {
        try Row.fetchAll(db, sql: "SELECT id,group_name,group_owner FROM thread WHERE \(clause)", arguments: arguments)
            .map { (id: $0["id"], name: $0["group_name"], owner: $0["group_owner"]) }
    }
    /// Puts back exactly the group fields it captured; a topic deleted since stays deleted.
    private static func restoring(_ states: [GroupState]) -> Undo {
        Undo { db in
            for state in states {
                try db.execute(sql: "UPDATE thread SET group_name=?,group_owner=? WHERE id=?", arguments: [state.name, state.owner, state.id])
            }
        }
    }

    /// The group names in use, in list order (Other last).
    func topicGroups() throws -> [String] {
        try database.queue.read { db in
            let names = try String.fetchAll(db, sql: "SELECT DISTINCT group_name FROM thread WHERE hidden=0 AND group_name IS NOT NULL")
            return TopicGroups.ordered(names.map(TopicGroups.clean).filter { !$0.isEmpty })
        }
    }

    /// Applies a Reorganize the owner accepted. Topics the owner placed by hand keep their group; a topic made while the
    /// preview was open stays ungrouped until it is placed. Undo puts every topic's previous group back.
    @discardableResult func applyGroups(_ proposal: TopicGroupProposal) throws -> Undo {
        try database.queue.write { db in
            let before = try Self.groupStates(db)
            for group in proposal.groups {
                let name = TopicGroups.clean(group.name)
                guard !name.isEmpty else { continue }
                for id in group.topics {
                    try db.execute(sql: "UPDATE thread SET group_name=? WHERE id=? AND group_owner=0", arguments: [name, id])
                }
            }
            return Self.restoring(before)
        }
    }

    /// The owner moved topics: they stay in that group through every later Reorganize.
    @discardableResult func moveTopics(_ ids: [Int64], toGroup raw: String) throws -> Undo {
        let name = TopicGroups.clean(raw)
        guard !name.isEmpty else { throw EditError.emptyName }
        guard !ids.isEmpty else { throw EditError.notFound }
        return try database.queue.write { db in
            let list = ids.map { _ in "?" }.joined(separator: ",")
            let before = try Self.groupStates(db, where: "id IN (\(list))", StatementArguments(ids))
            guard !before.isEmpty else { throw EditError.notFound }
            try db.execute(sql: "UPDATE thread SET group_name=?,group_owner=1 WHERE id IN (\(list))", arguments: StatementArguments([name as DatabaseValueConvertible] + ids.map { $0 as DatabaseValueConvertible }))
            return Self.restoring(before)
        }
    }

    /// Renaming a group is the owner choosing it, so its topics stay in it through later Reorganizes. Renaming onto an
    /// existing group's name joins the two.
    @discardableResult func renameGroup(_ old: String, to raw: String) throws -> Undo {
        let name = TopicGroups.clean(raw)
        guard !name.isEmpty else { throw EditError.emptyName }
        return try database.queue.write { db in
            let before = try Self.groupStates(db, where: "group_name=? COLLATE NOCASE", [old])
            guard !before.isEmpty else { throw EditError.notFound }
            try db.execute(sql: "UPDATE thread SET group_name=?,group_owner=1 WHERE group_name=? COLLATE NOCASE", arguments: [name, old])
            return Self.restoring(before)
        }
    }

    /// Places topics that have no group yet, once some topics have one: on the phone, no AI call. Returns how many moved.
    /// `placer` is read only when there is something to place, so the embedding loads only then.
    @discardableResult func placeUngroupedTopics(using placer: @autoclosure () -> TopicGroupPlacer?) throws -> Int {
        let (waiting, members): ([(Int64, String)], [String: [String]]) = try database.queue.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT id,title,group_name FROM thread WHERE hidden=0")
            var waiting: [(Int64, String)] = [], members: [String: [String]] = [:]
            for row in rows {
                if let group = (row["group_name"] as String?).map(TopicGroups.clean), !group.isEmpty {
                    members[group, default: []].append(row["title"])
                } else {
                    waiting.append((row["id"], row["title"]))
                }
            }
            return (waiting, members)
        }
        guard !waiting.isEmpty, !members.isEmpty, let placer = placer() else { return 0 }
        let placements = waiting.map { ($0.0, placer.group(for: $0.1, among: members)) }
        return try database.queue.write { db in
            var moved = 0
            for (id, group) in placements {
                try db.execute(sql: "UPDATE thread SET group_name=? WHERE id=? AND group_name IS NULL", arguments: [group, id])
                moved += db.changesCount
            }
            return moved
        }
    }
}
