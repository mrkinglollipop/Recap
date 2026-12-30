import XCTest
import GRDB
@testable import Recap

/// A transcript line in the gap between diarizer turns can be named rather than stuck as "Unknown".
final class GapLineSpeakerTests: XCTestCase {
    func testALineInAShortGapTakesTheNearestVoice() throws {
        let db = try RecapDatabase(path: ":memory:")
        let store = SpeakerStore(database: db)
        var v0 = [Float](repeating: 0, count: 256); v0[0] = 1
        var v1 = [Float](repeating: 0, count: 256); v1[1] = 1
        let segment = try db.queue.write { d in
            try d.execute(sql: "INSERT INTO segment(start_time,audio_path) VALUES(0,'fixture.opuslog')"); return d.lastInsertedRowID
        }
        let ids = try store.commit(segmentID: segment, batchStart: 0, turns: [
            .init(start: 0, end: 5_000, label: "S0", embedding: v0, loudness: -20),
            .init(start: 6_000, end: 10_000, label: "S1", embedding: v1, loudness: -20)
        ], through: 10_000, expectedForgetRevision: 0)
        let turns = try db.queue.read { try store.turns($0, ids: ids) }
        func speaker(_ number: Int, _ id: Int64) -> ConversationSpeaker {
            .init(number: number, turnIDs: [id], personID: nil, personName: nil, isOwner: false, assignment: .none,
                  confidence: nil, seconds: 5, firstStart: 0)
        }
        func line(_ id: Int64, _ start: Double, _ end: Double) -> TranscriptChunk {
            TranscriptChunk(id: id, segmentID: segment, start: start, end: end, text: "line \(id)", audioPath: "")
        }
        let lines = [line(1, 1, 4), line(2, 5.1, 5.5), line(3, 5.6, 5.95), line(4, 7, 9), line(5, 20, 21)]
        let numbers = VoiceLabels.assign(lines: lines, turns: turns, speakers: [speaker(1, ids[0]), speaker(2, ids[1])])
        XCTAssertEqual(numbers[1], 1)
        XCTAssertEqual(numbers[2], 1, "100 ms after the first voice")
        XCTAssertEqual(numbers[3], 2, "50 ms before the second voice")
        XCTAssertEqual(numbers[4], 2)
        XCTAssertNil(numbers[5], "10 s from any voice stays unknown")
    }
}
