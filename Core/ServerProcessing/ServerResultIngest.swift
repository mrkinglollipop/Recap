import Foundation
import GRDB

/// A Recap server result, format 1 (contract 3.1). All times are absolute wall ms.
struct ServerProcessingResult: Decodable {
    struct STT: Decodable { var engine: String; var model: String; var quantization: String; var version: String; var rank: Int? }
    /// `[start_ms, end_ms, text]`.
    struct Word: Decodable {
        var start: Int64; var end: Int64; var text: String
        init(from decoder: Decoder) throws {
            var row = try decoder.unkeyedContainer()
            start = try row.decode(Int64.self); end = try row.decode(Int64.self); text = try row.decode(String.self)
        }
    }
    struct Piece: Decodable { var startMs: Int64; var endMs: Int64; var text: String; var words: [Word]? }
    struct Diarization: Decodable { var embeddingModel: String? }
    struct Turn: Decodable { var startMs: Int64; var endMs: Int64; var label: String; var embedding: String?; var loudnessDb: Double?; var mixed: Bool? }
    struct Batch: Decodable { var batchStartMs: Int64; var throughMs: Int64; var turns: [Turn] }
    struct NamedTurn: Decodable { var batchStartMs: Int64; var startMs: Int64; var personKey: String?; var profileKey: String?; var confidence: Double? }
    struct Naming: Decodable { var rule: String?; var turns: [NamedTurn]? }
    struct Timing: Decodable { var audioSeconds: Double?; var computeSeconds: Double? }
    /// SRV-BRK: touching runs of the phone's 20 ms boundary marks; `frames` are run lengths and the runs alternate,
    /// the first being `speech` (`BoundaryMarks.runs`).
    struct ActivityBlock: Decodable { var startMs: Int64; var speech: Bool; var frames: [Int] }
    var format: Int
    var jobId: String
    var kind: String?
    var segmentUid: String
    var audioSha256: String
    var forgetRevision: Int64
    var startMs: Int64
    var consumedThroughMs: Int64
    var frames: Int
    var stt: STT
    var pieces: [Piece]
    var diarization: Diarization?
    var batches: [Batch]?
    var naming: Naming?
    var timing: Timing?
    /// SRV-BRK: absent from older servers; empty when the server's decode gives no evidence.
    var activity: [ActivityBlock]?
}

/// Applies a server result through the phone's own write paths in ONE transaction (contract 3.5): text exactly as a
/// sealed draft writes it, then voice turns through `SpeakerStore.commit(_ db:)`. The phone stays the source of truth:
/// a result for a segment the phone took back or already transcribed is dropped, and every check in 3.4 runs first.
final class ServerResultIngest {
    static let knownFormats: Set<Int> = [1]
    enum Outcome: Equatable {
        case applied(ServerProcessingWire.Naming?)
        /// The phone has (or is doing) this segment: the first committed wins and nothing is written.
        case droppedPhoneFirst
        /// One of the 3.4 codes: `format-unknown`, `sha-mismatch`, `forget-changed`, `clock-mismatch`, `out-of-span`.
        case rejected(String)
        /// A forget rewrite of the local file is pending; try again after it.
        case notReady
        var ack: ServerProcessingWire.Ack {
            switch self {
            case .applied(let naming): return .init(outcome: "applied", code: nil, naming: naming)
            case .droppedPhoneFirst, .notReady: return .init(outcome: "dropped-phone-first", code: nil, naming: nil)
            case .rejected(let code): return .init(outcome: "rejected", code: code, naming: nil)
            }
        }
    }
    /// What the phone's own reader makes of the local file (contract 3.4 check 4).
    struct LocalCount: Equatable { let through: Int64; let frames: Int; let cursor: Int; let fileSize: UInt64 }

    let repository: TranscriptRepository
    let speakers: SpeakerStore
    var compatibleEmbeddingModels: Set<String>
    init(repository: TranscriptRepository, speakers: SpeakerStore? = nil,
         compatibleEmbeddingModels: Set<String> = ServerProcessingSchema.compatibleEmbeddingModels) {
        self.repository = repository; self.speakers = speakers ?? SpeakerStore(database: repository.database)
        self.compatibleEmbeddingModels = compatibleEmbeddingModels
    }

    /// The frames transcription decodes (loss concealment included), the frame cursor and the wall ms after the last
    /// frame, walked with `SegmentAudioReader` exactly as transcription reads the file but without running Opus: check 4
    /// compares counts and times only, and the decoding is the server's job (SYN-2). nil when the file has no audio.
    static func count(url: URL, byteLimit: UInt64) throws -> LocalCount? {
        let reader = try SegmentAudioReader(url: url, byteLimit: byteLimit, decodes: false)
        var frames = 0
        var last: DecodedAudioFrame?
        while true {
            let group: [DecodedAudioFrame]?
            do { group = try reader.nextGroup() } catch CaptureStoreError.invalidRecord { break }
            guard let group else { break }
            frames += group.count
            if let tail = group.last { last = tail }
        }
        guard let last else { return nil }
        return LocalCount(through: Int64(clamping: last.wallMilliseconds + 20), frames: frames, cursor: last.consumedFrames, fileSize: byteLimit)
    }

    func apply(segmentID: Int64, body: Data) throws -> Outcome {
        let heatCost = HeatActivity.begin(); defer { HeatActivity.end("server_ingest", heatCost) } // CPU per step (cloud-only audit)
        HeatActivity.mark("server_ingest", started: true) // Heat telemetry: applying one server transcript.
        defer { HeatActivity.mark("server_ingest", started: false) }
        struct Header: Decodable { var format: Int }
        guard let header = try? ServerProcessingWire.decoder.decode(Header.self, from: body), Self.knownFormats.contains(header.format),
              let result = try? ServerProcessingWire.decoder.decode(ServerProcessingResult.self, from: body) else { return .rejected("format-unknown") }
        // Step 1's cheap checks come first (SYN-2): a result the phone drops anyway never reads the file. The write makes
        // them again, as the authority.
        let (owned, path) = try repository.database.queue.read { db -> (Bool, String?) in
            let owner = try Self.owner(db, segmentID: segmentID, through: result.consumedThroughMs)
            guard case .server = owner else { return (false, nil) }
            return (true, try String.fetchOne(db, sql: "SELECT audio_path FROM segment WHERE id=?", arguments: [segmentID]))
        }
        // Check 4 reads the local file with the phone's reader, outside the write and under the read hold.
        var local: LocalCount?, stamp: (size: Int, modified: Date?)?
        if owned, let path {
            let url = repository.audioURL(path: path)
            if FileManager.default.fileExists(atPath: url.path) {
                if try repository.hasPendingRewrite(segmentID: segmentID) { return .notReady }
                repository.rewriter.beginRead(url)
                defer { repository.rewriter.endRead(url) }
                let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                let size = UInt64(values.fileSize ?? 0)
                local = try Self.count(url: url, byteLimit: size)
                stamp = (Int(size), values.contentModificationDate)
            }
        }
        // WR1: made (and registered with the database) outside the write; the voice commits read it (`commitVoices`).
        let clusters = speakers.clusterCache()
        let outcome = try repository.database.queue.write { db in
            try apply(db, segmentID: segmentID, result: result, local: local, counted: owned, clusters: clusters)
        }
        // SRV-BRK: the server's boundary marks for this file as it was read above, so conversation grouping reads
        // them instead of decoding the audio (`ConversationAudioSignals`). Saved only once the transcript applied.
        if case .applied = outcome, let blocks = result.activity, let path, let stamp {
            BoundaryMarks(root: repository.root).save(path, size: stamp.size, modified: stamp.modified, activity: BoundaryMarks.runs(blocks))
        }
        return outcome
    }

    /// Who has the segment, for step 1.
    private enum Owner {
        /// The server still owns it and the phone has not started it: the result may apply.
        case server(uid: String, sha256: String?)
        /// The server owns it, but the phone has transcribed or labelled it (through the result's end) first.
        case phoneStarted
        /// The server does not own it (or the segment is gone).
        case notServer
    }
    private static func owner(_ db: Database, segmentID: Int64, through: Int64) throws -> Owner {
        guard let row = try Row.fetchOne(db, sql: "SELECT state,sha256 FROM server_processing WHERE segment_id=?", arguments: [segmentID]),
              let state = ServerProcessingState(rawValue: row["state"]), state.isServerOwned,
              let uid = try String.fetchOne(db, sql: "SELECT uid FROM segment WHERE id=?", arguments: [segmentID]) else { return .notServer }
        let phoneStarted = try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM transcript_run WHERE segment_id=? AND state='current') OR EXISTS(SELECT 1 FROM transcript_chunk WHERE segment_id=?)
              OR COALESCE((SELECT through_ms FROM diarization_progress WHERE segment_id=?),0)>=?
            """, arguments: [segmentID, segmentID, segmentID, through]) ?? true
        return phoneStarted ? .phoneStarted : .server(uid: uid, sha256: row["sha256"] as String?)
    }

    /// `counted`: step 1 passed before the write, so the local file was read for check 4.
    private func apply(_ db: Database, segmentID: Int64, result: ServerProcessingResult, local: LocalCount?, counted: Bool,
                       clusters: VoiceClusterCache) throws -> Outcome {
        // 1. Preconditions: only a segment the server still owns, that the phone has not transcribed or labelled.
        let uid: String, sha256: String?
        let owner = try Self.owner(db, segmentID: segmentID, through: result.consumedThroughMs)
        switch owner {
        case .notServer:
            return .droppedPhoneFirst
        case .phoneStarted:
            // The phone committed first; the segment is the phone's to finish (its draft query sees it again).
            try db.execute(sql: "UPDATE server_processing SET state='released',updated_at=? WHERE segment_id=?", arguments: [Self.now(), segmentID])
            return .droppedPhoneFirst
        case .server(let ownerUID, let ownerSHA):
            // It passed only now, so the file was not read for check 4: try again next round.
            guard counted else { return .notReady }
            uid = ownerUID; sha256 = ownerSHA
        }
        // 2. The checks of 3.4, in this transaction.
        guard uid == result.segmentUid else { return .rejected("out-of-span") }
        guard sha256 == result.audioSha256 else { return .rejected("sha-mismatch") }
        let revision = try TranscriptRepository.forgetRevision(in: db, segmentID: segmentID)
        guard revision == result.forgetRevision else { return .rejected("forget-changed") }
        if let local, local.through != result.consumedThroughMs || local.frames != result.frames { return .rejected("clock-mismatch") }
        guard Self.inSpan(result) else { return .rejected("out-of-span") }
        // 3. Text: the sealed draft's statements. A piece over a range forgotten here is never kept (R6a).
        let forgotten = try Row.fetchAll(db, sql: "SELECT start_time,end_time FROM forgotten_range WHERE segment_id=?", arguments: [segmentID])
            .map { ForgottenRange(start: $0["start_time"], end: $0["end_time"]) }
        let texts = result.pieces.compactMap { piece -> TimedTranscript? in
            let text = piece.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, piece.endMs > piece.startMs,
                  !forgotten.contains(where: { $0.overlaps(start: UInt64(piece.startMs), end: UInt64(piece.endMs)) }) else { return nil }
            let words = piece.words?.map { TimedTranscript.Word(startUnixMilliseconds: UInt64($0.start), endUnixMilliseconds: UInt64($0.end), text: $0.text) }
            return TimedTranscript(startUnixMilliseconds: UInt64(piece.startMs), endUnixMilliseconds: UInt64(piece.endMs), text: text,
                                   engine: result.stt.engine, isFinal: true, words: words)
        }
        let provenance = STTProvenance(engine: result.stt.engine, model: result.stt.model, quantization: result.stt.quantization,
                                       version: result.stt.version, rank: ServerProcessingSchema.serverRank)
        try repository.commitSealed(db, segment: segmentID, frameCount: local?.cursor ?? result.frames, results: texts,
                                    consumedThrough: result.consumedThroughMs, batchStart: result.startMs, provenance: provenance,
                                    consumedFileSize: local?.fileSize, expectedForgetID: revision)
        try db.execute(sql: "UPDATE transcript_run SET pieces=?,audio_seconds=?,compute_seconds=? WHERE segment_id=? AND state='current'",
                       arguments: [texts.count, result.timing?.audioSeconds, result.timing?.computeSeconds, segmentID])
        // 4. Voices, only from a fingerprint model on the compatible list; otherwise they wait (Server only) or the
        // phone's own pass labels them (the other modes).
        var naming: ServerProcessingWire.Naming?
        let compatible = isCompatible(result)
        if compatible { naming = try commitVoices(db, segmentID: segmentID, result: result, revision: revision, clusters: clusters) }
        // 5. Applied; the ack follows the commit. A row left waiting records the result's model, so the engine fetches
        // the result again only once a build accepts that model (`applyVoices`).
        try db.execute(sql: "UPDATE server_processing SET state=?,last_error=?,updated_at=? WHERE segment_id=?",
                       arguments: [compatible ? ServerProcessingState.applied.rawValue : ServerProcessingState.voicesWaiting.rawValue,
                                   compatible ? nil : Self.waitingMarker(result.diarization?.embeddingModel), Self.now(), segmentID])
        return .applied(naming)
    }

    /// What `applyVoices` made of a `voices_waiting` row.
    enum VoicesOutcome: Equatable {
        /// The server's voice turns are committed (or the phone had labelled the segment already): the row is `applied`.
        case applied(ServerProcessingWire.Naming?)
        /// The result's model is still not on this build's list: the row keeps waiting, with the model recorded.
        case incompatible
        /// The row no longer waits, or the result is not for this segment's audio: nothing is committed.
        case skipped
    }
    /// `server_processing.last_error` of a `voices_waiting` row: the result's fingerprint model (empty without one).
    static func waitingMarker(_ model: String?) -> String { "voices:" + (model ?? "") }
    /// A `voices_waiting` row whose server result can never be used (gone on the server, or not for this audio).
    static let unusableMarker = "voices-unusable"

    /// Contract 3.5 step 4, later (Server only): a segment left `voices_waiting` because its result's fingerprint model
    /// was not on the list gets its voice turns once a build accepts that model, from the result the server still holds,
    /// through the same `SpeakerStore.commit` the first apply uses. The text is already applied, so only the checks that
    /// tie the result to this segment's audio run again (3.4 checks 1, 2 and 5); a forget made since is covered by
    /// `commit`, which drops every turn over a forgotten range. The other modes hand such rows to the phone's own pass
    /// instead (`ServerProcessingEngine.handWaitingVoicesToPhone`).
    func applyVoices(segmentID: Int64, body: Data) throws -> VoicesOutcome {
        let heatCost = HeatActivity.begin(); defer { HeatActivity.end("server_voices", heatCost) } // CPU per step (cloud-only audit)
        HeatActivity.mark("server_voices", started: true) // Heat telemetry: applying one server voice labelling.
        defer { HeatActivity.mark("server_voices", started: false) }
        let result = try? ServerProcessingWire.decoder.decode(ServerProcessingResult.self, from: body)
        let clusters = speakers.clusterCache() // outside the write (WR1, `commitVoices`)
        return try repository.database.queue.write { db in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT s.uid,sp.sha256 FROM server_processing sp JOIN segment s ON s.id=sp.segment_id
                WHERE sp.segment_id=? AND sp.state='voices_waiting'
                """, arguments: [segmentID]) else { return .skipped }
            guard let result, Self.knownFormats.contains(result.format), (row["uid"] as String?) == result.segmentUid,
                  (row["sha256"] as String?) == result.audioSha256, Self.inSpan(result) else {
                try db.execute(sql: "UPDATE server_processing SET last_error=?,updated_at=? WHERE segment_id=?",
                               arguments: [Self.unusableMarker, Self.now(), segmentID])
                return .skipped
            }
            guard isCompatible(result) else {
                try db.execute(sql: "UPDATE server_processing SET last_error=?,updated_at=? WHERE segment_id=?",
                               arguments: [Self.waitingMarker(result.diarization?.embeddingModel), Self.now(), segmentID])
                return .incompatible
            }
            // A segment the phone has labelled already (a pass from before the row waited) keeps the phone's turns.
            let labelled = try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM speaker_turn WHERE segment_id=?) OR EXISTS(SELECT 1 FROM diarization_progress WHERE segment_id=? AND through_ms>0)
                """, arguments: [segmentID, segmentID]) ?? true
            var naming: ServerProcessingWire.Naming?
            if !labelled {
                let revision = try TranscriptRepository.forgetRevision(in: db, segmentID: segmentID)
                naming = try commitVoices(db, segmentID: segmentID, result: result, revision: revision, clusters: clusters)
            }
            try db.execute(sql: "UPDATE server_processing SET state='applied',last_error=NULL,updated_at=? WHERE segment_id=?",
                           arguments: [Self.now(), segmentID])
            return .applied(naming)
        }
    }

    private func isCompatible(_ result: ServerProcessingResult) -> Bool {
        result.diarization?.embeddingModel.map { compatibleEmbeddingModels.contains($0) } ?? false
    }
    /// Step 4's voice turns, batch by batch, through the phone's own `SpeakerStore.commit` (match, owner learning,
    /// clusters, VoiceFill), then one empty commit: everything the text covers has been heard for voices (a batch-less
    /// result had no speech). WR1: the commits read the voice clusters from `clusters` (`speakers.clusterCache()`, made
    /// outside the write), as the phone's own `SpeakerStore.commit(segmentID:...)` does, so the batches share one read
    /// instead of reading every cluster twice each; the labels are the same as a full read's.
    private func commitVoices(_ db: Database, segmentID: Int64, result: ServerProcessingResult, revision: Int64,
                              clusters: VoiceClusterCache) throws -> ServerProcessingWire.Naming? {
        try clusters.activate {
            for batch in (result.batches ?? []).sorted(by: { $0.batchStartMs < $1.batchStartMs }) {
                let turns = batch.turns.map { turn in
                    SpeakerStore.NewTurn(start: turn.startMs, end: turn.endMs, label: turn.label,
                                         embedding: turn.embedding.flatMap { Data(base64Encoded: $0) }.map(VoiceMath.decode),
                                         loudness: turn.loudnessDb ?? -100)
                }
                try speakers.commit(db, segmentID: segmentID, batchStart: batch.batchStartMs, turns: turns, through: batch.throughMs,
                                    expectedForgetRevision: revision)
            }
            try speakers.commit(db, segmentID: segmentID, batchStart: result.consumedThroughMs, turns: [], through: result.consumedThroughMs,
                                expectedForgetRevision: revision)
        }
        return try Self.agreement(db, segmentID: segmentID, naming: result.naming)
    }

    /// Check 5: every piece, word and turn lies inside `[start_ms, consumed_through_ms]`.
    static func inSpan(_ result: ServerProcessingResult) -> Bool {
        let lower = result.startMs, upper = result.consumedThroughMs
        func inside(_ start: Int64, _ end: Int64) -> Bool { start >= lower && end <= upper && end >= start }
        guard upper > lower else { return false }
        for piece in result.pieces {
            guard inside(piece.startMs, piece.endMs) else { return false }
            for word in piece.words ?? [] where !inside(word.start, word.end) { return false }
        }
        for batch in result.batches ?? [] {
            guard inside(batch.batchStartMs, batch.throughMs) else { return false }
            for turn in batch.turns where !inside(turn.startMs, turn.endMs) { return false }
        }
        return true
    }

    /// The running 3d agreement figure (contract 2.6): of the turns the server named, how many the phone named the same.
    static func agreement(_ db: Database, segmentID: Int64, naming: ServerProcessingResult.Naming?) throws -> ServerProcessingWire.Naming? {
        guard let turns = naming?.turns else { return nil }
        var agreed = 0
        for turn in turns {
            guard let row = try Row.fetchOne(db, sql: "SELECT person_id,suppressed_profile_id FROM speaker_turn WHERE segment_id=? AND batch_start=? AND start_time=? ORDER BY id LIMIT 1",
                                             arguments: [segmentID, turn.batchStartMs, turn.startMs]) else { continue }
            let person = (row["person_id"] as Int64?).map(String.init), suppressed = (row["suppressed_profile_id"] as Int64?).map(String.init)
            if let key = turn.personKey { if person == key { agreed += 1 } } else if person == nil, suppressed == turn.profileKey { agreed += 1 }
        }
        return .init(turns: turns.count, agreed: agreed)
    }

    private static func now() -> Int64 { Int64((Date().timeIntervalSince1970 * 1000).rounded()) }
}
