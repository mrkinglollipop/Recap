import XCTest
import GRDB
@testable import Recap

/// The fixture's clock and sign-in, shared with the engine's closures.
final class ServerFixtureState {
    var clock: Int64 = 1_700_000_100_000
    var signedIn = true
    var hostedMembership: HostedCloudMembership?
    var phoneEngines = 0
    /// Awaited by the phone's engine before it finishes a segment (nothing is sealed until it returns).
    var phoneGate: (() async -> Void)?
}

/// One closed capture file, a repository, the engine (a round runs only when the test calls `tick()`) and a
/// transcription coordinator wired to it, as the app wires them.
final class ServerProcessingFixture {
    static let start: UInt64 = 1_700_000_000_000
    static let session = AccountSession(token: "fixture-token", accountID: "fixture-account", appleUser: "fixture-user", created: false)
    let root: URL
    let repository: TranscriptRepository
    let server = FakeProcessingServer()
    let state = ServerFixtureState()
    let defaults: UserDefaults
    let engine: ServerProcessingEngine
    let coordinator: TranscriptionCoordinator
    let url: URL
    var phoneEngines: Int { state.phoneEngines }
    var database: RecapDatabase { repository.database }
    var clock: Int64 {
        get { state.clock }
        set { state.clock = newValue }
    }

    /// `withEngine: false` is today's app, with no Recap server engine at all. `api`: what the engine talks to, made
    /// over the in-memory server (the server itself when nil).
    init(test: XCTestCase, mode: ServerProcessingMode, frames: Int = 250, withEngine: Bool = true,
         voiceprints: (@MainActor (ServerProcessingMode, String?) -> Void)? = nil, autoRun: Bool = false,
         api: ((FakeProcessingServer) -> ServerProcessingAPI)? = nil, account: AccountSession = ServerProcessingFixture.session,
         roundPriority: TaskPriority = .utility, hostedMembership: HostedCloudMembership? = nil,
         personalCloudDraft: Bool = false) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("srv1-" + UUID().uuidString)
        self.root = root
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        test.addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        defaults = UserDefaults(suiteName: "srv1-" + UUID().uuidString)!
        repository = try TranscriptRepository(database: RecapDatabase(path: root.appendingPathComponent("recap.sqlite").path), root: root)
        let state = state, server = server
        let madeAPI = api?(server)
        server.now = { state.clock }
        state.hostedMembership = hostedMembership
        if hostedMembership != nil { server.capabilitiesAnswer.hostedAudioScope = true }
        let engineSleep: (TimeInterval) async throws -> Void = autoRun
            ? { _ in try await Task.sleep(for: .seconds(3_600)) }
            : { _ in }
        engine = ServerProcessingEngine(repository: repository, defaults: defaults,
                                        session: { state.signedIn ? account : nil },
                                        makeAPI: { _ in madeAPI ?? server }, clock: { state.clock }, sleep: engineSleep, autoRun: autoRun, voiceprints: voiceprints,
                                        roundPriority: roundPriority, hostedMembership: { state.hostedMembership },
                                        makeHostedAPI: { _ in server })
        let phone: () -> any STTEngine = {
            state.phoneEngines += 1
            return ServerTestSTT(beforeFinish: { await state.phoneGate?() })
        }
        let draft: DraftTranscriber? = personalCloudDraft ? DraftTranscriber(database: repository.database, engines: .init(
            route: { _ in CTX1Tests.route(.cloud) },
            cloud: { _ in
                XCTFail("A hosted recording returned to this phone cannot spend a personal key.")
                throw ProviderError.transport
            },
            parakeet: { nil }, apple: phone, phoneFallback: { phone() })) : nil
        coordinator = TranscriptionCoordinator(repository: repository, maxChunkSeconds: 30, draft: draft,
                                                server: withEngine ? engine : nil, makeEngine: { phone() })
        try repository.database.queue.write { try AccountSettings.set($0, value: mode.rawValue, forKey: ServerProcessingMode.settingKey) }
        let data = try Data(contentsOf: XCTUnwrap(Bundle(for: ServerProcessingFixture.self).url(forResource: "known-speech", withExtension: "frames")))
        let size: UInt16 = try data.integer(at: 0)
        let packet = data.subdata(in: 2..<(2 + Int(size)))
        let store = try CaptureStore(directory: root.appendingPathComponent("audio"), rotationSeconds: 3600)
        for index in 0..<frames {
            try store.append(CapturedFrame(arrivalUnixMilliseconds: Self.start + UInt64(index * 20), packetID: UInt16(truncatingIfNeeded: index),
                                           source: .live, opus: packet))
        }
        try store.close()
        url = try XCTUnwrap(store.segmentURLs().first)
        try repository.register(url: url)
    }
    /// The engine as the app's (`ServerProcessingEngine.current`) until the test ends, when it stops. With `autoRun`, the
    /// code under test that wakes the app's engine starts a real round, with no `tick()`.
    func makeCurrent(_ test: XCTestCase) {
        ServerProcessingEngine.setCurrentForTesting(engine)
        let engine = engine
        test.addTeardownBlock {
            engine.stop()
            ServerProcessingEngine.setCurrentForTesting(nil)
        }
    }
    func setMode(_ mode: ServerProcessingMode) throws {
        try database.queue.write { try AccountSettings.set($0, value: mode.rawValue, forKey: ServerProcessingMode.settingKey) }
    }
    /// Synchronous on purpose: in an async test GRDB's async overloads would be chosen.
    func write<T>(_ body: (Database) throws -> T) throws -> T { try database.queue.write(body) }
    func execute(_ sql: String, _ arguments: StatementArguments = []) throws {
        try database.queue.write { try $0.execute(sql: sql, arguments: arguments) }
    }
    /// A forgotten range as the Forget flow records it (`'none'`: no local rewrite is pending).
    func forget(_ start: Int64, _ end: Int64, localAudio: String = "none") throws {
        let segment = try segmentID()
        try execute("INSERT INTO forgotten_range(segment_id,start_time,end_time,local_audio) VALUES(?,?,?,?)", [segment, start, end, localAudio])
    }
    func int(_ sql: String, _ arguments: StatementArguments = []) throws -> Int64? {
        try database.queue.read { try Int64.fetchOne($0, sql: sql, arguments: arguments) }
    }
    func string(_ sql: String, _ arguments: StatementArguments = []) throws -> String? {
        try database.queue.read { try String.fetchOne($0, sql: sql, arguments: arguments) }
    }
    func strings(_ sql: String, _ arguments: StatementArguments = []) throws -> [String] {
        try database.queue.read { try String.fetchAll($0, sql: sql, arguments: arguments) }
    }
    func segmentID() throws -> Int64 { try XCTUnwrap(try int("SELECT id FROM segment WHERE audio_path IS NOT NULL ORDER BY id LIMIT 1")) }
    func uid() throws -> String { try XCTUnwrap(try string("SELECT uid FROM segment WHERE audio_path IS NOT NULL ORDER BY id LIMIT 1")) }
    func processingState() throws -> String? { try string("SELECT state FROM server_processing ORDER BY segment_id LIMIT 1") }
    func job() throws -> String { try XCTUnwrap(try string("SELECT job_id FROM server_processing ORDER BY segment_id LIMIT 1")) }
    func chunkEngines() throws -> [String] { try strings("SELECT engine FROM transcript_chunk ORDER BY start_time,id") }
    func chunkTexts() throws -> [String] { try strings("SELECT text FROM transcript_chunk ORDER BY start_time,id") }
    func sealed() throws -> Int64? {
        let segment = try segmentID()
        return try int("SELECT sealed FROM transcription_progress WHERE segment_id=?", [segment])
    }
    var reachability: ServerReachability { ServerReachability(defaults: defaults, account: Self.session.accountID) }
    func advance(minutes: Double) { state.clock += Int64(minutes * 60_000) }
    /// A closed conversation over the file, which the phone's diarization pass needs before it labels voices.
    func closeConversation() throws {
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state) VALUES(?,?,'2023-11-14','closed')",
                           arguments: [Int64(Self.start), Int64(Self.start) + 10_000])
        }
    }
    /// The file as an outside import (contract 7.1: imports never go to the server).
    func makeImport() throws {
        let segment = try segmentID()
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO outside_import(id,uid,kind,door,recorded_at,time_source,state,created_at) VALUES(1,'import-1','audio','picker',0,'owner','ready',0)")
            try db.execute(sql: "UPDATE segment SET import_id=1 WHERE id=?", arguments: [segment])
        }
    }

    /// A second closed pendant file `offset` ms after the first, registered like it: its URL and segment id.
    func addSegment(after offset: UInt64, frames: Int = 250) throws -> (url: URL, segment: Int64) {
        let data = try Data(contentsOf: XCTUnwrap(Bundle(for: ServerProcessingFixture.self).url(forResource: "known-speech", withExtension: "frames")))
        let size: UInt16 = try data.integer(at: 0)
        let packet = data.subdata(in: 2..<(2 + Int(size)))
        let store = try CaptureStore(directory: root.appendingPathComponent("audio-\(offset)"), rotationSeconds: 3600)
        for index in 0..<frames {
            try store.append(CapturedFrame(arrivalUnixMilliseconds: Self.start + offset + UInt64(index * 20), packetID: UInt16(truncatingIfNeeded: index),
                                           source: .live, opus: packet))
        }
        try store.close()
        let file = try XCTUnwrap(store.segmentURLs().first)
        try repository.register(url: file)
        let segment = try XCTUnwrap(try int("SELECT id FROM segment WHERE audio_path IS NOT NULL ORDER BY id DESC LIMIT 1"))
        return (file, segment)
    }

    /// A format-1 result for `job`, made as the server would from this file (contract 3.1), with the phone's own counts.
    /// `file` and `segment` pick another segment than the first (`addSegment`), starting at `startMs`.
    func resultBody(job: String, pieces: [(Int64, Int64, String)], batches: [[String: Any]] = [], model: String = "wespeaker-resnet34-fixture",
                    sha: String? = nil, forgetRevision: Int64? = nil, through: Int64? = nil, format: Int = 1,
                    file: URL? = nil, segment other: Int64? = nil, startMs: Int64? = nil) throws -> Data {
        let url = file ?? self.url
        let bytes = try Data(contentsOf: url)
        let local = try XCTUnwrap(try ServerResultIngest.count(url: url, byteLimit: UInt64(bytes.count)))
        let segment = try other ?? segmentID()
        let current = try database.queue.read { try TranscriptRepository.forgetRevision(in: $0, segmentID: segment) }
        let segmentUID = try XCTUnwrap(try string("SELECT uid FROM segment WHERE id=?", [segment]))
        let body: [String: Any] = [
            "server_time_ms": state.clock, "format": format, "job_id": job, "kind": "process", "segment_uid": segmentUID, "generation": 0,
            "audio_sha256": sha ?? ServerSegmentUploader.hex(bytes), "forget_revision": forgetRevision ?? current,
            "start_ms": startMs ?? Int64(Self.start), "consumed_through_ms": through ?? local.through, "frames": local.frames,
            "stt": ["engine": "recap-server", "model": "parakeet-tdt-0.6b-v3", "quantization": "int8", "version": "sherpa-onnx fixture", "rank": 20] as [String: Any],
            "pieces": pieces.map { piece -> [String: Any] in
                ["start_ms": piece.0, "end_ms": piece.1, "text": piece.2, "words": [[piece.0, piece.1, piece.2] as [Any]]]
            },
            "diarization": ["pipeline": "fixture", "segmentation": "fixture", "embedding_model": model, "version": "fixture"],
            "batches": batches,
            "timing": ["audio_seconds": 5.0, "compute_seconds": 1.0]]
        return try JSONSerialization.data(withJSONObject: body)
    }
    /// A 256-value unit vector as the wire carries it (`VoiceMath.encode`, base64).
    static func embedding(_ seed: Int) -> String {
        let vector = (0..<256).map { Float(($0 * 7 + seed * 13) % 17) - 8 }
        return VoiceMath.encode(VoiceMath.normalized(vector) ?? vector).base64EncodedString()
    }
}
