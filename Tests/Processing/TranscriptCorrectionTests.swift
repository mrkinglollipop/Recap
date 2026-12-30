import XCTest
import GRDB
@testable import Recap

final class TranscriptCorrectionTests: ForgetTestCase {
    func testConversationScopeUsesExactCaseWholeWordsAndStaysInConversation() throws {
        let f = try ForgetFixture()
        let id = try f.conversation([("Marco met marco and Marco's friend for $14,800.", t0, t0 + 1_000),
                                     ("Marco agreed.", t0 + 2_000, t0 + 3_000)])
        let other = try f.conversation([("Marco elsewhere.", t0 + 200_000, t0 + 201_000)], segment: 2)
        let chunk = try XCTUnwrap(try f.value("SELECT id FROM transcript_chunk WHERE text LIKE 'Marco met%'", []) as Int64?)

        let result = try f.database.queue.write { db in
            try TranscriptCorrections.apply(db, conversation: id, chunkID: chunk, oldWords: "Marco", newWords: "Marek",
                                            scope: .conversation, now: f.now)
        }

        XCTAssertEqual(result.count, 3)
        XCTAssertEqual(try f.value("SELECT text FROM transcript_chunk WHERE id=?", [chunk]) as String?,
                       "Marek met marco and Marek's friend for $14,800.")
        XCTAssertEqual(try f.value("SELECT COUNT(*) FROM transcript_chunk WHERE text='Marco elsewhere.'", []) as Int64?, 1)
        XCTAssertNotEqual(id, other)
        XCTAssertEqual(try f.value("SELECT COUNT(*) FROM job WHERE reason='owner_update'", []) as Int64?, 0)
        XCTAssertEqual(try f.value("SELECT COUNT(*) FROM owner_action WHERE kind='transcript-correction'", []) as Int64?, 1)
    }

    func testOwnerUpdateQueuesExactlyOneJob() throws {
        let f = try ForgetFixture()
        let id = try f.conversation([("Marco", t0, t0 + 1_000)])
        let chunk = try XCTUnwrap(try f.value("SELECT id FROM transcript_chunk", []) as Int64?)
        try f.write {
            try TranscriptCorrections.apply($0, conversation: id, chunkID: chunk, oldWords: "Marco",
                                            newWords: "Marek", scope: .line, now: f.now)
            try ExtractionJobs.queueOwnerUpdate($0, conversation: id, settings: f.settings, now: f.now + 1)
            try ExtractionJobs.queueOwnerUpdate($0, conversation: id, settings: f.settings, now: f.now + 2)
        }
        XCTAssertEqual(try f.value(
            "SELECT COUNT(*) FROM job WHERE target=? AND reason='owner_update' AND desired=1",
            [String(id)]) as Int64?, 1)
    }

    func testCorrectionSurvivesRetranscriptionReplacement() throws {
        let f = try ForgetFixture()
        let id = try f.conversation([("Marco spoke.", t0, t0 + 1_000)])
        let chunk = try XCTUnwrap(try f.value("SELECT id FROM transcript_chunk", []) as Int64?)
        try f.write {
            try TranscriptCorrections.apply($0, conversation: id, chunkID: chunk, oldWords: "Marco",
                                            newWords: "Marek", scope: .line, now: f.now)
        }
        try f.repository.commit(segment: 1, frameCount: 1, results: [
            TimedTranscript(startUnixMilliseconds: UInt64(t0), endUnixMilliseconds: UInt64(t0 + 1_000),
                            text: "Marco spoke more clearly.", engine: "replacement", isFinal: true)
        ])
        try f.builder.drain()

        XCTAssertEqual(try f.value("SELECT text FROM transcript_chunk WHERE id=?", [chunk]) as String?, "Marek spoke.")
        XCTAssertEqual(try f.value("SELECT owner_edited FROM transcript_chunk WHERE id=?", [chunk]) as Int64?, 1)
    }

    /// Hunt 3 STT-2 (transcription-pipeline-1): a replacement piece that spans an owner's corrected line and the
    /// speech around it used to be skipped whole while every unedited line was deleted, losing that speech.
    /// Lines are given as (text, start, end) in ms after t0; "Marco spoke." is the line the owner corrects.
    private func upgradeAroundACorrectedLine(_ lines: [(String, Int64, Int64)], pieces: [TimedTranscript]) throws -> [String] {
        let f = try ForgetFixture()
        let id = try f.conversation(lines.map { ($0.0, t0 + $0.1, t0 + $0.2) })
        let end = try XCTUnwrap(lines.map(\.2).max())
        try f.write { db in
            try db.execute(sql: "UPDATE segment SET start_time=?,end_time=? WHERE id=1", arguments: [Double(t0) / 1000, Double(t0 + end) / 1000])
            try db.execute(sql: "INSERT INTO transcription_progress(segment_id,frame_count,consumed_file_size,sealed,consumed_through_ms) VALUES(1,3000,0,1,?)", arguments: [t0 + end])
        }
        let chunk = try XCTUnwrap(try f.value("SELECT id FROM transcript_chunk WHERE text='Marco spoke.'", []) as Int64?)
        try f.write {
            try TranscriptCorrections.apply($0, conversation: id, chunkID: chunk, oldWords: "Marco", newWords: "Marek", scope: .line, now: f.now)
        }
        let cloud = LDB1Tests.cloud
        let snapshot = try f.repository.beginReplacement(segment: 1, provenance: cloud, now: f.now)
        try f.repository.swapReplacement(snapshot, accepted: pieces, rejected: [], frameCount: 3000, consumedFileSize: 0,
                                         consumedThrough: XCTUnwrap(snapshot.end), now: f.now)
        try f.builder.drain()
        XCTAssertEqual(try f.value("SELECT text FROM transcript_chunk WHERE id=?", [chunk]) as String?, "Marek spoke.")
        return try f.database.queue.read { try String.fetchAll($0, sql: "SELECT text FROM transcript_chunk ORDER BY start_time") }
    }
    private func piece(_ text: String, _ start: Int64, _ end: Int64, words: [(String, Int64, Int64)]? = nil) -> TimedTranscript {
        TimedTranscript(startUnixMilliseconds: UInt64(t0 + start), endUnixMilliseconds: UInt64(t0 + end), text: text, engine: "replacement", isFinal: true,
                        words: words?.map { TimedTranscript.Word(startUnixMilliseconds: UInt64(t0 + $0.1), endUnixMilliseconds: UInt64(t0 + $0.2), text: $0.0) })
    }
    private let threeLines: [(String, Int64, Int64)] = [("Hello there.", 0, 1_000), ("Marco spoke.", 1_000, 2_000), ("See you soon.", 2_000, 3_000)]
    func testUpgradeReplacesTheSpeechAroundACorrectedLine() throws {
        let words: [(String, Int64, Int64)] = [("Hello", 0, 400), ("there", 400, 900), ("Marco", 1_100, 1_500), ("spoke", 1_500, 1_900),
                                               ("See", 2_100, 2_400), ("you", 2_400, 2_600), ("later", 2_600, 2_900)]
        XCTAssertEqual(try upgradeAroundACorrectedLine(threeLines, pieces: [piece("Hello there. Marco spoke. See you later.", 0, 3_000, words: words)]),
                       ["Hello there.", "Marek spoke.", "See you later."],
                       "the new words beside the owner's line replace the old ones; the owner's line stays")
    }
    func testUpgradeCutsAPieceWhereAnOwnersLineSitsBetweenTwoWords() throws {
        // No word of the piece falls inside the owner's line, yet the line lies in the pause between "there" and "See".
        let words: [(String, Int64, Int64)] = [("Hello", 0, 400), ("there", 400, 900), ("See", 2_100, 2_400), ("you", 2_400, 2_600), ("later", 2_600, 2_900)]
        XCTAssertEqual(try upgradeAroundACorrectedLine(threeLines, pieces: [piece("Hello there. See you later.", 0, 3_000, words: words)]),
                       ["Hello there.", "Marek spoke.", "See you later."])
    }
    func testUpgradeWithoutWordTimingsKeepsTheLinesAroundACorrectedLine() throws {
        XCTAssertEqual(try upgradeAroundACorrectedLine(threeLines, pieces: [piece("Hello there. Marco spoke. See you later.", 0, 3_000)]),
                       ["Hello there.", "Marek spoke.", "See you soon."],
                       "a piece that cannot be cut leaves the earlier lines under it")
    }
    func testUpgradeDoesNotWriteAStretchTwiceBesideAKeptLine() throws {
        // The uncut middle piece keeps the old last line, which reaches into the next piece; that piece gives way to it.
        let lines: [(String, Int64, Int64)] = [("Hello there.", 0, 1_000), ("Marco spoke.", 1_000, 2_000), ("See you soon, friend.", 2_000, 4_000)]
        XCTAssertEqual(try upgradeAroundACorrectedLine(lines, pieces: [piece("Hi there.", 0, 1_000), piece("spoke. See you", 1_500, 3_000),
                                                                     piece("later, friend.", 3_000, 4_000)]),
                       ["Hi there.", "Marek spoke.", "See you soon, friend."])
    }

    func testUndoRestoresExactLabelAndCorrectionUpdatesSearchIndex() throws {
        let f = try ForgetFixture()
        let original = "Marco: The figure is $14,800."
        let id = try f.conversation([(original, t0, t0 + 1_000)])
        let chunk = try XCTUnwrap(try f.value("SELECT id FROM transcript_chunk WHERE text=?", [original]) as Int64?)
        try f.database.queue.write { db in
            try TranscriptCorrections.apply(db, conversation: id, chunkID: chunk, oldWords: "$14,800", newWords: "$14,900",
                                            scope: .line, now: f.now)
        }
        XCTAssertEqual(try f.value("SELECT owner_edited FROM transcript_chunk WHERE id=?", [chunk]) as Int64?, 1)
        XCTAssertEqual(try f.value("SELECT COUNT(*) FROM transcript_fts WHERE transcript_fts MATCH '\"14 900\"'", []) as Int64?, 1)
        XCTAssertEqual(try f.value("SELECT COUNT(*) FROM transcript_fts WHERE transcript_fts MATCH '\"14 800\"'", []) as Int64?, 0)
        let correction = try XCTUnwrap(try f.value("SELECT id FROM transcript_correction WHERE chunk_id=?", [chunk]) as Int64?)
        try f.database.queue.write {
            try TranscriptCorrections.clearHint($0, conversation: id)
            try TranscriptCorrections.undo($0, correctionID: correction, now: f.now + 1)
        }
        XCTAssertEqual(try f.value("SELECT text FROM transcript_chunk WHERE id=?", [chunk]) as String?, original)
        XCTAssertEqual(try f.value("SELECT owner_edited FROM transcript_chunk WHERE id=?", [chunk]) as Int64?, 0)
        XCTAssertEqual(try f.value("SELECT COUNT(*) FROM transcript_correction WHERE chunk_id=?", [chunk]) as Int64?, 0)
        let hint = try XCTUnwrap(try f.value("SELECT update_hint FROM conversation WHERE id=?", [id]) as String?)
        XCTAssertTrue(hint.contains("$14,900"))
        XCTAssertTrue(hint.contains("$14,800"))
    }

    func testCombineKeepsLaterConversationCorrectionHistoryUndoable() throws {
        let f = try ForgetFixture()
        let first = try f.conversation([("First conversation.", t0, t0 + 1_000)])
        let original = "Marco joined later."
        let second = try f.conversation([(original, t0 + 200_000, t0 + 201_000)], segment: 2)
        let chunk = try XCTUnwrap(try f.value("SELECT id FROM transcript_chunk WHERE text=?", [original]) as Int64?)
        try f.write {
            try TranscriptCorrections.apply($0, conversation: second, chunkID: chunk, oldWords: "Marco",
                                            newWords: "Marek", scope: .line, now: f.now)
        }

        try ConversationOperations(store: f.store, settings: { f.settings }, now: { f.now })
            .combineAny(first, second)

        let combined = try f.conversationID(at: t0 + 200_000)
        let correction = try f.database.queue.read {
            try XCTUnwrap(TranscriptCorrections.history($0, conversation: combined).first)
        }
        XCTAssertEqual(correction.chunkID, chunk)
        let revision = try XCTUnwrap(try f.value("SELECT transcript_rev FROM conversation WHERE id=?", [combined]) as Int64?)
        try f.write {
            try TranscriptCorrections.clearHint($0, conversation: combined)
            try TranscriptCorrections.undo($0, correctionID: correction.id, now: f.now + 1)
        }
        XCTAssertEqual(try f.value("SELECT text FROM transcript_chunk WHERE id=?", [chunk]) as String?, original)
        XCTAssertEqual(try f.value("SELECT transcript_rev FROM conversation WHERE id=?", [combined]) as Int64?, revision + 1)
        let hint = try XCTUnwrap(try f.value("SELECT update_hint FROM conversation WHERE id=?", [combined]) as String?)
        XCTAssertTrue(hint.contains("Marek"))
        XCTAssertTrue(hint.contains("Marco"))
    }

    func testReplayAfterCombineCorrectsSurvivorAndMarksItsRecapOutOfDate() throws {
        let f = try ForgetFixture()
        let first = try f.conversation([("First conversation.", t0, t0 + 1_000)])
        let second = try f.conversation([("Marco joined later.", t0 + 200_000, t0 + 201_000)], segment: 2)
        try ConversationOperations(store: f.store, settings: { f.settings }, now: { f.now })
            .combineAny(first, second)
        let changes: [[String: Any]] = [[
            "segment_uid": ForgetFixture.segmentUID(2), "start_time": Double(t0 + 200_000) / 1000,
            "original_text": "Marco joined later.", "corrected_text": "Marek joined later.",
            "old_words": "Marco", "new_words": "Marek"
        ]]
        let revision = try XCTUnwrap(try f.value("SELECT transcript_rev FROM conversation WHERE id=?", [first]) as Int64?)

        XCTAssertTrue(try f.database.queue.write {
            try TranscriptCorrections.replay($0, payload: ["action": "apply", "changes": changes], now: f.now + 1)
        })

        XCTAssertEqual(try f.value("SELECT text FROM transcript_chunk WHERE segment_id=2", []) as String?,
                       "Marek joined later.")
        XCTAssertEqual(try f.value("SELECT transcript_rev FROM conversation WHERE id=?", [first]) as Int64?, revision + 1)
        let hint = try XCTUnwrap(try f.value("SELECT update_hint FROM conversation WHERE id=?", [first]) as String?)
        XCTAssertTrue(hint.contains("Marco"))
        XCTAssertTrue(hint.contains("Marek"))
    }

    func testUndoInvalidatesEveryConversationChangedAfterSeparate() throws {
        let f = try ForgetFixture()
        let tokens = ["Marco", "left.", "Marco", "right."]
        let words = tokens.enumerated().map { index, text in
            TimedTranscript.Word(startUnixMilliseconds: UInt64(t0 + Int64(index) * 1_000),
                                 endUnixMilliseconds: UInt64(t0 + Int64(index) * 1_000 + 500), text: text)
        }
        var chunk: Int64 = 0
        try f.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO segment(id,start_time,uid) VALUES(1,0,?)",
                           arguments: [ForgetFixture.segmentUID(1)])
            try db.execute(sql: """
                INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine,words)
                VALUES(1,?,?,?,'fixture',?)
                """, arguments: [Double(t0) / 1_000, Double(t0 + 4_000) / 1_000,
                                   tokens.joined(separator: " "),
                                   try TranscriptWordCodec.encode(words, chunkStart: UInt64(t0))])
            chunk = db.lastInsertedRowID
            try db.execute(sql: """
                INSERT INTO transcript_change(segment_id,kind,start_time,end_time,words_changed,created_at)
                VALUES(1,'added',?,?,1,0)
                """, arguments: [t0, t0 + 4_000])
        }
        try f.builder.drain()
        let originalConversation = try f.conversationID(at: t0)
        try f.write {
            try TranscriptCorrections.apply($0, conversation: originalConversation, chunkID: chunk,
                                            oldWords: "Marco", newWords: "Marek", scope: .line, now: f.now)
        }
        try ConversationOperations(store: f.store, settings: { f.settings }, now: { f.now })
            .separate(originalConversation, atTime: t0 + 2_000)

        let left = try f.conversationID(at: t0)
        let right = try latestConversation(f, at: t0 + 2_000)
        let leftRevision = try XCTUnwrap(try f.value("SELECT transcript_rev FROM conversation WHERE id=?", [left]) as Int64?)
        let rightRevision = try XCTUnwrap(try f.value("SELECT transcript_rev FROM conversation WHERE id=?", [right]) as Int64?)
        let correction = try f.database.queue.read {
            try XCTUnwrap(TranscriptCorrections.history($0, conversation: left).first)
        }
        try f.write {
            try TranscriptCorrections.clearHint($0, conversation: left)
            try TranscriptCorrections.clearHint($0, conversation: right)
            try TranscriptCorrections.undo($0, correctionID: correction.id, now: f.now + 1)
        }

        XCTAssertEqual(try f.value("SELECT transcript_rev FROM conversation WHERE id=?", [left]) as Int64?, leftRevision + 1)
        XCTAssertEqual(try f.value("SELECT transcript_rev FROM conversation WHERE id=?", [right]) as Int64?, rightRevision + 1)
        XCTAssertNotNil(try f.value("SELECT update_hint FROM conversation WHERE id=?", [left]) as String?)
        XCTAssertNotNil(try f.value("SELECT update_hint FROM conversation WHERE id=?", [right]) as String?)
    }

    func testReplayedUndoInvalidatesEveryConversationChangedAfterSeparate() throws {
        let f = try ForgetFixture()
        let tokens = ["Marco", "left.", "Marco", "right."]
        let words = tokens.enumerated().map { index, text in
            TimedTranscript.Word(startUnixMilliseconds: UInt64(t0 + Int64(index) * 1_000),
                                 endUnixMilliseconds: UInt64(t0 + Int64(index) * 1_000 + 500), text: text)
        }
        var chunk: Int64 = 0
        try f.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO segment(id,start_time,uid) VALUES(1,0,?)",
                           arguments: [ForgetFixture.segmentUID(1)])
            try db.execute(sql: """
                INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine,words)
                VALUES(1,?,?,?,'fixture',?)
                """, arguments: [Double(t0) / 1_000, Double(t0 + 4_000) / 1_000,
                                   tokens.joined(separator: " "),
                                   try TranscriptWordCodec.encode(words, chunkStart: UInt64(t0))])
            chunk = db.lastInsertedRowID
            try db.execute(sql: """
                INSERT INTO transcript_change(segment_id,kind,start_time,end_time,words_changed,created_at)
                VALUES(1,'added',?,?,1,0)
                """, arguments: [t0, t0 + 4_000])
        }
        try f.builder.drain()
        let originalConversation = try f.conversationID(at: t0)
        try f.write {
            try TranscriptCorrections.apply($0, conversation: originalConversation, chunkID: chunk,
                                            oldWords: "Marco", newWords: "Marek", scope: .line, now: f.now)
        }
        let journal = try XCTUnwrap(try f.value(
            "SELECT payload FROM owner_action WHERE kind='transcript-correction'", []) as String?)
        var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(journal.utf8)) as? [String: Any])
        payload["action"] = "undo"

        try ConversationOperations(store: f.store, settings: { f.settings }, now: { f.now })
            .separate(originalConversation, atTime: t0 + 2_000)
        let left = try f.conversationID(at: t0)
        let right = try latestConversation(f, at: t0 + 2_000)
        let leftRevision = try XCTUnwrap(try f.value(
            "SELECT transcript_rev FROM conversation WHERE id=?", [left]) as Int64?)
        let rightRevision = try XCTUnwrap(try f.value(
            "SELECT transcript_rev FROM conversation WHERE id=?", [right]) as Int64?)
        try f.write {
            try TranscriptCorrections.clearHint($0, conversation: left)
            try TranscriptCorrections.clearHint($0, conversation: right)
            XCTAssertTrue(try TranscriptCorrections.replay($0, payload: payload, now: f.now + 1))
        }

        XCTAssertEqual(try f.value("SELECT transcript_rev FROM conversation WHERE id=?", [left]) as Int64?,
                       leftRevision + 1)
        XCTAssertEqual(try f.value("SELECT transcript_rev FROM conversation WHERE id=?", [right]) as Int64?,
                       rightRevision + 1)
        XCTAssertNotNil(try f.value("SELECT update_hint FROM conversation WHERE id=?", [left]) as String?)
        XCTAssertNotNil(try f.value("SELECT update_hint FROM conversation WHERE id=?", [right]) as String?)
    }

    func testImportedCorrectionDoesNotReplaceSpeakerLabel() throws {
        let f = try ForgetFixture()
        var conversation: Int64 = 0
        var chunk: Int64 = 0
        try f.write { db in
            try db.execute(sql: """
                INSERT INTO outside_import(id,uid,kind,door,recorded_at,time_source,state,created_at)
                VALUES(1,'labelled-import','text','paste',?,'owner','ready',0)
                """, arguments: [t0])
            try db.execute(sql: "INSERT INTO segment(id,start_time,uid,import_id) VALUES(2,0,?,1)",
                           arguments: [ForgetFixture.segmentUID(2)])
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(2,?,?,?,'text-import')",
                           arguments: [Double(t0) / 1000, Double(t0 + 1_000) / 1000, "Marco: I spoke to Marco."])
            chunk = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state,import_id) VALUES(?,?,'2026-01-01','closed',1)",
                           arguments: [t0, t0 + 1_000])
            conversation = db.lastInsertedRowID
        }

        let result = try f.database.queue.write {
            try TranscriptCorrections.apply($0, conversation: conversation, chunkID: chunk, oldWords: "Marco",
                                            newWords: "Marek", scope: .line, now: f.now)
        }

        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(try f.value("SELECT text FROM transcript_chunk WHERE id=?", [chunk]) as String?,
                       "Marco: I spoke to Marek.")
        XCTAssertEqual(try f.database.queue.read {
            try TranscriptCorrections.matchCount($0, conversation: conversation, words: "Marco")
        }, 0)
    }

    func testSeparateCorrectionChangesOnlyWordsOwnedBySelectedConversation() throws {
        let f = try ForgetFixture()
        let start = t0
        let tokens = ["Marco", "left.", "Marco", "right."]
        let words = tokens.enumerated().map { index, text in
            TimedTranscript.Word(startUnixMilliseconds: UInt64(start + Int64(index) * 1_000),
                                 endUnixMilliseconds: UInt64(start + Int64(index) * 1_000 + 500), text: text)
        }
        var chunk: Int64 = 0
        try f.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO segment(id,start_time,uid) VALUES(1,0,?)",
                           arguments: [ForgetFixture.segmentUID(1)])
            try db.execute(sql: """
                INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine,words)
                VALUES(1,?,?,?,'fixture',?)
                """, arguments: [Double(start) / 1000, Double(start + 4_000) / 1000, tokens.joined(separator: " "),
                                   try TranscriptWordCodec.encode(words, chunkStart: UInt64(start))])
            chunk = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO transcript_change(segment_id,kind,start_time,end_time,words_changed,created_at) VALUES(1,'added',?,?,1,0)",
                           arguments: [start, start + 4_000])
        }
        try f.builder.drain()
        let left = try f.conversationID(at: start)
        let operations = ConversationOperations(store: f.store, settings: { f.settings }, now: { f.now })
        try operations.separate(left, atTime: start + 2_000)
        let right = try latestConversation(f, at: start + 2_000)

        let result = try f.database.queue.write { db in
            try TranscriptCorrections.apply(db, conversation: left, chunkID: chunk, oldWords: "Marco", newWords: "Marek",
                                            scope: .conversation, now: f.now)
        }

        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(try f.database.queue.read {
            try ConversationTranscript.read($0, conversationID: left, store: f.store)?.lines.map(\.text)
        }, ["Marek left."])
        XCTAssertEqual(try f.database.queue.read {
            try ConversationTranscript.read($0, conversationID: right, store: f.store)?.lines.map(\.text)
        }, ["Marco right."])
    }

    func testFigureCorrectionPreservesUntouchedTimedWordsAndSeparateBoundary() throws {
        let f = try ForgetFixture()
        let tokens = ["The", "figure", "is", "$14,800."]
        let words = tokens.enumerated().map { index, text in
            TimedTranscript.Word(startUnixMilliseconds: UInt64(t0 + Int64(index) * 1_000),
                                 endUnixMilliseconds: UInt64(t0 + Int64(index) * 1_000 + 500), text: text)
        }
        var chunk: Int64 = 0
        try f.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO segment(id,start_time,uid) VALUES(1,0,?)",
                           arguments: [ForgetFixture.segmentUID(1)])
            try db.execute(sql: """
                INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine,words)
                VALUES(1,?,?,?,'fixture',?)
                """, arguments: [Double(t0) / 1000, Double(t0 + 4_000) / 1000, tokens.joined(separator: " "),
                                   try TranscriptWordCodec.encode(words, chunkStart: UInt64(t0))])
            chunk = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO transcript_change(segment_id,kind,start_time,end_time,words_changed,created_at) VALUES(1,'added',?,?,1,0)",
                           arguments: [t0, t0 + 4_000])
        }
        try f.builder.drain()
        let left = try f.conversationID(at: t0)
        try ConversationOperations(store: f.store, settings: { f.settings }, now: { f.now })
            .separate(left, atTime: t0 + 2_000)
        let right = try latestConversation(f, at: t0 + 2_000)

        try f.database.queue.write {
            try TranscriptCorrections.apply($0, conversation: right, chunkID: chunk, oldWords: "$14,800",
                                            newWords: "$14,900", scope: .line, now: f.now)
        }

        let storedWords = try XCTUnwrap(try f.value("SELECT words FROM transcript_chunk WHERE id=?", [chunk]) as String?)
        XCTAssertEqual(TranscriptWordCodec.decode(storedWords, chunkStart: UInt64(t0))?.map(\.text),
                       ["The", "figure", "is", "$14,900."])
        XCTAssertEqual(try f.database.queue.read {
            try ConversationTranscript.read($0, conversationID: left, store: f.store)?.lines.map(\.text)
        }, ["The figure"])
        XCTAssertEqual(try f.database.queue.read {
            try ConversationTranscript.read($0, conversationID: right, store: f.store)?.lines.map(\.text)
        }, ["is $14,900."])
    }

    func testSeparateCorrectionUndoRestoresWordTimingsAndBothSides() throws {
        let f = try ForgetFixture()
        let split = try separatedChunk(f)
        try f.database.queue.write { db in
            try TranscriptCorrections.apply(db, conversation: split.left, chunkID: split.chunk, oldWords: "Marco",
                                            newWords: "Marek", scope: .line, now: f.now)
            let correction = try Int64.fetchOne(db, sql: "SELECT id FROM transcript_correction WHERE chunk_id=?",
                                                arguments: [split.chunk])!
            try TranscriptCorrections.undo(db, correctionID: correction, now: f.now + 1)
        }

        XCTAssertNotNil(try f.value("SELECT words FROM transcript_chunk WHERE id=?", [split.chunk]) as String?)
        XCTAssertEqual(try f.database.queue.read {
            try ConversationTranscript.read($0, conversationID: split.left, store: f.store)?.lines.map(\.text)
        }, ["Marco left."])
        XCTAssertEqual(try f.database.queue.read {
            try ConversationTranscript.read($0, conversationID: split.right, store: f.store)?.lines.map(\.text)
        }, ["Marco right."])
    }

    func testReplayUsesJournaledSeparateConversationSpan() throws {
        let f = try ForgetFixture()
        let split = try separatedChunk(f)
        let span = try f.database.queue.read { db in
            try Row.fetchOne(db, sql: "SELECT start_time,end_time FROM conversation WHERE id=?",
                             arguments: [split.right])!
        }
        let changes: [[String: Any]] = [[
            "segment_uid": ForgetFixture.segmentUID(1), "start_time": Double(t0) / 1000,
            "conversation_start": span["start_time"] as Int64, "conversation_end": span["end_time"] as Int64,
            "original_text": "Marco left. Marco right.", "corrected_text": "Marco left. Marek right.",
            "old_words": "Marco", "new_words": "Marek"
        ]]
        try f.write {
            try $0.execute(sql: "UPDATE conversation SET end_time=end_time+10000 WHERE id=?", arguments: [split.right])
        }

        XCTAssertTrue(try f.database.queue.write {
            try TranscriptCorrections.replay($0, payload: ["action": "apply", "changes": changes], now: f.now)
        })
        XCTAssertEqual(try f.database.queue.read {
            try ConversationTranscript.read($0, conversationID: split.left, store: f.store)?.lines.map(\.text)
        }, ["Marco left."])
        XCTAssertEqual(try f.database.queue.read {
            try ConversationTranscript.read($0, conversationID: split.right, store: f.store)?.lines.map(\.text)
        }, ["Marek right."])
    }

    func testCorrectedTimedChunkRetainsWordLevelSpeakerAttribution() throws {
        let f = try ForgetFixture()
        let words = [
            TimedTranscript.Word(startUnixMilliseconds: UInt64(t0), endUnixMilliseconds: UInt64(t0 + 900), text: "I spoke."),
            TimedTranscript.Word(startUnixMilliseconds: UInt64(t0 + 1_100), endUnixMilliseconds: UInt64(t0 + 1_900), text: "Dana replied.")
        ]
        let conversation = try f.conversation([("I spoke. Dana replied.", t0, t0 + 2_000)])
        let chunk = try XCTUnwrap(try f.value("SELECT id FROM transcript_chunk", []) as Int64?)
        try f.write { db in
            try db.execute(sql: "UPDATE transcript_chunk SET words=? WHERE id=?",
                           arguments: [try TranscriptWordCodec.encode(words, chunkStart: UInt64(t0)), chunk])
            let owner = try Int64.fetchOne(db, sql: "SELECT id FROM person WHERE is_self=1")!
            try db.execute(sql: """
                INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,person_id,assignment,confidence)
                VALUES(1,?,?,?,'S1',?,'owner',1)
                """, arguments: [t0, t0 + 1_000, t0, owner])
            try db.execute(sql: """
                INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label)
                VALUES(1,?,?,?,'S2')
                """, arguments: [t0 + 1_000, t0 + 2_000, t0])
            try TranscriptCorrections.apply(db, conversation: conversation, chunkID: chunk, oldWords: "Dana",
                                            newWords: "Dena", scope: .line, now: f.now)
        }

        let lines = try f.database.queue.read {
            try ConversationTranscript.read($0, conversationID: conversation, store: f.store)?.lines
        }
        XCTAssertEqual(lines?.map(\.text), ["I spoke.", "Dena replied."])
        XCTAssertEqual(lines?.map(\.speaker), ["Me", "Speaker 2"])
    }

    func testReplayImportIgnoresOverlappingPendantConversationAndUndoRemovesHistory() throws {
        let f = try ForgetFixture()
        let pendant = try f.conversation([("Pendant words.", t0, t0 + 2_000)])
        try f.write { db in
            try db.execute(sql: """
                INSERT INTO outside_import(id,uid,kind,door,recorded_at,time_source,state,created_at)
                VALUES(1,'import-one','text','paste',?,'owner','ready',0)
                """, arguments: [t0])
            try db.execute(sql: "INSERT INTO segment(id,start_time,uid,import_id) VALUES(2,0,?,1)",
                           arguments: [ForgetFixture.segmentUID(2)])
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(2,?,?,?,'fixture')",
                           arguments: [Double(t0) / 1000, Double(t0 + 1_000) / 1000, "Marco imported."])
            try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state,import_id,transcript_rev) VALUES(?,?,'2026-01-01','closed',1,0)",
                           arguments: [t0, t0 + 1_000])
        }
        let changes: [[String: Any]] = [[
            "segment_uid": ForgetFixture.segmentUID(2), "start_time": Double(t0) / 1000,
            "original_text": "Marco imported.", "corrected_text": "Marek imported.",
            "old_words": "Marco", "new_words": "Marek"
        ]]
        let payload: [String: Any] = ["action": "apply", "changes": changes]
        XCTAssertTrue(try f.database.queue.write { try TranscriptCorrections.replay($0, payload: payload, now: f.now) })
        XCTAssertEqual(try f.value("SELECT text FROM transcript_chunk WHERE segment_id=2", []) as String?, "Marek imported.")
        XCTAssertEqual(try f.value("SELECT transcript_rev FROM conversation WHERE id=?", [pendant]) as Int64?, 0)

        let undo: [String: Any] = ["action": "undo", "changes": changes]
        XCTAssertTrue(try f.database.queue.write { try TranscriptCorrections.replay($0, payload: undo, now: f.now + 1) })
        XCTAssertEqual(try f.value("SELECT COUNT(*) FROM transcript_correction WHERE conversation_id IN (SELECT id FROM conversation WHERE import_id=1)", []) as Int64?, 0)
    }

    func testCorrectionHintCombinesWithExistingHint() throws {
        let f = try ForgetFixture()
        let id = try f.conversation([("Marco", t0, t0 + 1_000)])
        let chunk = try XCTUnwrap(try f.value("SELECT id FROM transcript_chunk WHERE text='Marco'", []) as Int64?)
        try f.write { try $0.execute(sql: "UPDATE conversation SET update_hint='{\"added_speech_ms\":120000}' WHERE id=?", arguments: [id]) }
        try f.database.queue.write { db in
            try TranscriptCorrections.apply(db, conversation: id, chunkID: chunk, oldWords: "Marco", newWords: "Marek",
                                            scope: .line, now: f.now)
        }
        let detail = try f.database.queue.read { try f.store.recapDetail($0, conversationID: id, importID: nil, startTime: t0, endTime: t0 + 1_000) }
        XCTAssertEqual(detail.updateNote, "2 more minutes added")
        XCTAssertEqual(detail.ownerCorrection, .init(count: 1, oldWords: "Marco", newWords: "Marek"))
    }

    func testCorrectionReplacesPendingFirstRecapAtNewRevision() throws {
        let f = try ForgetFixture()
        let id = try f.conversation([("Marco", t0, t0 + 1_000)])
        let chunk = try XCTUnwrap(try f.value("SELECT id FROM transcript_chunk WHERE text='Marco'", []) as Int64?)
        try f.write {
            try ExtractionJobs.queue($0, target: String(id), rev: 0, reason: "new", settings: f.settings, now: f.now)
            try TranscriptCorrections.apply($0, conversation: id, chunkID: chunk, oldWords: "Marco", newWords: "Marek",
                                            scope: .line, now: f.now + 1)
        }
        XCTAssertEqual(try f.value("SELECT COUNT(*) FROM job WHERE target=? AND desired=1 AND input_rev=1", [String(id)]) as Int64?, 1)
        XCTAssertEqual(try f.value("SELECT COUNT(*) FROM job WHERE target=? AND desired=1 AND input_rev=0", [String(id)]) as Int64?, 0)
    }

    func testUndoReplacesPendingFirstRecapAtNewRevision() throws {
        let f = try ForgetFixture()
        let id = try f.conversation([("Marco", t0, t0 + 1_000)])
        let chunk = try XCTUnwrap(try f.value("SELECT id FROM transcript_chunk WHERE text='Marco'", []) as Int64?)
        try f.write {
            try ExtractionJobs.queue($0, target: String(id), rev: 0, reason: "new", settings: f.settings, now: f.now)
            try TranscriptCorrections.apply($0, conversation: id, chunkID: chunk, oldWords: "Marco", newWords: "Marek",
                                            scope: .line, now: f.now + 1)
            let correction = try Int64.fetchOne($0, sql: "SELECT id FROM transcript_correction WHERE chunk_id=?", arguments: [chunk])!
            try TranscriptCorrections.undo($0, correctionID: correction, now: f.now + 2)
        }
        XCTAssertEqual(try f.value("SELECT COUNT(*) FROM job WHERE target=? AND desired=1 AND input_rev=2", [String(id)]) as Int64?, 1)
        XCTAssertEqual(try f.value("SELECT COUNT(*) FROM owner_action WHERE kind='transcript-correction'", []) as Int64?, 2)
    }

    func testReplayedUndoReplacesPendingFirstRecapAndRestoresOwnership() throws {
        let f = try ForgetFixture()
        let id = try f.conversation([("Marco", t0, t0 + 1_000)])
        try f.write {
            try ExtractionJobs.queue($0, target: String(id), rev: 0, reason: "new", settings: f.settings, now: f.now)
        }
        let changes: [[String: Any]] = [[
            "segment_uid": ForgetFixture.segmentUID(1), "start_time": Double(t0) / 1000,
            "original_text": "Marco", "corrected_text": "Marek", "old_words": "Marco", "new_words": "Marek",
            "conversation_start": t0, "conversation_end": t0 + 1_000, "original_owner_edited": false
        ]]
        try f.write {
            XCTAssertTrue(try TranscriptCorrections.replay($0, payload: ["action": "apply", "changes": changes], now: f.now + 1))
            XCTAssertTrue(try TranscriptCorrections.replay($0, payload: ["action": "undo", "changes": changes], now: f.now + 2))
        }

        XCTAssertEqual(try f.value("SELECT COUNT(*) FROM job WHERE target=? AND desired=1 AND input_rev=2", [String(id)]) as Int64?, 1)
        XCTAssertEqual(try f.value("SELECT owner_edited FROM transcript_chunk WHERE text='Marco'", []) as Int64?, 0)
    }

    func testForgetScrubsCorrectionJournalWords() throws {
        let f = try ForgetFixture()
        let words = [TimedTranscript.Word(startUnixMilliseconds: UInt64(t0),
                                          endUnixMilliseconds: UInt64(t0 + 500), text: "Marco")]
        let encoded = try TranscriptWordCodec.encode(words, chunkStart: UInt64(t0))
        let id = try f.conversation([("Marco", t0, t0 + 1_000)])
        let chunk = try XCTUnwrap(try f.value("SELECT id FROM transcript_chunk WHERE text='Marco'", []) as Int64?)
        try f.write {
            try $0.execute(sql: "UPDATE transcript_chunk SET words=? WHERE id=?", arguments: [encoded, chunk])
            try TranscriptCorrections.apply($0, conversation: id, chunkID: chunk, oldWords: "Marco", newWords: "Marek",
                                            scope: .line, now: f.now)
            try ForgetSteps.blankJournal($0, anchors: [.init(segmentUID: ForgetFixture.segmentUID(1), start: t0, end: t0 + 1_000)],
                                         names: [], titles: [], madeItems: [])
        }
        let payload = try XCTUnwrap(try f.value("SELECT payload FROM owner_action WHERE kind='transcript-correction'", []) as String?)
        XCTAssertFalse(payload.contains("Marco"))
        XCTAssertFalse(payload.contains("Marek"))
        XCTAssertTrue(payload.contains(ForgetFixture.segmentUID(1)))
    }

    func testForgetScrubsCorrectionJournalWhenRangeOverlapsChunkSuffix() throws {
        let f = try ForgetFixture()
        let id = try f.conversation([("Marco left and Marek stayed", t0, t0 + 4_000)])
        let chunk = try XCTUnwrap(try f.value("SELECT id FROM transcript_chunk", []) as Int64?)
        try f.write {
            try TranscriptCorrections.apply($0, conversation: id, chunkID: chunk, oldWords: "Marek", newWords: "Dana",
                                            scope: .line, now: f.now)
            try ForgetSteps.blankJournal($0, anchors: [.init(segmentUID: ForgetFixture.segmentUID(1),
                                                            start: t0 + 2_000, end: t0 + 4_000)],
                                         names: [], titles: [], madeItems: [])
        }
        let payload = try XCTUnwrap(try f.value(
            "SELECT payload FROM owner_action WHERE kind='transcript-correction'", []) as String?)
        XCTAssertFalse(payload.contains("Marco"))
        XCTAssertFalse(payload.contains("Marek"))
        XCTAssertFalse(payload.contains("Dana"))
    }

    func testReplayedUndoRestoresCorrectionHintForPublishedRecap() throws {
        let f = try ForgetFixture()
        let id = try f.conversation([("Marek", t0, t0 + 1_000)])
        let changes: [[String: Any]] = [[
            "segment_uid": ForgetFixture.segmentUID(1), "start_time": Double(t0) / 1_000,
            "end_time": Double(t0 + 1_000) / 1_000,
            "original_text": "Marco", "corrected_text": "Marek", "old_words": "Marco", "new_words": "Marek",
            "conversation_start": t0, "conversation_end": t0 + 1_000, "original_owner_edited": false
        ]]
        try f.extract(id, extraction(title: "Published", gist: "Marek spoke.", items: []))
        try f.write {
            let replayed = try TranscriptCorrections.replay($0, payload: ["action": "undo", "changes": changes],
                                                            now: f.now)
            XCTAssertTrue(replayed)
        }
        let hint = try XCTUnwrap(try f.value("SELECT update_hint FROM conversation WHERE id=?", [id]) as String?)
        XCTAssertTrue(hint.contains("Marek"))
        XCTAssertTrue(hint.contains("Marco"))
    }

    func testSuccessfulRedoClearsOnlyCorrectionPartOfHint() throws {
        let f = try ForgetFixture()
        let id = try f.conversation([("Marco", t0, t0 + 1_000)])
        try f.write {
            try $0.execute(sql: """
                UPDATE conversation SET update_hint=
                '{"added_speech_ms":120000,"owner_correction_count":1,"owner_correction_from":"Marco","owner_correction_to":"Marek"}'
                WHERE id=?
                """, arguments: [id])
            try TranscriptCorrections.clearHint($0, conversation: id)
        }
        let hint = try XCTUnwrap(try f.value("SELECT update_hint FROM conversation WHERE id=?", [id]) as String?)
        XCTAssertTrue(hint.contains("added_speech_ms"))
        XCTAssertFalse(hint.contains("owner_correction"))
    }

    func testForgetClearsCorrectionWordsButPreservesOtherHintMetadata() throws {
        let f = try ForgetFixture()
        let id = try f.conversation([("Marco was corrected.", t0, t0 + 1_000),
                                     ("This line remains.", t0 + 70_000, t0 + 71_000)])
        let chunk = try XCTUnwrap(try f.value("SELECT id FROM transcript_chunk WHERE text='Marco was corrected.'", []) as Int64?)
        try f.write { db in
            try db.execute(sql: "UPDATE conversation SET update_hint='{\"added_speech_ms\":120000}' WHERE id=?",
                           arguments: [id])
            try TranscriptCorrections.apply(db, conversation: id, chunkID: chunk, oldWords: "Marco", newWords: "Marek",
                                            scope: .line, now: f.now)
        }

        _ = try f.commit(t0, t0 + 1_000)

        let hint = try XCTUnwrap(try f.value("SELECT update_hint FROM conversation WHERE id=?", [id]) as String?)
        XCTAssertTrue(hint.contains("added_speech_ms"))
        XCTAssertFalse(hint.contains("Marco"))
        XCTAssertFalse(hint.contains("Marek"))
        XCTAssertFalse(hint.contains("owner_correction"))
    }

    func testForgetClearsCorrectionHintOnMergedHistoricalConversation() throws {
        let f = try ForgetFixture()
        let first = try f.conversation([("First conversation remains.", t0, t0 + 1_000)])
        let second = try f.conversation([("Marco is forgotten.", t0 + 200_000, t0 + 201_000)], segment: 2)
        let chunk = try XCTUnwrap(try f.value("SELECT id FROM transcript_chunk WHERE text='Marco is forgotten.'", []) as Int64?)
        try f.write {
            try $0.execute(sql: "UPDATE conversation SET update_hint='{\"added_speech_ms\":120000}' WHERE id=?",
                           arguments: [second])
            try TranscriptCorrections.apply($0, conversation: second, chunkID: chunk, oldWords: "Marco",
                                            newWords: "Marek", scope: .line, now: f.now)
        }
        try ConversationOperations(store: f.store, settings: { f.settings }, now: { f.now })
            .combineAny(first, second)
        XCTAssertEqual(try f.value("SELECT state FROM conversation WHERE id=?", [second]) as String?, "merged")

        _ = try f.commit(t0 + 200_000, t0 + 201_000)

        let hint = try XCTUnwrap(try f.value("SELECT update_hint FROM conversation WHERE id=?", [second]) as String?)
        XCTAssertTrue(hint.contains("added_speech_ms"))
        XCTAssertFalse(hint.contains("Marco"))
        XCTAssertFalse(hint.contains("Marek"))
        XCTAssertEqual(try f.value("SELECT COUNT(*) FROM transcript_correction WHERE conversation_id=?", [second]) as Int64?, 0)
    }

    func testSeparateAcceptsValidatedOwnerCorrectedWordTimings() throws {
        let f = try ForgetFixture()
        let tokens = ["Marco", "finished.", "Dana", "continued."]
        let words = tokens.enumerated().map { index, text in
            TimedTranscript.Word(startUnixMilliseconds: UInt64(t0 + Int64(index) * 1_000),
                                 endUnixMilliseconds: UInt64(t0 + Int64(index) * 1_000 + 500), text: text)
        }
        var chunk: Int64 = 0
        try f.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO segment(id,start_time,uid) VALUES(1,0,?)",
                           arguments: [ForgetFixture.segmentUID(1)])
            try db.execute(sql: """
                INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine,words)
                VALUES(1,?,?,?,'fixture',?)
                """, arguments: [Double(t0) / 1000, Double(t0 + 4_000) / 1000, tokens.joined(separator: " "),
                                   try TranscriptWordCodec.encode(words, chunkStart: UInt64(t0))])
            chunk = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO transcript_change(segment_id,kind,start_time,end_time,words_changed,created_at) VALUES(1,'added',?,?,1,0)",
                           arguments: [t0, t0 + 4_000])
        }
        try f.builder.drain()
        let conversation = try f.conversationID(at: t0)
        try f.write {
            try TranscriptCorrections.apply($0, conversation: conversation, chunkID: chunk, oldWords: "Dana",
                                            newWords: "Dena", scope: .line, now: f.now)
        }

        try ConversationOperations(store: f.store, settings: { f.settings }, now: { f.now })
            .separate(conversation, atTime: t0 + 2_000)

        let left = try f.conversationID(at: t0)
        let right = try latestConversation(f, at: t0 + 2_000)
        XCTAssertNotEqual(left, right)
        XCTAssertEqual(try f.database.queue.read { try TranscriptCorrections.history($0, conversation: left).count }, 0)
        XCTAssertEqual(try f.database.queue.read { try TranscriptCorrections.history($0, conversation: right).count }, 1)
        let rightRevision = try XCTUnwrap(try f.value("SELECT transcript_rev FROM conversation WHERE id=?", [right]) as Int64?)
        let correction = try f.database.queue.read {
            try XCTUnwrap(TranscriptCorrections.history($0, conversation: right).first)
        }
        let leftRevision = try XCTUnwrap(try f.value("SELECT transcript_rev FROM conversation WHERE id=?", [left]) as Int64?)
        // The correction was made before the Separate, so the left side (which keeps the original
        // row) still carries its notice. Clear both to see where the Undo writes.
        try f.write {
            try TranscriptCorrections.clearHint($0, conversation: left)
            try TranscriptCorrections.clearHint($0, conversation: right)
            try TranscriptCorrections.undo($0, correctionID: correction.id, now: f.now + 1)
        }
        XCTAssertEqual(try f.value("SELECT transcript_rev FROM conversation WHERE id=?", [right]) as Int64?, rightRevision + 1)
        XCTAssertNotNil(try f.value("SELECT update_hint FROM conversation WHERE id=?", [right]) as String?)
        XCTAssertEqual(try f.value("SELECT transcript_rev FROM conversation WHERE id=?", [left]) as Int64?, leftRevision)
        XCTAssertNil(try f.value("SELECT update_hint FROM conversation WHERE id=?", [left]) as String?)
    }

    func testWholeLineCorrectionStartsAfterImportedSpeakerLabel() {
        XCTAssertEqual(TranscriptCorrectionSheet.spokenText("Marco: I spoke to Marco."), "I spoke to Marco.")
        XCTAssertEqual(TranscriptCorrectionSheet.spokenText("No label here."), "No label here.")
    }

    func testSuccessfulFirstRecapClearsConsumedCorrectionHint() throws {
        let f = try ForgetFixture()
        let id = try f.conversation([("Marco", t0, t0 + 1_000)])
        let chunk = try XCTUnwrap(try f.value("SELECT id FROM transcript_chunk WHERE text='Marco'", []) as Int64?)
        try f.write {
            try TranscriptCorrections.apply($0, conversation: id, chunkID: chunk, oldWords: "Marco", newWords: "Marek",
                                            scope: .line, now: f.now)
        }

        try f.extract(id, extraction(title: "Corrected", gist: "Marek spoke.", items: []))

        XCTAssertNil(try f.value("SELECT update_hint FROM conversation WHERE id=?", [id]) as String?)
    }

    func testUndoInvalidatesOnlyTheSideWhoseOccurrenceChanged() throws {
        for replayed in [false, true] {
            let f = try ForgetFixture()
            let (left, right, chunk) = try separatedChunk(f)
            try f.write {
                try TranscriptCorrections.apply($0, conversation: right, chunkID: chunk, oldWords: "Marco",
                                                newWords: "M", scope: .line, now: f.now)
            }
            XCTAssertEqual(try f.value("SELECT text FROM transcript_chunk WHERE id=?", [chunk]) as String?,
                           "Marco left. M right.")
            let journal = try XCTUnwrap(try f.value(
                "SELECT payload FROM owner_action WHERE kind='transcript-correction'", []) as String?)
            var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(journal.utf8)) as? [String: Any])
            payload["action"] = "undo"
            let correction = try f.database.queue.read {
                try XCTUnwrap(TranscriptCorrections.history($0, conversation: right).first)
            }
            let leftRevision = try XCTUnwrap(try f.value("SELECT transcript_rev FROM conversation WHERE id=?", [left]) as Int64?)
            let rightRevision = try XCTUnwrap(try f.value("SELECT transcript_rev FROM conversation WHERE id=?", [right]) as Int64?)
            try f.write { db in
                try TranscriptCorrections.clearHint(db, conversation: left)
                try TranscriptCorrections.clearHint(db, conversation: right)
                if replayed {
                    let applied = try TranscriptCorrections.replay(db, payload: payload, now: f.now + 1)
                    XCTAssertTrue(applied)
                } else {
                    try TranscriptCorrections.undo(db, correctionID: correction.id, now: f.now + 1)
                }
            }

            XCTAssertEqual(try f.value("SELECT text FROM transcript_chunk WHERE id=?", [chunk]) as String?,
                           "Marco left. Marco right.", "replayed: \(replayed)")
            XCTAssertEqual(try f.value("SELECT transcript_rev FROM conversation WHERE id=?", [right]) as Int64?,
                           rightRevision + 1, "replayed: \(replayed)")
            XCTAssertNotNil(try f.value("SELECT update_hint FROM conversation WHERE id=?", [right]) as String?,
                            "replayed: \(replayed)")
            XCTAssertEqual(try f.value("SELECT transcript_rev FROM conversation WHERE id=?", [left]) as Int64?,
                           leftRevision, "replayed: \(replayed)")
            XCTAssertNil(try f.value("SELECT update_hint FROM conversation WHERE id=?", [left]) as String?,
                         "replayed: \(replayed)")
        }
    }

    func testReplacedRangesAlignOnlyTheChangedOccurrences() {
        XCTAssertEqual(TranscriptCorrections.replacedRanges(original: "Marco left. Marco right.", corrected: "Marco left. M right.",
                                                            oldWords: "Marco", newWords: "M"), [12..<13])
        XCTAssertEqual(TranscriptCorrections.replacedRanges(original: "Marco left. Marco right.", corrected: "Marek left. Marek right.",
                                                            oldWords: "Marco", newWords: "Marek"), [0..<5, 12..<17])
        XCTAssertEqual(TranscriptCorrections.replacedRanges(original: "Marco: I spoke to Marco.", corrected: "Marco: I spoke to Marek.",
                                                            oldWords: "Marco", newWords: "Marek"), [18..<23])
        // Texts that no single replacement explains count as changed throughout.
        XCTAssertEqual(TranscriptCorrections.replacedRanges(original: "abc", corrected: "xyz",
                                                            oldWords: "Marco", newWords: "M"), [0..<3])
    }

    func testForgetClearsUndoneCorrectionHintOnMergedConversation() throws {
        let f = try ForgetFixture()
        let first = try f.conversation([("First conversation remains.", t0, t0 + 1_000)])
        let second = try f.conversation([("Marco is forgotten.", t0 + 200_000, t0 + 201_000)], segment: 2)
        let chunk = try XCTUnwrap(try f.value("SELECT id FROM transcript_chunk WHERE text='Marco is forgotten.'", []) as Int64?)
        try f.write { db in
            try db.execute(sql: "UPDATE conversation SET update_hint='{\"added_speech_ms\":120000}' WHERE id=?",
                           arguments: [second])
            try TranscriptCorrections.apply(db, conversation: second, chunkID: chunk, oldWords: "Marco",
                                            newWords: "Marek", scope: .line, now: f.now)
            let correction = try XCTUnwrap(try Int64.fetchOne(db, sql: "SELECT id FROM transcript_correction WHERE chunk_id=?",
                                                              arguments: [chunk]))
            try TranscriptCorrections.undo(db, correctionID: correction, now: f.now + 1)
        }
        XCTAssertEqual(try f.value("SELECT COUNT(*) FROM transcript_correction", []) as Int64?, 0)
        try ConversationOperations(store: f.store, settings: { f.settings }, now: { f.now })
            .combineAny(first, second)
        XCTAssertEqual(try f.value("SELECT state FROM conversation WHERE id=?", [second]) as String?, "merged")
        let before = try XCTUnwrap(try f.value("SELECT update_hint FROM conversation WHERE id=?", [second]) as String?)
        XCTAssertTrue(before.contains("Marek"))

        _ = try f.commit(t0 + 200_000, t0 + 201_000)

        let hint = try XCTUnwrap(try f.value("SELECT update_hint FROM conversation WHERE id=?", [second]) as String?)
        XCTAssertTrue(hint.contains("added_speech_ms"))
        XCTAssertFalse(hint.contains("Marco"))
        XCTAssertFalse(hint.contains("Marek"))
    }

    private func separatedChunk(_ f: ForgetFixture) throws -> (left: Int64, right: Int64, chunk: Int64) {
        let tokens = ["Marco", "left.", "Marco", "right."]
        let words = tokens.enumerated().map { index, text in
            TimedTranscript.Word(startUnixMilliseconds: UInt64(t0 + Int64(index) * 1_000),
                                 endUnixMilliseconds: UInt64(t0 + Int64(index) * 1_000 + 500), text: text)
        }
        var chunk: Int64 = 0
        try f.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO segment(id,start_time,uid) VALUES(1,0,?)",
                           arguments: [ForgetFixture.segmentUID(1)])
            try db.execute(sql: """
                INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine,words)
                VALUES(1,?,?,?,'fixture',?)
                """, arguments: [Double(t0) / 1000, Double(t0 + 4_000) / 1000, tokens.joined(separator: " "),
                                   try TranscriptWordCodec.encode(words, chunkStart: UInt64(t0))])
            chunk = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO transcript_change(segment_id,kind,start_time,end_time,words_changed,created_at) VALUES(1,'added',?,?,1,0)",
                           arguments: [t0, t0 + 4_000])
        }
        try f.builder.drain()
        let left = try f.conversationID(at: t0)
        let operations = ConversationOperations(store: f.store, settings: { f.settings }, now: { f.now })
        try operations.separate(left, atTime: t0 + 2_000)
        return (left, try latestConversation(f, at: t0 + 2_000), chunk)
    }

    /// The conversation that starts latest at or before `time`. Both sides of a Separate inside one
    /// chunk can span the cut's time, so the side that starts there is the one shown at it.
    private func latestConversation(_ f: ForgetFixture, at time: Int64) throws -> Int64 {
        try XCTUnwrap(try f.database.queue.read {
            try Int64.fetchOne($0, sql: """
                SELECT id FROM conversation WHERE state!='merged' AND start_time<=? AND end_time>=?
                ORDER BY start_time DESC, id DESC LIMIT 1
                """, arguments: [time, time])
        })
    }
}
