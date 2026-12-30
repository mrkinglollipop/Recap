import Foundation
import FluidAudio
import GRDB
import os

/// Diarizes the audio transcription has already consumed, batch by batch, at the end of every
/// catch-up pass (so it runs exactly when transcription may: foreground, or the overnight
/// charger task). It holds the heavy-model lease from loading the models until they are dropped
/// (R29), and waits for the lease when another heavy model holds it so long-running owners yield at
/// their next safe boundary. Forgotten frames are silenced before the model hears them and no turn
/// is kept across a forgotten range (R6a), as for every transcriber.
final class SpeakerDiarizationPass {
    struct Stats: Equatable { var batches = 0; var audioSeconds = 0.0; var diarizeSeconds = 0.0 }
    private let repository: TranscriptRepository
    let store: SpeakerStore
    private let lease: HeavyModelLease
    private let makeDiarizer: () -> any SpeakerDiarizing
    private let maxFrames: Int
    private let fileSize: (URL) throws -> UInt64
    private let thermalState: () -> ProcessInfo.ThermalState
    private let log = Logger(subsystem: RecapIdentity.logSubsystem, category: "Diarization")
    private(set) var lastStats = Stats()
    /// TSK1: waits before each on-device batch when the iPhone is hot or on battery (never pauses).
    var pace: () async throws -> Void = { try await HeavyWorkPacing.pace() }
    private(set) var lastError: Error?
    /// SPK5: "active", "background" or "inactive" when a failure is logged (`failureKind`); the app reads UIApplication.
    private let appState: @Sendable () async -> String
    private let clock: () -> Date

    init(repository: TranscriptRepository, store: SpeakerStore? = nil, lease: HeavyModelLease = .shared, maxBatchSeconds: Int = 600,
         fileSize: @escaping (URL) throws -> UInt64 = { (try FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? NSNumber)?.uint64Value ?? 0 },
         thermalState: @escaping () -> ProcessInfo.ThermalState = { ProcessInfo.processInfo.thermalState },
         appState: @escaping @Sendable () async -> String = { "unknown" }, clock: @escaping () -> Date = Date.init,
         makeDiarizer: @escaping () -> any SpeakerDiarizing = { FluidSpeakerDiarizer() }) {
        self.repository = repository; self.store = store ?? SpeakerStore(database: repository.database); self.lease = lease
        self.makeDiarizer = makeDiarizer; self.fileSize = fileSize; self.thermalState = thermalState
        self.appState = appState; self.clock = clock
        maxFrames = min(600, max(1, maxBatchSeconds)) * 50
    }

    /// Segments with transcribed audio not yet diarized: (segment, file, diarized through, transcribed through).
    func pending() throws -> [(segment: Int64, url: URL, through: Int64, transcribed: Int64)] {
        try repository.database.queue.read { db -> [(segment: Int64, url: URL, through: Int64, transcribed: Int64)] in
            // Cloud stage 1: never a segment the Recap server owns, nor (Server only) one whose voices wait for it.
            let server = try ServerProcessingSchema.diarizationCondition(db, segment: "s.id")
            return try Row.fetchAll(db, sql: """
                SELECT s.id,s.audio_path,COALESCE(d.through_ms,0) AS through,p.consumed_through_ms AS transcribed
                FROM transcription_progress p JOIN segment s ON s.id=p.segment_id LEFT JOIN diarization_progress d ON d.segment_id=s.id
                WHERE s.audio_path IS NOT NULL AND p.consumed_through_ms IS NOT NULL AND p.consumed_through_ms>COALESCE(d.through_ms,0)
                  AND \(server)
                  AND COALESCE(d.failures,0)<3
                  AND COALESCE(d.pass_failures,0)<5
                  AND ((s.import_id IS NOT NULL AND EXISTS(SELECT 1 FROM outside_import i WHERE i.id=s.import_id AND i.state='ready'))
                    OR (s.import_id IS NULL
                      AND EXISTS(SELECT 1 FROM conversation c WHERE c.import_id IS NULL AND c.state='closed'
                        AND c.start_time<p.consumed_through_ms AND c.end_time>s.start_time*1000)
                      AND NOT EXISTS(SELECT 1 FROM conversation c WHERE c.import_id IS NULL AND c.state='open'
                        AND c.start_time<p.consumed_through_ms AND c.end_time>s.start_time*1000)))
                ORDER BY s.start_time,s.id
                """).map { ($0["id"], repository.audioURL(path: $0["audio_path"]), $0["through"], $0["transcribed"]) }
        }
    }

    /// SPK4: a failure of one segment's own audio (its file is missing or unreadable, or it does not decode).
    struct SegmentAudioError: Error { let underlying: Error }

    /// SPK4: only failures that belong to a segment's audio count against that segment.
    /// Pass failures do not count: model loading or execution, memory or heat, backgrounding or suspension,
    /// the lease, the database, and cancellation. Counting them can permanently skip good audio.
    static func isSegmentFailure(_ error: Error) -> Bool {
        if let audio = error as? SegmentAudioError {
            // libopus could not allocate a decoder (OPUS_ALLOC_FAIL): memory, not this file.
            if case .some(.codec(-7)) = audio.underlying as? OpusDecodeError { return false }
            return true
        }
        // An invalid span belongs to these samples. Silence is a valid empty batch and is committed.
        switch error as? OfflineDiarizationError {
        case .some(.invalidSpan): return true
        default: return false
        }
    }

    /// Release review follow-up 1: a database error can mean the database is temporarily unavailable rather than
    /// that this segment's rows are wrong. This includes locks, exhausted memory or disk, an interrupted operation,
    /// and I/O or open failures (such as file protection while the iPhone is locked). These never count against a
    /// segment: another segment's commit or a silence probe does not prove this write could run.
    /// Errors tied to the segment's rows (such as a constraint or schema mismatch) count against its five-pass
    /// budget so a row that always fails cannot reload the models on every pass.
    static func isTransientDatabaseFailure(_ error: Error) -> Bool {
        guard let database = error as? DatabaseError else { return false }
        switch database.resultCode {
        case .SQLITE_BUSY, .SQLITE_LOCKED, .SQLITE_NOMEM, .SQLITE_IOERR, .SQLITE_FULL, .SQLITE_CANTOPEN,
             .SQLITE_INTERRUPT, .SQLITE_PROTOCOL:
            return true
        default: return false
        }
    }

    /// Throws only `CancellationError`. A failure of a segment's own audio is logged and counted against
    /// that segment (after three it is left alone) and the pass goes on. A failure loading the models
    /// ends the pass without charging a segment. A transient database failure on one segment is never charged:
    /// the pass moves on and that segment is retried next pass. Once they loaded, any other processing failure is kept
    /// in a separate five-pass budget for that segment and the pass moves on, so one row cannot stall the
    /// lane. There is no retry inside a pass.
    @discardableResult
    func run() async throws -> Bool {
        lastStats = Stats(); lastError = nil
        var failed = Failures()
        let ran: Bool
        do { ran = try await pass(&failed) } catch { await record(failed); throw error }
        await record(failed)
        return ran
    }

    private func pass(_ failed: inout Failures) async throws -> Bool {
        // RS1: once, before any new audio, give back the voices the old whole-batch rule marked mixed.
        do { try store.repairWholeBatchMixedOnce() }
        catch { log.info("mixed-voice repair failed: \(String(describing: error), privacy: .public)") }
        guard !Self.mustDefer(thermalState()) else { return false }
        let work: [(segment: Int64, url: URL, through: Int64, transcribed: Int64)]
        do { work = try pending() } catch { lastError = error; return false }
        guard !work.isEmpty else { return false }
        let token = try await lease.acquire()
        let diarizer = makeDiarizer()
        do {
            try await diarizer.prepare()
            // Processing failures not yet followed by another segment's model commit, and those that were.
            var unproven: [Int64] = [], proven: [Int64] = []
            for item in work {
                try Task.checkCancellation()
                do {
                    if try await diarize(item, with: diarizer) { proven += unproven; unproven.removeAll() }
                }
                catch TranscriptRepository.WriteError.forgottenAudioChanged { continue }
                catch let error where Self.isSegmentFailure(error) {
                    lastError = error
                    failed.add("audio", error)
                    log.info("diarization failed for a segment's audio: \(String(describing: error), privacy: .public)")
                    try? store.recordFailure(segmentID: item.segment)
                }
                catch let error where Self.isTransientDatabaseFailure(error) {
                    lastError = error
                    failed.add("database", error)
                    log.info("diarization could not save one segment, retried next pass: \(String(describing: error), privacy: .public)")
                }
                catch {
                    if error is CancellationError { throw error }
                    lastError = error
                    failed.add("processing", error)
                    log.info("diarization failed while processing one segment: \(String(describing: error), privacy: .public)")
                    unproven.append(item.segment)
                }
            }
            // Another segment's model commit after a failure proves that the models and database still worked once it
            // happened. Only then can the failure be attributed to its particular segment. A commit before it proves
            // nothing about it: a pass-wide failure can start mid-pass (memory, the app leaving the foreground) and then
            // fails every later segment. Release review L6: failures no other segment followed (the last of the work,
            // often the only one) get the same proof from one model run on a short silent probe; before, a segment
            // that always failed and came last was never charged, so every pass loaded the models to retry it. If the
            // probe fails too, the failure is the pass's and they stay uncharged, so the backlog remains eligible.
            // A transient database failure never joins `unproven` (`isTransientDatabaseFailure`): the probe runs the
            // models, not the database, so it could not prove one.
            if !unproven.isEmpty, await modelsStillRun(diarizer) { proven += unproven }
            for segment in proven { try? store.recordPassFailure(segmentID: segment) }
        } catch {
            diarizer.release(); await lease.release(token)
            if error is CancellationError { throw error }
            lastError = error
            failed.add("pass", error)
            log.info("diarization pass stopped, retried next pass: \(String(describing: error), privacy: .public)")
            return true
        }
        diarizer.release(); await lease.release(token)
        return true
    }

    /// SPK4 (release review L6): one model run after the pass's last failures, standing in for the later segment's
    /// commit that proves them. Silence, padded to one model window: the model hearing no speech still ran.
    private func modelsStillRun(_ diarizer: any SpeakerDiarizing) async -> Bool {
        guard !Task.isCancelled else { return false }
        do {
            try await pace()
            _ = try await diarizer.turns(in: Self.probe)
        } catch OfflineDiarizationError.noSpeechDetected { return !Task.isCancelled } catch { return false }
        return !Task.isCancelled
    }
    static let probe = [Float](repeating: 0, count: 16_000)

    /// SPK5: keep diarization failures in the local export, not just in `os.Logger`. One `connection_event` line
    /// per stage and pass: `stage=` (`audio`, `processing`, `database` or `pass`), `n=` failures, and the first
    /// error's Swift type, NSError domain and code, underlying domain and code, and up to 120 characters of its
    /// framework message. `revealsWhere` excludes words that look like paths, filenames or times. Never store
    /// transcript words, audio times or filenames. Each stage writes at most one line per `failureEvery`; a
    /// write removes lines older than `failureRetention`.
    static let failureKind = "diarization_failed"
    static let failureEvery: TimeInterval = 10 * 60
    static let failureRetention: TimeInterval = 14 * 24 * 60 * 60
    struct Failures {
        private(set) var stages: [(stage: String, count: Int, error: Error)] = []
        var isEmpty: Bool { stages.isEmpty }
        mutating func add(_ stage: String, _ error: Error) {
            if let index = stages.firstIndex(where: { $0.stage == stage }) { stages[index].count += 1 }
            else { stages.append((stage, 1, error)) }
        }
    }
    static func describe(_ error: Error) -> String {
        let shown = (error as? SegmentAudioError)?.underlying ?? error
        let ns = shown as NSError
        var parts = ["type=\(String(describing: type(of: shown)))", "code=\(ns.domain):\(ns.code)"]
        if let under = ns.userInfo[NSUnderlyingErrorKey] as? NSError { parts.append("under=\(under.domain):\(under.code)") }
        let words = ns.localizedDescription.split(whereSeparator: \.isWhitespace).filter { !revealsWhere($0) }
        let message = String(words.joined(separator: " ").prefix(120))
        if !message.isEmpty { parts.append("msg=\(message)") }
        return parts.joined(separator: " ")
    }
    /// Release review L1 (#443): a word of an error message that could say which audio failed or when. A path, a file
    /// name (a Foundation file error quotes it without its folder, and a capture file's name starts with the recording
    /// time in ms, `<unix ms>-<uuid>.opuslog`), or a run of 10 or more digits (a time in seconds or ms) anywhere.
    static func revealsWhere(_ word: Substring) -> Bool {
        if word.contains("/") || word.contains("\\") { return true }
        var digits = 0
        for character in word {
            digits = character.isASCII && character.isNumber ? digits + 1 : 0
            if digits >= 10 { return true }
        }
        // A file name: a dot inside the word, then a short extension with a letter in it ("x.opuslog", "a.m4a").
        let core = word.trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.symbols))
        guard let dot = core.lastIndex(of: "."), dot != core.startIndex else { return false }
        let tail = core[core.index(after: dot)...]
        return (1...10).contains(tail.count) && tail.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
            && tail.contains(where: \.isLetter)
    }
    private func record(_ failed: Failures) async {
        guard !failed.isEmpty else { return }
        let state = await appState()
        do { try save(failed, state: state, at: clock().timeIntervalSince1970) }
        catch { log.info("diarization failure line not saved: \(String(describing: error), privacy: .public)") }
    }
    // Synchronous on purpose: from an async context GRDB's async overloads would be chosen.
    private func save(_ failed: Failures, state: String, at time: TimeInterval) throws {
        try repository.database.queue.write { db in
            try db.execute(sql: "DELETE FROM connection_event WHERE kind=? AND time<?", arguments: [Self.failureKind, time - Self.failureRetention])
            for entry in failed.stages {
                let prefix = "stage=\(entry.stage) "
                if let last = try Double.fetchOne(db, sql: "SELECT max(time) FROM connection_event WHERE kind=? AND substr(detail,1,?)=?",
                                                  arguments: [Self.failureKind, prefix.count, prefix]),
                   last > time - Self.failureEvery, last <= time { continue }
                try db.execute(sql: "INSERT INTO connection_event(time,kind,detail,app_state) VALUES(?,?,?,?)",
                               arguments: [time, Self.failureKind, "stage=\(entry.stage) n=\(entry.count) " + Self.describe(entry.error), state])
            }
        }
    }

    static func mustDefer(_ state: ProcessInfo.ThermalState) -> Bool {
        state == .serious || state == .critical
    }

    private func diarize(_ item: (segment: Int64, url: URL, through: Int64, transcribed: Int64), with diarizer: any SpeakerDiarizing) async throws -> Bool {
        guard try !repository.hasPendingRewrite(segmentID: item.segment) else { return false }
        repository.rewriter.beginRead(item.url)
        defer { repository.rewriter.endRead(item.url) }
        let forgotten = try repository.forgetSnapshot(segmentID: item.segment)
        let reader: SegmentAudioReader
        do { reader = try SegmentAudioReader(url: item.url, byteLimit: try fileSize(item.url)) }
        catch { throw SegmentAudioError(underlying: error) }
        var batch: [DecodedAudioFrame] = []
        var ranModel = false
        var reachedMark = false, readable = true
        reading: while true {
            let group: [DecodedAudioFrame]?
            do { group = try reader.nextGroup() }
            catch CaptureStoreError.invalidRecord { readable = false; group = nil }
            catch { throw SegmentAudioError(underlying: error) }
            guard let group else { break }
            try Task.checkCancellation()
            for frame in group where Int64(clamping: frame.wallMilliseconds) >= item.through {
                guard Int64(clamping: frame.wallMilliseconds + 20) <= item.transcribed else { reachedMark = true; break reading }
                if let last = batch.last, batch.count >= maxFrames || frame.wallMilliseconds > last.wallMilliseconds + 2_000 || frame.wallMilliseconds < last.wallMilliseconds {
                    try await diarize(batch, segment: item.segment, forgotten: forgotten, with: diarizer)
                    ranModel = true
                    batch.removeAll(keepingCapacity: true)
                }
                batch.append(frame)
            }
        }
        // Everything readable up to the transcribed mark is in the last batch, so its progress is the mark
        // (an unreadable record leaves the rest for a later pass, as transcription does).
        let mark = reachedMark || readable ? item.transcribed : nil
        if !batch.isEmpty {
            try await diarize(batch, segment: item.segment, forgotten: forgotten, through: mark, with: diarizer)
            ranModel = true
        }
        else if let mark {
            _ = try store.commit(segmentID: item.segment, batchStart: item.through, turns: [], through: mark, expectedForgetRevision: forgotten.revision)
        }
        return ranModel
    }

    /// Shortest turn embedded; shorter turns keep their batch label and no vector.
    static let minimumEmbeddingSeconds = 1.0
    private func diarize(_ frames: [DecodedAudioFrame], segment: Int64, forgotten: TranscriptRepository.ForgetSnapshot,
                         through: Int64? = nil, with diarizer: any SpeakerDiarizing) async throws {
        let silenced = frames.map { frame in
            forgotten.ranges.contains { $0.overlaps(start: frame.wallMilliseconds, end: frame.wallMilliseconds + 20) }
        }
        var samples: [Float] = []
        samples.reserveCapacity(frames.count * 320)
        for (frame, silent) in zip(frames, silenced) {
            if silent { samples.append(contentsOf: repeatElement(0, count: frame.samples.count)) }
            else { samples.append(contentsOf: frame.samples.map { Float($0) / 32_768 }) }
        }
        try await pace()
        let started = Date()
        let turns: [DiarizedTurn]
        do { turns = try await diarizer.turns(in: samples) }
        catch OfflineDiarizationError.noSpeechDetected {
            try store.commit(segmentID: segment, batchStart: Int64(clamping: frames[0].wallMilliseconds), turns: [],
                             through: max(through ?? 0, Int64(clamping: frames.last!.wallMilliseconds + 20)), expectedForgetRevision: forgotten.revision)
            lastStats.batches += 1
            lastStats.audioSeconds += Double(frames.count) / 50
            lastStats.diarizeSeconds += Date().timeIntervalSince(started)
            return
        }
        try Task.checkCancellation()
        // Frame runs of each turn outside every forgotten range.
        var pieces: [(label: String, frames: Range<Int>)] = []
        for turn in turns {
            let lower = max(0, min(frames.count, Int((turn.start * 50).rounded(.down))))
            let upper = max(lower, min(frames.count, Int((turn.end * 50).rounded(.up))))
            var run: Int?
            for index in lower...upper {
                if index < upper, !silenced[index] { if run == nil { run = index }; continue }
                if let start = run, index - start >= 15 { pieces.append((turn.label, start..<index)) }  // >= 0.3 s
                run = nil
            }
        }
        let embedded = pieces.indices.filter { Double(pieces[$0].frames.count) / 50 >= Self.minimumEmbeddingSeconds }
        let vectors = try await diarizer.embeddings(in: samples, spans: embedded.map { Double(pieces[$0].frames.lowerBound) / 50 ..< Double(pieces[$0].frames.upperBound) / 50 })
        try Task.checkCancellation()
        var embeddings: [Int: [Float]] = [:]
        for (index, vector) in zip(embedded, vectors) { embeddings[index] = vector }
        let newTurns = pieces.enumerated().map { index, piece in
            SpeakerStore.NewTurn(start: Int64(clamping: frames[piece.frames.lowerBound].wallMilliseconds),
                                 end: Int64(clamping: frames[piece.frames.upperBound - 1].wallMilliseconds + 20),
                                 label: piece.label, embedding: embeddings[index],
                                 loudness: VoiceMath.loudness(samples[piece.frames.lowerBound * 320 ..< min(samples.count, piece.frames.upperBound * 320)]))
        }
        try store.commit(segmentID: segment, batchStart: Int64(clamping: frames[0].wallMilliseconds), turns: newTurns,
                         through: max(through ?? 0, Int64(clamping: frames.last!.wallMilliseconds + 20)), expectedForgetRevision: forgotten.revision)
        lastStats.batches += 1
        lastStats.audioSeconds += Double(frames.count) / 50
        lastStats.diarizeSeconds += Date().timeIntervalSince(started)
    }
}
