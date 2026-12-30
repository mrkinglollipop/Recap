import XCTest
import GRDB
@testable import Recap

/// A long turn with a short interjection passes `commit`'s 25% overlap rule, so it is not a mixed clip.
/// Its 8 s excerpt still has two voices in it, so neither the Voice page nor "Who is this?" may offer it.
final class CleanClipTests: XCTestCase {
    func vector(_ axis: Int) -> [Float] { var v = [Float](repeating: 0, count: 256); v[axis] = 1; return v }

    func testInterruptedExcerptIsNotOfferedAsAClip() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let db = try RecapDatabase(path: root.appendingPathComponent("db.sqlite").path)
        let store = SpeakerStore(database: db)
        let (segment, ann) = try db.queue.write { d -> (Int64, Int64) in
            try d.execute(sql: "INSERT INTO segment(start_time,audio_path) VALUES(0,'fixture.opuslog')")
            let segment = d.lastInsertedRowID
            try d.execute(sql: "INSERT INTO person(name,owner_named) VALUES('Ann',1)")
            return (segment, d.lastInsertedRowID)
        }
        let clean = try store.commit(segmentID: segment, batchStart: 0, turns: [
            .init(start: 0, end: 12_000, label: "S0", embedding: vector(0), loudness: -20)
        ], through: 12_000, expectedForgetRevision: 0)
        let interrupted = try store.commit(segmentID: segment, batchStart: 100_000, turns: [
            .init(start: 100_000, end: 130_000, label: "S0", embedding: vector(0), loudness: -20),
            .init(start: 102_000, end: 106_000, label: "S1", embedding: vector(1), loudness: -20)
        ], through: 130_000, expectedForgetRevision: 0)
        let long = interrupted[0]
        try db.queue.read { d in
            let turn = try XCTUnwrap(store.turns(d, ids: [long]).first)
            XCTAssertFalse(turn.mixedClip, "precondition: the interjection is under the 25% overlap rule")
        }
        func speaker(_ ids: [Int64]) -> ConversationSpeaker {
            .init(number: 1, turnIDs: ids, personID: nil, personName: nil, isOwner: false, assignment: .none,
                  confidence: nil, seconds: 30, firstStart: 0, clusters: [])
        }
        _ = try store.assign(speaker(clean), to: ann)
        _ = try store.assign(speaker([long]), to: ann)

        XCTAssertEqual(try store.voiceClips(personID: ann).map(\.turnID), clean)
        XCTAssertEqual(try store.clips(for: speaker([long])), [])
        XCTAssertEqual(try store.clips(for: speaker([long] + clean)).map(\.start), [0])
        XCTAssertEqual(try store.clip(for: speaker([long] + clean))?.start, 0, "the clean turn wins although it is shorter")
    }
}
