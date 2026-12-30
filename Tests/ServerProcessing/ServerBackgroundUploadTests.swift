import XCTest
import GRDB
@testable import Recap

/// A background upload task as iOS keeps it: made suspended, sent when the test says (`FakeUploadSession.deliver`).
final class FakeUploadTask: ServerUploadTask {
    let taskIdentifier: Int
    var taskDescription: String?
    let originalRequest: URLRequest?
    let file: URL
    var state: URLSessionTask.State = .suspended
    weak var session: FakeUploadSession?
    /// Called once the cancelled task has finished (after the sender saw its finish).
    var onCancel: (() -> Void)?
    init(id: Int, request: URLRequest, file: URL, description: String) {
        taskIdentifier = id; originalRequest = request; self.file = file; taskDescription = description
    }
    func resume() {
        guard state == .suspended else { return }
        state = .running
        session?.resumed(self)
    }
    /// As iOS does: a cancelled task still finishes, with `URLError.cancelled`.
    func cancel() {
        guard state == .running || state == .suspended else { return }
        state = .canceling
        session?.finish(self, status: nil, body: Data(), error: URLError(.cancelled))
        onCancel?()
    }
}

/// The background session's stand-in. Tasks outlive the transport that made them, as iOS keeps them across a kill:
/// a relaunch is a new transport over `FakeUploadSession(surviving:)`.
final class FakeUploadSession: ServerUploadSession {
    private(set) var made: [FakeUploadTask] = []
    private var handler: ((ServerUploadFinish) -> Void)?
    private var early: [ServerUploadFinish] = []
    private var nextID: Int
    /// Sends each task as soon as it resumes (the app in front, a fast network).
    var autoDeliverTo: FakeProcessingServer?
    init(surviving: [FakeUploadTask] = [], firstID: Int = 1) {
        made = surviving; nextID = firstID
        for task in surviving { task.session = self }
    }
    var live: [FakeUploadTask] { made.filter { $0.state == .running || $0.state == .suspended } }

    func uploadTask(with request: URLRequest, fromFile file: URL, description: String) -> ServerUploadTask {
        let task = FakeUploadTask(id: nextID, request: request, file: file, description: description)
        nextID += 1
        task.session = self
        made.append(task)
        return task
    }
    func allTasks() async -> [ServerUploadTask] { made.filter { $0.state != .completed } }
    func setFinishHandler(_ handler: @escaping (ServerUploadFinish) -> Void) {
        self.handler = handler
        let waiting = early; early = []
        for finish in waiting { handler(finish) }
    }
    func resumed(_ task: FakeUploadTask) {
        guard let server = autoDeliverTo else { return }
        Task { await self.deliver(task, to: server) }
    }
    func finish(_ task: FakeUploadTask, status: Int?, body: Data, error: Error?) {
        if task.state != .canceling { task.state = .completed }
        let finish = ServerUploadFinish(taskIdentifier: task.taskIdentifier, taskDescription: task.taskDescription,
                                        authorization: task.originalRequest?.value(forHTTPHeaderField: "Authorization"),
                                        status: status, body: body, error: error)
        if let handler { handler(finish) } else { early.append(finish) }
    }

    /// iOS sends the task's file to the server (or answers `forcedStatus` without it reaching the route).
    func deliver(_ task: FakeUploadTask, to server: FakeProcessingServer, forcedStatus: Int? = nil) async {
        XCTAssertEqual(task.state, .running, "only a resumed task is sent")
        if let forcedStatus {
            finish(task, status: forcedStatus, body: Data(#"{"error":"unauthorized"}"#.utf8), error: nil); return
        }
        let parts = task.originalRequest?.url?.pathComponents ?? []
        guard let bytes = try? Data(contentsOf: task.file), parts.count >= 7, let index = Int(parts[parts.count - 1]) else {
            XCTFail("the chunk's file is gone before iOS sent it"); return
        }
        XCTAssertEqual(task.originalRequest?.value(forHTTPHeaderField: "X-Chunk-Sha256"), ServerSegmentUploader.hex(bytes))
        do {
            let status = try await server.putChunk(segmentUID: parts[parts.count - 5], uploadID: parts[parts.count - 3],
                                                   index: index, bytes: bytes, cellular: true)
            let body: [String: Any] = ["server_time_ms": 0, "upload": ["upload_id": status.upload.uploadId ?? "", "state": status.upload.state,
                                                                       "next_index": status.upload.nextIndex ?? 0, "chunk_count": status.upload.chunkCount ?? 0]]
            finish(task, status: 200, body: try JSONSerialization.data(withJSONObject: body), error: nil)
        } catch ServerProcessingError.answer(let status, let code) {
            finish(task, status: status, body: Data(#"{"error":"\#(code ?? "")"}"#.utf8), error: nil)
        } catch {
            finish(task, status: 503, body: Data(), error: nil)
        }
    }
}

/// The in-memory server behind an API that can hand chunks to a background session (as `ServerProcessingClient`).
final class BackgroundCapableAPI: ServerProcessingAPI {
    let server: FakeProcessingServer
    var token = "fixture-token"
    init(_ server: FakeProcessingServer) { self.server = server }
    var serverOffsetMilliseconds: Int64? { server.serverOffsetMilliseconds }
    func chunkRequest(segmentUID: String, uploadID: String, index: Int, sha256: String, cellular: Bool) -> URLRequest? {
        var request = URLRequest(url: URL(string: "https://recap.invalid/")!
            .appendingPathComponent(ServerProcessingClient.chunkPath(segmentUID: segmentUID, uploadID: uploadID, index: index)))
        request.httpMethod = "PUT"; request.allowsCellularAccess = cellular
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue(sha256, forHTTPHeaderField: "X-Chunk-Sha256")
        return request
    }
    func capabilities() async throws -> ServerProcessingWire.Capabilities { try await server.capabilities() }
    func beginUpload(segmentUID: String, manifest: ServerProcessingWire.Manifest, cellular: Bool) async throws -> ServerProcessingWire.UploadStatus {
        try await server.beginUpload(segmentUID: segmentUID, manifest: manifest, cellular: cellular)
    }
    /// FAST1: off screen a chunk may go straight from the app (`ServerBackgroundChunks.sendDirect`), only where a test allows it.
    var directAllowed = false
    var directUnreachable = false
    private(set) var directSends = 0
    func putChunk(segmentUID: String, uploadID: String, index: Int, bytes: Data, cellular: Bool) async throws -> ServerProcessingWire.UploadStatus {
        if directAllowed {
            if directUnreachable { throw ServerProcessingError.unreachable }
            directSends += 1
            return try await server.putChunk(segmentUID: segmentUID, uploadID: uploadID, index: index, bytes: bytes, cellular: cellular)
        }
        XCTFail("a chunk went on the foreground session"); return try await server.putChunk(segmentUID: segmentUID, uploadID: uploadID, index: index, bytes: bytes, cellular: cellular)
    }
    func completeUpload(segmentUID: String, uploadID: String, cellular: Bool) async throws -> ServerProcessingWire.Completed {
        try await server.completeUpload(segmentUID: segmentUID, uploadID: uploadID, cellular: cellular)
    }
    func jobs(after cursor: Int64, limit: Int) async throws -> ServerProcessingWire.JobPage { try await server.jobs(after: cursor, limit: limit) }
    func result(jobID: String) async throws -> Data { try await server.result(jobID: jobID) }
    func ack(jobID: String, _ ack: ServerProcessingWire.Ack) async throws { try await server.ack(jobID: jobID, ack) }
    func release(jobID: String, reason: String) async throws -> ServerProcessingWire.Release { try await server.release(jobID: jobID, reason: reason) }
    func requeue(jobID: String) async throws { try await server.requeue(jobID: jobID) }
    func status() async throws -> ServerProcessingWire.Status { try await server.status() }
    func settings(mode: String) async throws { try await server.settings(mode: mode) }
    func forgets(_ forgets: [ServerProcessingWire.Forget]) async throws -> [ServerProcessingWire.ForgetState] { try await server.forgets(forgets) }
}

/// Chunk PUTs use background upload tasks. They resume after a kill, are cancelled by a forget, a mode change
/// or a new sign-in, and never send twice.
final class ServerBackgroundUploadTests: XCTestCase {
    private let start = Int64(ServerProcessingFixture.start)
    /// About 2.3 MB of capture file: three 1 MiB chunks.
    private let threeChunks = 14_000

    private final class Account { var token = "fixture-token"; var signedIn = true }
    private final class Kicks { var count = 0 }

    private func fixture(mode: ServerProcessingMode = .serverOnly, frames: Int? = nil) throws -> ServerProcessingFixture {
        try ServerProcessingFixture(test: self, mode: mode, frames: frames ?? threeChunks, api: { BackgroundCapableAPI($0) })
    }
    private func makeChunks(_ f: ServerProcessingFixture, session: FakeUploadSession, account: Account = Account(), kicks: Kicks = Kicks(),
                            wait: TimeInterval = 0, holdTime: ServerBackgroundChunks.TimeHold? = nil) -> ServerBackgroundChunks {
        let engine = f.engine
        let chunks = ServerBackgroundChunks(
            session: session, directory: f.root.appendingPathComponent("server-upload", isDirectory: true), database: f.database,
            account: { account.signedIn ? AccountSession(token: account.token, accountID: "fixture-account", appleUser: "fixture-user", created: false) : nil },
            mode: { (try? engine.configuredMode()) ?? .iphone }, onAnswer: { kicks.count += 1 },
            waitLimit: { wait }, sleep: { _ in try await Task.sleep(for: .seconds(3_600)) }, holdTime: holdTime)
        f.engine.uploader.chunks = chunks
        return chunks
    }
    private func chunkCount(_ f: ServerProcessingFixture) throws -> Int {
        let manifest = try XCTUnwrap(f.server.manifests.values.first)
        return manifest.chunkCount
    }
    private func count(_ f: ServerProcessingFixture, _ call: String) -> Int { f.server.calls.filter { $0 == call }.count }

    // MARK: The chain

    func testChunksGoOneAtATimeAsBackgroundTasksAndTheUploadCompletesAfterTheLastAnswer() async throws {
        let f = try fixture()
        let session = FakeUploadSession(), kicks = Kicks()
        let chunks = makeChunks(f, session: session, kicks: kicks)

        _ = await f.engine.tick()
        let total = try chunkCount(f)
        XCTAssertEqual(total, 3)
        XCTAssertEqual(try f.processingState(), "uploading")
        XCTAssertEqual(session.live.count, 1, "one chunk with iOS")
        XCTAssertEqual(chunks.files().count, 1)
        let folder = try f.root.appendingPathComponent("server-upload").resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(folder.isExcludedFromBackup, true)

        // A round while the chunk is with iOS asks nothing and makes nothing.
        let begins = count(f, "begin")
        _ = await f.engine.tick()
        XCTAssertEqual(count(f, "begin"), begins)
        XCTAssertEqual(session.made.count, 1)

        for index in 0..<total {
            let task = try XCTUnwrap(session.live.first)
            XCTAssertEqual(session.live.count, 1)
            XCTAssertTrue(task.originalRequest?.url?.path.hasSuffix("/chunks/\(index)") == true)
            await session.deliver(task, to: f.server)
            XCTAssertEqual(kicks.count, index + 1, "each answer wakes the engine")
            XCTAssertFalse(FileManager.default.fileExists(atPath: task.file.path), "an answered chunk's file goes")
            _ = await f.engine.tick()
        }

        XCTAssertEqual(try f.processingState(), "queued")
        XCTAssertEqual(f.server.stored[try f.uid()], try Data(contentsOf: f.url))
        XCTAssertEqual(count(f, "chunk"), total, "every chunk sent exactly once")
        XCTAssertEqual(session.made.count, total)
        XCTAssertEqual(chunks.files(), [])
        XCTAssertNil(f.reachability.uploadUnavailableSince)
    }

    func testInFrontTheWholeUploadFinishesInOneRound() async throws {
        let f = try fixture()
        let session = FakeUploadSession()
        session.autoDeliverTo = f.server
        let chunks = makeChunks(f, session: session, wait: 30)

        _ = await f.engine.tick()

        XCTAssertEqual(try f.processingState(), "queued")
        XCTAssertEqual(count(f, "chunk"), 3)
        XCTAssertEqual(chunks.files(), [])
    }

    // MARK: Off screen, straight from the app (FAST1)

    private final class Holds: @unchecked Sendable { var claimed = 0; var released = 0; var refuse = false }
    private func hold(_ holds: Holds) -> ServerBackgroundChunks.TimeHold {
        { _ in
            if holds.refuse { return nil }
            holds.claimed += 1
            return { holds.released += 1 }
        }
    }
    private func directFixture(unreachable: Bool = false) throws -> (ServerProcessingFixture, BackgroundCapableAPI) {
        var made: BackgroundCapableAPI?
        let f = try ServerProcessingFixture(test: self, mode: .serverOnly, frames: threeChunks, api: { server in
            let api = BackgroundCapableAPI(server); api.directAllowed = true; api.directUnreachable = unreachable
            made = api; return api
        })
        return (f, try XCTUnwrap(made))
    }

    /// Off screen the file close starts the upload round. Each chunk keeps background time until it finishes sending
    /// to avoid deferring the upload.
    func testOffScreenTheWholeUploadGoesStraightFromTheAppInOneRound() async throws {
        let (f, api) = try directFixture()
        let session = FakeUploadSession(), holds = Holds()
        let chunks = makeChunks(f, session: session, holdTime: hold(holds))

        _ = await f.engine.tick()

        XCTAssertEqual(try f.processingState(), "queued", "the job exists on the server after one round")
        XCTAssertEqual(api.directSends, 3)
        XCTAssertEqual(session.made.count, 0, "nothing waited on iOS")
        XCTAssertEqual(f.server.stored[try f.uid()], try Data(contentsOf: f.url))
        XCTAssertEqual(holds.claimed, 3); XCTAssertEqual(holds.released, 3)
        XCTAssertEqual(chunks.files(), [])
    }

    /// No network off screen: the chunk goes to iOS as before, which sends it when it can.
    func testOffScreenWithoutTheServerTheChunkGoesToIOS() async throws {
        let (f, _) = try directFixture(unreachable: true)
        let session = FakeUploadSession(), holds = Holds()
        _ = makeChunks(f, session: session, holdTime: hold(holds))

        _ = await f.engine.tick()

        XCTAssertEqual(try f.processingState(), "uploading")
        XCTAssertEqual(session.live.count, 1, "the chunk is with iOS")
        XCTAssertEqual(holds.claimed, holds.released, "the time is handed back")
        XCTAssertNil(f.reachability.uploadUnavailableSince, "a direct try that falls back is no outage")
    }

    /// iOS refused background time: no direct send, the chunk goes to iOS.
    func testOffScreenWithoutBackgroundTimeTheChunkGoesToIOS() async throws {
        let (f, api) = try directFixture()
        let session = FakeUploadSession(), holds = Holds()
        holds.refuse = true
        _ = makeChunks(f, session: session, holdTime: hold(holds))

        _ = await f.engine.tick()

        XCTAssertEqual(api.directSends, 0)
        XCTAssertEqual(session.live.count, 1)
    }

    // MARK: Kill and relaunch

    func testARelaunchWaitsForTheChunkIOSStillHoldsAndRemovesWhatNothingUses() async throws {
        let f = try fixture()
        let before = FakeUploadSession()
        _ = makeChunks(f, session: before)
        _ = await f.engine.tick()
        let held = try XCTUnwrap(before.live.first)
        let stale = try XCTUnwrap(before.uploadTask(with: try XCTUnwrap(held.originalRequest), fromFile: held.file,
                                                    description: ServerBackgroundChunks.describe(segmentID: 999, revision: 0,
                                                        key: .init(uploadID: "gone-upload", index: 0), file: "gone-upload.0.x.chunk")) as? FakeUploadTask)
        stale.resume()
        let folder = f.root.appendingPathComponent("server-upload")
        try Data("orphan".utf8).write(to: folder.appendingPathComponent("gone-upload.0.x.chunk"))

        // Killed: the process and its transport are gone; iOS keeps the tasks.
        let after = FakeUploadSession(surviving: before.made, firstID: 100), kicks = Kicks()
        let chunks = makeChunks(f, session: after, kicks: kicks)
        let begins = count(f, "begin")
        _ = await f.engine.tick()

        XCTAssertEqual(stale.state, .canceling, "a task for an upload no row owns is cancelled")
        XCTAssertEqual(held.state, .running, "the chunk iOS holds is kept")
        XCTAssertEqual(count(f, "begin"), begins, "and waited for: no second copy, not even a begin")
        XCTAssertEqual(after.made.count, before.made.count)
        XCTAssertEqual(chunks.files(), [held.file.lastPathComponent], "the orphan file is removed")

        await after.deliver(held, to: f.server)
        XCTAssertEqual(kicks.count, 1)
        for _ in 0..<3 {
            _ = await f.engine.tick()
            if let next = after.live.first { await after.deliver(next, to: f.server) }
        }
        XCTAssertEqual(try f.processingState(), "queued")
        XCTAssertEqual(count(f, "chunk"), 3, "every chunk sent exactly once across the kill")
        XCTAssertEqual(chunks.files(), [])
    }

    func testAChunkThatFinishedWhileTheAppWasDeadIsNotSentAgain() async throws {
        let f = try fixture()
        let before = FakeUploadSession()
        _ = makeChunks(f, session: before)
        _ = await f.engine.tick()
        let held = try XCTUnwrap(before.live.first)

        // iOS sends it while Recap is not running; the answer waits for the next launch's session.
        let after = FakeUploadSession(surviving: before.made, firstID: 100)
        await after.deliver(held, to: f.server)
        let kicks = Kicks()
        let chunks = makeChunks(f, session: after, kicks: kicks)
        XCTAssertEqual(kicks.count, 1, "the waiting answer is delivered at connect and wakes the engine")

        _ = await f.engine.tick()
        let next = try XCTUnwrap(after.live.first)
        XCTAssertTrue(next.originalRequest?.url?.path.hasSuffix("/chunks/1") == true, "resumes at the server's next_index")
        XCTAssertEqual(count(f, "chunk"), 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: held.file.path))
        XCTAssertEqual(chunks.files().count, 1)
    }

    // MARK: Auth

    func testA401ForATokenNoLongerHeldSendsTheChunkAgainWithTheCurrentOne() async throws {
        let f = try fixture()
        let session = FakeUploadSession(), account = Account(), kicks = Kicks()
        _ = makeChunks(f, session: session, account: account, kicks: kicks)
        _ = await f.engine.tick()
        await session.deliver(try XCTUnwrap(session.live.first), to: f.server)
        _ = await f.engine.tick()
        let second = try XCTUnwrap(session.live.first)
        XCTAssertEqual(second.originalRequest?.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-token")

        // Signed in again while iOS held the chunk, which then went with the old token.
        account.token = "new-token"
        await session.deliver(second, to: f.server, forcedStatus: 401)
        XCTAssertEqual(kicks.count, 2)
        _ = await f.engine.tick()

        let again = try XCTUnwrap(session.live.first)
        XCTAssertNotEqual(again.taskIdentifier, second.taskIdentifier)
        XCTAssertTrue(again.originalRequest?.url?.path.hasSuffix("/chunks/1") == true)
        XCTAssertEqual(again.originalRequest?.value(forHTTPHeaderField: "Authorization"), "Bearer new-token")
        XCTAssertNil(try f.string("SELECT last_error FROM server_processing"), "a stale token is not a failure")
        XCTAssertEqual(try f.int("SELECT upload_failures FROM server_processing"), 0)

        await session.deliver(again, to: f.server)
        _ = await f.engine.tick()
        await session.deliver(try XCTUnwrap(session.live.first), to: f.server)
        _ = await f.engine.tick()
        XCTAssertEqual(try f.processingState(), "queued")
        XCTAssertEqual(count(f, "chunk"), 3)
    }

    func testANewSignInCancelsTheChunkIOSHoldsAndSendsItWithTheNewToken() async throws {
        let f = try fixture()
        let session = FakeUploadSession(), account = Account(), kicks = Kicks()
        let chunks = makeChunks(f, session: session, account: account, kicks: kicks)
        _ = await f.engine.tick()
        let old = try XCTUnwrap(session.live.first)

        account.token = "new-token"
        _ = await f.engine.tick()

        XCTAssertEqual(old.state, .canceling)
        XCTAssertEqual(kicks.count, 0, "a cancelled chunk's finish wakes nothing")
        let fresh = try XCTUnwrap(session.live.first)
        XCTAssertTrue(fresh.originalRequest?.url?.path.hasSuffix("/chunks/0") == true)
        XCTAssertEqual(fresh.originalRequest?.value(forHTTPHeaderField: "Authorization"), "Bearer new-token")
        XCTAssertEqual(chunks.files(), [fresh.file.lastPathComponent])
    }

    // MARK: Forgets and modes

    func testAForgetDuringAnUploadCancelsTheChunkRemovesItsFileAndTheNextUploadCarriesTheRange() async throws {
        let f = try fixture()
        let session = FakeUploadSession(), kicks = Kicks()
        let chunks = makeChunks(f, session: session, kicks: kicks)
        _ = await f.engine.tick()
        let first = try XCTUnwrap(session.live.first)
        let firstUpload = try XCTUnwrap(f.server.manifests.keys.first)

        try f.forget(start + 100, start + 300)
        await chunks.reconcile()  // what the forget's commit notification runs

        XCTAssertEqual(first.state, .canceling)
        XCTAssertEqual(chunks.files(), [], "no copy of the forgotten audio stays on disk")
        XCTAssertEqual(kicks.count, 0)

        // Contract 6.1: the server abandoned that upload; the phone starts a new upload id whose manifest lists the range.
        f.advance(minutes: 6)
        _ = await f.engine.tick()
        XCTAssertEqual(try f.string("SELECT last_error FROM server_processing"), "conflict")
        XCTAssertEqual(session.live.count, 0)
        // From here each answer goes on at once (no clock moves): the conflict's backoff never stalls the chain.
        f.advance(minutes: 1)
        for _ in 0..<4 {
            _ = await f.engine.tick()
            if let next = session.live.first { await session.deliver(next, to: f.server) }
        }
        XCTAssertEqual(try f.processingState(), "queued")
        let final = try XCTUnwrap(f.server.manifests.values.first { $0.uploadId != firstUpload })
        XCTAssertEqual(final.forgotten, [ServerProcessingWire.Span(startMs: start + 100, endMs: start + 300)])
        XCTAssertTrue(f.server.received[firstUpload, default: []].isEmpty, "the cancelled chunk never reached the server")
        XCTAssertEqual(chunks.files(), [])
    }

    func testAChunkIOSCancelledIsSentAgainWithoutCountingAsAnOutage() async throws {
        let f = try fixture()
        let session = FakeUploadSession(), kicks = Kicks()
        let chunks = makeChunks(f, session: session, kicks: kicks)
        _ = await f.engine.tick()
        let first = try XCTUnwrap(session.live.first)

        // A force-quit: iOS cancels the task and reports it at the next launch.
        session.finish(first, status: nil, body: Data(), error: URLError(.cancelled))
        XCTAssertEqual(kicks.count, 1, "the next round sends it again")
        XCTAssertEqual(chunks.files(), [])
        _ = await f.engine.tick()

        XCTAssertEqual(try f.int("SELECT upload_failures FROM server_processing"), 0)
        XCTAssertNil(try f.string("SELECT last_error FROM server_processing"))
        let again = try XCTUnwrap(session.live.first)
        XCTAssertNotEqual(again.taskIdentifier, first.taskIdentifier)
        XCTAssertTrue(again.originalRequest?.url?.path.hasSuffix("/chunks/0") == true)
    }

    func testAnAnswerAfterAnEarlierFailureGoesOnAtOnceInsteadOfWaitingOutTheBackoff() async throws {
        let f = try fixture()
        let session = FakeUploadSession(), kicks = Kicks()
        _ = makeChunks(f, session: session, kicks: kicks)
        _ = await f.engine.tick()
        await session.deliver(try XCTUnwrap(session.live.first), to: f.server, forcedStatus: 503)
        _ = await f.engine.tick()
        XCTAssertEqual(try f.string("SELECT last_error FROM server_processing"), "unreachable")
        XCTAssertEqual(session.live.count, 0, "an outage waits out its backoff")

        f.advance(minutes: 1)
        // A suspended app gets no other wake than the answer, so the clock does not move between these rounds.
        for _ in 0..<(try chunkCount(f) + 1) {
            _ = await f.engine.tick()
            if let next = session.live.first { await session.deliver(next, to: f.server) }
        }
        XCTAssertEqual(try f.processingState(), "queued")
        XCTAssertEqual(count(f, "complete"), 1)
    }

    func testAForgetCommitStopsTheChunkWithoutWaitingForARound() async throws {
        let f = try fixture()
        let session = FakeUploadSession()
        let chunks = makeChunks(f, session: session)
        _ = await f.engine.tick()
        let first = try XCTUnwrap(session.live.first)
        let cancelled = expectation(description: "cancelled")
        first.onCancel = { cancelled.fulfill() }

        try f.forget(start + 100, start + 300)
        NotificationCenter.default.post(name: ProcessingForget.didCommit, object: nil)

        await fulfillment(of: [cancelled], timeout: 5)
        XCTAssertEqual(chunks.files(), [], "its file went with it")
    }

    func testThisIPhoneOnlyCancelsChunksWithIOS() async throws {
        let f = try fixture()
        let session = FakeUploadSession()
        let chunks = makeChunks(f, session: session)
        _ = await f.engine.tick()
        let first = try XCTUnwrap(session.live.first)

        try f.setMode(.iphone)
        _ = await f.engine.tick()

        XCTAssertEqual(first.state, .canceling)
        XCTAssertEqual(chunks.files(), [])
        XCTAssertEqual(session.live.count, 0)
        XCTAssertEqual(try f.processingState(), "phone")
    }

    func testKeepOnlyChunksKeepTheOwnersCellularChoice() async throws {
        let f = try fixture(frames: 250)
        let session = FakeUploadSession()
        let chunks = makeChunks(f, session: session)
        let api = BackgroundCapableAPI(f.server)
        let segment = try f.segmentID()
        try f.execute("INSERT INTO server_processing(segment_id,state,upload_id,updated_at) VALUES(?,'keep_only','u-1',0)", [segment])
        let revision = try XCTUnwrap(try f.int("SELECT forget_mutations FROM segment WHERE id=?", [segment]))

        do {
            _ = try await chunks.put(ServerChunk(segmentID: segment, segmentUID: try f.uid(), uploadID: "u-1", index: 0, bytes: Data([1, 2, 3]),
                                                 forgetRevision: revision, cellular: false), api: api)
            XCTFail("in the background the chunk is left with iOS")
        } catch is ServerChunkInFlight {}

        let task = try XCTUnwrap(session.live.first)
        XCTAssertEqual(task.originalRequest?.allowsCellularAccess, false, "upload_on_cellular off keeps keep-only chunks off cellular")
    }

    // MARK: Uploading at close

    /// The rounds run at user-initiated priority here: this times rounds woken by the engine itself, and at utility
    /// they ran seconds late on a loaded Xcode Cloud clone (pass 20261217: this test ran 21 s against its 5 s wait).
    func testAFileThatClosedDuringAPhonePassIsClaimedAndUploadedWhenThePassEnds() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .serverOnly, autoRun: true, roundPriority: .userInitiated)
        f.makeCurrent(self)
        let engine = f.engine
        engine.connect(.init(claim: { false }, returned: {}))
        await engine.settle()
        XCTAssertNil(try f.processingState(), "the pass held the claim")

        engine.connect(.init(claim: { (try? engine.claimNow()) != nil }, returned: {}))
        let uploaded = expectation(description: "uploaded")
        f.server.onCompleted = { _ in uploaded.fulfill() }
        engine.phonePassEnded()

        await fulfillment(of: [uploaded], timeout: 5)
    }
}
