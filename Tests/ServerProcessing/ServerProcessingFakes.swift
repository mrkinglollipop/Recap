import XCTest
import GRDB
@testable import Recap

/// An in-memory Recap server for the phone engine's tests: the routes of contract sections 1, 2 and 6.1, no network.
final class FakeProcessingServer: ServerProcessingAPI {
    var serverOffsetMilliseconds: Int64? = 0
    var now: () -> Int64 = { 0 }
    private(set) var calls: [String] = []
    /// Every request fails as "can't be reached".
    var down = false
    /// Only upload requests fail (a 507 `disk-low` while polls still answer).
    var uploadsDown = false
    var expireUploadIDs = false
    private(set) var attemptedUploadIDs: [String] = []
    private var expiredUploadIDs: Set<String> = []
    var beginRefusal: ServerProcessingError?
    var forgetsUnreachable = false
    var failJobsAfter: Int64?
    /// Only acknowledgements fail as "can't be reached".
    var ackDown = false
    var jobsGate: (@Sendable () async -> Void)?
    /// Awaited by each upload's begin request, after it is counted.
    var uploadGate: (@Sendable () async -> Void)?
    var afterChunk: (() -> Void)?
    /// Awaited by each forgets request before it is answered (`down` is read after it).
    var forgetsGate: (@Sendable () async -> Void)?
    /// Called with each manifest whose upload completed.
    var onCompleted: ((ServerProcessingWire.Manifest) -> Void)?
    var capabilitiesAnswer = ServerProcessingWire.Capabilities(api: 1, minClientApi: 1, resultFormats: [1], processing: true, voices: false)
    private(set) var manifests: [String: ServerProcessingWire.Manifest] = [:]
    private(set) var received: [String: [Data]] = [:]
    private(set) var stored: [String: Data] = [:]
    private(set) var jobs: [String: (uid: String, state: String)] = [:]
    private(set) var events: [ServerProcessingWire.Job] = []
    var results: [String: Data] = [:]
    /// Only the result request cannot reach the server (every other call answers).
    var resultUnreachable = false
    var recoveredHostedPause: ServerProcessingWire.HostedPause?
    private(set) var acks: [(job: String, ack: ServerProcessingWire.Ack)] = []
    private(set) var releases: [(job: String, reason: String)] = []
    var releaseAnswer: ServerProcessingWire.Release = .released
    private(set) var requeued: [String] = []
    private(set) var forgetBatches: [[ServerProcessingWire.Forget]] = []
    var forgetState: (ServerProcessingWire.Forget) -> String = { _ in "done" }
    /// Called with each batch of forgets the server received.
    var onForgets: (([ServerProcessingWire.Forget]) -> Void)?

    var jobIDs: [String] { jobs.keys.sorted() }
    var uploadCalls: Int { calls.filter { ["begin", "chunk", "complete"].contains($0) }.count }

    private func gate(_ name: String, upload: Bool = false) throws {
        calls.append(name)
        if down || upload && uploadsDown { throw ServerProcessingError.unreachable }
    }
    /// A job state change, as the worker or the API records it (contract 2.5).
    func event(_ job: String, _ state: String, error: String? = nil, lease: Int64? = nil,
               hostedPause: ServerProcessingWire.HostedPause? = nil) {
        guard let uid = jobs[job]?.uid else { return }
        jobs[job] = (uid, state)
        events.append(.init(jobId: job, segmentUid: uid, kind: "process", state: state, error: error, leaseExpiresAt: lease, seq: Int64(events.count + 1), hostedPause: hostedPause))
    }

    func capabilities() async throws -> ServerProcessingWire.Capabilities { try gate("capabilities"); return capabilitiesAnswer }
    func beginUpload(segmentUID: String, manifest: ServerProcessingWire.Manifest, cellular: Bool) async throws -> ServerProcessingWire.UploadStatus {
        try gate("begin", upload: true)
        attemptedUploadIDs.append(manifest.uploadId)
        if expireUploadIDs { expiredUploadIDs.insert(manifest.uploadId) }
        if let beginRefusal { throw beginRefusal }
        if let uploadGate { await uploadGate() }
        if let known = manifests[manifest.uploadId], known != manifest { throw ServerProcessingError.answer(status: 409, code: "conflict") }
        manifests[manifest.uploadId] = manifest
        let next = received[manifest.uploadId, default: []].count
        received[manifest.uploadId] = received[manifest.uploadId, default: []]
        return .init(upload: .init(uploadId: manifest.uploadId, state: "receiving", nextIndex: next, chunkCount: manifest.chunkCount), segment: nil)
    }
    func putChunk(segmentUID: String, uploadID: String, index: Int, bytes: Data, cellular: Bool) async throws -> ServerProcessingWire.UploadStatus {
        try gate("chunk", upload: true)
        if expiredUploadIDs.contains(uploadID) { throw ServerProcessingError.answer(status: 409, code: "conflict") }
        guard index == received[uploadID, default: []].count else { throw ServerProcessingError.answer(status: 409, code: "conflict") }
        received[uploadID, default: []].append(bytes)
        afterChunk?()
        return .init(upload: .init(uploadId: uploadID, state: "receiving", nextIndex: index + 1, chunkCount: manifests[uploadID]?.chunkCount), segment: nil)
    }
    func completeUpload(segmentUID: String, uploadID: String, cellular: Bool) async throws -> ServerProcessingWire.Completed {
        try gate("complete", upload: true)
        guard let manifest = manifests[uploadID] else { throw ServerProcessingError.answer(status: 404, code: "not-found") }
        let bytes = received[uploadID, default: []].reduce(Data(), +)
        guard ServerSegmentUploader.hex(bytes) == manifest.sha256 else { throw ServerProcessingError.answer(status: 422, code: "invalid") }
        stored[segmentUID] = bytes
        onCompleted?(manifest)
        guard manifest.process else { return .init(segment: nil, job: nil) }
        let job = "job-\(jobs.count + 1)", lease = now() + 30 * 60_000
        jobs[job] = (segmentUID, "queued")
        if let pause = recoveredHostedPause {
            return .init(segment: nil, job: .init(jobId: job, segmentUid: segmentUID, kind: "process", state: "retry_wait",
                                                 error: pause.error, leaseExpiresAt: lease, seq: nil, hostedPause: pause))
        }
        event(job, "queued", lease: lease)
        return .init(segment: nil, job: .init(jobId: job, segmentUid: segmentUID, kind: "process", state: "queued", error: nil, leaseExpiresAt: lease, seq: nil))
    }
    func jobs(after cursor: Int64, limit: Int) async throws -> ServerProcessingWire.JobPage {
        try gate("jobs")
        if let jobsGate { await jobsGate() }
        if failJobsAfter == cursor { throw ServerProcessingError.unreachable }
        let remaining = events.filter { ($0.seq ?? 0) > cursor }
        let page = Array(remaining.prefix(limit))
        return .init(jobs: page, cursor: page.last?.seq ?? cursor, more: remaining.count > page.count)
    }
    func result(jobID: String) async throws -> Data {
        try gate("result")
        if resultUnreachable { throw ServerProcessingError.unreachable }
        guard let body = results[jobID] else { throw ServerProcessingError.answer(status: 404, code: "not-found") }
        return body
    }
    func ack(jobID: String, _ ack: ServerProcessingWire.Ack) async throws {
        try gate("ack")
        if ackDown { throw ServerProcessingError.unreachable }
        acks.append((jobID, ack))
    }
    func release(jobID: String, reason: String) async throws -> ServerProcessingWire.Release {
        try gate("release"); releases.append((jobID, reason)); return releaseAnswer
    }
    func requeue(jobID: String) async throws { try gate("requeue"); requeued.append(jobID) }
    /// AUDKEEP1: segments with a Forget not yet done here.
    var forgetPending: Set<String> = []
    /// AUDKEEP1: the server holds `data` as this segment's file (as a completed upload leaves it).
    func hold(_ uid: String, _ data: Data) { stored[uid] = data }
    /// AUDKEEP2: how `segment` describes a held file. `.bucket` is a copy the server just read back and checked;
    /// `.staleRow` is the answer of a server without the check (or before it), a row saying present with its saved hash.
    enum Held { case bucket, host, missing, staleRow }
    var heldAs: [String: Held] = [:]
    func segment(uid: String) async throws -> ServerProcessingWire.Segment? {
        try gate("segment")
        guard let data = stored[uid] else { return nil }
        let forgotten: [ServerProcessingWire.SegmentForget] = forgetPending.contains(uid) ? [.init(forgetId: "f-1", state: "pending")] : []
        let sha = ServerSegmentUploader.hex(data)
        switch heldAs[uid] ?? .bucket {
        case .bucket:
            return .init(segmentUid: uid, present: true, generation: 0, sha256: sha, jobs: [], forgotten: forgotten,
                         audio: "bucket", audioHeld: true)
        case .host:
            return .init(segmentUid: uid, present: true, generation: 0, sha256: nil, jobs: [], forgotten: forgotten,
                         audio: "host", audioHeld: false)
        case .missing:
            return .init(segmentUid: uid, present: true, generation: 0, sha256: nil, jobs: [], forgotten: forgotten,
                         audio: "missing", audioHeld: false)
        case .staleRow:
            return .init(segmentUid: uid, present: true, generation: 0, sha256: sha, jobs: [], forgotten: forgotten)
        }
    }
    func segmentAudio(uid: String, cellular: Bool) async throws -> ServerProcessingWire.SegmentAudio {
        try gate("segment-audio")
        if forgetPending.contains(uid) { throw ServerProcessingError.answer(status: 409, code: "forget-pending") }
        guard let data = stored[uid] else { throw ServerProcessingError.answer(status: 404, code: "not-found") }
        return .init(data: data, sha256: ServerSegmentUploader.hex(data))
    }
    /// The worker state `status` answers (`down` when its heartbeat is older than 3 minutes, contract 2.5).
    var worker = "idle"
    /// Footnote voices: what `footnote-people` offers (as on the server, a voice in a sent set is offered as linked
    /// to that person and name, and a dropped one is no longer offered), every link set and drop list the phone
    /// sent, and the ids it calls unknown. Not in `calls`, so the engine's call-order tests are unchanged.
    var footnoteOffered: [ServerProcessingWire.FootnotePerson] = []
    var footnoteUnknown: Set<String> = []
    private(set) var footnoteGets = 0
    private(set) var footnoteSets: [[String: ServerProcessingWire.FootnoteLink]] = []
    private(set) var footnoteDrops: [[String]] = []
    func footnotePeople() async throws -> [ServerProcessingWire.FootnotePerson] {
        if down { throw ServerProcessingError.unreachable }
        footnoteGets += 1
        return footnoteOffered
    }
    func footnoteLinks(_ links: [String: ServerProcessingWire.FootnoteLink], dropped: [String]) async throws -> [String] {
        if down { throw ServerProcessingError.unreachable }
        footnoteSets.append(links)
        footnoteDrops.append(dropped)
        footnoteOffered.removeAll { dropped.contains($0.voiceId) || (links[$0.voiceId] != nil && !footnoteUnknown.contains($0.voiceId)) }
        for (voice, link) in links.sorted(by: { $0.key < $1.key }) where !footnoteUnknown.contains(voice) {
            footnoteOffered.append(.init(voiceId: voice, name: link.name, personKey: link.person, linked: true))
        }
        return links.keys.filter(footnoteUnknown.contains).sorted()
    }
    func status() async throws -> ServerProcessingWire.Status { try gate("status"); return .init(worker: worker, waiting: 0, estimatedWaitMs: nil) }
    /// The modes the phone mirrored (contract 7.1), in order.
    private(set) var settingsModes: [String] = []
    func settings(mode: String) async throws { try gate("settings"); settingsModes.append(mode) }
    func forgets(_ forgets: [ServerProcessingWire.Forget]) async throws -> [ServerProcessingWire.ForgetState] {
        if let forgetsGate { await forgetsGate() }
        try gate("forgets")
        if forgetsUnreachable { throw ServerProcessingError.unreachable }
        forgetBatches.append(forgets); onForgets?(forgets)
        return forgets.map { .init(forgetId: $0.forgetId, state: forgetState($0)) }
    }
}

/// The phone's own engine in these tests: one line of text over everything it hears.
final class ServerTestSTT: STTEngine {
    let results: AsyncThrowingStream<TimedTranscript, Error>
    private let continuation: AsyncThrowingStream<TimedTranscript, Error>.Continuation
    private var duration: UInt64 = 0
    private let beforeFinish: (() async -> Void)?
    init(beforeFinish: (() async -> Void)? = nil) {
        let stream = AsyncThrowingStream<TimedTranscript, Error>.makeStream()
        results = stream.stream; continuation = stream.continuation
        self.beforeFinish = beforeFinish
    }
    func ingest(_ pcm: PCMChunk) async throws { duration += UInt64(pcm.samples.count / 16) }
    func finish() async throws {
        await beforeFinish?()
        continuation.yield(TimedTranscript(startUnixMilliseconds: 0, endUnixMilliseconds: duration, text: "phone words", engine: "fake", isFinal: true))
        continuation.finish()
    }
}

/// Holds the first caller of `wait()` until the test calls `open()`; `waitUntilEntered()` returns once it is held.
actor ServerTestGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var enteredContinuation: CheckedContinuation<Void, Never>?
    private var entered = false
    func wait() async {
        entered = true
        enteredContinuation?.resume(); enteredContinuation = nil
        await withCheckedContinuation { continuation = $0 }
    }
    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { enteredContinuation = $0 }
    }
    func open() { continuation?.resume(); continuation = nil }
}
