import XCTest
import GRDB
@testable import Recap

final class SPK2Tests: XCTestCase {
    private final class Kit {
        let f: QueueFixture
        let speakers: SpeakerStore
        init() throws {
            f = try QueueFixture()
            try FileManager.default.createDirectory(at: f.uploads, withIntermediateDirectories: true)
            let fixture = f
            speakers = SpeakerStore(database: f.database, now: { fixture.now })
            speakers.processingEnabled = { true }
            speakers.extractionSettings = { fixture.settings }
        }
        func conversation(_ at: Int64, axis: Int) throws -> Int64 {
            let cid = try f.conversation([("We should finish the deck", at, at + 12_000)])
            let segment = try XCTUnwrap(try f.rows("SELECT segment_id FROM transcript_chunk WHERE start_time=?", [Double(at) / 1000]).first?["segment_id"] as Int64?)
            var vector = [Float](repeating: 0, count: 256); vector[axis] = 1
            try speakers.commit(segmentID: segment, batchStart: at,
                                turns: [.init(start: at, end: at + 12_000, label: "S1", embedding: vector, loudness: -20)],
                                through: at + 12_000, expectedForgetRevision: 0)
            try f.write { try $0.execute(sql: "UPDATE job SET state='done' WHERE target=?", arguments: [String(cid)]) }
            return cid
        }
        func speaker(_ cid: Int64) throws -> ConversationSpeaker { try XCTUnwrap(speakers.speakers(conversationID: cid).first) }
        func pending(_ cid: Int64) throws -> [ProcessingQueue.Job] { try f.desired(cid) }
    }

    func testClusterTagQueuesExactlyAffectedConversationsUndoAndRenameCoalesce() throws {
        let k = try Kit()
        let first = try k.conversation(t0, axis: 0), second = try k.conversation(t0 + 3_600_000, axis: 0)
        let unrelated = try k.conversation(t0 + 7_200_000, axis: 1)
        let change = try k.speakers.assign(k.speaker(first), toNewPersonNamed: "Dan", now: k.f.now)
        XCTAssertTrue(try k.pending(first).isEmpty, "v2 step 9: naming a voice never queues recap extraction")
        XCTAssertTrue(try k.pending(second).isEmpty, "COST1: rematching a cluster buys no work in its other conversations")
        XCTAssertTrue(try k.pending(unrelated).isEmpty)
        XCTAssertTrue(try k.f.queue.due().isEmpty, "Wait five minutes after the last identity edit")
        k.f.now += 30_000
        try PeopleTopicsStore(database: k.f.database, now: { k.f.now }).renamePerson(id: change.personID, to: "Daniel")
        XCTAssertTrue(try k.pending(first).isEmpty, "v2 step 9: renaming a voice never queues recap extraction")
        XCTAssertTrue(try k.pending(second).isEmpty)
        k.f.now += 30_000
        let correction = try k.speakers.assign(k.speaker(first), toNewPersonNamed: "Sarah", now: k.f.now)
        XCTAssertTrue(try k.pending(first).isEmpty, "v2 step 9: correcting a voice never queues recap extraction")
        try k.speakers.undo(correction)
        XCTAssertEqual(try k.speaker(first).label, "Daniel")
        XCTAssertTrue(try k.pending(first).isEmpty, "v2 step 9: undoing a voice edit never queues recap extraction")
        k.f.now += 299_999
        XCTAssertTrue(try k.f.queue.due().isEmpty)
        k.f.now += 1
        XCTAssertTrue(try k.f.queue.due().isEmpty)
        XCTAssertTrue(try k.pending(second).isEmpty)
        XCTAssertTrue(try k.pending(unrelated).isEmpty)
    }

    func testProcessingOffQueuesNothingAndCorrectionStillChangesNames() throws {
        let k = try Kit(), cid = try k.conversation(t0, axis: 0)
        k.speakers.processingEnabled = { false }
        let change = try k.speakers.assign(k.speaker(cid), toNewPersonNamed: "Dan", now: k.f.now)
        XCTAssertTrue(try k.pending(cid).isEmpty)
        try k.speakers.undo(change)
        XCTAssertTrue(try k.pending(cid).isEmpty)
        k.speakers.processingEnabled = { true }
        _ = try k.speakers.assign(k.speaker(cid), toNewPersonNamed: "Dan", now: k.f.now)
        k.f.now += 120_000
        let correction = try k.speakers.assign(k.speaker(cid), toNewPersonNamed: "Sarah", now: k.f.now)
        XCTAssertEqual(try k.speaker(cid).label, "Sarah")
        XCTAssertTrue(try k.pending(cid).isEmpty, "v2 step 9: voice correction queues no recap extraction")
        try k.speakers.undo(correction)
        XCTAssertNotEqual(try k.speaker(cid).label, "Sarah")
        XCTAssertTrue(try k.pending(cid).isEmpty, "v2 step 9: voice undo queues no recap extraction")
    }

    func testBuilderReadsStableVoiceNamePersonAndMeAndSpendingHold() throws {
        let k = try Kit(), cid = try k.conversation(t0, axis: 0)
        func request(_ label: String) throws {
            let lines = try k.f.store.transcriptLines(startTime: t0, endTime: t0 + 12_001)
            XCTAssertEqual(lines.first?.speaker, label)
            let context = ExtractionInputBuilder.Context(startTime: t0, endTime: t0 + 12_000, timeZone: TimeZone(secondsFromGMT: 0)!, people: [], threads: [], keep: [], dropped: [], lines: lines)
            let part = try XCTUnwrap(ExtractionInputBuilder().build(context, identity: .init(target: String(cid), inputRevision: 1, provider: "xai", model: "grok-4.7", effort: "low")).first)
            XCTAssertTrue(part.input.contains("\(label): We should finish the deck"))
        }
        try request("Voice 1")
        let change = try k.speakers.assign(k.speaker(cid), toNewPersonNamed: "Dan", now: k.f.now)
        try request("Dan")
        k.f.now += 300_000
        k.f.queue.holdReplacements = { _, _ in true }
        XCTAssertTrue(try k.pending(cid).isEmpty, "v2 step 9: a stable voice name records a hint instead of a held job")
        try k.f.write { try $0.execute(sql: "UPDATE person SET is_self=1,name='Mark' WHERE id=?", arguments: [change.personID]) }
        try request("Me")
    }

    func testNewRecordingsRunBeforeNameRefreshes() throws {
        let k = try Kit(), cid = try k.conversation(t0, axis: 0)
        try k.speakers.assign(k.speaker(cid), toNewPersonNamed: "Dan", now: k.f.now)
        let fresh = try k.f.conversation([("Brand new recording", t0 + 3_600_000, t0 + 3_612_000)])
        k.f.now += 300_000
        XCTAssertEqual(try k.f.queue.due().map(\.target), [String(fresh)], "v2 step 9: new recordings run without an automatic name refresh")
    }
    func testAskFindsTheSameVoiceAndThenNameAcrossConversationsAndKeepsQuotesClean() throws {
        let k = try Kit(), first = try k.conversation(t0, axis: 0)
        let second = try k.conversation(t0 + 3_600_000, axis: 0)
        _ = try k.conversation(t0 + 7_200_000, axis: 1)
        let tools = AskTools(database: k.f.database, asks: AskStore(database: k.f.database))
        var state = AskTools.State()
        func call(_ name: String, _ args: [String: Any]) throws -> [String: Any] {
            let text = try tools.run(call: .init(callID: "spk2", name: name, arguments: AskTools.json(args)), exchangeID: 0, exchangeUID: "spk2", state: &state)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        }
        func search(_ name: String) throws {
            let output = try call("search", ["query": name, "kinds": ["transcript"], "from": "", "to": "", "page": ""])
            let hits = try XCTUnwrap(output["hits"] as? [[String: Any]])
            XCTAssertEqual(Set(hits.compactMap { $0["conversation_id"] as? Int64 }), Set([first, second]))
            XCTAssertEqual(hits.compactMap { $0["speaker"] as? String }, [name, name])
        }
        try search("Voice 1")
        let result = try call("read", ["what": "conversation", "id": String(first), "parts": ["transcript"], "page": ""])
        let lines = try XCTUnwrap(result["lines"] as? [[String: Any]])
        XCTAssertTrue((lines.first?["text"] as? String)?.contains("Voice 1: We should finish the deck") == true)
        XCTAssertEqual(Set(state.refs.values.map(\.quote)), ["We should finish the deck"])
        try k.speakers.assign(k.speaker(first), toNewPersonNamed: "Dan", now: k.f.now)
        try search("Dan")
    }

}


extension SPK2Tests {
    func testSameDisplayedLabelDoesNotQueueAnotherExtraction() throws {
        let k = try Kit(), cid = try k.conversation(t0, axis: 0)
        let change = try k.speakers.assign(k.speaker(cid), toNewPersonNamed: "Dan", now: k.f.now)
        XCTAssertTrue(try k.pending(cid).isEmpty, "v2 step 9: displayed-label edits queue no recap extraction")
        let revision = try k.f.count("SELECT transcript_rev FROM conversation WHERE id=?", [cid])
        try PeopleTopicsStore(database: k.f.database).renamePerson(id: change.personID, to: "Dan")
        XCTAssertTrue(try k.pending(cid).isEmpty)
        XCTAssertEqual(try k.f.count("SELECT transcript_rev FROM conversation WHERE id=?", [cid]), revision)
        // An owner profile name edit still displays Me, so it must not buy a new extraction.
        try k.f.write { db in
            try k.speakers.changingLabels(db) {
                try db.execute(sql: "UPDATE person SET is_self=1 WHERE id=?", arguments: [change.personID])
            }
        }
        try k.f.write { db in
            try k.speakers.changingLabels(db) {
                try db.execute(sql: "UPDATE person SET name='Mark' WHERE id=?", arguments: [change.personID])
            }
        }
        XCTAssertTrue(try k.pending(cid).isEmpty, "v2 step 9: owner profile renames queue no recap extraction")
    }
}
