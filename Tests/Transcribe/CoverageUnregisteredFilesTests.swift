import XCTest
import GRDB
@testable import Recap

/// `coverage()` must see capture files that have no `segment` row yet (R3). Every test names the
/// failure it catches. No test reaches the network.
private struct ListingFailure: Error {}

/// Silence: the file is read to its end and nothing is written.
private final class SilenceEngine: STTEngine {
    let results: AsyncThrowingStream<TimedTranscript, Error>
    private let continuation: AsyncThrowingStream<TimedTranscript, Error>.Continuation
    init() {
        let pair = AsyncThrowingStream<TimedTranscript, Error>.makeStream()
        results = pair.stream; continuation = pair.continuation
    }
    func ingest(_ pcm: PCMChunk) async throws {}
    func finish() async throws { continuation.finish() }
}

private final class Clock: @unchecked Sendable { var value: Int64 = 0 }

final class CoverageUnregisteredFilesTests: XCTestCase {
    private static let parallelLock = NSLock()

    override func setUp() {
        Self.parallelLock.lock()
    }

    override func tearDown() {
        Self.parallelLock.unlock()
    }
    private let T: Int64 = 1_800_000_000_000 // the end of the conversation's last line, in ms
    private let settings = ConversationBuilder.JobSettings(provider: "xai", model: "grok-4.7", effort: "low")

    private func tempRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cov-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
    private func packet() throws -> Data {
        let bytes = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: "known-speech", withExtension: "frames")))
        let size: UInt16 = try bytes.integer(at: 0)
        return bytes.subdata(in: 2..<(2 + Int(size)))
    }
    /// A real capture file written and closed by a `CaptureStore` in `directory`, starting at `start` ms.
    @discardableResult
    private func writeFile(in directory: URL, start: Int64, frames: Int = 5) throws -> URL {
        let store = try CaptureStore(directory: directory)
        let opus = try packet()
        for i in 0..<frames { try store.append(CapturedFrame(arrivalUnixMilliseconds: UInt64(start) + UInt64(i * 20), packetID: UInt16(i), source: .live, opus: opus)) }
        let url = try XCTUnwrap(store.openFileURL)
        try store.close()
        return url
    }
    /// A conversation's last line, ending at `end`, announced to the outbox. Synchronous: GRDB would pick its async overload in an async test.
    fileprivate static func addLine(_ repository: TranscriptRepository, end: Int64) throws {
        try repository.database.queue.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO segment(id,start_time,uid) VALUES(1,0.0,'00000000-0000-0000-0000-000000000001')")
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(1,?,?,'hello there','fixture')", arguments: [Double(end - 10_000) / 1000, Double(end) / 1000])
            try db.execute(sql: "INSERT INTO transcript_change(segment_id,kind,start_time,end_time,words_changed,created_at) VALUES(1,'added',?,?,1,0)", arguments: [end - 10_000, end])
        }
    }
    private func fileSize(_ url: URL) throws -> UInt64 { UInt64(try Data(contentsOf: url).count) }
    private func segmentID(_ repository: TranscriptRepository, _ url: URL) throws -> Int64 {
        let path = String(url.resolvingSymlinksInPath().standardizedFileURL.path.dropFirst(repository.root.path.count + 1))
        return try XCTUnwrap(try repository.database.queue.read { try Int64.fetchOne($0, sql: "SELECT id FROM segment WHERE audio_path=?", arguments: [path]) })
    }
    /// Registers the file and consumes it to its end, so it seals.
    private func registerAndConsume(_ repository: TranscriptRepository, _ url: URL, start: Int64) throws {
        try repository.register(url: url)
        let id = try segmentID(repository, url)
        try repository.commit(segment: id, frameCount: 5, results: [], consumedThrough: start + 80)
        try repository.finish(segment: id, consumedFileSize: try fileSize(url))
    }

    /// A repository, the conversation builder over its database, and one open conversation whose last line ends at T.
    private final class Rig {
        let repository: TranscriptRepository
        let store: ProcessingStore
        let builder: ConversationBuilder
        let clock = Clock()
        init(repository: TranscriptRepository, end: Int64, settings: ConversationBuilder.JobSettings) throws {
            self.repository = repository
            let clock = self.clock
            store = ProcessingStore(database: repository.database, calendar: Calendar(identifier: .gregorian), now: { clock.value })
            builder = ConversationBuilder(store: store, coverage: { try repository.coverage(in: $0) }, now: { clock.value }, settings: { settings })
            try CoverageUnregisteredFilesTests.addLine(repository, end: end)
            clock.value = end + 1_000
            try builder.drain()
        }
        var states: [String] { (try? repository.database.queue.read { try String.fetchAll($0, sql: "SELECT state FROM conversation WHERE state!='merged' ORDER BY id") }) ?? ["?"] }
        var jobs: Int { (try? repository.database.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM job") }) ?? -1 }
    }
    private func makeRig(root: URL) throws -> Rig {
        let repository = try TranscriptRepository(database: RecapDatabase(path: ":memory:"), root: root, rewriteAfterCommit: false)
        let rig = try Rig(repository: repository, end: T, settings: settings)
        XCTAssertEqual(rig.states, ["open"])
        rig.clock.value = T + 600_000 // 10 minutes later
        return rig
    }

    /// Catches the blind spot itself: a file that was written and closed but has no segment row is in neither
    /// the unsealed rows nor the open files, so the drain closed the conversation and queued a paid extraction
    /// for a truncated conversation. Coverage must be the file's start, and release only when it seals.
    func testClosedUnregisteredCaptureFileHoldsCoverageUntilItIsConsumed() throws {
        let root = try tempRoot()
        let rig = try makeRig(root: root)
        let url = try writeFile(in: root.appendingPathComponent("audio/live"), start: T + 30_000)
        XCTAssertFalse(CaptureStore.isOpen(url))
        XCTAssertEqual(try rig.repository.coverage(), T + 30_000)
        try rig.builder.drain()
        XCTAssertEqual(rig.states, ["open"], "30 s after the last line is not 120 s")
        XCTAssertEqual(rig.jobs, 0, "no extraction may be queued for a conversation that cannot close yet")
        try registerAndConsume(rig.repository, url, start: T + 30_000)
        XCTAssertNil(try rig.repository.coverage())
        try rig.builder.drain()
        XCTAssertEqual(rig.states, ["closed"])
        XCTAssertEqual(rig.jobs, 1)
    }

    /// Catches a fix that keeps conversations open forever: each kind of file that holds no pending audio
    /// (a closed 0-byte file, a recorded skip, an import's file, a deleted file, a sealed segment) leaves
    /// coverage nil, and the conversation closes.
    func testFilesThatHoldNoPendingAudioDoNotHoldCoverage() throws {
        let start = T + 30_000
        let cases: [(String, (Rig, URL) throws -> Void)] = [
            ("closed 0-byte tracked file", { _, root in
                let url = root.appendingPathComponent("audio/live/\(start)-\(UUID().uuidString).opuslog")
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try CaptureStore.createTrackedFile(url); CaptureStore.markClosed(url)
            }),
            ("recorded skip", { rig, root in
                let url = try self.writeFile(in: root.appendingPathComponent("audio/live"), start: start)
                try rig.repository.recordSkip(url: url, reason: "fixture")
            }),
            ("under audio/external", { _, root in
                try self.writeFile(in: root.appendingPathComponent("audio/external/abc"), start: start)
            }),
            ("deleted from disk", { _, root in
                try FileManager.default.removeItem(at: try self.writeFile(in: root.appendingPathComponent("audio/live"), start: start))
            }),
            ("sealed segment row", { rig, root in
                try self.registerAndConsume(rig.repository, try self.writeFile(in: root.appendingPathComponent("audio/live"), start: start), start: start)
            })
        ]
        for (name, setup) in cases {
            let root = try tempRoot()
            let rig = try makeRig(root: root)
            try setup(rig, root)
            XCTAssertNil(try rig.repository.coverage(), name)
            try rig.builder.drain()
            XCTAssertEqual(rig.states, ["closed"], name)
            XCTAssertEqual(rig.jobs, 1, name)
        }
    }

    /// A storage whose listing and per-file registration can be replaced.
    private func launch(root: URL, listAudioFiles: @escaping (URL) throws -> [URL] = RecapStorage.audioFiles,
                        registerAudioFile: @escaping (TranscriptRepository, URL) throws -> Void = { try $0.register(url: $1) }) throws -> (RecapStorage, TranscriptRepository, Rig) {
        let storage = try RecapStorage(root: root, listAudioFiles: listAudioFiles, registerAudioFile: registerAudioFile)
        let repository = try TranscriptRepository(storage: storage, holdCoverageUntilFirstListing: true)
        let rig = try Rig(repository: repository, end: T, settings: settings)
        rig.clock.value = T + 600_000
        return (storage, repository, rig)
    }
    /// A capture file from an earlier process: written under another root, then placed in this root's `audio/live`.
    private func previousProcessFile(into storage: RecapStorage, start: Int64) throws -> URL {
        let other = try tempRoot()
        let written = try writeFile(in: other.appendingPathComponent("audio/live"), start: start)
        let url = storage.liveDirectory.appendingPathComponent(written.lastPathComponent)
        try FileManager.default.copyItem(at: written, to: url)
        XCTAssertFalse(CaptureStore.wasCreated(url, after: 0), "this process never created it under that path")
        return url
    }

    /// Catches the launch drain closing before registration (a file of an earlier process is unknown until the
    /// first listing), a failed historical registration releasing coverage, and an incomplete listing opening the hold.
    func testLaunchHoldsCoverageUntilTheFirstListingAndAFailedFileKeepsHoldingIt() throws {
        // The listing succeeds.
        do {
            let root = try tempRoot()
            let (storage, repository, rig) = try launch(root: root)
            let url = try previousProcessFile(into: storage, start: T + 30_000)
            XCTAssertEqual(try repository.coverage(), 0)
            try rig.builder.drain()
            XCTAssertEqual(rig.states, ["open"], "nothing closes before the listing")
            XCTAssertEqual(rig.jobs, 0)
            try storage.registerAudioFiles(in: repository)
            XCTAssertEqual(try repository.coverage(), T + 30_000)
            try rig.builder.drain()
            XCTAssertEqual(rig.states, ["open"])
            let id = try segmentID(repository, url)
            try repository.commit(segment: id, frameCount: 5, results: [], consumedThrough: T + 30_080)
            try repository.finish(segment: id, consumedFileSize: try fileSize(url))
            XCTAssertNil(try repository.coverage())
            try rig.builder.drain()
            XCTAssertEqual(rig.states, ["closed"])
            XCTAssertEqual(rig.jobs, 1)
        }
        // Registration of that file fails with a plain error: the listing still ends, the file holds coverage,
        // and a later successful registration (once sealed) releases it.
        do {
            let root = try tempRoot()
            let (storage, repository, rig) = try launch(root: root, registerAudioFile: { _, _ in throw ListingFailure() })
            let url = try previousProcessFile(into: storage, start: T + 30_000)
            XCTAssertThrowsError(try storage.registerAudioFiles(in: repository)) { XCTAssertTrue($0 is ListingFailure) }
            XCTAssertEqual(try repository.coverage(), T + 30_000, "the hold is open, the failed file holds its own start")
            try rig.builder.drain()
            XCTAssertEqual(rig.states, ["open"])
            try registerAndConsume(repository, url, start: T + 30_000)
            XCTAssertNil(try repository.coverage(), "a segment row releases the failed file")
            try rig.builder.drain()
            XCTAssertEqual(rig.states, ["closed"])
        }
        // The listing itself throws: the hold stays on.
        do {
            let root = try tempRoot()
            let (storage, repository, rig) = try launch(root: root, listAudioFiles: { _ in throw ListingFailure() })
            XCTAssertThrowsError(try storage.registerAudioFiles(in: repository))
            XCTAssertEqual(try repository.coverage(), 0)
            try rig.builder.drain()
            XCTAssertEqual(rig.states, ["open"])
            XCTAssertEqual(rig.jobs, 0)
        }
    }

    @MainActor
    private final class NoScheduler: TranscriptCatchUpScheduling {
        func after(_ seconds: TimeInterval, _ action: @escaping @MainActor () -> Void) -> () -> Void { {} }
    }
    @MainActor
    private func settle(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(20)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(condition(), "Async work did not settle", file: file, line: line)
    }

    /// Catches the drain running before registration in the real model: the first drain (launch) must leave the
    /// conversation open while a previous process's file is still unlisted, and the conversation closes only
    /// after the pass has registered and sealed that file.
    @MainActor
    func testTheModelsLaunchDrainRunsBeforeRegistrationAndLeavesTheConversationOpen() async throws {
        let root = try tempRoot()
        let firstDrainDone = DispatchSemaphore(value: 0)
        let listed = Flag()
        let storage = try RecapStorage(root: root, listAudioFiles: { directory in
            // The pass waits here until the test has seen the first drain finish.
            listed.value = true
            XCTAssertEqual(firstDrainDone.wait(timeout: .now() + 20), .success)
            return try RecapStorage.audioFiles(directory)
        })
        let repository = try TranscriptRepository(storage: storage, holdCoverageUntilFirstListing: true)
        // The conversation ended an hour ago; the file of the previous process starts 30 s after it.
        let end = Int64(Date().timeIntervalSince1970 * 1000) - 3_600_000
        try Self.addLine(repository, end: end)
        _ = try previousProcessFile(into: storage, start: end + 30_000)
        let coordinator = TranscriptionCoordinator(repository: repository, storage: storage) { SilenceEngine() }
        let model = TranscriptsModel(storage: storage, repository: repository, coordinator: coordinator, isActive: { true }, scheduler: NoScheduler())
        let states = { (try? repository.database.queue.read { try String.fetchAll($0, sql: "SELECT state FROM conversation WHERE state!='merged'") }) ?? [] }
        model.catchUp()
        await settle { listed.value && !model.isDraining && states() == ["open"] }
        XCTAssertNil(model.lastDrainError)
        XCTAssertEqual(states(), ["open"], "the launch drain ran before the file was registered")
        firstDrainDone.signal()
        await settle { states() == ["closed"] }
        XCTAssertNil(model.lastDrainError)
        model.enteredBackground()
    }

    /// Catches a lock-order inversion: `coverage(in:)` runs inside the drain's write transaction while
    /// `register(url:)` holds the registration lock and waits for the database queue. Coverage reaches the new
    /// code (a closed unregistered file and a failed-file entry exist) while a second thread registers files.
    func testCoverageInsideAWriteTransactionAndRegistrationDoNotDeadlock() throws {
        let root = try tempRoot()
        let repository = try TranscriptRepository(database: RecapDatabase(path: ":memory:"), root: root, rewriteAfterCommit: false)
        let live = root.appendingPathComponent("audio/live")
        let unregistered = try writeFile(in: live, start: T + 30_000)
        let failed = try writeFile(in: live, start: T + 60_000)
        repository.noteRegistrationFailed(url: failed)
        XCTAssertEqual(try repository.coverage(), T + 30_000)
        let toRegister = try (0..<40).map { try writeFile(in: live, start: T + 100_000 + Int64($0) * 1_000) }
        let group = DispatchGroup()
        let reached = Flag(), failures = Box<[String]>([])
        group.enter()
        Thread.detachNewThread {
            defer { group.leave() }
            for _ in 0..<400 {
                do {
                    let value = try repository.database.queue.write { try repository.coverage(in: $0) }
                    if value == nil || value! > self.T + 30_000 { failures.value.append("coverage \(String(describing: value))") }
                    reached.value = true
                } catch { failures.value.append("\(error)") }
            }
        }
        group.enter()
        Thread.detachNewThread {
            defer { group.leave() }
            for url in toRegister {
                do { try repository.register(url: url) } catch { failures.value.append("\(error)") }
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 30), .success, "coverage(in:) and register(url:) deadlocked")
        XCTAssertTrue(reached.value)
        XCTAssertEqual(failures.value, [])
        _ = unregistered
    }
}

// Flag and Box come from Tests/Processing/ProcessingTestSupport.swift (shared test helpers).
