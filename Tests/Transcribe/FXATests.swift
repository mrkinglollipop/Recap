import XCTest
import GRDB
@testable import Recap

final class FXATests: XCTestCase {
    private let cloud = STTProvenance(engine: "openrouter", model: "fixture", quantization: "cloud", version: "1", rank: 30)
    override func tearDown() { UpgradeAim.current = .unknown; super.tearDown() }

    private func fixture() throws -> TranscriptRepository {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fxa-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return try TranscriptRepository(database: RecapDatabase(path: root.appendingPathComponent("recap.sqlite").path), root: root, rewriteAfterCommit: false)
    }
    @discardableResult private func audio(_ r: TranscriptRepository, at: UInt64 = 100_000, frames: Int = 10) throws -> URL {
        let bytes = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: "known-speech", withExtension: "frames")))
        let length: UInt16 = try bytes.integer(at: 0)
        let packet = bytes.subdata(in: 2..<(2 + Int(length)))
        let store = try CaptureStore(directory: r.root)
        // A header-only file is produced by retaining its real header after close.
        for index in 0..<max(1, frames) {
            try store.append(.init(arrivalUnixMilliseconds: at + UInt64(index * 20), packetID: UInt16(index), source: .ring, opus: packet))
        }
        try store.close()
        let url = try XCTUnwrap(store.segmentURLs().first)
        if frames == 0 { try Data(contentsOf: url).prefix(19).write(to: url) }
        try r.register(url: url)
        return url
    }
    private func draft(_ r: TranscriptRepository, id: Int64 = 1, start: UInt64 = 100_000, end: UInt64 = 160_000, text: String = "We discussed the kitchen renovation and agreed to call the builder tomorrow with our final decision about the cabinets and flooring before ordering anything.") throws {
        let path = try r.database.queue.read { try String.fetchOne($0, sql: "SELECT audio_path FROM segment WHERE id=?", arguments: [id])! }
        try r.commit(segment: id, frameCount: 10,
                     results: [.init(startUnixMilliseconds: start, endUnixMilliseconds: end, text: text, engine: "apple-speech", isFinal: true)],
                     consumedThrough: Int64(end), finishingFileSize: UInt64(Data(contentsOf: r.audioURL(path: path)).count))
        try r.database.queue.write { try $0.execute(sql: "UPDATE segment SET end_time=? WHERE id=?", arguments: [Double(end)/1000, id]) }
    }
    private func builder(_ r: TranscriptRepository, aim: UpgradeAim = .none, now: Int64 = 4_000_000, brief: ConversationRules.Brief? = nil) -> ConversationBuilder {
        var settle = ConversationRules.Settle.standard; settle.aim = { aim }
        return ConversationBuilder(store: ProcessingStore(database: r.database), coverage: { try r.coverage(in: $0) }, now: { now },
            settings: { .init(provider: "openrouter", model: "fixture", effort: "low") }, tuning: .init(brief: brief, settle: settle))
    }
    private func scalar(_ r: TranscriptRepository, _ sql: String) throws -> Int {
        try r.database.queue.read { try Int.fetchOne($0, sql: sql)! }
    }
    private func queue(_ r: TranscriptRepository, brief: ConversationRules.Brief? = nil, rules: Bool = false, now: TimeInterval = 4000) -> TranscriptionUpgradeQueue {
        let local: ((String) async -> TranscriptionUpgradeQueue.Plan?)? = rules ? { _ in
            .init(provenance: .apple, makeEngines: { _ in XCTFail("An Apple draft needs no second Apple pass"); return { ParakeetEngine { _ in "" } } })
        } : nil
        return TranscriptionUpgradeQueue(repository: r, now: { Date(timeIntervalSince1970: now) }, rulePlan: local,
            settle: .standard, brief: brief) {
                .init(provenance: self.cloud, makeEngines: { _ in XCTFail("Excluded work must never invoke cloud"); return { ParakeetEngine { _ in "" } } })
            }
    }
    func testUnavailableRowsReleaseCoverageButRecoverableAudioStillHolds() throws {
        let r = try fixture(), missing = try audio(r)
        XCTAssertEqual(try r.coverage(), 100_000, "A healthy pending source holds coverage")
        let bytes = try Data(contentsOf: missing)
        try FileManager.default.removeItem(at: missing)
        try r.recordDraftFailure(segment: 1)
        XCTAssertNil(try r.coverage(), "Missing audio must not pin every later conversation")
        try r.database.queue.write { db in
            try db.execute(sql: "INSERT INTO segment(start_time,audio_path) VALUES(1,NULL)")
            try db.execute(sql: "INSERT INTO transcription_progress(segment_id) VALUES(2)")
        }
        XCTAssertNil(try r.coverage(), "Old NULL-path snapshots cannot hold coverage either")
        try audio(r, at: 1_000_000); try draft(r, id: 3, start: 1_000_000, end: 1_060_000)
        try builder(r).drain()
        XCTAssertEqual(try scalar(r, "SELECT count(*) FROM conversation WHERE state='closed'"), 1)
        XCTAssertEqual(try scalar(r, "SELECT count(*) FROM job WHERE kind='extract'"), 1)
        try bytes.write(to: missing)
        XCTAssertEqual(try r.coverage(), 100_000, "Returning audio resumes at its original cursor")
        XCTAssertTrue(try r.segments().contains { $0.0 == 1 })
    }
    /// Hunt 3 STT-8: in Server only, a recording the server failed (or this iPhone cannot upload) is held for the owner
    /// and never transcribed here. It must not pin coverage, or no later conversation closes until the mode changes.
    func testServerOnlyHeldRecordingDoesNotPinCoverage() throws {
        let r = try fixture(); try audio(r)
        XCTAssertEqual(try r.coverage(), 100_000, "A healthy pending source holds coverage")
        try r.database.queue.write { db in
            try db.execute(sql: "INSERT INTO server_processing(segment_id,state,last_error,updated_at) VALUES(1,'queued','held:audio-unreadable',0)")
        }
        XCTAssertNil(try r.coverage(), "A held recording waits for the owner without holding later conversations")
        try r.database.queue.write { try $0.execute(sql: "UPDATE server_processing SET last_error=NULL WHERE segment_id=1") }
        XCTAssertEqual(try r.coverage(), 100_000, "Server work still in progress keeps holding coverage")
    }
    func testMissingPartialDraftCannotHoldCloudSettlementForever() async throws {
        let r = try fixture(), url = try audio(r)
        try r.commit(segment: 1, frameCount: 2, results: [.init(startUnixMilliseconds: 100_000, endUnixMilliseconds: 100_040,
            text: "Partial saved words", engine: "apple-speech", isFinal: true)], consumedThrough: 100_040)
        try FileManager.default.removeItem(at: url)
        do {
            try await TranscriptionCoordinator(repository: r) { ParakeetEngine(provenance: .apple) { _ in "" } }.catchUp()
            XCTFail("The missing source must report its draft error")
        } catch { XCTAssertTrue(try scalar(r, "SELECT draft_failures FROM transcription_progress") > 0) }
        XCTAssertNil(try r.coverage())
        try builder(r, aim: .engine(cloud)).drain()
        XCTAssertEqual(try scalar(r, "SELECT count(*) FROM conversation WHERE state='closed'"), 1)
        XCTAssertEqual(try scalar(r, "SELECT count(*) FROM job WHERE kind='extract'"), 1)
    }
    func testPrivateAndOrdinaryConversationsSharingSegmentCloseWithoutCloud() async throws {
        let r = try fixture(); try audio(r); try draft(r)
        try r.commit(segment: 1, frameCount: 10, results: [.init(startUnixMilliseconds: 1_000_000, endUnixMilliseconds: 1_060_000,
            text: "Another ordinary conversation with enough words to keep its recap visible and useful for tomorrow, when we will decide who should contact the contractor.", engine: "apple-speech", isFinal: true)])
        try await r.database.queue.write { db in
            try db.execute(sql: "UPDATE segment SET end_time=1060")
            try db.execute(sql: "INSERT INTO rule_processing_interval(rule_id,start_time,end_time,private_level,priority) VALUES('private',100000,160001,'noCloudAIOrClaude',0)")
        }
        let q = queue(r, brief: .standard, rules: true)
        // Create the conversations while the global aim is still unknown, as on launch.
        try builder(r, aim: .unknown, brief: .standard).drain()
        try await q.catchUp()
        let targets = try await q.pendingTargets()
        XCTAssertTrue(targets.isEmpty)
        try builder(r, aim: UpgradeAim.current, brief: .standard).drain()
        XCTAssertEqual(try scalar(r, "SELECT count(*) FROM conversation WHERE state='closed' AND ambient=0"), 2)
        XCTAssertEqual(try scalar(r, "SELECT count(*) FROM job WHERE kind='extract'"), 2)
        let privateClosed = try await r.database.queue.read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM conversation c WHERE state='closed' AND \(RuleProcessingIntervals.privateConversationSQL))")!
        }
        XCTAssertTrue(privateClosed, "Closed private speech can reach local extraction")
        let values = try await TranscriptionProgressReader().read(repository: r, targetRank: 30, upgradeTargets: targets)
        XCTAssertFalse(try XCTUnwrap(values.first).pending)
        XCTAssertEqual(values.first?.progress.fraction, 1)
    }
    func testIntervalOverrideHoldsForTheWorkersRoutedPlanEvenWithGlobalApple() async throws {
        let r = try fixture(); try audio(r); try draft(r, end: 100_200)
        try await r.database.queue.write { db in
            try db.execute(sql: "INSERT INTO rule_processing_interval(rule_id,start_time,transcriber,priority) VALUES('route',100000,'apple',0)")
        }
        let q = TranscriptionUpgradeQueue(repository: r, now: { Date(timeIntervalSince1970: 4000) },
            rulePlan: { _ in .init(provenance: .apple, makeEngines: { _ in { ParakeetEngine(provenance: .apple) { _ in "Routed words" } } }) },
            settle: .standard, brief: nil) {
                .init(provenance: .apple, makeEngines: { _ in { ParakeetEngine(provenance: .apple) { _ in "Base words" } } })
            }
        try builder(r, aim: .unknown).drain()
        _ = try await q.hasPendingWork()
        let aim = UpgradeAim.current
        try builder(r, aim: aim).drain()
        XCTAssertEqual(try scalar(r, "SELECT count(*) FROM job"), 0, "The interval-routing pass is still needed")
        try await q.catchUp()
        try builder(r, aim: UpgradeAim.current).drain()
        XCTAssertEqual(try scalar(r, "SELECT count(*) FROM conversation WHERE state='closed'"), 1)
        XCTAssertEqual(try scalar(r, "SELECT count(*) FROM job WHERE kind='extract'"), 1)
    }
    func testSettleEndsOneConversationRuleAtInclusiveTranscriptBoundary() throws {
        let r = try fixture(); try audio(r); try draft(r)
        try r.database.queue.write { db in
            try db.execute(sql: "INSERT INTO rule_processing_interval(rule_id,start_time,transcriber,priority,until_conversation_end) VALUES('once',100000,'apple',0,1)")
        }
        try builder(r).drain()
        try r.database.queue.read { db in
            XCTAssertEqual(try Int64.fetchOne(db, sql: "SELECT end_time FROM rule_processing_interval"), 160_001)
            XCTAssertEqual(try RuleProcessingIntervals.policy(db, start: 160_000, end: 160_000).transcriber, "apple")
            XCTAssertNil(try RuleProcessingIntervals.policy(db, start: 160_001, end: 170_000).transcriber)
        }
    }
    func testHiddenBriefAndUnsettledSegmentsDoNotInventPendingUpgrade() async throws {
        for kind in ["brief", "hidden", "unsettled"] {
            let r = try fixture(); try audio(r)
            try draft(r, end: kind == "brief" ? 100_200 : 160_000)
            let brief: ConversationRules.Brief? = kind == "brief" ? .standard : nil
            try builder(r, aim: .unknown, now: kind == "unsettled" ? 200_000 : 4_000_000, brief: brief).drain()
            if kind == "hidden" {
                try await r.database.queue.write { try $0.execute(sql: "UPDATE conversation SET ambient=1,hidden_reason='brief'") }
            }
            let q = queue(r, brief: brief, now: kind == "unsettled" ? 200 : 4000)
            try await q.catchUp()
            let targets = try await q.pendingTargets()
            XCTAssertTrue(targets.isEmpty, kind)
            let pending = try await q.hasPendingWork(); XCTAssertFalse(pending, kind)
            let values = try await TranscriptionProgressReader().read(repository: r, targetRank: 30, upgradeTargets: targets)
            XCTAssertFalse(try XCTUnwrap(values.first).pending, kind)
            XCTAssertEqual(values.first?.progress.fraction, 1, kind)
        }
    }
    func testRetryBackoffRemainsPendingAfterTwoFailures() async throws {
        let r = try fixture(); try audio(r); try draft(r)
        try builder(r, aim: .engine(.parakeet)).drain()
        var now = Date(timeIntervalSince1970: 4000), attempts = 0
        let q = TranscriptionUpgradeQueue(repository: r, now: { now }, settle: .standard, brief: nil) {
            .init(provenance: .parakeet, makeEngines: { _ in attempts += 1; throw TranscriptionError.invalidAudio })
        }
        try await q.catchUp(); now.addTimeInterval(901); try await q.catchUp()
        let targets = try await q.pendingTargets()
        let values = try await TranscriptionProgressReader().read(repository: r, upgradeTargets: targets)
        XCTAssertEqual(attempts, 2)
        XCTAssertTrue(try XCTUnwrap(values.first).pending, "FIX1 retries failures; they are not terminal")
        XCTAssertEqual(values.first?.progress.fraction, 0.5)
    }
    func testFIX1KeepsSealedHeaderOnlyAndNonzeroSilenceOffHome() async throws {
        for frames in [0, 50] {
            let r = try fixture(); try audio(r, frames: frames)
            try await TranscriptionCoordinator(repository: r) { ParakeetEngine(provenance: .apple) { _ in "" } }.catchUp()
            XCTAssertEqual(try scalar(r, "SELECT sealed FROM transcription_progress"), 1)
            XCTAssertTrue(try r.recapConversations().isEmpty)
            let q = queue(r)
            let targets = try await q.pendingTargets()
            let values = try await TranscriptionProgressReader().read(repository: r, upgradeTargets: targets)
            XCTAssertFalse(try XCTUnwrap(values.first).pending)
            if frames > 0 { XCTAssertGreaterThan(try XCTUnwrap(values.first).end, try XCTUnwrap(values.first).start) }
        }
    }
}
