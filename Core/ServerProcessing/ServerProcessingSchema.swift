import Foundation
import GRDB

/// Cloud processing stage 1 (contract `docs/architecture/cloud-processing-contract.md`, section 10): the phone's
/// bookkeeping for the "Recap server" engine. Ids, states, hashes and times only; no words, names or audio.
/// The tables stay out of the account snapshot's content tables (no `change_seq` triggers) and the mirror.
enum ServerProcessingSchema {
    static let migration = "srv1-server-processing"
    /// A deleted enrollment recording is forgotten on the server too (`migrateEnrollmentForget`).
    static let enrollmentForgetMigration = "srv2-enrollment-forget"
    static let tables = ["server_processing", "server_forget_outbox", "server_library"]

    /// "Server-owned" (contract 7.2): the phone's own draft and diarization passes leave these segments alone.
    static let serverOwnedStates = "'waiting','uploading','queued','running','done'"
    /// The condition both phone passes add, for a segment row named `segment` in the query.
    static func notServerOwned(_ segment: String) -> String {
        "NOT EXISTS(SELECT 1 FROM server_processing sp WHERE sp.segment_id=\(segment) AND sp.state IN (\(serverOwnedStates)))"
    }

    /// The server's speech result has the rank of on-phone Parakeet (contract decision 10).
    static let serverRank = 20

    /// The diarization pass's condition (contract 7.2): never a server-owned segment,
    /// and in Server only never one whose voices wait for the server. Read with the pass's own query, so a change of the
    /// setting is seen by the next pass. The mode is the one in force, so Server only as the default counts too.
    static func diarizationCondition(_ db: Database, segment: String) throws -> String {
        try diarizationCondition(segment: segment, mode: ServerProcessingEngine.modeInForce(db))
    }
    static func diarizationCondition(segment: String, mode: ServerProcessingMode) -> String {
        let waiting = mode == .serverOnly
            ? " AND NOT EXISTS(SELECT 1 FROM server_processing sw WHERE sw.segment_id=\(segment) AND sw.state='voices_waiting')" : ""
        return notServerOwned(segment) + waiting
    }
    /// The live worker's fingerprint stamp: WeSpeaker ResNet34-LM through the phone's own front end (#439, worker
    /// `voiceprint.PhoneEmbedder`; `diarize.EMBEDDING_MODEL` on the server, which a server test keeps equal to this).
    static let workerEmbeddingModel = "wespeaker-resnet34-lm, phone front end v1 (FluidAudio 0.18.3 embedSpans)"
    /// Embedding models whose fingerprints may enter the phone's voice library (contract 3.5 step 4). Check agreement and
    /// conflicting names before accepting a model (contract 4.5). A new stamp (model, front end or FluidAudio version)
    /// requires a new check (VPAR1).
    static let compatibleEmbeddingModels: Set<String> = [workerEmbeddingModel]

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE server_processing (
              segment_id INTEGER PRIMARY KEY REFERENCES segment(id) ON DELETE CASCADE,
              state TEXT NOT NULL CHECK (state IN ('waiting','uploading','queued','running','done','applied','voices_waiting',
                                                   'phone','released','failed','keep_only','kept','deleted')),
              mode_at_close TEXT, upload_id TEXT, sha256 TEXT, job_id TEXT,
              lease_expires_at INTEGER,          -- server clock, ms
              closed_at INTEGER, upload_failures INTEGER NOT NULL DEFAULT 0, last_error TEXT,
              rejections INTEGER NOT NULL DEFAULT 0,  -- results this iPhone rejected for this segment (contract 7.3)
              updated_at INTEGER NOT NULL);
            CREATE INDEX server_processing_open ON server_processing(state) WHERE state IN ('waiting','uploading','queued','running','done');
            CREATE INDEX server_processing_job ON server_processing(job_id) WHERE job_id IS NOT NULL;
            CREATE TABLE server_forget_outbox (
              forget_id TEXT PRIMARY KEY, segment_uid TEXT NOT NULL,
              start_ms INTEGER NOT NULL, end_ms INTEGER NOT NULL, sent_state TEXT NOT NULL DEFAULT 'new');
            CREATE TABLE server_library (id INTEGER PRIMARY KEY CHECK (id = 1), library_id TEXT NOT NULL);
            -- Contract 6.1: every forgotten range (Forget, a recording or a conversation deleted) is copied, by id and
            -- hull, into the outbox, so a deletion reaches the server without an edit to the Forget flow. Imports never
            -- go to the server, so their ranges are not copied. Enrollment anchors ('enrollment:<id>') are.
            CREATE TRIGGER server_forget_outbox_insert AFTER INSERT ON forgotten_range BEGIN
              INSERT OR IGNORE INTO server_forget_outbox(forget_id,segment_uid,start_ms,end_ms)
                SELECT 'fr-'||new.id||'-'||new.start_time||'-'||new.end_time,s.uid,new.start_time,new.end_time
                FROM segment s WHERE s.id=new.segment_id AND s.uid IS NOT NULL AND s.import_id IS NULL;
            END;
            CREATE TRIGGER server_forget_outbox_hull AFTER UPDATE OF start_time,end_time ON forgotten_range
              WHEN new.start_time IS NOT old.start_time OR new.end_time IS NOT old.end_time BEGIN
              INSERT OR IGNORE INTO server_forget_outbox(forget_id,segment_uid,start_ms,end_ms)
                SELECT 'fr-'||new.id||'-'||new.start_time||'-'||new.end_time,s.uid,new.start_time,new.end_time
                FROM segment s WHERE s.id=new.segment_id AND s.uid IS NOT NULL AND s.import_id IS NULL;
            END;
            """)
        // One UUID per local library (contract 4.2). A Restore brings the library and keeps it; a fresh library gets a new one.
        try db.execute(sql: "INSERT INTO server_library(id,library_id) VALUES(1,?)", arguments: [UUID().uuidString.lowercased()])
    }

    /// Contract 6.1 and 7.2: an enrollment recording deleted on the phone must leave the server, in every mode. In This
    /// iPhone only the profile document is never sent again, so the server would keep the audio its unchanged document
    /// still references. The last `voice_sample` row of an enrollment going away (Delete recording, a replacement, a
    /// profile or person deleted, Delete voice data) queues an `enrollment:<id>` forget, which removes that audio and its
    /// samples on the server (`forget.py`, step 4). The engine sends it as it sends every forget.
    static func migrateEnrollmentForget(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TRIGGER server_forget_outbox_enrollment AFTER DELETE ON voice_sample
              WHEN old.enrollment_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM voice_sample WHERE enrollment_id=old.enrollment_id) BEGIN
              INSERT OR IGNORE INTO server_forget_outbox(forget_id,segment_uid,start_ms,end_ms)
                VALUES('enrollment-'||old.enrollment_id,'enrollment:'||old.enrollment_id,COALESCE(old.recorded_start,0),
                       MAX(COALESCE(old.recorded_end,0),COALESCE(old.recorded_start,0)+1));
            END;
            """)
    }

    static func libraryID(_ db: Database) throws -> String? {
        try String.fetchOne(db, sql: "SELECT library_id FROM server_library WHERE id=1")
    }
}

/// `server_processing.state` (contract section 10).
enum ServerProcessingState: String, CaseIterable {
    case waiting, uploading, queued, running, done, applied, phone, released, failed, kept, deleted
    case keepOnly = "keep_only"
    /// The server's text is applied but its voice part was skipped (its embedding model is not on the compatible
    /// list). In Server only the phone's diarization pass leaves the segment alone; in the other modes it labels it.
    case voicesWaiting = "voices_waiting"
    var isServerOwned: Bool { [.waiting, .uploading, .queued, .running, .done].contains(self) }
}

/// The account setting "Where Recap does its work" (contract 7.1), chosen in Settings › Transcription › Where Recap Does
/// Its Work. The value is written only when the owner picks one, so a missing value means the owner never chose; the
/// account database keeps that through upgrades and a Restore as it keeps any setting. An owner who never chose gets
/// Server only once this account's Recap server has been ready for the work on this iPhone (`resolved`), and This iPhone
/// only until then. An explicit choice, This iPhone only included, is never rewritten and wins over the default.
/// Privacy › On-Device Only wins over both.
enum ServerProcessingMode: String, CaseIterable {
    case serverFallback = "server_fallback", serverOnly = "server_only", iphone
    static let settingKey = "processing.where"
    /// The owner's own choice; nil when they never chose. A value this build does not know counts as This iPhone only,
    /// so a choice made by a newer build is never turned into uploads.
    static func choice(_ value: String?) -> ServerProcessingMode? { value.map { Self(rawValue: $0) ?? .iphone } }
    /// The explicit choice, This iPhone only without one.
    static func stored(_ value: String?) -> ServerProcessingMode { choice(value) ?? .iphone }
    /// The mode in force. On-Device Only overrides Where Recap Does Its Work: this iPhone does the work and nothing uploads
    /// (Hunt 3 STT-3). The stored choice is kept, so turning the switch off brings it back.
    /// Otherwise the owner's choice, else the default: Server only once `serverReady` (`ServerProcessingEngine.serverReady`:
    /// this account's server has said on this iPhone that it processes for this app while its worker ran), and This
    /// iPhone only before that, exactly as before the setting existed.
    static func resolved(_ value: String?, serverReady: Bool, onDeviceOnly: Bool) -> ServerProcessingMode {
        if onDeviceOnly { return .iphone }
        return choice(value) ?? (serverReady ? .serverOnly : .iphone)
    }
    /// Privacy › On-Device Only (`ProviderSettings.onDeviceOnly`).
    static let onDeviceOnlyKey = "processing.onDeviceOnly"
    /// The On-Device Only switch, read in the caller's transaction.
    static func onDeviceOnly(_ db: Database) throws -> Bool {
        (try AccountSettings.object(db, forKey: onDeviceOnlyKey) as? NSNumber)?.boolValue ?? false
    }
    var usesServer: Bool { self != .iphone }
}

/// Where the account's work stands, for Settings and Home (`ServerProcessingEngine.presence`).
struct ServerProcessingPresence: Equatable {
    enum State: Equatable {
        /// This iPhone only, chosen or by default: everything as before the setting existed.
        case iphone
        /// A server mode, and the server is taking the work.
        case server
        /// A server mode chosen, but the server answered that it does not process for this app (contract 9): this
        /// iPhone does the work until it does.
        case unavailable
        /// Server with this iPhone as fallback, and the server has not been reached for 15 minutes: this iPhone works.
        case fallingBack
        /// Server only, and the server cannot be reached or does not process now: recordings wait on this iPhone and
        /// nothing is processed here.
        case waiting
    }
    /// The owner's choice; nil when they never chose.
    var choice: ServerProcessingMode?
    /// The mode in force.
    var mode: ServerProcessingMode
    /// The server's last answer about processing; nil when this iPhone has not asked it yet.
    var available: Bool?
    var state: State
    /// Recordings the server holds and has not finished.
    var waiting: Int
    /// Server only: recordings the server finished without a usable result, kept on this iPhone and not processed here
    /// (`ServerProcessingEngine.held`). Choosing another mode lets this iPhone do them.
    var held: Int = 0
}
