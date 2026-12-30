import XCTest
import GRDB
@testable import Recap

/// TRV1: a stretch is hidden only when every window agrees on one non-conversation reason, and a
/// short stretch with human words gets its normal extraction instead of a silent brief hide.
final class TRV1ClassificationTests: XCTestCase {
    func testAggregateHidesOnlyWhenEveryWindowAgrees() {
        XCTAssertEqual(ConversationRules.Reason.aggregate(["brief"]), .brief)
        XCTAssertEqual(ConversationRules.Reason.aggregate(["media", "media", "media"]), .media)
        XCTAssertNil(ConversationRules.Reason.aggregate(["media", "conversation"]), "One conversation vote keeps it")
        XCTAssertNil(ConversationRules.Reason.aggregate(["conversation", "brief"]), "The first window does not decide alone")
        XCTAssertNil(ConversationRules.Reason.aggregate(["brief", "media"]), "Mixed reasons keep it")
        XCTAssertNil(ConversationRules.Reason.aggregate(["brief"], expected: 2), "A missing window keeps it")
        XCTAssertNil(ConversationRules.Reason.aggregate([]))
        XCTAssertNil(ConversationRules.Reason.aggregate(["unknown"]))
    }

    func testDeviceWindowsWithMixedReasonsOrAMissingWindowStayVisible() async throws {
        let lines = (0..<8).map { ProcessingStore.TranscriptLine(segmentID: 1, segmentUID: "s", startTime: t0 + Int64($0) * 5_000, endTime: t0 + Int64($0) * 5_000 + 4_000, text: "line \($0)") }
        let input = try LocalExtractionInput.build(startTime: t0, endTime: t0 + 40_000, timeZone: TimeZone(secondsFromGMT: 0)!, lines: lines)
        func run(_ second: String, refuseSecond: Bool = false) async throws -> LocalExtractionOutput? {
            let calls = Box(0)
            let session = P7FakeSession(windowReply: { _ in
                calls.value += 1
                if refuseSecond, calls.value > 1 { throw LocalModelError.refused }
                return LocalWindowReply(title: "T", gist: "G", items: [], classification: calls.value == 1 ? "brief" : second)
            })
            return try await LocalWindowing().run(input, session: session)
        }
        let mixed = try await run("media")
        XCTAssertEqual(mixed?.classification, ConversationRules.Reason.conversation, "First window's reason no longer decides")
        let agreed = try await run("brief")
        XCTAssertEqual(agreed?.classification, "brief")
        let missing = try await run("brief", refuseSecond: true)
        XCTAssertEqual(missing?.classification, ConversationRules.Reason.conversation, "A window with no judgment keeps it visible")
    }

    /// A window too long to read splits in two; a refused half is a missing judgment even though the other half
    /// answered "media", so the conversation stays visible.
    func testARefusedHalfOfASplitWindowKeepsTheConversationVisible() async throws {
        let lines = (0..<8).map { ProcessingStore.TranscriptLine(segmentID: 1, segmentUID: "s", startTime: t0 + Int64($0) * 5_000, endTime: t0 + Int64($0) * 5_000 + 4_000, text: "line \($0)") }
        let input = try LocalExtractionInput.build(startTime: t0, endTime: t0 + 40_000, timeZone: TimeZone(secondsFromGMT: 0)!, lines: lines)
        func run(leftRefused: Bool) async throws -> LocalExtractionOutput? {
            let session = P7FakeSession(contextSize: 10_000, windowReply: { prompt in
                if prompt.contains("line 0") && prompt.contains("line 7") { throw LocalModelError.contextExceeded }
                if leftRefused && prompt.contains("line 0") { throw LocalModelError.refused }
                return LocalWindowReply(title: "T", gist: "G", items: [], classification: "media")
            })
            return try await LocalWindowing().run(input, session: session)
        }
        let refused = try await run(leftRefused: true)
        XCTAssertEqual(refused?.classification, ConversationRules.Reason.conversation, "A half with no judgment keeps it visible")
        let both = try await run(leftRefused: false)
        XCTAssertEqual(both?.classification, "media", "Both halves agreeing still hides it")
    }

    func testCloudApplyNeedsEveryJudgment() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("the news at six", t0, t0 + 10_000)])
        func reply(_ classification: String) throws -> ExtractionResult {
            var object = try JSONSerialization.jsonObject(with: Data(extraction(items: []).utf8)) as! [String: Any]
            object["classification"] = classification
            object["continues_previous"] = false; object["looks_like_two"] = false; object["split_at_line"] = 0; object["topic_shift"] = false
            let body = try JSONSerialization.data(withJSONObject: object)
            return try ExtractionValidator().validate(body, sourceMap: [:], people: [], threads: [], existingPeople: [])
        }
        let operations = ConversationOperations(store: f.store, settings: { f.settings }, now: { f.now })
        let brief = try reply("brief"), media = try reply("media"), talk = try reply("conversation")
        try f.write { db in
            try operations.applyModel(db, conversation: id, judgments: [(brief, [:]), (talk, [:])], boundaries: false)
            XCTAssertEqual(try Bool.fetchOne(db, sql: "SELECT ambient FROM conversation WHERE id=?", arguments: [id]), false)
            try operations.applyModel(db, conversation: id, judgments: [(brief, [:]), (media, [:])], boundaries: false)
            XCTAssertEqual(try Bool.fetchOne(db, sql: "SELECT ambient FROM conversation WHERE id=?", arguments: [id]), false)
            try operations.applyModel(db, conversation: id, judgments: [(media, [:]), (media, [:])], boundaries: false)
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT hidden_reason FROM conversation WHERE id=?", arguments: [id]), "media")
        }
    }

    func testShortStretchWithWordsIsExtractedInsteadOfHidden() throws {
        let f = try QueueFixture()
        let builder = ConversationBuilder(store: f.store, coverage: { _ in nil }, now: { f.now }, settings: { f.settings },
                                          tuning: .init(brief: ConversationRules.Brief()))
        try f.chunk("Pickup moved to five thirty.", t0, t0 + 2_000)
        try builder.drain()
        let id = try XCTUnwrap(f.store.conversations().first).id
        XCTAssertEqual(try f.count("SELECT ambient FROM conversation WHERE id=?", [id]), 0)
        XCTAssertEqual(try f.desired(id).count, 1, "The normal extraction decides, not the length")
        XCTAssertEqual(try f.count("SELECT count(*) FROM conversation_adjustment WHERE origin='signal' AND reason='brief'"), 0)
    }
}
