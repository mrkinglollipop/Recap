import XCTest
import GRDB
@testable import Recap

/// SPK1: one unknown voice is one "Voice N" across batches and conversations; tagging it tags the whole cluster,
/// teaches the profile and undoes cleanly; the voice page picks the matches worth checking.
final class VoiceClusterTests: XCTestCase {
    func testVoiceQualityRoutesCoherentSpeechAndIncoherentSingingDifferently() {
        let coherent = (0..<6).map { index in
            VoiceQuality.Sample(milliseconds: 3_000, label: "speaker", embedding: vector(0, toward: index + 1, cosine: 0.95))
        }
        let sung = (0..<6).map { index in
            VoiceQuality.Sample(milliseconds: 3_000, label: "singer", embedding: vector(index))
        }
        XCTAssertFalse(VoiceQuality.isNonPerson(coherent))
        XCTAssertTrue(VoiceQuality.isNonPerson(sung))
    }

    func testVoiceQualityRoutesFragmentedGroupAudioButNotTwoPersonConversation() {
        let group = (0..<12).map { index in
            VoiceQuality.Sample(milliseconds: 900, label: "voice-\(index % 6)", embedding: vector(index))
        }
        let conversation = (0..<12).map { index in
            VoiceQuality.Sample(milliseconds: 4_000, label: "speaker-\(index % 2)", embedding: vector(index % 2))
        }
        XCTAssertTrue(VoiceQuality.isNonPerson(group))
        XCTAssertFalse(VoiceQuality.isNonPerson(conversation))
    }
    struct Fixture {
        let repository: TranscriptRepository
        var database: RecapDatabase { repository.database }
        let store: SpeakerStore
        func count(_ sql: String, _ arguments: StatementArguments = []) throws -> Int {
            try database.queue.read { try Int.fetchOne($0, sql: sql, arguments: arguments)! }
        }
        func person(_ name: String) throws -> Int64 {
            try database.queue.write { db in try db.execute(sql: "INSERT INTO person(name,owner_named) VALUES(?,1)", arguments: [name]); return db.lastInsertedRowID }
        }
        func conversation(start: Int64, end: Int64) throws -> Int64 {
            try database.queue.write { db in
                try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state) VALUES(?,?,'2026-11-12','closed')", arguments: [start, end])
                return db.lastInsertedRowID
            }
        }
        func segment() throws -> Int64 {
            try database.queue.write { db in
                try db.execute(sql: "INSERT INTO segment(start_time,audio_path) VALUES(0,?)", arguments: ["v/1000-\(UUID().uuidString).opuslog"])
                return db.lastInsertedRowID
            }
        }
        /// One batch, one 12 s turn per voice, all equally loud (so the owner is never learned here).
        @discardableResult
        func batch(at start: Int64, _ voices: [[Float]]) throws -> [Int64] {
            let segment = try segment()
            let turns = voices.enumerated().map { index, vector in
                SpeakerStore.NewTurn(start: start + Int64(index) * 12_000, end: start + Int64(index + 1) * 12_000, label: "S\(index + 1)", embedding: vector, loudness: -20)
            }
            return try store.commit(segmentID: segment, batchStart: start, turns: turns, through: start + Int64(voices.count) * 12_000, expectedForgetRevision: 0)
        }
        func cluster(_ turn: Int64) throws -> Int64? {
            try database.queue.read { try Int64.fetchOne($0, sql: "SELECT voice_cluster FROM speaker_turn WHERE id=?", arguments: [turn]) }
        }
        func speaker(_ conversation: Int64, containing turn: Int64) throws -> ConversationSpeaker {
            try XCTUnwrap(try store.speakers(conversationID: conversation).first { $0.turnIDs.contains(turn) })
        }
        func samples(_ person: Int64, kind: String = "tagged") throws -> Int {
            try count("SELECT count(*) FROM voice_sample v JOIN voice_profile p ON p.id=v.profile_id WHERE p.person_id=? AND v.kind=?", [person, kind])
        }
    }
    private func makeFixture() throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let repository = try TranscriptRepository(database: RecapDatabase(path: root.appendingPathComponent("db.sqlite").path), root: root)
        return Fixture(repository: repository, store: SpeakerStore(database: repository.database))
    }
    private func vector(_ axis: Int, toward: Int? = nil, cosine: Float = 1) -> [Float] {
        var v = [Float](repeating: 0, count: 256)
        v[axis] = cosine
        if let toward { v[toward] = (1 - cosine * cosine).squareRoot() }
        return v
    }
    private let hour: Int64 = 3_600_000

    // MARK: Clustering

    func testTheSameVoiceAcrossBatchesAndConversationsIsOneVoiceNumber() throws {
        let f = try makeFixture()
        // Three conversations hours apart (no shared context): the 10-minute batches each say "S1", "S2".
        let first = try f.batch(at: 0, [vector(0), vector(5)])
        let second = try f.batch(at: 3 * hour, [vector(0, toward: 1, cosine: 0.9), vector(9)])
        let third = try f.batch(at: 30 * hour, [vector(9, toward: 2, cosine: 0.88), vector(5, toward: 3, cosine: 0.92)])
        XCTAssertEqual(try f.cluster(first[0]), 1); XCTAssertEqual(try f.cluster(first[1]), 2)
        XCTAssertEqual(try f.cluster(second[0]), 1, "the same voice 3 hours later is still Voice 1")
        XCTAssertEqual(try f.cluster(second[1]), 3, "a new voice is a new number")
        XCTAssertEqual(try f.cluster(third[0]), 3); XCTAssertEqual(try f.cluster(third[1]), 2, "next day, same numbers")

        let c1 = try f.conversation(start: 0, end: 24_000), c2 = try f.conversation(start: 3 * hour, end: 3 * hour + 24_000)
        XCTAssertEqual(try f.speaker(c1, containing: first[0]).displayLabel, "Voice 1")
        XCTAssertEqual(try f.speaker(c2, containing: second[0]).displayLabel, "Voice 1")
        XCTAssertEqual(try f.speaker(c2, containing: second[1]).displayLabel, "Voice 3")
        XCTAssertEqual(VoiceLabels.text(try f.speaker(c2, containing: second[1])), "Voice 3")
        XCTAssertEqual(try f.speaker(c2, containing: second[1]).label, "Voice 3", "extraction uses the stable cluster label")
    }

    func testTwoVoicesOfOneBatchNeverShareANumberEvenWhenTheyAreClose() throws {
        let f = try makeFixture()
        try f.batch(at: 0, [vector(0)])
        // The diarizer said these are two people; the closer one takes Voice 1, the other gets its own.
        let both = try f.batch(at: 5 * hour, [vector(0, toward: 1, cosine: 0.95), vector(0, toward: 2, cosine: 0.9)])
        XCTAssertEqual(try f.cluster(both[0]), 1)
        XCTAssertNotEqual(try f.cluster(both[1]), 1)
    }

    func testWeakMatchesStayApartNearOrFarAndCloseMatchesJoin() throws {
        let f = try makeFixture()
        let a = try f.batch(at: 0, [vector(0)])
        // 0.65 is below the library threshold (0.7): hours later, that is a different voice.
        let far = try f.batch(at: 6 * hour, [vector(0, toward: 1, cosine: 0.65)])
        XCTAssertNotEqual(try f.cluster(far[0]), try f.cluster(a[0]))
        // EV1: the old 0.5 in-context bar merged distinct voices, so nearby voices also need 0.7.
        let nearWeak = try f.batch(at: 600_000, [vector(0, toward: 2, cosine: 0.65)])
        XCTAssertNotEqual(try f.cluster(nearWeak[0]), try f.cluster(a[0]))
        let near = try f.batch(at: 900_000, [vector(0, toward: 3, cosine: 0.8)])
        XCTAssertEqual(try f.cluster(near[0]), try f.cluster(a[0]))
        // And clearly different voices never join, near or far.
        let other = try f.batch(at: 1_200_000, [vector(7)])
        XCTAssertNotEqual(try f.cluster(other[0]), try f.cluster(a[0]))
    }

    func testBacklogFromBeforeSPK1IsClusteredOnFirstOpenAndNewBatchesAddIncrementally() throws {
        let f = try makeFixture()
        let first = try f.batch(at: 0, [vector(0), vector(5)])
        let second = try f.batch(at: 4 * hour, [vector(5, toward: 6, cosine: 0.9)])
        // Turns diarized before SPK1 have no clusters yet.
        try f.database.queue.write { try $0.execute(sql: "UPDATE speaker_turn SET voice_cluster=NULL") }
        let conversation = try f.conversation(start: 0, end: 24_000)
        let line = TranscriptChunk(id: 1, segmentID: 1, start: 13, end: 20, text: "hi", audioPath: "")
        let result = try f.store.lineSpeakers(conversationID: conversation, lines: [line])
        XCTAssertEqual(result.speakers.map(\.displayLabel), ["Voice 1", "Voice 2"], "opening a recap clusters the backlog first")
        XCTAssertEqual(try f.cluster(second[0]), 2)
        XCTAssertEqual(try f.count("SELECT count(*) FROM speaker_turn WHERE voice_cluster IS NULL"), 0)
        // A new batch is added to the existing clusters; earlier numbers do not move.
        let third = try f.batch(at: 9 * hour, [vector(0, toward: 4, cosine: 0.9), vector(11)])
        XCTAssertEqual(try f.cluster(third[0]), 1)
        XCTAssertEqual(try f.cluster(third[1]), 3)
        XCTAssertEqual(try f.cluster(first[1]), 2)
    }

    func testAVoiceTheOwnerRejectedForAPersonDoesNotJoinThatPersonsCluster() throws {
        let f = try makeFixture()
        let dan = try f.person("Dan")
        let first = try f.batch(at: 0, [vector(0)])
        let c1 = try f.conversation(start: 0, end: 12_000)
        _ = try f.store.assign(try f.speaker(c1, containing: first[0]), to: dan)
        // Matched as Dan at commit, then the owner says "not Dan": it must not slide into Dan's voice cluster.
        let second = try f.batch(at: 6 * hour, [vector(0, toward: 1, cosine: 0.8)])
        let c2 = try f.conversation(start: 6 * hour, end: 6 * hour + 12_000)
        XCTAssertEqual(try f.speaker(c2, containing: second[0]).personID, dan)
        try f.store.notThem(try f.speaker(c2, containing: second[0]))
        XCTAssertNil(try f.speaker(c2, containing: second[0]).personID)
        XCTAssertNotNil(try f.cluster(second[0]))
        XCTAssertNotEqual(try f.cluster(second[0]), try f.cluster(first[0]))
    }

    // MARK: Tagging a cluster

    func testTaggingOneVoiceNamesItsWholeClusterTrainsTheProfileAndUndoTakesItAllBack() throws {
        let f = try makeFixture()
        let a = try f.batch(at: 0, [vector(0), vector(5)])
        let b = try f.batch(at: 5 * hour, [vector(0, toward: 1, cosine: 0.9)])
        let c = try f.batch(at: 30 * hour, [vector(0, toward: 2, cosine: 0.88), vector(9)])
        let ca = try f.conversation(start: 0, end: 24_000), cb = try f.conversation(start: 5 * hour, end: 5 * hour + 12_000)
        let cc = try f.conversation(start: 30 * hour, end: 30 * hour + 24_000)
        XCTAssertEqual(Set([try f.cluster(a[0]), try f.cluster(b[0]), try f.cluster(c[0])]).count, 1)

        let change = try f.store.assign(try f.speaker(cc, containing: c[0]), toNewPersonNamed: "Sarah")
        let sarah = change.personID
        for (conversation, turn) in [(ca, a[0]), (cb, b[0]), (cc, c[0])] {
            let speaker = try f.speaker(conversation, containing: turn)
            XCTAssertEqual(speaker.displayLabel, "Sarah"); XCTAssertEqual(speaker.assignment, turn == c[0] ? .owner : .auto, "only the selected turns are owner-confirmed")
        }
        XCTAssertEqual(try f.samples(sarah), 1, "only the chosen clip teaches at full weight")
        XCTAssertNil(try f.speaker(ca, containing: a[1]).personID, "other voices are untouched")
        XCTAssertEqual(change.turnIDs, [c[0]])

        try f.store.undo(change)
        for (conversation, turn) in [(ca, a[0]), (cb, b[0]), (cc, c[0])] {
            XCTAssertNil(try f.speaker(conversation, containing: turn).personID)
            XCTAssertEqual(try f.speaker(conversation, containing: turn).displayLabel, "Voice 1", "back to the same number")
        }
        XCTAssertEqual(try f.count("SELECT count(*) FROM person WHERE name='Sarah'"), 0)
        XCTAssertEqual(try f.count("SELECT count(*) FROM voice_sample"), 0)
    }

    func testClusterTagToAKnownPersonLeavesTheOwnersOtherTagsAndUndoRemovesItsSamples() throws {
        let f = try makeFixture()
        let dan = try f.person("Dan"), ray = try f.person("Ray")
        let a = try f.batch(at: 0, [vector(0)])
        let b = try f.batch(at: 5 * hour, [vector(0, toward: 1, cosine: 0.9)])
        let c = try f.batch(at: 10 * hour, [vector(0, toward: 2, cosine: 0.9)])
        let ca = try f.conversation(start: 0, end: 12_000), cb = try f.conversation(start: 5 * hour, end: 5 * hour + 12_000)
        let cc = try f.conversation(start: 10 * hour, end: 10 * hour + 12_000)
        // The owner already said b is Ray (DZ1's tag, this conversation only), then forgot Ray's voice: the label stays,
        // nothing auto-matches Ray. A cluster tag must not overrule the owner's own label.
        try f.store.tag(try f.speaker(cb, containing: b[0]), as: ray)
        try f.store.forgetVoice(personID: ray)
        XCTAssertNil(try f.speaker(ca, containing: a[0]).personID)
        let change = try f.store.assign(try f.speaker(cc, containing: c[0]), to: dan)
        XCTAssertEqual(try f.speaker(ca, containing: a[0]).personID, dan)
        XCTAssertEqual(try f.speaker(ca, containing: a[0]).assignment, .auto)
        XCTAssertEqual(try f.speaker(cb, containing: b[0]).personID, ray, "the owner's own tag stays")
        XCTAssertEqual(try f.samples(dan), 1)
        try f.store.undo(change)
        XCTAssertEqual(try f.samples(dan), 0)
        XCTAssertEqual(try f.count("SELECT count(*) FROM voice_profile WHERE person_id=?", [dan]), 0, "an emptied profile goes")
        XCTAssertEqual(try f.speaker(cb, containing: b[0]).personID, ray)
    }

    @MainActor
    func testTheModelsTagPathReachesTheClusterAndItsToastUndoes() async throws {
        let f = try makeFixture()
        let a = try f.batch(at: 0, [vector(0), vector(5)])
        let b = try f.batch(at: 5 * hour, [vector(0, toward: 1, cosine: 0.9), vector(9)])
        let cb = try f.conversation(start: 5 * hour, end: 5 * hour + 24_000), ca = try f.conversation(start: 0, end: 24_000)
        let segment = Int64(try f.count("SELECT segment_id FROM speaker_turn WHERE id=?", [b[0]]))
        let lines = [TranscriptChunk(id: 1, segmentID: segment, start: Double(5 * hour) / 1000 + 1, end: Double(5 * hour) / 1000 + 10,
                                     text: "I can bring the mixer", audioPath: "")]
        let toasts = FixToasts()
        let model = RecapSpeakers(toasts: toasts)
        model.configure(store: f.store, conversation: RecapConversation(id: "c", startMilliseconds: 5 * hour, endMilliseconds: 5 * hour + 24_000,
                                                                        lines: lines, conversationID: cb))
        await model.reload()
        XCTAssertTrue(model.chips.isEmpty, "PPL1 collapses unnamed header chips into review")
        XCTAssertEqual(model.peopleSummary.unknownVoices.map(\.displayLabel), ["Voice 1", "Voice 3"])
        let voice = try XCTUnwrap(model.speakers.first { $0.displayLabel == "Voice 1" })
        await model.assign(voice, toNewPersonNamed: "Sarah")
        XCTAssertEqual(try f.speaker(ca, containing: a[0]).displayLabel, "Sarah", "an earlier conversation's Voice 1 is Sarah too")
        XCTAssertEqual(toasts.current?.title, "Now recognizing Sarah")
        let undo = try XCTUnwrap(toasts.current?.undo)
        await undo()
        XCTAssertEqual(try f.speaker(ca, containing: a[0]).displayLabel, "Voice 1")
    }

    // MARK: Check these

    func testCheckTheseSelection() {
        let none = VoiceChecks.select([(key: 1, confidence: 0.9, at: 1), (key: 2, confidence: 0.8, at: 2)], limit: 5)
        XCTAssertEqual(none, [2, 1], "no unsure matches: the least sure first")
        let some = VoiceChecks.select([(key: 1, confidence: 0.9, at: 1), (key: 2, confidence: 0.7, at: 2), (key: 3, confidence: 0.62, at: 3),
                                       (key: 4, confidence: 0.75, at: 4), (key: 5, confidence: 0.95, at: 5)], limit: 5)
        XCTAssertEqual(some, [3, 2], "only 0.60 ..< 0.75, least sure first; 0.75 counts as sure")
        let many = (1...9).map { (key: $0, confidence: 0.9 + Double($0) / 100, at: Int64($0)) }
        XCTAssertEqual(VoiceChecks.select(many, limit: 5), [1, 2, 3, 4, 5], "the lowest 5 when none are unsure")
        let ties = VoiceChecks.select([(key: 1, confidence: 0.7, at: 1), (key: 2, confidence: 0.7, at: 9)], limit: 5)
        XCTAssertEqual(ties, [2, 1], "same confidence: newest first")
    }

    func testVoiceChecksConfirmAndNotThemWithUndo() throws {
        let f = try makeFixture()
        let dan = try f.person("Dan")
        let first = try f.batch(at: 0, [vector(0)])
        try f.store.tag(try f.speaker(try f.conversation(start: 0, end: 12_000), containing: first[0]), as: dan)
        let unsure = try f.batch(at: 2 * hour, [vector(0, toward: 1, cosine: 0.66)])
        let middling = try f.batch(at: 4 * hour, [vector(0, toward: 2, cosine: 0.72)])
        let sure = try f.batch(at: 6 * hour, [vector(0, toward: 3, cosine: 0.93)])
        for turn in [unsure[0], middling[0], sure[0]] {
            XCTAssertEqual(try f.count("SELECT count(*) FROM speaker_turn WHERE id=? AND person_id=? AND assignment='auto'", [turn, dan]), 1)
        }
        for start in [2 * hour, 4 * hour, 6 * hour] { _ = try f.conversation(start: start, end: start + 12_000) }
        XCTAssertEqual(try f.store.recognizedConversations(personID: dan), 4)
        var checks = try f.store.voiceChecks(personID: dan)
        XCTAssertEqual(checks.map { $0.speaker.turnIDs }, [[unsure[0]], [middling[0]]], "only the unsure ones, least sure first")
        XCTAssertEqual(checks[0].speaker.personName, "Dan"); XCTAssertEqual(checks[0].clip.end - checks[0].clip.start, 8_000)

        // "That's Dan": the match becomes the owner's tag and teaches the profile.
        let confirm = try f.store.assign(checks[0].speaker, to: dan)
        checks = try f.store.voiceChecks(personID: dan)
        XCTAssertEqual(checks.map { $0.speaker.turnIDs }, [[middling[0]]])
        XCTAssertEqual(try f.samples(dan), 2)
        // "Not Dan" → Someone else: rejected, so it leaves Dan and the list; Undo brings the match back.
        let rejected = try f.store.notThem(checks[0].speaker)
        XCTAssertEqual(try f.count("SELECT count(*) FROM voice_rejection WHERE person_id=? AND turn_id=?", [dan, middling[0]]), 1)
        XCTAssertEqual(try f.count("SELECT count(*) FROM speaker_turn WHERE id=? AND person_id IS NULL", [middling[0]]), 1)
        XCTAssertTrue(try f.store.voiceChecks(personID: dan).allSatisfy { $0.confidence >= VoiceLabels.sureAt },
                      "nothing unsure is left, so the least sure confident match shows instead")
        try f.store.undo(rejected)
        XCTAssertEqual(try f.count("SELECT count(*) FROM voice_rejection WHERE person_id=?", [dan]), 0)
        XCTAssertEqual(try f.count("SELECT count(*) FROM speaker_turn WHERE id=? AND person_id=? AND assignment='auto'", [middling[0], dan]), 1)
        try f.store.undo(confirm)
        XCTAssertEqual(try f.samples(dan), 1)
        XCTAssertEqual(try f.store.voiceChecks(personID: dan).count, 2)
    }

    func testClipsGroupByDayLongestFirst() {
        let calendar = Calendar(identifier: .gregorian)
        let noon = calendar.date(bySettingHour: 12, minute: 0, second: 0, of: Date(timeIntervalSince1970: 1_800_000_000))!
        func clip(_ id: Int64, dayOffset: Int, minutes: Int, seconds: Double) -> VoiceClip {
            let at = Int64(noon.addingTimeInterval(Double(dayOffset * 86_400 + minutes * 60)).timeIntervalSince1970 * 1000)
            return VoiceClip(turnID: id, clip: SpeakerClip(segmentID: 1, audioPath: "", start: at, end: at + 6_000), text: "", seconds: seconds)
        }
        let days = VoiceDay.group([clip(1, dayOffset: 0, minutes: 0, seconds: 3), clip(2, dayOffset: 0, minutes: 5, seconds: 9),
                                   clip(3, dayOffset: -1, minutes: 0, seconds: 4), clip(4, dayOffset: 0, minutes: 9, seconds: 9)], calendar: calendar)
        XCTAssertEqual(days.map { $0.clips.map(\.turnID) }, [[4, 2, 1], [3]], "newest day first; longest first, then newest")
    }
}
