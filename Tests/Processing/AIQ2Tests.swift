import XCTest
import GRDB
import FluidAudio
@testable import Recap

final class AIQ2Tests: XCTestCase {
    private struct Fixture {
        let database: RecapDatabase
        let store: ProcessingStore
        let start: Int64
    }

    private func fixture(words: [TimedTranscript.Word]?, ownerEdited: Bool = false,
                         text: String = "I saved the window seat and Dana brought tickets") throws -> Fixture {
        let database = try RecapDatabase(path: ":memory:")
        let store = ProcessingStore(database: database)
        let start: Int64 = 1_800_000_000_000
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO segment(id,start_time,uid) VALUES(1,?,?)",
                           arguments: [Double(start) / 1000, "00000000-0000-0000-0000-000000000001"])
            let json = try TranscriptWordCodec.encode(words, chunkStart: UInt64(start))
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine,words,owner_edited) VALUES(1,?,?,?,'fixture',?,?)",
                           arguments: [Double(start) / 1000, Double(start + 30_000) / 1000, text, json, ownerEdited])
            let owner = try Int64.fetchOne(db, sql: "SELECT id FROM person WHERE is_self=1")!
            try db.execute(sql: "INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,person_id,assignment,confidence) VALUES(1,?,?,?,'S1',?,'owner',1)",
                           arguments: [start, start + 12_000, start, owner])
            try db.execute(sql: "INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label) VALUES(1,?,?,?,'S2')",
                           arguments: [start + 12_000, start + 30_000, start])
        }
        return Fixture(database: database, store: store, start: start)
    }

    private func word(_ text: String, _ start: Int64, _ end: Int64) -> TimedTranscript.Word {
        .init(startUnixMilliseconds: UInt64(start), endUnixMilliseconds: UInt64(end), text: text)
    }

    private func overlappingFixture(words: [TimedTranscript.Word], firstTurnIsMedia: Bool = true) throws -> Fixture {
        let f = try fixture(words: words, text: words.map(\.text).joined(separator: " "))
        try f.database.queue.write { db in
            try db.execute(sql: "INSERT INTO person(id,name) VALUES(50,'Nora')")
            try db.execute(sql: "UPDATE speaker_turn SET start_time=?,end_time=? WHERE batch_label='S1'",
                           arguments: [f.start + 1_000, f.start + 4_120])
            try db.execute(sql: """
                UPDATE speaker_turn SET start_time=?,end_time=?,person_id=50,assignment='owner',confidence=1
                WHERE batch_label='S2'
                """, arguments: [f.start + 3_800, f.start + 10_000])
            if firstTurnIsMedia {
                try db.execute(sql: "INSERT INTO voice_profile(kind,reason,created_at,updated_at) VALUES('non_person','media',1,1)")
                try db.execute(sql: """
                    UPDATE speaker_turn SET suppressed_profile_id=?,suppression_owned=1,person_id=NULL,assignment='none',confidence=NULL
                    WHERE batch_label='S1'
                    """, arguments: [db.lastInsertedRowID])
            }
        }
        return f
    }

    func testWordCoveredByMediaAndAPersonReachesRecapUnattributed() throws {
        let base: Int64 = 1_800_000_000_000
        let f = try overlappingFixture(words: [word("window", base + 4_000, base + 4_200)])
        let lines = try f.store.transcriptLines(startTime: base, endTime: base + 31_000)
        let line = try XCTUnwrap(lines.first)
        XCTAssertEqual(line.wordRange, 0..<1, "The overlap must not fall back to a whole-chunk label")
        XCTAssertNil(line.speaker)
        XCTAssertNil(line.nonPersonReason)

        let context = ExtractionInputBuilder.Context(startTime: base, endTime: base + 30_000, timeZone: TimeZone(secondsFromGMT: 0)!,
            placeName: nil, previous: nil, people: [], threads: [], keep: [], dropped: [], lines: lines)
        let part = try XCTUnwrap(ExtractionInputBuilder().build(context,
            identity: .init(target: "test", inputRevision: 1, provider: "test", model: "test", effort: "test")).first)
        let rendered = try XCTUnwrap(part.input.split(separator: "\n").first { $0.hasPrefix("[c1 ") })
        let payload = rendered.split(separator: "]", maxSplits: 1).dropFirst().first
        XCTAssertEqual(payload?.trimmingCharacters(in: .whitespaces), "window")
    }

    func testOnlyMixedOverlapLosesItsVoiceLabel() throws {
        let base: Int64 = 1_800_000_000_000
        let words = [word("Commercial", base + 2_000, base + 2_200),
                     word("window", base + 4_000, base + 4_200),
                     word("Confirmed", base + 5_000, base + 5_200)]
        let f = try overlappingFixture(words: words)
        let lines = try f.store.transcriptLines(startTime: base, endTime: base + 31_000)
        XCTAssertEqual(lines.map(\.text), ["Commercial", "window", "Confirmed"])
        XCTAssertEqual(lines.map(\.nonPersonReason), [.media, nil, nil])
        XCTAssertEqual(lines.map(\.speaker), [nil, nil, "Nora"])
    }

    func testTwoPeopleCoveringOneWordStillUsesTheEarlierTurn() throws {
        let base: Int64 = 1_800_000_000_000
        let f = try overlappingFixture(words: [word("window", base + 4_000, base + 4_200)], firstTurnIsMedia: false)
        let lines = try f.store.transcriptLines(startTime: base, endTime: base + 31_000)
        XCTAssertEqual(lines.map(\.speaker), ["Me"])
    }

    func testTimedChunkSplitsAtTurnsAndCitationsKeepTheStoredChunkAnchor() throws {
        let base: Int64 = 1_800_000_000_000
        let f = try fixture(words: [word("I saved the window seat and", base + 1_000, base + 11_000),
                                    word("Dana brought tickets", base + 13_000, base + 29_000)])
        let lines = try f.store.transcriptLines(startTime: base, endTime: base + 31_000)
        XCTAssertEqual(lines.map(\.speaker), ["Me", "Speaker 2"])
        XCTAssertEqual(lines.map(\.startTime), [base + 1_000, base + 13_000])
        XCTAssertEqual(lines.map(\.text), ["I saved the window seat and", "Dana brought tickets"])

        let context = ExtractionInputBuilder.Context(startTime: base, endTime: base + 30_000, timeZone: TimeZone(secondsFromGMT: 0)!, placeName: nil,
            previous: nil, people: [], threads: [], keep: [], dropped: [], lines: lines)
        let part = try XCTUnwrap(ExtractionInputBuilder().build(context, identity: .init(target: "test", inputRevision: 1, provider: "test", model: "test", effort: "test")).first)
        XCTAssertTrue(part.input.contains("[c1 8:00:01 AM] Me: I saved the window seat and"))
        XCTAssertTrue(part.input.contains("[c2 8:00:13 AM] Speaker 2: Dana brought tickets"))
        XCTAssertEqual(part.sourceMap["c1"]?.segmentID, 1)
        XCTAssertEqual(part.sourceMap["c2"]?.segmentID, 1)
    }

    /// VL1: turns with gaps between them, as the diarizer really leaves them: Nora 0-8 s, the owner 10-12 s and
    /// 25-30 s, nobody 12-25 s.
    private func gappedFixture(words: [TimedTranscript.Word], text: String) throws -> Fixture {
        let database = try RecapDatabase(path: ":memory:")
        let store = ProcessingStore(database: database)
        let start: Int64 = 1_800_000_000_000
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO segment(id,start_time,uid) VALUES(1,?,?)",
                           arguments: [Double(start) / 1000, "00000000-0000-0000-0000-000000000001"])
            let json = try TranscriptWordCodec.encode(words, chunkStart: UInt64(start))
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine,words) VALUES(1,?,?,?,'fixture',?)",
                           arguments: [Double(start) / 1000, Double(start + 30_000) / 1000, text, json])
            let owner = try Int64.fetchOne(db, sql: "SELECT id FROM person WHERE is_self=1")!
            try db.execute(sql: "INSERT INTO person(id,name) VALUES(50,'Nora')")
            try db.execute(sql: "INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,person_id,assignment,confidence) VALUES(1,?,?,?,'S1',50,'owner',1)",
                           arguments: [start, start + 8_000, start])
            for (from, to) in [(10_000, 12_000), (25_000, 30_000)] as [(Int64, Int64)] {
                try db.execute(sql: "INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,person_id,assignment,confidence) VALUES(1,?,?,?,'S2',?,'owner',1)",
                               arguments: [start + from, start + to, start, owner])
            }
        }
        return Fixture(database: database, store: store, start: start)
    }

    func testWordInAGapTakesTheNearbyVoiceInsteadOfGivingTheWholeLineToOneVoice() throws {
        let base: Int64 = 1_800_000_000_000
        // "Good plan." sits in the pause, 0.6 s from each turn. Its two words stay together and go to the later voice.
        // "Okay" is just past the owner's turn.
        let f = try gappedFixture(words: [word("Top", base + 1_000, base + 2_000), word("shelf.", base + 2_000, base + 7_000),
                                          word("Good", base + 8_600, base + 9_000), word("plan.", base + 9_000, base + 9_400),
                                          word("Okay.", base + 12_500, base + 13_000)],
                                  text: "Top shelf. Good plan. Okay.")
        let lines = try f.store.transcriptLines(startTime: base, endTime: base + 31_000)
        XCTAssertEqual(lines.map(\.text), ["Top shelf.", "Good plan. Okay."])
        XCTAssertEqual(lines.map(\.speaker), ["Nora", "Me"])
        XCTAssertEqual(lines.map(\.wordRange), [0..<2, 2..<5])
    }

    func testWordFarFromEveryTurnStaysWithoutAVoice() throws {
        let base: Int64 = 1_800_000_000_000
        // "Hurry" is 6 s from any turn: it is nobody's rather than Nora's or the owner's.
        let f = try gappedFixture(words: [word("Top", base + 1_000, base + 2_000), word("Hurry,", base + 18_000, base + 19_000),
                                          word("Yep.", base + 26_000, base + 27_000)],
                                  text: "Top Hurry, Yep.")
        let lines = try f.store.transcriptLines(startTime: base, endTime: base + 31_000)
        XCTAssertEqual(lines.map(\.text), ["Top", "Hurry,", "Yep."])
        XCTAssertEqual(lines.map(\.speaker), ["Nora", nil, "Me"])
    }

    func testChunkWithoutWordsKeepsLegacySingleLine() throws {
        let f = try fixture(words: nil)
        let lines = try f.store.transcriptLines(startTime: f.start, endTime: f.start + 31_000)
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines[0].startTime, f.start)
        XCTAssertEqual(lines[0].endTime, f.start + 30_000)
        XCTAssertEqual(lines[0].text, "I saved the window seat and Dana brought tickets")
        XCTAssertEqual(lines[0].speaker, "Speaker 2")
    }

    func testBoundaryStraddlingWordUsesItsMidpoint() throws {
        let base: Int64 = 1_800_000_000_000
        let f = try fixture(words: [word("before", base + 10_000, base + 11_000),
                                    word("boundary", base + 11_000, base + 13_000)], text: "before boundary")
        let lines = try f.store.transcriptLines(startTime: base, endTime: base + 31_000)
        XCTAssertEqual(lines.map(\.speaker), ["Me", "Speaker 2"])
        XCTAssertEqual(lines.map(\.text), ["before", "boundary"])
    }

    func testPersistedWordsRoundTrip() throws {
        let base: Int64 = 1_800_000_000_000
        let words = [word("round", base + 1_000, base + 2_000), word("trip", base + 2_000, base + 3_000)]
        let f = try fixture(words: words, text: "round trip")
        let json: String = try f.database.queue.read { try String.fetchOne($0, sql: "SELECT words FROM transcript_chunk")! }
        XCTAssertEqual(TranscriptWordCodec.decode(json, chunkStart: UInt64(base)), words)
        XCTAssertTrue(json.contains("[1000,2000,\"round\"]"))
        XCTAssertEqual(try f.store.transcriptLines(startTime: base, endTime: base + 31_000).flatMap { $0.words ?? [] }, words)
    }

    func testOwnerEditedChunkWithStaleWordsIsNotSplit() throws {
        let base: Int64 = 1_800_000_000_000
        let f = try fixture(words: [word("stale", base + 1_000, base + 2_000)], ownerEdited: true)
        let lines = try f.store.transcriptLines(startTime: base, endTime: base + 31_000)
        XCTAssertEqual(lines.map(\.text), ["I saved the window seat and Dana brought tickets"])
    }

    func testFixSecondSplitPieceAndUndo() throws {
        let base: Int64 = 1_800_000_000_000
        let f = try fixture(words: [word("I saved the window seat and", base + 1_000, base + 11_000),
                                    word("Dana brought tickets", base + 13_000, base + 29_000)])
        try f.database.queue.write { db in
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(1,?,?, '2027-01-15','closed')", arguments: [base, base + 30_000])
            var payload = ClaudeFeedPayload(); payload.conversation_id = "1"; payload.idx = 1; payload.text = "Dana brought maps"
            let undo = try ClaudeEdits.apply(.init(id: 7, kind: "fix_transcript", payload: payload), key: "test", db: db, database: f.database)
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT text FROM transcript_chunk"), "I saved the window seat and Dana brought maps")
            let storedWords: String? = try String.fetchOne(db, sql: "SELECT words FROM transcript_chunk")
            XCTAssertNil(storedWords)
            try OwnerCorrections.runUndo(db, undo.statements)
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT text FROM transcript_chunk"), "I saved the window seat and Dana brought tickets")
        }
    }

    func testParakeetSentencePieceTokensBecomeOneWord() throws {
        let tokens = [TokenTiming(token: "▁sh", tokenId: 1, startTime: 1, endTime: 1.1, confidence: 1),
                      TokenTiming(token: "ell", tokenId: 2, startTime: 1.1, endTime: 1.2, confidence: 1),
                      TokenTiming(token: "fish", tokenId: 3, startTime: 1.2, endTime: 1.4, confidence: 1)]
        XCTAssertEqual(ParakeetRuntime.words(from: tokens, matching: "shellfish"), [word("shellfish", 1_000, 1_400)])
    }

    func testCloudWordsWithoutSpeakersAreReturned() throws {
        let data = Data(#"{"text":"hello","words":[{"start":0.1,"end":0.4,"word":"hello"}]}"#.utf8)
        XCTAssertEqual(OpenRouterTranscriber.words(in: data, duration: 1), [word("hello", 100, 400)])
        XCTAssertNil(OpenRouterTranscriber.speakerHints(in: data, duration: 1))
    }

    func testPunctuationOnlyWordDoesNotPreventSpeakerSplit() throws {
        let base: Int64 = 1_800_000_000_000
        let f = try fixture(words: [word("hello", base + 1_000, base + 2_000),
                                    word("—", base + 2_000, base + 2_100),
                                    word("there", base + 13_000, base + 14_000)], text: "hello — there")
        let lines = try f.store.transcriptLines(startTime: base, endTime: base + 31_000)
        XCTAssertEqual(lines.map(\.speaker), ["Me", "Speaker 2"])
        XCTAssertEqual(lines.map(\.text), ["hello —", "there"])
    }
}
