import Foundation
import GRDB

enum TranscriptionError: LocalizedError {
    case unavailable, unsupportedLocale, invalidAudio, invalidResult
    case assetInstallationFailed(Error)
    var errorDescription: String? {
        switch self {
        case .unavailable: return "The selected transcription engine is not ready on this iPhone. Check its download and network in Settings."
        case .unsupportedLocale: return "The selected language is not supported for on-device transcription."
        case .invalidAudio: return "The audio could not be converted for transcription."
        case .invalidResult: return "The speech engine returned an invalid time range."
        case .assetInstallationFailed(let error): return error.localizedDescription
        }
    }
}
actor TranscriptionCoordinator {
    /// Posted after every catch-up pass, whatever its outcome. A notification, not a callback:
    /// processing drains the outbox when it hears it (R2) and transcription knows nothing of it.
    nonisolated static let didFinishRun = Notification.Name("RecapTranscriptionRunFinished")
    nonisolated static let didCommitSegment = Notification.Name("RecapTranscriptionSegmentCommitted")
    private var deleted = false
    private var recoveredImports = false
    private let repository: TranscriptRepository
    private let makeEngine: () async throws -> any STTEngine
    private let maxFrames: Int
    private var running = false
    private var catchUpWaiters: [CheckedContinuation<Void, Never>] = []
    private var closeObserver: NSObjectProtocol?
    private var closeWork: Task<Void, Error>?
    private var closeRequested = false
    private(set) var lastCloseError: Error?
    private let now: () -> Date
    private let fileSize: (URL) throws -> UInt64
    private let storage: RecapStorage?
    /// Whether a file-closed event may start a pass. The app passes "active, or the background
    /// catch-up task is running"; a close while backgrounded with no task leaves the file for the
    /// next foreground pass or the task. Explicit `catchUp()` calls are never gated.
    private let mayRun: @Sendable () async -> Bool
    /// DZ1: who spoke when, run after transcription in every pass. nil leaves transcription as it was.
    private let speakers: SpeakerDiarizationPass?
    /// CTX1: the chosen engine writes the first transcript, batch by batch. nil uses `makeEngine`.
    private let draft: DraftTranscriber?
    /// Deterministic test checkpoint immediately before a transcribed batch is committed.
    private let onWillCommit: (() -> Void)?
    /// Cloud stage 1: the "Recap server" engine. It claims new segments only through this actor, while no pass is
    /// drafting, and hands segments back through `fileClosed()`. In This iPhone only it changes nothing.
    private let server: ServerProcessingEngine?
    init(repository: TranscriptRepository, maxChunkSeconds: Int = 600, now: @escaping () -> Date = Date.init,
         storage: RecapStorage? = nil, speakers: SpeakerDiarizationPass? = nil, draft: DraftTranscriber? = nil,
         fileSize: @escaping (URL) throws -> UInt64 = { (try FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? NSNumber)?.uint64Value ?? 0 },
         mayRun: @escaping @Sendable () async -> Bool = { true },
         onWillCommit: (() -> Void)? = nil, server: ServerProcessingEngine? = nil,
         makeEngine: @escaping () async throws -> any STTEngine) {
        self.repository = repository; self.makeEngine = makeEngine; self.now = now; self.draft = draft
        self.fileSize = fileSize; self.storage = storage; self.mayRun = mayRun; self.speakers = speakers
        self.onWillCommit = onWillCommit
        // The app's coordinator (it has storage) runs the live engine; tests pass their own or none.
        let engine = server ?? (storage == nil ? nil : ServerProcessingEngine.live(repository: repository))
        self.server = engine
        maxFrames = min(600, max(1, maxChunkSeconds)) * 50
        engine?.connect(.init(claim: { [weak self] in
            guard let self else { return false }
            return await self.claimForServer()
        }, returned: { [weak self] in await self?.serverReturnedWork() }))
    }
    /// The engine's claim, refused while a pass of this coordinator may be drafting (that pass claims at its start).
    func claimForServer() -> Bool {
        guard !deleted, !running, let server else { return false }
        do { try server.claimNow() } catch { return false }
        return true
    }
    /// The server gave segments back: run a pass as a file close would.
    func serverReturnedWork() async { await fileClosed() }
    func stopForAccountDeletion() async {
        deleted = true; closeRequested = false
        server?.stop()
        if let closeObserver { NotificationCenter.default.removeObserver(closeObserver); self.closeObserver = nil }
        if running { await withCheckedContinuation { catchUpWaiters.append($0) } }
    }
    struct ProgressPreparation {
        let registrationError: Error?
    }
    func prepareForProgress() throws -> ProgressPreparation? {
        // An existing pass has already registered its files before its first engine await.
        guard !running else { return nil }
        try recoverImports()
        try repository.prepareForCatchUp()
        do {
            try storage?.registerAudioFiles(in: repository)
            return ProgressPreparation(registrationError: nil)
        } catch {
            // The same pass processes successfully registered siblings, then reports this error.
            return ProgressPreparation(registrationError: error)
        }
    }
    func catchUp(preparation: ProgressPreparation? = nil) async throws {
        guard !deleted else { return }
        if closeObserver == nil {
            let rootPrefix = repository.root.path + "/"
            closeObserver = NotificationCenter.default.addObserver(forName: CaptureStore.didCloseFile, object: nil, queue: nil) { [weak self] notification in
                guard let url = notification.object as? URL,
                      url.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(rootPrefix) else { return }
                Task { await self?.fileClosed() }
            }
        }
        if running {
            // A close-triggered pass can race an explicit foreground request.
            // Join it, then poll again so newly completed headers are not lost.
            await withCheckedContinuation { catchUpWaiters.append($0) }
            try Task.checkCancellation()
            return try await catchUp(preparation: preparation)
        }
        running = true
        defer {
            running = false
            NotificationCenter.default.post(name: Self.didFinishRun, object: nil)
            let waiters = catchUpWaiters; catchUpWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
            NotificationCenter.default.post(name: Self.didCommitSegment, object: nil)
            if closeRequested {
                closeRequested = false
                Task { await self.fileClosed() }
            }
        }
        do { try await performCatchUp(preparation: preparation) }
        catch { await draft?.finishPass(); throw error }
    }
    private func performCatchUp(preparation: ProgressPreparation?) async throws {
        HeatActivity.mark("catch_up", started: true) // Wall time of one catch-up pass, server only included (cloud-only audit).
        defer { HeatActivity.mark("catch_up", started: false) }
        try Task.checkCancellation()
        // Cloud stage 1: a segment this pass sealed may owe the server its keep-only copy.
        defer { server?.phonePassEnded() }
        try recoverImports()
        try repository.prepareForCatchUp()
        var firstError: Error? = preparation?.registrationError
        do { try repository.rewriter.recover() }
        catch { firstError = error }
        if preparation == nil {
            do { try storage?.registerAudioFiles(in: repository) }
            catch { if firstError == nil { firstError = error } }
        }
        // Successfully registered files still transcribe in this pass; surface the
        // registration error after their durable progress has been saved.
        var unavailable = false
        // Cloud stage 1: before anything is drafted, segments the phone has not started go to the Recap server in a
        // server mode. The ordinary route retains its fallback on a failed claim.
        if let server {
            try server.claimBeforePhonePass()
            server.kick()
        }
        segments: for initial in try repository.segments() {
            var pending: (Int64, URL, Int, UInt64?)? = initial
            while let (segment, url, _, _) = pending {
                pending = nil
                try Task.checkCancellation()
                do {
                    try repository.rewriter.removeForgottenFrames(segmentID: segment)
                    guard try !repository.hasPendingRewrite(segmentID: segment) else { continue }
                } catch {
                    repository.rewriter.recordFailure(segmentID: segment, error: error)
                    if firstError == nil { firstError = error }
                    continue
                }
                do {
                    repository.rewriter.beginRead(url)
                    defer { repository.rewriter.endRead(url); repository.rewriter.schedule(segmentID: segment) }
                    // Snapshot the monotonic forget generation BEFORE opening the audio reader.
                    let forgotten = try repository.forgetSnapshot(segmentID: segment)
                    guard try !repository.hasPendingRewrite(segmentID: segment) else { continue }
                    let progress = try repository.progress(segment: segment)
                    let cursor = progress.frames, consumedSize = progress.bytes
                    let size = try fileSize(url)
                    if consumedSize == size {
                        try repository.finish(segment: segment, consumedFileSize: size, expectedForgetID: forgotten.revision)
                    } else {
                        TranscriptionActivity.post(repository, segmentID: segment)
                        try await process(segment: segment, url: url, cursor: cursor, snapshotSize: size, forgotten: forgotten)
                    }
                }
                catch TranscriptRepository.WriteError.forgottenAudioChanged {
                    // Nothing from the refused batch advanced its cursor. Re-read after the swap.
                    do {
                        try repository.rewriter.removeForgottenFrames(segmentID: segment)
                        pending = try repository.segments().first { $0.0 == segment }
                    } catch {
                        repository.rewriter.recordFailure(segmentID: segment, error: error)
                        if firstError == nil { firstError = error }
                    }
                }
                catch TranscriptRepository.WriteError.higherRank { continue }
                catch TranscriptRepository.WriteError.missingSegment { continue }
                catch is CancellationError { throw CancellationError() }
                catch TranscriptionError.unavailable {
                    // SPK4: Cloud failing or deferred stops transcription, not the speaker labels of
                    // audio already transcribed; the error is reported once they have run.
                    unavailable = true
                    break segments
                }
                catch TranscriptionError.unsupportedLocale { throw TranscriptionError.unsupportedLocale }
                catch TranscriptionError.assetInstallationFailed(let underlying) { throw underlying }
                catch {
                    if firstError == nil { firstError = error }
                    do { try repository.recordDraftFailure(segment: segment) }
                    catch { /* retain the original failure and continue with the other segments */ }
                }
            }
        }
        // Free Parakeet and its lease (CTX1) before diarization asks for the lease.
        await draft?.finishPass()
        // Diarize what is transcribed, under the heavy-model lease. Only cancellation escapes it:
        // a missing model or a bad batch is retried by a later pass and never fails transcription.
        if let speakers {
            let task = Task(priority: .utility) { try await speakers.run() }
            try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        }
        if unavailable { throw TranscriptionError.unavailable }
        if let firstError { throw firstError }
    }
    /// SPK5: run an extra diarization pass after the drain. The first pass skips audio in open conversations
    /// (`SpeakerDiarizationPass.pending`), so a conversation closed by the drain can otherwise wait for labels
    /// until the app opens. Returns false if another pass is running (it diarizes at its end) or diarization is unavailable.
    @discardableResult
    func diarizeClosed() async throws -> Bool {
        guard !deleted, !running, let speakers else { return false }
        running = true
        defer {
            running = false
            let waiters = catchUpWaiters; catchUpWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
            if closeRequested {
                closeRequested = false
                Task { await self.fileClosed() }
            }
        }
        let task = Task(priority: .utility) { try await speakers.run() }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }
    func recoverImports() throws {
        guard !recoveredImports else { return }
        let count = try OutsideAudioPlacement(repository: repository).recover()
        if count > 0 {
            try repository.database.queue.write { db in
                try db.execute(sql: "INSERT INTO connection_event(time,kind,detail,app_state) VALUES(?,'import_orphans',?,'active')", arguments: [Date().timeIntervalSince1970,"Untracked recording folders: \(count)"])
            }
        }
        recoveredImports = true
    }
    func deleteImport(id: Int64, prepareRows: @escaping (Database) throws -> Void = { _ in }) async throws {
        while running { await withCheckedContinuation { catchUpWaiters.append($0) } }
        running = true
        defer {
            running = false
            let waiters = catchUpWaiters; catchUpWaiters.removeAll(); for waiter in waiters { waiter.resume() }
        }
        try OutsideAudioPlacement(repository: repository).delete(id: id, prepareRows: prepareRows)
    }
    deinit { if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) } }
    /// The replay in `catchUp()`'s `defer` comes through here too, so it is gated the same way.
    private func fileClosed() async {
        guard !deleted, await mayRun(), !deleted else { return }
        if running { closeRequested = true; return }
        let work = Task { try await self.catchUp() }
        closeWork = work
        defer { closeWork = nil }
        do { try await work.value; lastCloseError = nil }
        catch { lastCloseError = error }
    }
    func cancelFileCloseRun() async {
        closeRequested = false; closeWork?.cancel()
        _ = try? await closeWork?.value
    }
    private func process(segment: Int64, url: URL, cursor: Int, snapshotSize: UInt64,
                         forgotten: TranscriptRepository.ForgetSnapshot) async throws {
        // Bound reads to this snapshot. An append during an awaited engine session
        // must never be marked consumed unless it was part of this pass.
        // TX-2: frames up to the cursor were transcribed on an earlier pass; decode only a warm-up before it.
        let reader = try SegmentAudioReader(url: url, byteLimit: snapshotSize, onUndecodable: { [repository] in
            try repository.recordSkip(url: url, reason: "Undecodable payload concealed")
        }, resumingAfterFrame: cursor)
        // Packet-loss concealment shares a cursor with the packet before it, so a rule split can be committed part
        // way through a group (`transcribe`, SPEND1). Frames before what was committed are never heard twice.
        let resumeThrough = try repository.consumedThrough(segment: segment)
        var batch: [DecodedAudioFrame] = []
        while true {
            let next: [DecodedAudioFrame]?
            do { next = try reader.nextGroup() }
            catch CaptureStoreError.invalidRecord {
                let currentSize = try fileSize(url)
                let closed = !repository.isOpen(url) && currentSize == snapshotSize
                if closed {
                    // The skip event and final cursor/seal belong to the same transaction.
                    if !batch.isEmpty {
                        try await transcribe(batch, segment: segment, forgotten: forgotten,
                                             finishingFileSize: snapshotSize, skipReason: "Invalid closed record; readable prefix retained")
                    } else {
                        try repository.commit(segment: segment, frameCount: cursor, results: [],
                                              expectedForgetID: forgotten.revision, finishingFileSize: snapshotSize,
                                              skipReason: "Invalid closed record; readable prefix retained")
                    }
                    return
                }
                try repository.recordSkip(url: url, reason: "Invalid record; trailing audio remains pending")
                if !batch.isEmpty { try await transcribe(batch, segment: segment, forgotten: forgotten) }
                throw CaptureStoreError.invalidRecord
            }
            guard let group = next else { break }
            try Task.checkCancellation()
            guard group.last!.consumedFrames > cursor else { continue }
            let fresh = resumeThrough.map { through in
                group.filter { $0.consumedFrames > cursor || Int64(clamping: $0.wallMilliseconds) >= through }
            } ?? group
            guard let frame = fresh.first else { continue }
            // Keep PLC plus its following real frame in one durable batch. A cursor
            // must never checkpoint half of a synthesized loss interval.
            if let last = batch.last,
               batch.count + fresh.count > maxFrames || frame.wallMilliseconds > last.wallMilliseconds + 2_000 || frame.wallMilliseconds < last.wallMilliseconds {
                try await transcribe(batch, segment: segment, forgotten: forgotten)
                batch.removeAll(keepingCapacity: true)
            }
            batch.append(contentsOf: fresh)
        }
        if let last = batch.last {
            let currentSize = try fileSize(url)
            let closedSnapshot = !repository.isOpen(url) && currentSize == snapshotSize
            // Keep an open capture's trailing utterance intact until the quiet window. A closed
            // file cannot receive more audio, so its tail is complete even when replay (or a
            // quick capture shutdown) closes it less than three seconds after its last frame.
            guard closedSnapshot || now() >= Date(timeIntervalSince1970: (Double(last.wallMilliseconds) + 3_000) / 1000) else { return }
            let closedTail = closedSnapshot && reader.completeByteCount < snapshotSize
            try await transcribe(batch, segment: segment, forgotten: forgotten,
                                 finishingFileSize: closedSnapshot ? snapshotSize : nil,
                                 skipReason: closedTail ? "Incomplete closed record; readable prefix retained" : nil)
        }
        var consumed = reader.completeByteCount
        let currentSize = try fileSize(url)
        if consumed < snapshotSize, !repository.isOpen(url), currentSize == snapshotSize {
            try repository.recordSkip(url: url, reason: "Incomplete closed record; readable prefix retained")
            consumed = snapshotSize
        }
        try repository.finish(segment: segment, consumedFileSize: consumed, expectedForgetID: forgotten.revision)
    }
    private func transcribe(_ frames: [DecodedAudioFrame], segment: Int64, forgotten: TranscriptRepository.ForgetSnapshot,
                            finishingFileSize: UInt64? = nil, skipReason: String? = nil) async throws {
        HeatActivity.mark("transcription", started: true)
        defer { HeatActivity.mark("transcription", started: false) }
        let batches = try draft?.batches(frames) ?? [frames]
        var commits: [TranscriptRepository.DraftCommit] = []
        do {
            for batch in batches {
                commits.append(try await transcribeBatch(batch, segment: segment, forgotten: forgotten))
            }
            try Task.checkCancellation()
        } catch {
            // SPEND1 (#800): a later rule split failing (Cloud refused or offline with the phone fallback off, a
            // cancel) keeps the splits already transcribed. An earlier one may be a paid Cloud answer, and dropping
            // it would buy the same audio again on the retry. The retry resumes after them (`process`).
            if !commits.isEmpty {
                do {
                    try repository.commitDraft(commits, segment: segment, expectedForgetID: forgotten.revision,
                                               finishingFileSize: nil, skipReason: nil)
                    NotificationCenter.default.post(name: Self.didCommitSegment, object: nil)
                } catch {}  // a Forget meanwhile refuses them, as it would the whole batch
            }
            throw error
        }
        onWillCommit?()
        try repository.commitDraft(commits, segment: segment, expectedForgetID: forgotten.revision,
                                   finishingFileSize: finishingFileSize, skipReason: skipReason)
        NotificationCenter.default.post(name: Self.didCommitSegment, object: nil)
    }
    private func transcribeBatch(_ frames: [DecodedAudioFrame], segment: Int64,
                                 forgotten: TranscriptRepository.ForgetSnapshot) async throws -> TranscriptRepository.DraftCommit {
        TranscriptionActivity.post(repository, segmentID: segment, at: frames.first.map { Int64(clamping: $0.wallMilliseconds) })
        let hostedOnPhone = try await repository.database.queue.read { db in
            try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM server_processing WHERE segment_id=? AND hosted_origin IS NOT NULL)
                """, arguments: [segment]) == true
        }
        let route: () async throws -> any STTEngine
        if let draft, let first = frames.first, let last = frames.last {
            let start = Int64(clamping: first.wallMilliseconds), end = Int64(clamping: last.wallMilliseconds + 19)
            route = { try await draft.engine(start: start, end: end, onPhoneOnly: hostedOnPhone) }
        } else { route = makeEngine }
        let output: (results: [TimedTranscript], engine: any STTEngine)
        do { output = try await TranscriptionAudio.transcribe(frames, forgotten: forgotten.ranges, makeEngine: route) }
        catch { await draft?.finishPass(); throw error }
        let engine = output.engine, results = output.results
        do {
            try Task.checkCancellation()
            let duration = UInt64(frames.count * 20)
            func wall(_ offset: UInt64, end: Bool) -> UInt64 {
                if offset == duration { return frames.last!.wallMilliseconds + 20 }
                if end, offset > 0, offset % 20 == 0 { return frames[Int(offset / 20) - 1].wallMilliseconds + 20 }
                return frames[Int(offset / 20)].wallMilliseconds + offset % 20
            }
            var kept: [TimedTranscript] = []
            for result in results {
                guard result.endUnixMilliseconds >= result.startUnixMilliseconds else { throw TranscriptionError.invalidResult }
                guard result.endUnixMilliseconds > result.startUnixMilliseconds else { continue }
                guard result.startUnixMilliseconds < duration,
                      !result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                let start = wall(result.startUnixMilliseconds, end: false)
                // Ring clock resets can leave neighboring walls equal or <20 ms apart.
                // Keep text and a positive span on both whole-result and word paths.
                let end = max(start + 1, wall(min(result.endUnixMilliseconds, duration), end: true))
                let mappedWords = result.words?.compactMap { word -> TimedTranscript.Word? in
                    let lo = max(word.startUnixMilliseconds, result.startUnixMilliseconds)
                    let hi = min(word.endUnixMilliseconds, result.endUnixMilliseconds, duration)
                    guard hi > lo, !word.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                    let mappedStart = wall(lo, end: false)
                    return .init(startUnixMilliseconds: mappedStart,
                                 endUnixMilliseconds: max(mappedStart + 1, wall(hi, end: true)), text: word.text)
                }
                if !forgotten.ranges.contains(where: { $0.overlaps(start: start, end: end) }) {
                    kept.append(TimedTranscript(startUnixMilliseconds: start, endUnixMilliseconds: end, text: result.text, engine: result.engine, isFinal: true, words: mappedWords))
                    continue
                }
                // Untimed overlapping text cannot safely be divided. Timed words keep
                // their own boundaries; never bridge a forgotten interval with a new chunk.
                guard let words = result.words else { continue }
                var group: [TimedTranscript.Word] = []
                func flush() {
                    defer { group.removeAll() }
                    guard let first = group.first, let last = group.last,
                          last.endUnixMilliseconds > first.startUnixMilliseconds else { return }
                    kept.append(TimedTranscript(startUnixMilliseconds: first.startUnixMilliseconds,
                        endUnixMilliseconds: last.endUnixMilliseconds,
                        text: group.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }.joined(separator: " "),
                        engine: result.engine, isFinal: true))
                }
                for word in words {
                    let wordStart = max(word.startUnixMilliseconds, result.startUnixMilliseconds)
                    let wordEnd = min(word.endUnixMilliseconds, result.endUnixMilliseconds, duration)
                    guard wordEnd > wordStart,
                          !word.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { flush(); continue }
                    let mappedStart = wall(wordStart, end: false)
                    let mapped = TimedTranscript.Word(startUnixMilliseconds: mappedStart,
                        endUnixMilliseconds: max(mappedStart + 1, wall(wordEnd, end: true)), text: word.text)
                    if forgotten.ranges.contains(where: { $0.overlaps(start: mapped.startUnixMilliseconds, end: mapped.endUnixMilliseconds) }) { flush(); continue }
                    if let last = group.last, mapped.startUnixMilliseconds < last.endUnixMilliseconds { flush() }
                    if let first = group.first,
                       forgotten.ranges.contains(where: { $0.overlaps(start: first.startUnixMilliseconds, end: mapped.endUnixMilliseconds) }) { flush() }
                    group.append(mapped)
                }
                flush()
            }
            let provenance = (engine as? any ProvenancedSTTEngine)?.provenance ?? .apple
            let draftRoute = engine as? any DraftRoutedEngine
            // A hosted outage must not buy a personal Cloud upgrade after this phone finishes.
            return .init(frameCount: frames.last!.consumedFrames, results: kept,
                         consumedThrough: Int64(clamping: frames.last!.wallMilliseconds + 20),
                         provenance: provenance,
                         wanted: hostedOnPhone ? provenance.rank : draftRoute?.wantedRank,
                         batchStart: Int64(clamping: frames.first!.wallMilliseconds),
                         checkedNoSpeech: (engine as? CloudSpeechChecking)?.checkedNoSpeech,
                         cloudFallback: hostedOnPhone ? nil : draftRoute?.cloudFallback)
        } catch { throw error }
    }
}
