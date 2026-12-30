import Foundation
import GRDB

extension SpeakerStore {
    /// Only the turns the owner explicitly edited may buy another extraction. A rematch or
    /// current-name change elsewhere updates display locally, without changing transcript_rev.
    func changingLabels<T>(_ db: Database, paidTurnIDs: [Int64] = [], _ edit: () throws -> T) throws -> T {
        try assignPendingClusters(db)
        let edited = Set(paidTurnIDs)
        var before: [Int64: [Int64: String]] = [:]
        if !edited.isEmpty {
            // DB1: find the edited turns' conversations from their own spans/import lanes instead of
            // scanning every conversation in the library (the old whole-history pass held the write for 39 s).
            let ids = Array(edited)
            let editedTurns = try stride(from: 0, to: ids.count, by: 500).flatMap { start in
                try turns(db, ids: Array(ids[start..<min(start + 500, ids.count)]))
            }
            var candidates = Set<Int64>()
            for t in editedTurns {
                candidates.formUnion(try Int64.fetchAll(db, sql: """
                    SELECT c.id FROM conversation c JOIN segment s ON s.id=?
                    WHERE c.state!='merged' AND ((c.import_id IS NULL AND s.import_id IS NULL AND c.start_time<? AND c.end_time>=?)
                      OR (c.import_id IS NOT NULL AND c.import_id=s.import_id))
                    """, arguments: [t.segmentID, t.end, t.start]))
            }
            for id in candidates {
                let members = try turns(db, conversationID: id)
                guard members.contains(where: { edited.contains($0.id) }) else { continue }
                before[id] = try voiceIdentities(db, turns: members)
            }
        }
        // PRF1: a label edit can relabel conversations it never named (a rematch after a tag, a cluster carry-over),
        // so profile learning watches every speaker turn and voice disposition the edit touches, not only the paid turns.
        let learning = try LearningRelabels(db)
        defer { learning?.drop(db) }
        let result = try edit()
        var relabeled = Set<Int64>()
        for (id, identities) in before {
            let after = try voiceIdentities(db, turns: turns(db, conversationID: id))
            let nonPersonRemoved = edited.contains {
                identities[$0]?.hasPrefix("non_person/") == true && after[$0]?.hasPrefix("non_person/") != true
            }
            // Removing the signal is an explicit owner decision. It must reveal a card hidden
            // solely by that signal even though write-once recaps no longer re-extract here.
            // Only when no tagged voice is left, and never over the owner's own Hide.
            if nonPersonRemoved, !after.values.contains(where: { $0.hasPrefix("non_person/") }) {
                try db.execute(sql: """
                    UPDATE conversation SET ambient=0,hidden_reason=NULL WHERE id=?
                      AND NOT EXISTS(SELECT 1 FROM conversation_adjustment a WHERE a.kind='ambient' AND a.origin='manual'
                        AND a.undone_at IS NULL AND a.value=1
                        AND \(ConversationRules.ambientCovers("conversation.start_time", decision: "a"))
                        AND a.id=(SELECT MAX(b.id) FROM conversation_adjustment b WHERE b.kind='ambient' AND b.origin='manual'
                          AND b.undone_at IS NULL AND \(ConversationRules.ambientCovers("conversation.start_time", decision: "b"))))
                    """, arguments: [id])
            }
            // Naming, confirming or correcting a voice changes speaker labels only. Only Redo, Combine and Separate
            // rewrite a recap. Labels resolve live in the transcript.
            // PRF1: profile details learned under the old labels may name the wrong speaker, so the conversation's
            // learning is invalidated and read again (the recap is untouched). PRF3: only when that can be so.
            if try Self.relearns(db, before: identities, after: after) { relabeled.insert(id) }
        }
        if let learning {
            let dispositions = try learning.dispositionsBefore(db, current: dispositionProfiles(db))
            for id in try learning.conversations(db) where before[id] == nil {
                let current = try turns(db, conversationID: id)
                let after = try voiceIdentities(db, turns: current)
                let earlier = try voiceIdentities(db, turns: learning.turnsBefore(db, conversationID: id, current: current),
                                                  dispositions: dispositions)
                if try Self.relearns(db, before: earlier, after: after) { relabeled.insert(id) }
            }
        }
        // Only marked stale here: the sources themselves go in the next `reconcile`, in its own transaction. Deleting
        // them inside the edit put them in the edit's Undo receipt, and Undo then refused (their learning run was gone).
        for id in relabeled.sorted() { try ProfileLearning.markRelabeled(db, conversationID: id) }
        // TODO(PPL2): summaries linked to people must resolve their current display names locally.
        return result
    }

    /// PRF3: a relabel buys a new read only when a learned detail may now name the wrong person: a voice for
    /// a person still on file becomes someone or something else. A first name (unknown or Voice N becoming a
    /// person) or a merge that moves the person's details takes nothing back. Naming one voice relabels every
    /// conversation it speaks in; re-reading each would risk re-reading a large library.
    static func relearns(_ db: Database, before: [Int64: String], after: [Int64: String]) throws -> Bool {
        for (voice, identity) in before where identity.hasPrefix("person/") && after[voice] != identity {
            guard let id = Int64(identity.dropFirst("person/".count)) else { return true }
            if try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM person WHERE id=?)", arguments: [id]) == true { return true }
        }
        return false
    }

    private func voiceIdentities(_ db: Database, turns: [Turn], dispositions: [Int64: DispositionProfile]? = nil) throws -> [Int64: String] {
        var result: [Int64: String] = [:]
        for speaker in try speakers(db, turns: turns, labelDispositions: dispositions) {
            let identity = speaker.personID.map { "person/" + String($0) }
                ?? speaker.nonPersonReason.map { "non_person/" + $0.rawValue } ?? "unknown"
            for id in speaker.turnIDs { result[id] = identity }
        }
        return result
    }
}

/// PRF1: which conversations with a profile learning job a label edit relabeled, wherever they are. Connection-local
/// temp triggers keep the first old copy of each speaker turn and voice disposition the edit changes (and the ids
/// it inserts), so the voices before the edit can be rebuilt for just those conversations; nothing scans the library.
/// Installed only while some conversation has a learning job.
private struct LearningRelabels {
    let prefix = "prf1_" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
    var oldTurns: String { prefix + "_turn" }
    var newTurns: String { prefix + "_new_turn" }
    var oldProfiles: String { prefix + "_profile" }
    var newProfiles: String { prefix + "_new_profile" }

    init?(_ db: Database) throws {
        guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM profile_learning_job)") == true else { return nil }
        let columns = try db.columns(in: "speaker_turn").map { VoiceEditRows.quote($0.name) }
        let list = columns.joined(separator: ","), old = columns.map { "OLD." + $0 }.joined(separator: ",")
        try db.execute(sql: """
            CREATE TEMP TABLE \(oldTurns) AS SELECT * FROM speaker_turn WHERE 0;
            CREATE INDEX \(oldTurns)_id ON \(oldTurns)(id);
            CREATE TEMP TABLE \(newTurns)(id INTEGER PRIMARY KEY);
            CREATE TEMP TABLE \(oldProfiles)(id INTEGER PRIMARY KEY, kind TEXT, reason TEXT);
            CREATE TEMP TABLE \(newProfiles)(id INTEGER PRIMARY KEY);
            CREATE TEMP TRIGGER \(prefix)_tu BEFORE UPDATE ON speaker_turn
              WHEN NOT EXISTS(SELECT 1 FROM \(oldTurns) WHERE id=OLD.id) AND NOT EXISTS(SELECT 1 FROM \(newTurns) WHERE id=OLD.id)
              BEGIN INSERT INTO \(oldTurns)(\(list)) SELECT \(old); END;
            CREATE TEMP TRIGGER \(prefix)_td BEFORE DELETE ON speaker_turn
              WHEN NOT EXISTS(SELECT 1 FROM \(oldTurns) WHERE id=OLD.id) AND NOT EXISTS(SELECT 1 FROM \(newTurns) WHERE id=OLD.id)
              BEGIN INSERT INTO \(oldTurns)(\(list)) SELECT \(old); END;
            CREATE TEMP TRIGGER \(prefix)_ti AFTER INSERT ON speaker_turn
              BEGIN INSERT OR IGNORE INTO \(newTurns)(id) VALUES(NEW.id); END;
            CREATE TEMP TRIGGER \(prefix)_pu BEFORE UPDATE ON voice_profile
              WHEN NOT EXISTS(SELECT 1 FROM \(oldProfiles) WHERE id=OLD.id) AND NOT EXISTS(SELECT 1 FROM \(newProfiles) WHERE id=OLD.id)
              BEGIN INSERT INTO \(oldProfiles)(id,kind,reason) VALUES(OLD.id,OLD.kind,OLD.reason); END;
            CREATE TEMP TRIGGER \(prefix)_pd BEFORE DELETE ON voice_profile
              WHEN NOT EXISTS(SELECT 1 FROM \(oldProfiles) WHERE id=OLD.id) AND NOT EXISTS(SELECT 1 FROM \(newProfiles) WHERE id=OLD.id)
              BEGIN INSERT INTO \(oldProfiles)(id,kind,reason) VALUES(OLD.id,OLD.kind,OLD.reason); END;
            CREATE TEMP TRIGGER \(prefix)_pi AFTER INSERT ON voice_profile
              BEGIN INSERT OR IGNORE INTO \(newProfiles)(id) VALUES(NEW.id); END;
            """)
    }

    /// Conversations with a learning job holding a turn the edit changed, or a turn of a voice disposition it changed.
    func conversations(_ db: Database) throws -> [Int64] {
        try Int64.fetchAll(db, sql: """
            SELECT DISTINCT c.id FROM profile_learning_job j JOIN conversation c ON c.id=j.conversation_id
            JOIN (SELECT segment_id,start_time,end_time FROM \(oldTurns)
                  UNION ALL SELECT t.segment_id,t.start_time,t.end_time FROM speaker_turn t
                    WHERE t.id IN (SELECT id FROM \(oldTurns)) OR t.id IN (SELECT id FROM \(newTurns))
                      OR t.suppressed_profile_id IN (SELECT id FROM \(oldProfiles)) OR t.suppressed_profile_id IN (SELECT id FROM \(newProfiles))
                  UNION ALL SELECT segment_id,start_time,end_time FROM \(oldTurns)
                    WHERE suppressed_profile_id IN (SELECT id FROM \(oldProfiles)) OR suppressed_profile_id IN (SELECT id FROM \(newProfiles))) t
            JOIN segment s ON s.id=t.segment_id
            WHERE c.state!='merged' AND ((c.import_id IS NULL AND s.import_id IS NULL AND c.start_time<t.end_time AND c.end_time>=t.start_time)
              OR (c.import_id IS NOT NULL AND c.import_id=s.import_id))
            ORDER BY c.id
            """)
    }

    /// The conversation's turns as they were before the edit: its turns now, less the ones the edit inserted, with
    /// the old copy of each one it changed, and the ones it deleted.
    func turnsBefore(_ db: Database, conversationID id: Int64, current: [SpeakerStore.Turn]) throws -> [SpeakerStore.Turn] {
        let inserted = try Set(Int64.fetchAll(db, sql: "SELECT id FROM \(newTurns)"))
        let old = try Row.fetchAll(db, sql: """
            SELECT t.* FROM \(oldTurns) t JOIN segment s ON s.id=t.segment_id JOIN conversation c ON c.id=?
            WHERE (c.import_id IS NULL AND s.import_id IS NULL AND t.start_time<c.end_time+1 AND t.end_time>c.start_time)
              OR (c.import_id IS NOT NULL AND c.import_id=s.import_id)
            """, arguments: [id]).map(SpeakerStore.Turn.init(row:))
        let replaced = Set(old.map(\.id))
        return (current.filter { !inserted.contains($0.id) && !replaced.contains($0.id) } + old).sorted { ($0.start, $0.id) < ($1.start, $1.id) }
    }

    /// The voice dispositions before the edit: now, less the profiles it inserted, with the old copy of each it changed.
    func dispositionsBefore(_ db: Database, current: [Int64: SpeakerStore.DispositionProfile]) throws -> [Int64: SpeakerStore.DispositionProfile] {
        var result = current
        for id in try Int64.fetchAll(db, sql: "SELECT id FROM \(newProfiles)") { result[id] = nil }
        for row in try Row.fetchAll(db, sql: "SELECT id,kind,reason FROM \(oldProfiles)") {
            let kind: String = row["kind"]
            let id: Int64 = row["id"]
            result[id] = kind == "person" ? nil
                : SpeakerStore.DispositionProfile(kind: kind, reason: (row["reason"] as String?).flatMap(NonPersonReason.init(rawValue:)))
        }
        return result
    }

    func drop(_ db: Database) {
        for kind in ["tu", "td", "ti", "pu", "pd", "pi"] { try? db.execute(sql: "DROP TRIGGER IF EXISTS temp.\(prefix)_\(kind)") }
        for table in [oldTurns, newTurns, oldProfiles, newProfiles] { try? db.execute(sql: "DROP TABLE IF EXISTS temp.\(table)") }
    }
}
