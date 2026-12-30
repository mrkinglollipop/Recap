import GRDB
import XCTest
@testable import Recap

/// SRV-BRK: the server's boundary marks (`server/recap_server/processing/result.py` `speech_activity`) equal the
/// phone's own decode of the same recording, and once saved they stand in for that decode.
final class BoundaryMarksTests: XCTestCase {
    private let start: Int64 = 1_700_000_000_000
    private var root: URL!
    private var caches: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        caches = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDown() {
        try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: caches)
    }

    private struct Block: Decodable { var startMs: Int64; var speech: Bool; var frames: [Int] }
    private func fixture(_ name: String, _ ext: String) throws -> Data {
        try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: ext)))
    }
    private func serverRuns() throws -> [ConversationBoundarySignals.Activity] {
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        let blocks = try decoder.decode([Block].self, from: fixture("boundary-activity", "json"))
        return BoundaryMarks.runs(blocks.map { .init(startMs: $0.startMs, speech: $0.speech, frames: $0.frames) })
    }
    /// The shared recording in a library, with two lines 70 s apart around it so its audio is read for the pause.
    private func library() throws -> (RecapDatabase, [ConversationBuilder.Chunk]) {
        try fixture("boundary-activity", "opuslog").write(to: root.appendingPathComponent("shared.opuslog"))
        let db = try RecapDatabase(path: ":memory:")
        try db.queue.write {
            try $0.execute(sql: "INSERT INTO segment(id,start_time,end_time,audio_path,uid) VALUES(1,?,?,'shared.opuslog','marks-test')",
                           arguments: [Double(start) / 1000, Double(start + 6_720) / 1000])
        }
        let chunks = [ConversationBuilder.Chunk(id: 1, segmentID: 1, segmentUID: "marks-test", start: start - 31_000, end: start - 30_000),
                      .init(id: 2, segmentID: 1, segmentUID: "marks-test", start: start + 40_000, end: start + 41_000)]
        return (db, chunks)
    }

    func testThePhonesDecodeOfTheSharedRecordingEqualsTheServersMarks() throws {
        let (db, chunks) = try library()
        let signals = ConversationAudioSignals(root: root)
        let phone = try db.queue.read { try signals.read($0, chunks: chunks) }
        XCTAssertFalse(phone.isEmpty)
        XCTAssertEqual(phone, try serverRuns())
    }

    func testSavedServerMarksStandInForTheDecode() throws {
        let (db, chunks) = try library()
        let marks = BoundaryMarks(root: root, caches: caches)
        let url = root.appendingPathComponent("shared.opuslog")
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let server = try serverRuns(), size = try XCTUnwrap(values.fileSize)
        marks.save("shared.opuslog", size: size, modified: values.contentModificationDate, activity: server)
        let signals = ConversationAudioSignals(root: root, marks: marks)
        var decodes = 0; signals.onDecode = { decodes += 1 }
        XCTAssertEqual(try db.queue.read { try signals.read($0, chunks: chunks) }, server)
        XCTAssertEqual(decodes, 0)
    }

    func testAPhoneDecodeIsSavedAndAChangedFileIsDecodedAgain() throws {
        let (db, chunks) = try library()
        let marks = BoundaryMarks(root: root, caches: caches)
        var decodes = 0
        let first = ConversationAudioSignals(root: root, marks: marks); first.onDecode = { decodes += 1 }
        let decoded = try db.queue.read { try first.read($0, chunks: chunks) }
        XCTAssertEqual(decodes, 1)
        // A relaunch: a new reader with an empty memory cache reads the saved marks.
        let second = ConversationAudioSignals(root: root, marks: marks); second.onDecode = { decodes += 1 }
        XCTAssertEqual(try db.queue.read { try second.read($0, chunks: chunks) }, decoded)
        XCTAssertEqual(decodes, 1)
        // A rewrite (Forget) changes the file's stamp, so the saved marks no longer count.
        let url = root.appendingPathComponent("shared.opuslog")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 60)], ofItemAtPath: url.path)
        let third = ConversationAudioSignals(root: root, marks: marks); third.onDecode = { decodes += 1 }
        _ = try db.queue.read { try third.read($0, chunks: chunks) }
        XCTAssertEqual(decodes, 2)
    }

    func testMarksRoundTripAndRefuseAnotherStamp() {
        let runs: [ConversationBoundarySignals.Activity] = [.init(start: start, end: start + 40, speech: true),
                                                           .init(start: start + 40, end: start + 100, speech: false),
                                                           .init(start: start + 20, end: start + 60, speech: true)]
        let date = Date(timeIntervalSinceReferenceDate: 786_000_000.123)
        let data = BoundaryMarks.encode(runs, size: 1_234, modified: date)
        XCTAssertEqual(BoundaryMarks.decode(data, size: 1_234, modified: date), runs)
        XCTAssertNil(BoundaryMarks.decode(data, size: 1_235, modified: date))
        XCTAssertNil(BoundaryMarks.decode(data, size: 1_234, modified: nil))
        XCTAssertNil(BoundaryMarks.decode(data.dropLast(), size: 1_234, modified: date))
        XCTAssertEqual(BoundaryMarks.decode(BoundaryMarks.encode([], size: 9, modified: nil), size: 9, modified: nil), [])
    }

    func testOnlyTheDefaultThresholdUsesSavedMarks() throws {
        let (db, chunks) = try library()
        let marks = BoundaryMarks(root: root, caches: caches)
        let url = root.appendingPathComponent("shared.opuslog")
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let size = try XCTUnwrap(values.fileSize)
        marks.save("shared.opuslog", size: size, modified: values.contentModificationDate, activity: [])
        var tuning = ConversationBoundarySignals.Tuning(); tuning.speechRMS = 100
        let signals = ConversationAudioSignals(root: root, tuning: tuning, marks: marks)
        var decodes = 0; signals.onDecode = { decodes += 1 }
        _ = try db.queue.read { try signals.read($0, chunks: chunks) }
        XCTAssertEqual(decodes, 1)
    }
}
