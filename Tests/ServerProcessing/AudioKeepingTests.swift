import XCTest
import GRDB
@testable import Recap

/// AUDKEEP1: audio stays on this iPhone for 30 days and while bookmarked. Older audio leaves only after
/// the Recap server has the same file and comes back on a tap.
final class AudioKeepingTests: XCTestCase {
    private let start = Int64(ServerProcessingFixture.start)
    private let day: Int64 = 86_400_000

    /// The fixture's file as a settled server segment the server holds byte for byte.
    private func settled(_ f: ServerProcessingFixture, held: Bool = true) throws -> (id: Int64, uid: String, path: String, data: Data) {
        let id = try f.segmentID(), uid = try f.uid()
        let path = try XCTUnwrap(try f.string("SELECT audio_path FROM segment WHERE id=?", [id]))
        try f.execute("UPDATE segment SET end_time=? WHERE id=?", [Double(start + 5_000) / 1000, id])
        try f.execute("UPDATE transcription_progress SET sealed=1 WHERE segment_id=?", [id])
        try f.execute("INSERT OR REPLACE INTO server_processing(segment_id,state,upload_id,updated_at) VALUES(?,'applied','u-1',0)", [id])
        let data = try Data(contentsOf: f.repository.audioURL(path: path))
        if held { f.server.hold(uid, data) }
        return (id, uid, path, data)
    }
    private func pass(_ f: ServerProcessingFixture, at now: Int64) async -> AudioKeeping.PassResult {
        await AudioKeeping.pass(repository: f.repository, api: f.server, defaults: f.defaults, now: now, force: true)
    }

    func testAnOldRecordingTheServerHoldsLeavesThisIPhoneAndStillDescribesItsAudio() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .serverOnly)
        let s = try settled(f)
        try f.closeConversation()
        let result = await pass(f, at: start + 31 * day)
        XCTAssertEqual(result.freed, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.repository.audioURL(path: s.path).path))
        XCTAssertNil(try f.string("SELECT audio_path FROM segment WHERE id=?", [s.id]))
        XCTAssertEqual(try f.string("SELECT local_state FROM segment WHERE id=?", [s.id]), "archived")
        XCTAssertEqual(try f.string("SELECT audio_path FROM audio_offload WHERE segment_id=?", [s.id]), s.path)
        // Claude's copy is unchanged: the conversation still names the server's segment.
        let low = start, root = f.root
        // A synchronous read (the async one needs a Sendable result, and a holder's descriptor is not).
        let describe: () throws -> (MirrorAudio.Recording?, MirrorAudio.Holder?) = {
            try f.database.queue.read { db -> (MirrorAudio.Recording?, MirrorAudio.Holder?) in
                guard let recording = try MirrorAudio.read(db, start: low, end: low + 10_000, importID: nil, root: root) else { return (nil, nil) }
                return (recording, try MirrorAudio.holder(db, recording))
            }
        }
        let (recording, holder) = try describe()
        XCTAssertEqual(recording?.sources.map(\.path), [s.path])
        guard case .server(let descriptor)? = holder else { return XCTFail("not server-held") }
        XCTAssertEqual(descriptor["segments"] as? [String], [s.uid])
    }

    func testRecentBookmarkedUnheldOrChangedRecordingsStay() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .serverOnly)
        var freed = 0
        let s = try settled(f)
        try f.closeConversation()
        freed = await pass(f, at: start + 29 * day).freed
        XCTAssertEqual(freed, 0, "younger than 30 days")
        try f.execute("UPDATE conversation SET bookmark_override=1")
        freed = await pass(f, at: start + 31 * day).freed
        XCTAssertEqual(freed, 0, "bookmarked")
        try f.execute("UPDATE conversation SET bookmark_override=0")
        f.server.hold(s.uid, s.data + Data([0]))
        freed = await pass(f, at: start + 31 * day).freed
        XCTAssertEqual(freed, 0, "the server's file differs")
        f.server.hold(s.uid, s.data)
        f.server.forgetPending = [s.uid]
        freed = await pass(f, at: start + 31 * day).freed
        XCTAssertEqual(freed, 0, "a Forget unfinished on the server")
        f.server.forgetPending = []
        try f.forget(start + 100, start + 300, localAudio: "pending")
        freed = await pass(f, at: start + 31 * day).freed
        XCTAssertEqual(freed, 0, "a Forget unfinished here")
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.repository.audioURL(path: s.path).path))
    }

    /// AUDKEEP2 (issue #800): a server restored without its processing audio still has the row and its saved hash. The
    /// iPhone keeps its copy unless the server just read the file back from the bucket.
    func testARecordingStaysUnlessTheServerJustCheckedItsCopyInTheBucket() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .serverOnly)
        let s = try settled(f)
        try f.closeConversation()
        for held: FakeProcessingServer.Held in [.staleRow, .host, .missing] {
            f.server.heldAs[s.uid] = held
            let freed = await pass(f, at: start + 31 * day).freed
            XCTAssertEqual(freed, 0, "\(held)")
            XCTAssertTrue(FileManager.default.fileExists(atPath: f.repository.audioURL(path: s.path).path))
        }
        f.server.heldAs[s.uid] = .bucket
        let freed = await pass(f, at: start + 31 * day).freed
        XCTAssertEqual(freed, 1)
    }

    func testARecordingTheServerNeverHadStays() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .serverOnly)
        var freed = 0
        let s = try settled(f, held: false)
        freed = await pass(f, at: start + 31 * day).freed
        XCTAssertEqual(freed, 0)
        XCTAssertNotNil(try f.string("SELECT audio_path FROM segment WHERE id=?", [s.id]))
    }

    func testServerHeldCustodyFileStaysAsARingReceipt() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .serverOnly)
        let original = try settled(f)
        let name = "\(start)-custody-11111111-2222-4333-8444-555555555555-42-7-12.opuslog"
        let path = "audio/ring/" + name
        let file = f.repository.audioURL(path: path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try original.data.write(to: file)
        try f.execute("UPDATE segment SET audio_path=? WHERE id=?", [path, original.id])
        let result = await pass(f, at: start + 31 * day)
        XCTAssertEqual(result.freed, 0)
        XCTAssertEqual(try Data(contentsOf: file), original.data)
        XCTAssertEqual(try f.string("SELECT audio_path FROM segment WHERE id=?", [original.id]), path)
    }

    func testPlayingBringsItBackSilencedAndItStaysAnotherThirtyDays() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .serverOnly)
        var freed = 0
        let s = try settled(f)
        try f.forget(start + 100, start + 300, localAudio: "removed")
        try f.execute("UPDATE server_forget_outbox SET sent_state='done'")  // the server has it
        freed = await pass(f, at: start + 31 * day).freed
        XCTAssertEqual(freed, 1)
        let back = try await AudioKeeping.restore(segment: s.id, repository: f.repository, api: f.server, now: start + 32 * day)
        XCTAssertTrue(back)
        XCTAssertEqual(try f.string("SELECT audio_path FROM segment WHERE id=?", [s.id]), s.path)
        XCTAssertEqual(try f.string("SELECT local_state FROM segment WHERE id=?", [s.id]), "local")
        // Every range forgotten here is silenced again in the downloaded file before it plays.
        f.repository.rewriter.waitForIdle()
        XCTAssertEqual(try f.strings("SELECT local_audio FROM forgotten_range WHERE segment_id=?", [s.id]), ["removed"])
        // It does not leave again the next pass.
        freed = await pass(f, at: start + 33 * day).freed
        XCTAssertEqual(freed, 0)
        XCTAssertEqual(try f.int("SELECT COUNT(*) FROM segment"), 1, "the file put back is not a new recording")
    }

    func testNoDownloadWhileTheServerIsStillForgetting() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .serverOnly)
        var freed = 0
        let s = try settled(f)
        freed = await pass(f, at: start + 31 * day).freed
        XCTAssertEqual(freed, 1)
        f.server.forgetPending = [s.uid]
        do {
            _ = try await AudioKeeping.restore(segment: s.id, repository: f.repository, api: f.server, now: start + 32 * day)
            XCTFail("restored during a Forget")
        } catch let error as AudioKeeping.RestoreError { XCTAssertEqual(error, .forgetPending) }
        XCTAssertNil(try f.string("SELECT audio_path FROM segment WHERE id=?", [s.id]))
    }

    func testAFileFoundAtAFreedPathIsNeverRegisteredAsANewRecording() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .serverOnly)
        var freed = 0
        let s = try settled(f)
        freed = await pass(f, at: start + 31 * day).freed
        XCTAssertEqual(freed, 1)
        let url = f.repository.audioURL(path: s.path)
        try s.data.write(to: url)
        try f.repository.register(url: url)
        XCTAssertEqual(try f.int("SELECT COUNT(*) FROM segment"), 1)
    }
}
