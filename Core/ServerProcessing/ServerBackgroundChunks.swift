import Foundation
import GRDB
#if canImport(UIKit)
import UIKit
#endif

/// One chunk of a process or keep-only upload (contract 1.5): bytes `[index × 1 MiB, …)` of the closed capture file.
struct ServerChunk {
    let segmentID: Int64
    let segmentUID: String
    let uploadID: String
    let index: Int
    let bytes: Data
    /// The manifest's `forget_revision`: a forget on the segment after this makes the chunk's bytes stale.
    let forgetRevision: Int64
    let cellular: Bool
}

/// The chunk is with iOS and has no answer yet. The engine leaves the segment `uploading`, counts no failure and moves
/// on; the answer wakes the engine (`ServerBackgroundChunks.onAnswer`), whose next round resumes at the server's
/// `next_index` (contract 1.4 rule 1).
struct ServerChunkInFlight: Error, Equatable {}

/// How the uploader's chunk PUTs travel.
protocol ServerChunkTransport: AnyObject {
    func put(_ chunk: ServerChunk, api: ServerProcessingAPI) async throws -> ServerProcessingWire.UploadStatus
    /// False while a chunk of this upload is with iOS, or while the most uploads already are: the engine neither reads
    /// the file nor asks the server about it this round.
    func mayStart(uploadID: String) -> Bool
    /// True once after a chunk of this upload was stored while nothing waited for its answer (a stored chunk is what
    /// ends an upload outage, `ServerReachability`).
    func takeDelivered(uploadID: String) -> Bool
    /// A chunk of this upload has an answer nothing has read yet: the upload goes on now, whatever the backoff of an
    /// earlier failure says (the answer is the attempt the backoff waited for).
    func hasAnswer(uploadID: String) -> Bool
    /// Cancels every chunk that may no longer go (a forget, a take-back, This iPhone only, a new sign-in) and removes
    /// files no chunk uses. Each round, and at a forget's commit.
    func reconcile() async
}

/// The app's own session, while the app runs (the tests' in-memory server, and any API without `chunkRequest`).
final class ServerForegroundChunks: ServerChunkTransport {
    func put(_ chunk: ServerChunk, api: ServerProcessingAPI) async throws -> ServerProcessingWire.UploadStatus {
        try await api.putChunk(segmentUID: chunk.segmentUID, uploadID: chunk.uploadID, index: chunk.index, bytes: chunk.bytes, cellular: chunk.cellular)
    }
    func mayStart(uploadID: String) -> Bool { true }
    func takeDelivered(uploadID: String) -> Bool { false }
    func hasAnswer(uploadID: String) -> Bool { false }
    func reconcile() async {}
}

// MARK: The session seam

/// A background upload task as the chunk sender uses it (`URLSessionTask`, or a test's fake).
protocol ServerUploadTask: AnyObject {
    var taskIdentifier: Int { get }
    var taskDescription: String? { get }
    var originalRequest: URLRequest? { get }
    var state: URLSessionTask.State { get }
    func resume()
    func cancel()
}
extension URLSessionTask: ServerUploadTask {}

/// What a finished task brought back. `status` nil: no HTTP answer (`error` says why).
struct ServerUploadFinish {
    let taskIdentifier: Int
    let taskDescription: String?
    let authorization: String?
    let status: Int?
    let body: Data
    let error: Error?
}

/// A background `URLSession` as the chunk sender uses it (`ServerUploadURLSession`, or a test's fake).
protocol ServerUploadSession: AnyObject {
    func uploadTask(with request: URLRequest, fromFile file: URL, description: String) -> ServerUploadTask
    func allTasks() async -> [ServerUploadTask]
    /// Every finished task goes here; finishes that arrive before it is set wait for it.
    func setFinishHandler(_ handler: @escaping (ServerUploadFinish) -> Void)
}

/// The process's one background session for processing chunks. iOS sends its tasks while Recap is suspended or not
/// running, and relaunches or wakes the app when they finish (`handleEvents`). Tasks carry the account's session token
/// in their `Authorization` header, as the archive's background uploads do (`ArchiveBackgroundHTTP`); nothing else of
/// the account is in the task, and redirects are refused so the token never goes to another host.
final class ServerUploadURLSession: NSObject, ServerUploadSession, URLSessionDataDelegate, @unchecked Sendable {
    static let identifier = RecapIdentity.id("server-upload")
    static let shared = ServerUploadURLSession()
    /// Bodies are small JSON status objects; anything longer is cut (it cannot be a status this app reads).
    private static let bodyLimit = 16_384
    private let lock = NSLock()
    private var bodies: [Int: Data] = [:]
    private var handler: ((ServerUploadFinish) -> Void)?
    private var early: [ServerUploadFinish] = []
    private var eventsDone: (() -> Void)?
    /// The session finished its events before iOS handed over its completion (`handleEvents`).
    private var eventsFinished = false
    private var session: URLSession!

    private override init() {
        super.init()
        let config = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        // Keep-only chunks carry the owner's `upload_on_cellular` choice on each request (contract 1.3).
        // A request can narrow the session, never widen it.
        config.allowsCellularAccess = true
        config.allowsExpensiveNetworkAccess = true
        config.allowsConstrainedNetworkAccess = true
        // Backlog should actually go. iOS still treats tasks made while the app is in the background as discretionary.
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        config.urlCache = nil; config.httpCookieStorage = nil; config.httpShouldSetCookies = false
        // A chunk iOS could not send in a day is dropped and made again, with the token of that time, by a later round.
        config.timeoutIntervalForResource = 24 * 60 * 60
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    func uploadTask(with request: URLRequest, fromFile file: URL, description: String) -> ServerUploadTask {
        let task = session.uploadTask(with: request, fromFile: file)
        task.taskDescription = description
        return task
    }
    func allTasks() async -> [ServerUploadTask] { await session.allTasks }
    func setFinishHandler(_ handler: @escaping (ServerUploadFinish) -> Void) {
        let waiting = lock.withLock { () -> [ServerUploadFinish] in
            self.handler = handler
            let waiting = early; early = []
            return waiting
        }
        for finish in waiting { handler(finish) }
    }

    /// `application(_:handleEventsForBackgroundURLSession:)` for this session. iOS's completion is called once the
    /// events are in and the engine has had its round (bounded), so the next chunk is with iOS before the app sleeps.
    /// Before storage opens (a launch before first unlock) no engine exists: the events wait for the next launch.
    static func handleEvents(_ completion: @escaping () -> Void) {
        guard ServerProcessingEngine.current != nil else { completion(); return }
        let finished = shared.lock.withLock { () -> Bool in
            if shared.eventsFinished { shared.eventsFinished = false; return true }
            shared.eventsDone = completion
            return false
        }
        if finished { finishEvents(completion) }
    }
    /// One engine round (bounded, `ServerProcessingEngine.wake`), then iOS may suspend the app.
    private static func finishEvents(_ completion: @escaping () -> Void) {
        Task.detached(priority: .utility) {
            await ServerProcessingEngine.wake()
            DispatchQueue.main.async { completion() }
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.withLock {
            let have = bodies[dataTask.taskIdentifier]?.count ?? 0
            if have < Self.bodyLimit { bodies[dataTask.taskIdentifier, default: Data()].append(data.prefix(Self.bodyLimit - have)) }
        }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let finish = ServerUploadFinish(
            taskIdentifier: task.taskIdentifier, taskDescription: task.taskDescription,
            authorization: task.originalRequest?.value(forHTTPHeaderField: "Authorization"),
            status: error == nil ? (task.response as? HTTPURLResponse)?.statusCode : nil,
            body: lock.withLock { bodies.removeValue(forKey: task.taskIdentifier) } ?? Data(), error: error)
        let handler = lock.withLock { () -> ((ServerUploadFinish) -> Void)? in
            if self.handler == nil { early.append(finish) }
            return self.handler
        }
        handler?(finish)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        let done = lock.withLock { () -> (() -> Void)? in
            let done = eventsDone; eventsDone = nil
            if done == nil { eventsFinished = true }
            return done
        }
        if let done { Self.finishEvents(done) }
    }
}

// MARK: Sending chunks in the background

/// Chunk PUTs use background upload tasks so uploads can continue while Recap is suspended.
///
/// - One task per upload at a time, so one per chunk: a chunk goes only at the server's `next_index` (contract 1.5),
///   and the next is made only after its answer. A task iOS still holds after a relaunch is found again by its
///   description and waited for, never sent twice.
/// - Each chunk is a file (`directory`): a copy of bytes the capture file already holds, with the capture files'
///   protection class (readable while locked, after the first unlock) and out of device backup. It is removed when its
///   task finishes or is cancelled, and at every reconcile when no task uses it. Nothing else is written.
/// - The task's description names the segment, its forget revision, the upload, the index and the file (never the
///   token), so a forget, a take-back, This iPhone only or a new sign-in cancels it (`reconcile`).
/// - While the app is in front, `put` waits for the answer (up to `foregroundWait`), as the foreground session did.
///   Otherwise it hands the chunk to iOS and returns at once (`ServerChunkInFlight`): every waiting upload gets its
///   chunk queued before the app is suspended, and each answer wakes the engine (`onAnswer`), which goes on to the
///   next chunk and to complete.
final class ServerBackgroundChunks: ServerChunkTransport, @unchecked Sendable {
    static let maxUploads = 4
    static let foregroundWait: TimeInterval = 30
    static let descriptionPrefix = "srv1-chunk"

    struct Key: Hashable { let uploadID: String; let index: Int }
    /// What a task's description records.
    struct Described: Equatable { let segmentID: Int64; let revision: Int64; let key: Key; let file: String }
    private struct Entry { let task: ServerUploadTask; let segmentID: Int64; let revision: Int64; let file: String; let authorization: String? }
    private struct Waiter { let id: UUID; let continuation: CheckedContinuation<Answer, Never> }
    private enum Answer {
        case status(ServerProcessingWire.UploadStatus)
        case failure(Error)
        /// A 401 for a token this iPhone no longer holds: the chunk goes again with the current one.
        case retry
        /// Not answered within the wait, or cancelled by `reconcile`.
        case pending
    }

    let directory: URL
    private let session: ServerUploadSession
    private let database: RecapDatabase
    private let account: () -> AccountSession?
    private let mode: () -> ServerProcessingMode
    private let fixedWait: (() -> TimeInterval)?
    private let sleep: (TimeInterval) async throws -> Void
    /// FAST1: claims background time for one direct send off screen and returns its release (nil: no direct sends).
    private let holdTime: TimeHold?
    /// An answer nothing waited for (the app was suspended or relaunched): the engine's next round goes on now.
    private let onAnswer: () -> Void

    private let lock = NSLock()
    private var entries: [Key: Entry] = [:]
    private var waiters: [Key: Waiter] = [:]
    private var answers: [Key: Answer] = [:]
    private var delivered: Set<String> = []
    private var cancelled: Set<Int> = []
    /// Files being written for a task not registered yet: `reconcile` leaves them.
    private var reserved: Set<String> = []
    private var adopted = false
    private var inFront = false
    /// Direct sends running now (FAST1), so a forget, a take-back or a new sign-in cancels them as it cancels tasks.
    private var directs: [UUID: (segmentID: Int64, revision: Int64, upload: String, authorization: String?, stop: DirectStop)] = [:]
    private var observers: [NSObjectProtocol] = []

    /// `waitLimit`: tests fix it; the app waits only while it is in front.
    init(session: ServerUploadSession, directory: URL, database: RecapDatabase, account: @escaping () -> AccountSession?,
         mode: @escaping () -> ServerProcessingMode, onAnswer: @escaping () -> Void, waitLimit: (() -> TimeInterval)? = nil,
         sleep: @escaping (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }, holdTime: TimeHold? = nil) {
        self.session = session; self.directory = directory; self.database = database; self.account = account
        self.mode = mode; self.onAnswer = onAnswer; self.fixedWait = waitLimit; self.sleep = sleep; self.holdTime = holdTime
        session.setFinishHandler { [weak self] in self?.finished($0) }
        // A forget's commit cancels at once what it made stale, so no copy of the forgotten audio stays on disk.
        observers.append(NotificationCenter.default.addObserver(forName: ProcessingForget.didCommit, object: nil, queue: nil) { [weak self] _ in
            guard let self else { return }
            Task.detached(priority: .userInitiated) { await self.reconcile() }
        })
        #if canImport(UIKit)
        observers.append(NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: nil) { [weak self] _ in
            self?.setInFront(true)
        })
        observers.append(NotificationCenter.default.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: nil) { [weak self] _ in
            self?.setInFront(false)
        })
        // Made after the app became active, the notification above has already gone by.
        Task { @MainActor [weak self] in
            let active = UIApplication.shared.applicationState == .active
            self?.setInFront(active)
        }
        #endif
    }
    deinit { for observer in observers { NotificationCenter.default.removeObserver(observer) } }
    private func setInFront(_ value: Bool) { lock.withLock { inFront = value } }
    private func waitLimit() -> TimeInterval {
        if let fixedWait { return fixedWait() }
        return lock.withLock { inFront } ? Self.foregroundWait : 0
    }

    // MARK: Descriptions and files

    static func describe(segmentID: Int64, revision: Int64, key: Key, file: String) -> String {
        [descriptionPrefix, String(segmentID), String(revision), key.uploadID, String(key.index), file].joined(separator: ":")
    }
    static func parse(_ description: String?) -> Described? {
        guard let parts = description?.split(separator: ":", omittingEmptySubsequences: false).map(String.init), parts.count == 6,
              parts[0] == descriptionPrefix, let segment = Int64(parts[1]), let revision = Int64(parts[2]), let index = Int(parts[4]),
              !parts[3].isEmpty, parts[5].hasSuffix(".chunk"), !parts[5].contains("/") else { return nil }
        return Described(segmentID: segment, revision: revision, key: Key(uploadID: parts[3], index: index), file: parts[5])
    }
    private func write(_ bytes: Data, name: String) throws {
        let protection = FileProtectionType.completeUntilFirstUserAuthentication
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.protectionKey: protection])
        var folder = directory
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        guard FileManager.default.createFile(atPath: directory.appendingPathComponent(name).path, contents: bytes,
                                             attributes: [.protectionKey: protection]) else { throw CocoaError(.fileWriteUnknown) }
    }
    private func remove(_ name: String) { try? FileManager.default.removeItem(at: directory.appendingPathComponent(name)) }
    /// Chunk files on disk now (names only).
    func files() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).filter { $0.hasSuffix(".chunk") }.sorted()
    }

    // MARK: ServerChunkTransport

    func mayStart(uploadID: String) -> Bool {
        lock.withLock {
            let uploads = Set(entries.keys.map(\.uploadID))
            return !uploads.contains(uploadID) && uploads.count < Self.maxUploads
        }
    }
    func takeDelivered(uploadID: String) -> Bool { lock.withLock { delivered.remove(uploadID) != nil } }
    func hasAnswer(uploadID: String) -> Bool { lock.withLock { answers.keys.contains { $0.uploadID == uploadID } } }

    func put(_ chunk: ServerChunk, api: ServerProcessingAPI) async throws -> ServerProcessingWire.UploadStatus {
        let sha = ServerSegmentUploader.hex(chunk.bytes)
        guard let request = api.chunkRequest(segmentUID: chunk.segmentUID, uploadID: chunk.uploadID, index: chunk.index,
                                             sha256: sha, cellular: chunk.cellular) else {
            return try await api.putChunk(segmentUID: chunk.segmentUID, uploadID: chunk.uploadID, index: chunk.index, bytes: chunk.bytes, cellular: chunk.cellular)
        }
        // Tasks iOS kept across a relaunch are known before any is made.
        if !lock.withLock({ adopted }) { await reconcile() }
        let key = Key(uploadID: chunk.uploadID, index: chunk.index)
        var retried = false
        while true {
            try Task.checkCancellation()
            let answer: Answer
            if let early = takeAnswer(key) {
                answer = early
            } else {
                let running = lock.withLock { () -> (mine: Bool, other: Bool) in
                    (entries[key] != nil, entries.keys.contains { $0.uploadID == key.uploadID && $0 != key })
                }
                if running.other { throw ServerChunkInFlight() }
                let limit = waitLimit()
                if !running.mine, limit <= 0, let status = try await sendDirect(chunk, api: api) { return status }
                // A cancelled direct send returns nil too: never hand that upload to iOS.
                try Task.checkCancellation()
                if !running.mine { try start(chunk, key: key, request: request) }
                answer = await wait(key, limit: limit)
            }
            switch answer {
            case .status(let status): return status
            case .failure(let error): throw error
            case .pending: throw ServerChunkInFlight()
            case .retry:
                // The task carried a token this iPhone no longer holds; once with the current one, then it is an answer.
                if retried { throw ServerProcessingError.answer(status: 401, code: nil) }
                retried = true
            }
        }
    }

    /// FAST1: off screen, the app sends a chunk directly within claimed background time, as it does for begin and complete.
    /// iOS treats tasks created while Recap is in the background as discretionary, which can delay uploads for hours. The
    /// app is already awake when a file closes during pendant streaming or when iOS wakes it, so this send adds no wake.
    /// If the server cannot be reached or time runs out, return nil so the chunk goes to iOS. As in `start`, a forget that
    /// commits after the bytes were read stops the send.
    private func sendDirect(_ chunk: ServerChunk, api: ServerProcessingAPI) async throws -> ServerProcessingWire.UploadStatus? {
        guard let holdTime else { return nil }
        let stop = DirectStop(), id = UUID()
        guard let release = await holdTime({ stop.cancel() }) else { return nil }
        defer { release() }
        // Registered before the check, as `start` does: a forget that commits from here on finds it (`reconcile`).
        let authorization = account().map { "Bearer " + $0.token }
        lock.withLock { directs[id] = (chunk.segmentID, chunk.forgetRevision, chunk.uploadID, authorization, stop) }
        defer { _ = lock.withLock { directs.removeValue(forKey: id) } }
        guard revision(chunk.segmentID) == chunk.forgetRevision else { throw ServerChunkInFlight() }
        let send = Task { try await api.putChunk(segmentUID: chunk.segmentUID, uploadID: chunk.uploadID, index: chunk.index,
                                                 bytes: chunk.bytes, cellular: chunk.cellular) }
        stop.watch(send)
        do { return try await withTaskCancellationHandler { try await send.value } onCancel: { stop.cancel() } }
        catch ServerProcessingError.unreachable { return nil }
        catch is CancellationError { return nil }
    }
    /// Cancels a direct send when its background time runs out, even if that happens before the send started.
    private final class DirectStop: @unchecked Sendable {
        private let lock = NSLock()
        private var send: Task<ServerProcessingWire.UploadStatus, Error>?
        private var stopped = false
        func watch(_ task: Task<ServerProcessingWire.UploadStatus, Error>) {
            let stop = lock.withLock { () -> Bool in send = task; return stopped }
            if stop { task.cancel() }
        }
        func cancel() {
            let task = lock.withLock { () -> Task<ServerProcessingWire.UploadStatus, Error>? in stopped = true; return send }
            task?.cancel()
        }
    }

    /// The answer that arrived with nothing waiting, for this chunk. Answers for earlier chunks of the upload are stale
    /// (the server moved past them) and go.
    private func takeAnswer(_ key: Key) -> Answer? {
        lock.withLock {
            for old in answers.keys where old.uploadID == key.uploadID && old.index < key.index { answers[old] = nil }
            return answers.removeValue(forKey: key)
        }
    }

    private func start(_ chunk: ServerChunk, key: Key, request: URLRequest) throws {
        var request = request
        if let token = account()?.token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        let name = "\(key.uploadID).\(key.index).\(UUID().uuidString.lowercased()).chunk"
        lock.withLock { _ = reserved.insert(name) }
        defer { lock.withLock { _ = reserved.remove(name) } }
        try write(chunk.bytes, name: name)
        let task = session.uploadTask(with: request, fromFile: directory.appendingPathComponent(name),
                                      description: Self.describe(segmentID: chunk.segmentID, revision: chunk.forgetRevision, key: key, file: name))
        lock.withLock {
            entries[key] = Entry(task: task, segmentID: chunk.segmentID, revision: chunk.forgetRevision, file: name,
                                 authorization: request.value(forHTTPHeaderField: "Authorization"))
        }
        // Registered first, checked second: a forget that commits from here on finds the entry (`reconcile`), and one
        // that committed since the file was read is seen now. Either way the stale bytes never go.
        guard revision(chunk.segmentID) == chunk.forgetRevision else {
            let dropped = lock.withLock { () -> Bool in
                guard entries[key]?.task === task else { return false }
                entries[key] = nil; cancelled.insert(task.taskIdentifier); return true
            }
            if dropped { task.cancel() }
            remove(name)
            throw ServerChunkInFlight()
        }
        task.resume()
    }
    /// Synchronous on purpose (GRDB's async overloads would be chosen from an async context).
    private func revision(_ segment: Int64) -> Int64? {
        try? database.queue.read { try TranscriptRepository.forgetRevision(in: $0, segmentID: segment) }
    }

    private func wait(_ key: Key, limit: TimeInterval) async -> Answer {
        if limit <= 0 { return takeAnswer(key) ?? .pending }
        let id = UUID(), sleep = sleep
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Answer, Never>) in
                let early = lock.withLock { () -> Answer? in
                    if let early = answers.removeValue(forKey: key) { return early }
                    if Task.isCancelled { return .pending }
                    waiters.removeValue(forKey: key)?.continuation.resume(returning: .pending)
                    waiters[key] = Waiter(id: id, continuation: continuation)
                    return nil
                }
                if let early { continuation.resume(returning: early); return }
                Task.detached { [weak self] in
                    try? await sleep(limit)
                    self?.resolve(key, id: id)
                }
            }
        } onCancel: {
            self.resolve(key, id: id)
        }
    }
    /// Ends this wait on `key` (a time limit, a cancelled caller) if it is still waiting.
    private func resolve(_ key: Key, id: UUID) {
        let waiter = lock.withLock { () -> Waiter? in
            guard waiters[key]?.id == id else { return nil }
            return waiters.removeValue(forKey: key)
        }
        waiter?.continuation.resume(returning: .pending)
    }

    // MARK: Answers

    private enum Delivery { case ignored, waiter(Waiter), stored, lost(Waiter?) }
    private func finished(_ finish: ServerUploadFinish) {
        guard let described = Self.parse(finish.taskDescription) else { return }
        let key = described.key
        remove(described.file)
        // Cancelled by iOS, not here (the app was force-quit, the session was reset): the server said nothing, so it
        // is no outage; the chunk goes again in the next round.
        let lost = (finish.error as? URLError)?.code == .cancelled
        let current = account().map { "Bearer " + $0.token }
        let answer: Answer
        if finish.error != nil || finish.status == nil {
            answer = .failure(ServerProcessingError.unreachable)
        } else if finish.status == 401, let current, current != finish.authorization {
            answer = .retry
        } else {
            do { answer = .status(try ServerProcessingClient.chunkAnswer(status: finish.status ?? 0, body: finish.body)) }
            catch { answer = .failure(error) }
        }
        let delivery = lock.withLock { () -> Delivery in
            if cancelled.remove(finish.taskIdentifier) != nil { return .ignored }
            if entries[key]?.task.taskIdentifier == finish.taskIdentifier { entries[key] = nil }
            if lost { return .lost(waiters.removeValue(forKey: key)) }
            if let waiter = waiters.removeValue(forKey: key) { return .waiter(waiter) }
            answers[key] = answer
            if case .status = answer { delivered.insert(key.uploadID) }
            return .stored
        }
        switch delivery {
        case .ignored: return  // cancelled here: nobody needs its answer
        case .waiter(let waiter): waiter.continuation.resume(returning: answer)
        case .stored: onAnswer()
        case .lost(let waiter):
            waiter?.continuation.resume(returning: .pending)
            onAnswer()
        }
    }

    // MARK: Reconciling

    func reconcile() async {
        var listed: [ServerUploadTask]?
        if !lock.withLock({ adopted }) { listed = await session.allTasks() }
        let cost = HeatActivity.begin(); defer { HeatActivity.end("server_chunk_reconcile", cost) }
        let authorization = account().map { "Bearer " + $0.token }
        let live = authorization == nil || !mode().usesServer ? [:] : liveUploads()
        let (drop, waiting) = lock.withLock { () -> ([ServerUploadTask], [Waiter]) in
            var drop: [ServerUploadTask] = []
            if let listed, !adopted {
                adopted = true
                for task in listed where task.state == .running || task.state == .suspended {
                    guard let described = Self.parse(task.taskDescription), entries[described.key] == nil else {
                        cancelled.insert(task.taskIdentifier); drop.append(task); continue
                    }
                    entries[described.key] = Entry(task: task, segmentID: described.segmentID, revision: described.revision,
                                                   file: described.file, authorization: task.originalRequest?.value(forHTTPHeaderField: "Authorization"))
                }
            }
            var waiting: [Waiter] = []
            // One task per upload: the lowest index is the one the server waits for.
            let lowest = Dictionary(entries.keys.map { ($0.uploadID, $0.index) }, uniquingKeysWith: { min($0, $1) })
            for (key, entry) in entries {
                let row = live[entry.segmentID]
                let keeps = row?.upload == key.uploadID && row?.revision == entry.revision
                    && entry.authorization == authorization && lowest[key.uploadID] == key.index
                if keeps { continue }
                entries[key] = nil
                cancelled.insert(entry.task.taskIdentifier); drop.append(entry.task)
                if let waiter = waiters.removeValue(forKey: key) { waiting.append(waiter) }
            }
            let uploads = Set(live.values.map(\.upload))
            for key in answers.keys where !uploads.contains(key.uploadID) { answers[key] = nil }
            delivered.formIntersection(uploads)
            return (drop, waiting)
        }
        for task in drop { task.cancel() }
        for waiter in waiting { waiter.continuation.resume(returning: .pending) }
        // A direct send whose bytes may no longer go stops too; its caller then finds the forget and drops the chunk.
        let stale = lock.withLock { () -> [DirectStop] in
            directs.values.filter { send in
                let row = live[send.segmentID]
                return !(row?.upload == send.upload && row?.revision == send.revision && send.authorization == authorization)
            }.map(\.stop)
        }
        for stop in stale { stop.cancel() }
        // Listed first, judged under the lock second: a file on disk was reserved before it was written and stays
        // reserved until its entry exists, so a chunk `start` is handing to iOS right now is never taken for unused.
        let present = files()
        let unused = lock.withLock { () -> [String] in
            let used = Set(entries.values.map(\.file)).union(reserved)
            return present.filter { !used.contains($0) }
        }
        for name in unused { remove(name) }
    }
    /// Each segment that may upload now (contract 1.3), with its upload id and forget revision. Synchronous on purpose.
    private func liveUploads() -> [Int64: (upload: String, revision: Int64)] {
        let rows = try? database.queue.read { db in
            try Row.fetchAll(db, sql: """
                SELECT sp.segment_id,sp.upload_id,COALESCE((SELECT MAX(id) FROM forgotten_range WHERE segment_id=s.id),0)+s.forget_mutations AS revision
                FROM server_processing sp JOIN segment s ON s.id=sp.segment_id
                WHERE sp.state IN ('waiting','uploading','keep_only') AND sp.upload_id IS NOT NULL
                """)
        }
        var live: [Int64: (upload: String, revision: Int64)] = [:]
        for row in rows ?? [] {
            let segment: Int64 = row["segment_id"], upload: String = row["upload_id"], revision: Int64 = row["revision"]
            live[segment] = (upload, revision)
        }
        return live
    }
}

extension ServerBackgroundChunks {
    /// Claims background time; the argument runs if iOS takes the time back first. Returns the release (called once
    /// the send ends), or nil when iOS refused the time.
    typealias TimeHold = (@escaping @Sendable () -> Void) async -> (() -> Void)?

    /// The app's chunk sender: the process's background session, its files beside the capture files.
    static func live(root: URL, database: RecapDatabase, account: @escaping () -> AccountSession?,
                     mode: @escaping () -> ServerProcessingMode, onAnswer: @escaping () -> Void) -> ServerBackgroundChunks {
        ServerBackgroundChunks(session: ServerUploadURLSession.shared, directory: root.appendingPathComponent("server-upload", isDirectory: true),
                               database: database, account: account, mode: mode, onAnswer: onAnswer, holdTime: liveHold)
    }

    /// `UIApplication` background time for one direct send. It is handed back as soon as the send ends, and at once
    /// when iOS says the time is up (the send is cancelled then and the chunk goes to iOS instead).
    static let liveHold: TimeHold? = {
        #if canImport(UIKit)
        return { expired in
            final class Claim: @unchecked Sendable {
                let lock = NSLock()
                var id = UIBackgroundTaskIdentifier.invalid
                var ended = false
                /// The identifier to end, once.
                func take() -> UIBackgroundTaskIdentifier? {
                    lock.withLock {
                        guard !ended else { return nil }
                        ended = true
                        return id
                    }
                }
            }
            let claim = Claim()
            let id = await MainActor.run { () -> UIBackgroundTaskIdentifier in
                let id = UIApplication.shared.beginBackgroundTask(withName: "Recap upload") {
                    expired()
                    if let id = claim.take(), id != .invalid { UIApplication.shared.endBackgroundTask(id) }
                }
                // An expiry that came before the identifier was stored could not end it: end it here.
                let expiredEarly = claim.lock.withLock { () -> Bool in claim.id = id; return claim.ended }
                if expiredEarly, id != .invalid { UIApplication.shared.endBackgroundTask(id); return .invalid }
                return id
            }
            guard id != .invalid else { return nil }
            return {
                guard let id = claim.take(), id != .invalid else { return }
                Task { @MainActor in UIApplication.shared.endBackgroundTask(id) }
            }
        }
        #else
        return nil
        #endif
    }()
}
