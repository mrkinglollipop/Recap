import XCTest
import GRDB
@testable import Recap

/// PRF1 slice 5: person and pet documents ride the same mirror worker as recaps.
extension MirrorUploaderTests {
    /// Learns Jane's garden detail from the seeded conversation's first line; returns Jane's id.
    @MainActor func learnFromFirstLine(_ f: Fixture, conversation id: Int64) throws -> Int64 {
        let database = f.local.database, store = f.local.store
        return try database.queue.write { db -> Int64 in
            let jane = try XCTUnwrap(try Int64.fetchOne(db, sql: "SELECT id FROM person WHERE name='Jane'"))
            let rev = try XCTUnwrap(try Int64.fetchOne(db, sql: "SELECT transcript_rev FROM conversation WHERE id=?", arguments: [id]))
            let line = try XCTUnwrap(try ConversationTranscript.read(db, conversationID: id, store: store)?.lines.first)
            let source = ProfileStore.Source(conversationID: id, transcriptRev: rev, segmentID: line.segmentID, start: line.startTime, end: line.endTime,
                                             lineKey: MirrorProfiles.Conversation.lineKey(line), sentence: "Buy seeds", speakerLabel: "Jane")
            _ = try ProfileStore(database: database).applyLearned(db, conversationID: id, transcriptRev: rev, candidates: [
                ProfileStore.Candidate(personID: jane, field: "garden", displayValue: "Seeds", normalizedValue: nil, unit: nil,
                                       observedOn: nil, observedPrecision: nil, source: source)])
            return jane
        }
    }

    @MainActor private func paths(_ f: Fixture, method: String) -> [String] {
        f.http.wire.requests.recaps.filter { $0.httpMethod == method }.compactMap { $0.url?.path }
    }

    @MainActor func testProfileUploadsAfterItsConversationAndLeavesWhenItsSourceGoes() async throws {
        let f = try Fixture(); defer { f.uploader.stop() }
        let id = try f.seed()
        let jane = try learnFromFirstLine(f, conversation: id)
        await f.uploader.bind(f.session); f.uploader.setEnabled(true)
        try await eventually("the profile follows its recap") { self.paths(f, method: "PUT").contains("/v1/mirror/people/\(jane)") && !f.uploader.busy }
        XCTAssertEqual(paths(f, method: "PUT"), ["/v1/mirror/conversations/\(id)", "/v1/mirror/people/\(jane)"])
        let request = try XCTUnwrap(f.http.wire.requests.last(where: { $0.url?.path == "/v1/mirror/people/\(jane)" }))
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(Set(body.keys), ["version", "name", "aliases", "kind", "facts", "updated_at"])
        XCTAssertEqual(body["kind"] as? String, "person")
        let fact = try XCTUnwrap((body["facts"] as? [[String: Any]])?.first)
        XCTAssertEqual(fact["value"] as? String, "Seeds")
        let source = try XCTUnwrap((fact["sources"] as? [[String: Any]])?.first)
        XCTAssertEqual(source["conversation_id"] as? String, String(id)); XCTAssertEqual(source["idx"] as? Int, 0)

        // Forgetting the sentence removes the learned detail; the person's document leaves the mirror.
        try await f.local.database.queue.write { db in try ProfileStore.forget(db, conversationID: id) }
        try await eventually("the withdrawn profile is deleted") { self.paths(f, method: "DELETE").contains("/v1/mirror/people/\(jane)") && !f.uploader.busy }
        XCTAssertEqual(paths(f, method: "PUT").filter { $0.hasPrefix("/v1/mirror/conversations/") }.count, 1, "the recap is not re-sent")
        XCTAssertNil(f.uploader.message)
    }

    @MainActor func testOlderServerWithoutProfileRoutesKeepsRecapsUploadingQuietly() async throws {
        let f = try Fixture(); defer { f.uploader.stop() }
        f.http.response = { request in request.url?.path.hasPrefix("/v1/mirror/people/") == true ? (404, "{\"error\":\"not-found\"}") : (204, "") }
        let id = try f.seed()
        _ = try learnFromFirstLine(f, conversation: id)
        await f.uploader.bind(f.session); f.uploader.setEnabled(true)
        try await eventually { self.paths(f, method: "PUT").count == 2 && !f.uploader.busy }
        let second = try f.seed(1)
        try await eventually("later recaps keep uploading") { self.paths(f, method: "PUT").contains("/v1/mirror/conversations/\(second)") && !f.uploader.busy }
        XCTAssertEqual(paths(f, method: "PUT").filter { $0.hasPrefix("/v1/mirror/people/") }.count, 1, "an older server is asked once")
        XCTAssertNil(f.uploader.message)
        XCTAssertEqual(f.uploader.completed, f.uploader.total)
    }
}
