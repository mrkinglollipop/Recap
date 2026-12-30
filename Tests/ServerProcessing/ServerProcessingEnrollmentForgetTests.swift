import XCTest
import GRDB
@testable import Recap

/// Contract 6.2: every way an enrollment recording leaves the phone queues one `enrollment:<id>` forget
/// (`ServerProcessingSchema.migrateEnrollmentForget`), and that forget waits until it can go out. "Delete recording" is
/// `ServerProcessingEngineTests.testADeletedEnrollmentRecordingIsForgottenOnTheServerInEveryMode`; these are the others:
/// a re-recording, the voice profile deleted (its samples go by cascade), the person deleted (two cascades, and Undo),
/// and the owner journal's replay of a recording delete, as a Restore runs it.
final class ServerProcessingEnrollmentForgetTests: XCTestCase {
    private var account: String { ServerProcessingFixture.session.accountID }

    private func sample(_ value: UInt8) -> VoiceEnrollment.UsableSample {
        var vector = [Float](repeating: 0, count: 256); vector[1] = 1
        return .init(pcm: Data(repeating: value, count: 14 * 32_000), embedding: vector, seconds: 14)
    }
    /// Every enrollment forget in the outbox, as "forget_id segment_uid start-end state", by forget id.
    private func forgets(_ f: ServerProcessingFixture) throws -> [String] {
        try f.strings("""
            SELECT forget_id||' '||segment_uid||' '||start_ms||'-'||end_ms||' '||sent_state FROM server_forget_outbox
              WHERE segment_uid LIKE 'enrollment:%' ORDER BY forget_id
            """)
    }
    private func sent(_ f: ServerProcessingFixture, _ id: String) -> [ServerProcessingWire.Forget] {
        f.server.forgetBatches.flatMap { $0 }.filter { $0.forgetId == "enrollment-" + id }
    }
    private func enrollments(_ f: ServerProcessingFixture) throws -> [String] {
        try f.strings("SELECT enrollment_id FROM voice_sample WHERE enrollment_id IS NOT NULL ORDER BY enrollment_id")
    }

    /// The queued forgets stay queued, unchanged, while they cannot go out: voiceprint sync off (This iPhone only and
    /// nothing of this phone on the server, so the engine makes no call), signed out, and the server unreachable. Once it
    /// can be reached each goes out exactly once, with the recording's span, and is confirmed.
    private func assertWaitsThenGoesOutOnce(_ f: ServerProcessingFixture, ids: [String: (Int64, Int64)],
                                            file: StaticString = #filePath, line: UInt = #line) async throws {
        let queued = try forgets(f)
        XCTAssertEqual(queued, ids.keys.sorted().map { id in "enrollment-\(id) enrollment:\(id) \(ids[id]!.0)-\(ids[id]!.1) new" },
                       "exactly one forget per recording", file: file, line: line)
        try f.setMode(.iphone)
        f.defaults.set(false, forKey: VoiceprintSync.onServerKey(account))
        _ = await f.engine.tick()
        XCTAssertEqual(try forgets(f), queued, "sync off: no call, the forget waits", file: file, line: line)

        f.defaults.set(true, forKey: VoiceprintSync.onServerKey(account))
        f.state.signedIn = false
        _ = await f.engine.tick()
        XCTAssertEqual(try forgets(f), queued, "signed out: the forget waits", file: file, line: line)

        f.state.signedIn = true
        f.server.down = true
        _ = await f.engine.tick()
        XCTAssertEqual(try forgets(f), queued, "offline: the forget waits", file: file, line: line)
        for id in ids.keys { XCTAssertTrue(sent(f, id).isEmpty, "\(id) not sent while offline", file: file, line: line) }

        f.server.down = false
        _ = await f.engine.tick()
        _ = await f.engine.tick()
        for (id, span) in ids {
            XCTAssertEqual(sent(f, id).map { [$0.segmentUid, "\($0.startMs)-\($0.endMs)"] }, [["enrollment:" + id, "\(span.0)-\(span.1)"]],
                           "\(id) goes out once", file: file, line: line)
        }
        XCTAssertEqual(try f.strings("SELECT DISTINCT sent_state FROM server_forget_outbox WHERE segment_uid LIKE 'enrollment:%'"), ["done"],
                       file: file, line: line)
    }

    // MARK: 1. Re-recording

    func testReRecordingQueuesTheReplacedRecordingsForgetOnce() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .iphone)
        let person = try PeopleTopicsStore(database: f.database).addPerson(name: "Ann")
        let speakers = SpeakerStore(database: f.database)
        try speakers.enroll(personID: person, id: "original", sample: sample(1), start: 1_000, end: 15_000)
        XCTAssertEqual(try forgets(f), [], "saving a recording queues nothing")

        try speakers.enroll(personID: person, id: "replacement", sample: sample(2), start: 20_000, end: 34_000, replacingID: "original")
        XCTAssertEqual(try enrollments(f), ["replacement"])
        XCTAssertEqual(try forgets(f), ["enrollment-original enrollment:original 1000-15000 new"])
        // The same save again (a retry of the sheet) is a no-op: nothing more is queued.
        try speakers.enroll(personID: person, id: "replacement", sample: sample(2), start: 20_000, end: 34_000, replacingID: "original")
        XCTAssertEqual(try forgets(f).count, 1)

        try await assertWaitsThenGoesOutOnce(f, ids: ["original": (1_000, 15_000)])
        XCTAssertTrue(sent(f, "replacement").isEmpty, "the new recording stays")
    }

    // MARK: 2. Deleting the voice profile

    /// Forget voice deletes the profile and its samples go by `ON DELETE CASCADE`. The People screen runs it on a private
    /// snapshot and replays the row delta (`VoiceEditTransaction`); Ask runs it in its own live transaction. Both queue one
    /// forget per recording.
    func testForgettingTheVoiceQueuesOneForgetPerRecording() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .iphone)
        let people = PeopleTopicsStore(database: f.database), speakers = SpeakerStore(database: f.database)
        let ann = try people.addPerson(name: "Ann"), ben = try people.addPerson(name: "Ben")
        try speakers.enroll(personID: ann, id: "ann-1", sample: sample(1), start: 1_000, end: 15_000)
        try speakers.enroll(personID: ann, id: "ann-2", sample: sample(2), start: 20_000, end: 34_000)
        try speakers.enroll(personID: ben, id: "ben-1", sample: sample(3), start: 40_000, end: 54_000)

        try speakers.forgetVoice(personID: ann)
        XCTAssertEqual(try f.int("SELECT COUNT(*) FROM voice_profile WHERE person_id=?", [ann]), 0)
        XCTAssertEqual(try enrollments(f), ["ben-1"])
        XCTAssertEqual(try forgets(f), ["enrollment-ann-1 enrollment:ann-1 1000-15000 new", "enrollment-ann-2 enrollment:ann-2 20000-34000 new"])

        try f.write { db in try speakers.forgetVoice(db, personID: ben) }
        XCTAssertEqual(try enrollments(f), [])
        try await assertWaitsThenGoesOutOnce(f, ids: ["ann-1": (1_000, 15_000), "ann-2": (20_000, 34_000), "ben-1": (40_000, 54_000)])
    }

    // MARK: 3. Deleting the person

    /// The person's row goes; its voice profile and then the samples go by two cascades. Undo before the forget is sent
    /// withdraws it (the recording is back), and deleting again queues it again.
    func testDeletingThePersonQueuesTheForgetAndUndoWithdrawsAnUnsentOne() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .iphone)
        let people = PeopleTopicsStore(database: f.database)
        let person = try people.addPerson(name: "Ann")
        try SpeakerStore(database: f.database).enroll(personID: person, id: "ann-1", sample: sample(1), start: 1_000, end: 15_000)

        let undo = try people.deletePeople(ids: [person])
        XCTAssertEqual(try enrollments(f), [])
        XCTAssertEqual(try forgets(f), ["enrollment-ann-1 enrollment:ann-1 1000-15000 new"])

        try people.undo(undo)
        XCTAssertEqual(try enrollments(f), ["ann-1"], "Undo brings the recording back")
        XCTAssertEqual(try forgets(f), [], "and withdraws the forget that was not sent")
        f.defaults.set(true, forKey: VoiceprintSync.onServerKey(account))
        _ = await f.engine.tick()
        XCTAssertTrue(sent(f, "ann-1").isEmpty, "the server never hears of it")

        _ = try people.deletePeople(ids: [person])
        try await assertWaitsThenGoesOutOnce(f, ids: ["ann-1": (1_000, 15_000)])
    }

    /// Once a forget is sent, Undo restores the recording only on the phone. The server keeps the tombstone and
    /// refuses that enrollment's audio (`voices.py`, `put_enrollment`), so a later delete queues nothing there.
    func testUndoAfterTheForgetWasSentKeepsItSent() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .iphone)
        f.defaults.set(true, forKey: VoiceprintSync.onServerKey(account))
        let people = PeopleTopicsStore(database: f.database)
        let person = try people.addPerson(name: "Ann")
        try SpeakerStore(database: f.database).enroll(personID: person, id: "ann-1", sample: sample(1), start: 1_000, end: 15_000)

        let undo = try people.deletePeople(ids: [person])
        _ = await f.engine.tick()
        XCTAssertEqual(sent(f, "ann-1").count, 1)
        XCTAssertEqual(try forgets(f), ["enrollment-ann-1 enrollment:ann-1 1000-15000 done"])

        try people.undo(undo)
        XCTAssertEqual(try enrollments(f), ["ann-1"])
        XCTAssertEqual(try forgets(f), ["enrollment-ann-1 enrollment:ann-1 1000-15000 done"], "a sent forget is not withdrawn")
        f.engine.appBecameActive()
        _ = await f.engine.tick()
        XCTAssertEqual(try forgets(f), ["enrollment-ann-1 enrollment:ann-1 1000-15000 done"], "an app open keeps a confirmed enrollment forget")

        _ = try people.deletePeople(ids: [person])
        _ = await f.engine.tick()
        XCTAssertEqual(try forgets(f), ["enrollment-ann-1 enrollment:ann-1 1000-15000 done"])
        XCTAssertEqual(sent(f, "ann-1").count, 1)
    }

    /// Undo while the forget is on its way (the request sent, no answer yet): the row is `sending`, so Undo leaves it and
    /// the forget stays sent, as one already answered would. Had Undo deleted the row, the server would apply a forget the
    /// phone no longer knew about.
    func testUndoWhileTheForgetIsOnItsWayKeepsItSent() async throws {
        let held = try await personDeletedWithItsForgetOnItsWay()
        let f = held.fixture, people = held.people
        try people.undo(held.undo)
        XCTAssertEqual(try enrollments(f), ["ann-1"], "Undo brings the recording back")
        XCTAssertEqual(try forgets(f), ["enrollment-ann-1 enrollment:ann-1 1000-15000 sending"], "and leaves the forget on its way")

        await held.gate.open()
        await f.engine.settle()
        XCTAssertEqual(try forgets(f), ["enrollment-ann-1 enrollment:ann-1 1000-15000 done"])
        XCTAssertEqual(sent(f, "ann-1").count, 1)
        _ = try people.deletePeople(ids: [held.person])
        _ = await f.engine.tick()
        XCTAssertEqual(sent(f, "ann-1").count, 1, "a later delete queues nothing new")
    }

    /// The same Undo, but the request got no answer: the forget is unsent again and the Undo that ran meanwhile now
    /// withdraws it, so the server never hears of it.
    func testUndoWhileTheForgetIsOnItsWayWithdrawsItWhenTheSendFails() async throws {
        let held = try await personDeletedWithItsForgetOnItsWay()
        let f = held.fixture
        try held.people.undo(held.undo)
        f.server.down = true
        await held.gate.open()
        await f.engine.settle()
        XCTAssertEqual(try enrollments(f), ["ann-1"])
        XCTAssertEqual(try forgets(f), [], "withdrawn once the send failed")
        f.server.down = false
        _ = await f.engine.tick()
        XCTAssertTrue(f.server.forgetBatches.isEmpty, "the server never received it")
    }

    private struct ForgetOnItsWay {
        let fixture: ServerProcessingFixture, people: PeopleTopicsStore, person: Int64, undo: PeopleTopicsStore.Undo, gate: ServerTestGate
    }
    /// Ann's one recording, her deletion's forget queued, and a round sending it, held at the server before it answers.
    private func personDeletedWithItsForgetOnItsWay() async throws -> ForgetOnItsWay {
        let f = try ServerProcessingFixture(test: self, mode: .iphone)
        f.defaults.set(true, forKey: VoiceprintSync.onServerKey(account))
        let people = PeopleTopicsStore(database: f.database)
        let person = try people.addPerson(name: "Ann")
        try SpeakerStore(database: f.database).enroll(personID: person, id: "ann-1", sample: sample(1), start: 1_000, end: 15_000)
        let undo = try people.deletePeople(ids: [person])
        let gate = ServerTestGate()
        f.server.forgetsGate = { await gate.wait() }
        Task { await f.engine.settle() }
        await gate.waitUntilEntered()
        f.server.forgetsGate = nil
        return ForgetOnItsWay(fixture: f, people: people, person: person, undo: undo, gate: gate)
    }

    // MARK: 4. Journal replay

    /// A Restore installs a backup made before the recording was deleted, imports the journal rows after it with
    /// `replayed_at` NULL and replays them (`ArchiveRestore.replay`, which the Transcripts screen also runs to retry
    /// waiting rows). The replayed delete queues the forget the backup lacks, once, however often the replay runs.
    func testJournalReplayOfARecordingDeleteQueuesTheForgetOnce() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .iphone)
        let person = try PeopleTopicsStore(database: f.database).addPerson(name: "Ann")
        try SpeakerStore(database: f.database).enroll(personID: person, id: "ann-1", sample: sample(1), start: 1_000, end: 15_000)
        try f.execute("""
            INSERT INTO owner_action(uid,kind,at,item_uid,payload,uploaded_at,replayed_at)
              VALUES('journal-1','voice-sample-delete',5,NULL,'{"enrollment_id":"ann-1"}',6,NULL)
            """)

        try ArchiveRestore.replay(database: f.database, root: f.root)
        XCTAssertEqual(try enrollments(f), [])
        XCTAssertNotNil(try f.int("SELECT replayed_at FROM owner_action WHERE uid='journal-1'"))
        XCTAssertEqual(try forgets(f), ["enrollment-ann-1 enrollment:ann-1 1000-15000 new"])
        try ArchiveRestore.replay(database: f.database, root: f.root)
        XCTAssertEqual(try forgets(f).count, 1)

        try await assertWaitsThenGoesOutOnce(f, ids: ["ann-1": (1_000, 15_000)])
    }

    // MARK: 5. Undo of a voice action withdraws an unsent forget

    /// Ask's actions on this fixture's library, with an open exchange to propose them in.
    private func ask(_ f: ServerProcessingFixture) throws -> (actions: AskRecapActions, exchange: (id: Int64, uid: String)) {
        let actions = AskRecapActions(database: f.database, defaults: try AccountSettings(database: f.database), keys: AskRecapActionsTests.Keys(),
                                      onDeviceOnly: { false })
        let exchange = try f.write { db in
            try AskStore(database: f.database).beginExchange(db, threadID: nil, question: "Forget Ann's voice", scope: .everything, scopeLabel: "")
        }
        return (actions, (exchange.exchangeID, exchange.exchangeUID))
    }

    /// The recording is back, its forget is withdrawn, and a round with voiceprints on the server sends nothing for it.
    private func assertWithdrawn(_ f: ServerProcessingFixture, _ id: String, file: StaticString = #filePath, line: UInt = #line) async throws {
        XCTAssertEqual(try enrollments(f), [id], "Undo brings the recording back", file: file, line: line)
        XCTAssertEqual(try forgets(f), [], "and withdraws the forget that was not sent", file: file, line: line)
        f.defaults.set(true, forKey: VoiceprintSync.onServerKey(account))
        _ = await f.engine.tick()
        XCTAssertTrue(sent(f, id).isEmpty, "the server never hears of it", file: file, line: line)
    }

    /// Ask's Forget voice and its Undo both run on the voice edit's private snapshot (`VoiceEditTransaction`); the
    /// withdrawal is part of the row delta that reaches the live library.
    func testAskForgetVoiceUndoneWithdrawsTheUnsentForget() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .iphone)
        let person = try PeopleTopicsStore(database: f.database).addPerson(name: "Ann")
        try SpeakerStore(database: f.database).enroll(personID: person, id: "ann-1", sample: sample(1), start: 1_000, end: 15_000)
        let (actions, exchange) = try ask(f)

        let uid = try actions.propose(.forgetVoice, arguments: ["person_id": String(person)], exchangeID: exchange.id, exchangeUID: exchange.uid)
        try actions.apply(uid: uid)
        XCTAssertEqual(try enrollments(f), [])
        XCTAssertEqual(try forgets(f), ["enrollment-ann-1 enrollment:ann-1 1000-15000 new"])

        try actions.undo(uid: uid)
        XCTAssertEqual(try f.string("SELECT state FROM ask_action WHERE uid=?", [uid]), "undone")
        try await assertWithdrawn(f, "ann-1")
    }

    /// "Mark as pet" deletes the voice profile (its recordings go by cascade); Undo brings them back.
    func testPetKindChangeUndoneWithdrawsTheUnsentForget() async throws {
        let f = try ServerProcessingFixture(test: self, mode: .iphone)
        let person = try PeopleTopicsStore(database: f.database).addPerson(name: "Rex")
        try SpeakerStore(database: f.database).enroll(personID: person, id: "rex-1", sample: sample(1), start: 1_000, end: 15_000)
        let profiles = ProfileStore(database: f.database)

        let receipt = try profiles.setKind(person: person, .pet)
        XCTAssertTrue(receipt.voice)
        XCTAssertEqual(try enrollments(f), [])
        XCTAssertEqual(try forgets(f), ["enrollment-rex-1 enrollment:rex-1 1000-15000 new"])

        try profiles.undo(receipt)
        XCTAssertEqual(try f.string("SELECT kind FROM person WHERE id=?", [person]), "person")
        try await assertWithdrawn(f, "rex-1")
    }

    // MARK: 6. The removal wakes the app's engine

    /// The app's engine (`ServerProcessingEngine.current`), running rounds on its own as in the app, voiceprints on the
    /// server. Fulfils the returned expectation when the server receives the forget for `id`; nothing calls `tick()`.
    private func wakeFixture(_ id: String) throws -> (ServerProcessingFixture, XCTestExpectation) {
        let f = try ServerProcessingFixture(test: self, mode: .iphone, autoRun: true)
        f.defaults.set(true, forKey: VoiceprintSync.onServerKey(account))
        f.makeCurrent(self)
        let received = expectation(description: "the server received the forget for \(id)")
        received.assertForOverFulfill = false
        f.server.onForgets = { batch in if batch.contains(where: { $0.forgetId == "enrollment-" + id }) { received.fulfill() } }
        return (f, received)
    }

    func testReRecordingWakesTheEngine() async throws {
        let (f, received) = try wakeFixture("original")
        let person = try PeopleTopicsStore(database: f.database).addPerson(name: "Ann")
        let speakers = SpeakerStore(database: f.database)
        try speakers.enroll(personID: person, id: "original", sample: sample(1), start: 1_000, end: 15_000)
        try speakers.enroll(personID: person, id: "replacement", sample: sample(2), start: 20_000, end: 34_000, replacingID: "original")
        await fulfillment(of: [received], timeout: 5)
    }

    func testForgettingTheVoiceWakesTheEngine() async throws {
        let (f, received) = try wakeFixture("ann-1")
        let person = try PeopleTopicsStore(database: f.database).addPerson(name: "Ann")
        let speakers = SpeakerStore(database: f.database)
        try speakers.enroll(personID: person, id: "ann-1", sample: sample(1), start: 1_000, end: 15_000)
        try speakers.forgetVoice(personID: person)
        await fulfillment(of: [received], timeout: 5)
    }

    func testDeletingThePersonWakesTheEngine() async throws {
        let (f, received) = try wakeFixture("ann-1")
        let people = PeopleTopicsStore(database: f.database)
        let person = try people.addPerson(name: "Ann")
        try SpeakerStore(database: f.database).enroll(personID: person, id: "ann-1", sample: sample(1), start: 1_000, end: 15_000)
        _ = try people.deletePeople(ids: [person])
        await fulfillment(of: [received], timeout: 5)
    }

    /// Ask applies Forget voice on the private snapshot; the engine is woken once the live write is in.
    func testAskForgetVoiceWakesTheEngine() async throws {
        let (f, received) = try wakeFixture("ann-1")
        let person = try PeopleTopicsStore(database: f.database).addPerson(name: "Ann")
        try SpeakerStore(database: f.database).enroll(personID: person, id: "ann-1", sample: sample(1), start: 1_000, end: 15_000)
        let (actions, exchange) = try ask(f)
        let uid = try actions.propose(.forgetVoice, arguments: ["person_id": String(person)], exchangeID: exchange.id, exchangeUID: exchange.uid)
        try actions.apply(uid: uid)
        await fulfillment(of: [received], timeout: 5)
    }
}
