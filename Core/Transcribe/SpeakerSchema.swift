import Foundation
import GRDB

/// DZ1: who spoke when, and the voices the app knows. Times are wall-clock milliseconds (R10).
extension RecapDatabase {
    /// Content tables added after `accounts-and-stores`: in the account snapshot like every other
    /// content table, with their change triggers created by this migration (not the earlier one).
    static let speakerSnapshotTables: [String] = ["speaker_turn", "voice_profile", "voice_sample", "voice_rejection"]

    static func migrateSpeakers(_ db: Database) throws {
        try db.execute(sql: """
            -- One diarized turn of one segment. A transcript line gets its speaker by time overlap (read time).
            CREATE TABLE speaker_turn (id INTEGER PRIMARY KEY,
              segment_id INTEGER NOT NULL REFERENCES segment(id) ON DELETE CASCADE,
              start_time INTEGER NOT NULL, end_time INTEGER NOT NULL,
              batch_start INTEGER NOT NULL,                  -- wall ms of the diarized batch's first frame: turns of one batch
              batch_label TEXT NOT NULL,                     -- the diarizer's label inside that batch ("S1"): same label, same voice
              embedding BLOB,                                -- 256 Float16, L2-normalized; NULL for a turn too short to embed
              loudness REAL NOT NULL DEFAULT -100,           -- mean RMS dBFS (the pendant wearer is the loudest)
              person_id INTEGER REFERENCES person(id) ON DELETE SET NULL,
              assignment TEXT NOT NULL DEFAULT 'none' CHECK(assignment IN ('none','auto','owner')),
              confidence REAL,                               -- cosine similarity of an auto match; 1 for an owner tag
              CHECK(end_time > start_time));                 -- person_id NULL reads as 'none' (a deleted person sets it NULL)
            CREATE INDEX speaker_turn_segment ON speaker_turn(segment_id, start_time);
            CREATE INDEX speaker_turn_span ON speaker_turn(start_time, end_time);
            CREATE INDEX speaker_turn_person ON speaker_turn(person_id) WHERE person_id IS NOT NULL;
            -- Bookkeeping, like transcription_progress: diarized through this wall ms.
            CREATE TABLE diarization_progress (segment_id INTEGER PRIMARY KEY REFERENCES segment(id) ON DELETE CASCADE,
              through_ms INTEGER NOT NULL DEFAULT 0, failures INTEGER NOT NULL DEFAULT 0);
            -- One known voice per person. Its centroid is computed from its samples whenever it is read.
            CREATE TABLE voice_profile (id INTEGER PRIMARY KEY,
              person_id INTEGER NOT NULL UNIQUE REFERENCES person(id) ON DELETE CASCADE,
              created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL);
            CREATE TABLE voice_sample (id INTEGER PRIMARY KEY,
              profile_id INTEGER NOT NULL REFERENCES voice_profile(id) ON DELETE CASCADE,
              turn_id INTEGER REFERENCES speaker_turn(id) ON DELETE CASCADE,  -- forgetting the turn's audio forgets the sample
              kind TEXT NOT NULL CHECK(kind IN ('tagged','owner_auto','negative')),  -- negative: a correction said "not this voice"
              embedding BLOB NOT NULL, weight REAL NOT NULL, created_at INTEGER NOT NULL);
            CREATE INDEX voice_sample_profile ON voice_sample(profile_id, kind);
            CREATE INDEX voice_sample_turn ON voice_sample(turn_id);
            -- The owner said this turn is not this person: auto-matching never puts it back.
            CREATE TABLE voice_rejection (turn_id INTEGER NOT NULL REFERENCES speaker_turn(id) ON DELETE CASCADE,
              person_id INTEGER NOT NULL REFERENCES person(id) ON DELETE CASCADE,
              PRIMARY KEY(turn_id, person_id));
            -- R6a: a forgotten range takes its speaker turns with it, whichever path wrote or widened it.
            CREATE TRIGGER speaker_turn_forget_ai AFTER INSERT ON forgotten_range BEGIN
              DELETE FROM speaker_turn WHERE segment_id=new.segment_id AND start_time<new.end_time AND end_time>new.start_time;
            END;
            CREATE TRIGGER speaker_turn_forget_au AFTER UPDATE OF start_time,end_time ON forgotten_range BEGIN
              DELETE FROM speaker_turn WHERE segment_id=new.segment_id AND start_time<new.end_time AND end_time>new.start_time;
            END;
            """)
        for table in speakerSnapshotTables {
            for (suffix, action) in [("i", "INSERT"), ("u", "UPDATE"), ("d", "DELETE")] {
                try db.execute(sql: "CREATE TRIGGER \(table)_seq_\(suffix) AFTER \(action) ON \(table) BEGIN UPDATE change_seq SET value=value+1 WHERE id=1; END")
            }
        }
    }

    /// SPK1: the voice a batch voice belongs to across batches and conversations, so one unknown person
    /// reads "Voice 3" everywhere until named. The number is the cluster id; `SpeakerStore.assignPendingClusters`
    /// fills it. Lives on `speaker_turn`, so the account snapshot and its change triggers already cover it.
    static func migrateVoiceClusters(_ db: Database) throws {
        try db.execute(sql: """
            ALTER TABLE speaker_turn ADD COLUMN voice_cluster INTEGER;
            CREATE INDEX speaker_turn_cluster ON speaker_turn(voice_cluster) WHERE voice_cluster IS NOT NULL;
            CREATE INDEX speaker_turn_unclustered ON speaker_turn(batch_start) WHERE voice_cluster IS NULL AND person_id IS NULL;
            """)
    }
}

extension RecapDatabase {
    /// Generalize the existing matcher profiles without making a synthetic person for media.
    /// GRDB defers FK checks while the parent table is rebuilt; sample/profile ids stay intact.
    static func migrateNonPersonVoices(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE voice_profile_np1(id INTEGER PRIMARY KEY,
              person_id INTEGER UNIQUE REFERENCES person(id) ON DELETE CASCADE,
              kind TEXT NOT NULL DEFAULT 'person' CHECK(kind IN ('person','non_person','dismissed')),
              reason TEXT CHECK(reason IN ('media','background','other')),
              original_turns BLOB,
              created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL,
              CHECK((kind='person' AND person_id IS NOT NULL) OR (kind<>'person' AND person_id IS NULL)));
            INSERT INTO voice_profile_np1(id,person_id,created_at,updated_at) SELECT id,person_id,created_at,updated_at FROM voice_profile;
            DROP TABLE voice_profile;
            ALTER TABLE voice_profile_np1 RENAME TO voice_profile;
            ALTER TABLE speaker_turn ADD COLUMN suppressed_profile_id INTEGER REFERENCES voice_profile(id) ON DELETE SET NULL;
            ALTER TABLE speaker_turn ADD COLUMN suppression_owned INTEGER NOT NULL DEFAULT 0;
            ALTER TABLE speaker_turn ADD COLUMN mixed_clip INTEGER NOT NULL DEFAULT 0;
            ALTER TABLE speaker_turn ADD COLUMN mixed_original BLOB;
            CREATE INDEX speaker_turn_suppressed ON speaker_turn(suppressed_profile_id) WHERE suppressed_profile_id IS NOT NULL;
            """)
        for (suffix, action) in [("i", "INSERT"), ("u", "UPDATE"), ("d", "DELETE")] {
            try db.execute(sql: "CREATE TRIGGER voice_profile_seq_\(suffix) AFTER \(action) ON voice_profile BEGIN UPDATE change_seq SET value=value+1 WHERE id=1; END")
        }
    }
}

// PPL3: old cluster-wide owner tags do not contain enough provenance to recover
// which clip was actually tapped. Preserve their labels, but quarantine that
// ambiguous evidence from named pages and learning. No confirmation backlog.
extension RecapDatabase {
    static func migrateVoiceEvidence(_ db: Database) throws {
        try db.execute(sql: "ALTER TABLE speaker_turn ADD COLUMN owner_confirmed INTEGER NOT NULL DEFAULT 0")
        try db.execute(sql: "ALTER TABLE speaker_turn ADD COLUMN training_blocked INTEGER NOT NULL DEFAULT 0")
        try repairVoiceEvidence(db)
    }
    static func repairVoiceEvidence(_ db: Database) throws {
        try db.execute(sql: """
            UPDATE speaker_turn SET training_blocked=1 WHERE mixed_clip=1;
            UPDATE speaker_turn SET owner_confirmed=1 WHERE assignment='owner' AND voice_cluster IS NULL AND mixed_clip=0 AND suppressed_profile_id IS NULL;
            UPDATE speaker_turn SET person_id=NULL,assignment='none',confidence=NULL
              WHERE assignment<>'owner' AND (mixed_clip=1 OR suppressed_profile_id IS NOT NULL);
            DELETE FROM voice_sample WHERE kind<>'negative' AND turn_id IS NOT NULL
              AND EXISTS(SELECT 1 FROM voice_profile p WHERE p.id=voice_sample.profile_id AND p.person_id IS NOT NULL)
              AND NOT EXISTS(SELECT 1 FROM speaker_turn t JOIN voice_profile p ON p.id=voice_sample.profile_id
                WHERE t.id=voice_sample.turn_id AND t.person_id=p.person_id AND t.mixed_clip=0 AND t.suppressed_profile_id IS NULL
                AND ((t.assignment='owner' AND t.owner_confirmed=1) OR (t.assignment='auto' AND t.confidence>=0.75))
                AND NOT EXISTS(SELECT 1 FROM voice_rejection r WHERE r.turn_id=t.id AND r.person_id=p.person_id));
            """)
        // Revalidate legacy automatic assignments against trustworthy seed evidence,
        // excluding their own old automatic samples (which would validate themselves).
        var centers: [Int64: [Float]] = [:]
        let seeds = try Row.fetchAll(db, sql: """
            SELECT v.*,p.person_id FROM voice_sample v JOIN voice_profile p ON p.id=v.profile_id
            LEFT JOIN speaker_turn t ON t.id=v.turn_id WHERE p.person_id IS NOT NULL AND v.kind<>'negative'
              AND (v.turn_id IS NULL OR (t.person_id=p.person_id AND t.owner_confirmed=1 AND t.mixed_clip=0
                AND t.training_blocked=0 AND t.suppressed_profile_id IS NULL))
            """)
        for (person, rows) in Dictionary(grouping: seeds, by: { $0["person_id"] as Int64 }) {
            centers[person] = VoiceMath.centroid(rows.map { (VoiceMath.decode($0["embedding"]), Float($0["weight"] as Double)) })
        }
        try keepConsistentLegacyEvidence(db, centers: &centers)
        for row in try Row.fetchAll(db, sql: "SELECT * FROM speaker_turn WHERE assignment='auto' AND person_id IS NOT NULL") {
            let turn = SpeakerStore.Turn(row: row)
            let target = turn.personID.flatMap { centers[$0] }
            let score = turn.embedding.flatMap { v in target.map { VoiceMath.cosine(v, $0) } } ?? -1
            let other = turn.embedding.flatMap { v in centers.filter { $0.key != turn.personID }.values.map { VoiceMath.cosine(v, $0) }.max() } ?? -1
            let rejected = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM voice_rejection WHERE turn_id=? AND person_id=?)", arguments: [turn.id, turn.personID]) ?? false
            if turn.mixedClip || turn.trainingBlocked || turn.suppressedProfileID != nil || rejected || score < 0.6 || score - other < 0.05 {
                try db.execute(sql: "UPDATE speaker_turn SET person_id=NULL,assignment='none',confidence=NULL WHERE id=?", arguments: [turn.id])
                try db.execute(sql: "DELETE FROM voice_sample WHERE turn_id=? AND kind<>'negative' AND profile_id IN (SELECT id FROM voice_profile WHERE person_id IS NOT NULL)", arguments: [turn.id])
            } else {
                try db.execute(sql: "UPDATE speaker_turn SET confidence=? WHERE id=?", arguments: [Double(score), turn.id])
            }
        }
    }
    /// PPL3 audit. Older cluster-wide owner tags (and loudness-learned "Me" turns) record no tapped
    /// clip, but discarding them all would empty every learned voice and unname every automatic match. Each person's consistent core (close to that person's own legacy centroid,
    /// clearly ahead of everyone else) becomes automatic evidence: shown as recognized with "Not them",
    /// eligible for rematch, teaching at the light automatic weight. Turns off the core (a second voice
    /// the cluster pulled in) keep their historical label but never teach or show on the person's page.
    static func keepConsistentLegacyEvidence(_ db: Database, centers: inout [Int64: [Float]]) throws {
        let legacy = try Row.fetchAll(db, sql: """
            SELECT t.* FROM speaker_turn t JOIN person p ON p.id=t.person_id
            WHERE t.mixed_clip=0 AND t.training_blocked=0 AND t.suppressed_profile_id IS NULL AND t.embedding IS NOT NULL
              AND ((t.assignment='owner' AND t.owner_confirmed=0)
                OR (p.is_self=1 AND t.assignment='auto' AND EXISTS(SELECT 1 FROM voice_sample v JOIN voice_profile q ON q.id=v.profile_id
                      WHERE v.turn_id=t.id AND v.kind='owner_auto' AND q.person_id=t.person_id)))
              AND NOT EXISTS(SELECT 1 FROM voice_rejection r WHERE r.turn_id=t.id AND r.person_id=t.person_id)
            """).map(SpeakerStore.Turn.init(row:))
        var cores: [Int64: [Float]] = [:]
        let byPerson = Dictionary(grouping: legacy, by: { $0.personID! })
        for (person, turns) in byPerson {
            guard let first = SpeakerStore.centroid(turns) else { continue }
            let close = turns.filter { turn in turn.embedding.map { VoiceMath.cosine($0, first) >= 0.6 } ?? false }
            cores[person] = SpeakerStore.centroid(close) ?? first
        }
        var rivals = centers
        for (person, core) in cores where rivals[person] == nil { rivals[person] = core }
        for (person, turns) in byPerson {
            guard let core = cores[person],
                  let profileID = try Int64.fetchOne(db, sql: "SELECT id FROM voice_profile WHERE person_id=?", arguments: [person]) else { continue }
            var kept: [SpeakerStore.Turn] = []
            for turn in turns.sorted(by: { $0.id > $1.id }) {
                guard let vector = turn.embedding else { continue }
                let score = VoiceMath.cosine(vector, core)
                let other = rivals.filter { $0.key != person }.values.map { VoiceMath.cosine(vector, $0) }.max() ?? -1
                guard score >= 0.75, score - other >= 0.05 else { continue }
                // Explicit evidence wins: never convert a label the revalidation below would then remove.
                if let seed = centers[person] { let s = VoiceMath.cosine(vector, seed); guard s >= 0.6, s - other >= 0.05 else { continue } }
                try db.execute(sql: "UPDATE speaker_turn SET assignment='auto',owner_confirmed=0,confidence=? WHERE id=?", arguments: [Double(score), turn.id])
                kept.append(turn)
            }
            for turn in kept.prefix(32) {
                try db.execute(sql: "DELETE FROM voice_sample WHERE profile_id=? AND turn_id=? AND kind<>'negative'", arguments: [profileID, turn.id])
                try db.execute(sql: "INSERT INTO voice_sample(profile_id,turn_id,kind,embedding,weight,created_at) VALUES(?,?,'owner_auto',?,?,?)",
                    arguments: [profileID, turn.id, VoiceMath.encode(turn.embedding!), min(turn.seconds, 10) * 0.1, Int64(Date().timeIntervalSince1970 * 1000)])
            }
            if centers[person] == nil, let center = SpeakerStore.centroid(kept) { centers[person] = center }
        }
    }
}
