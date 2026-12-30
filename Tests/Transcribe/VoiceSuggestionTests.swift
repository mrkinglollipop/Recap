import XCTest
import GRDB
@testable import Recap

final class VoiceSuggestionTests: XCTestCase {
    private func fixture() throws -> VoiceClusterTests.Fixture {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("build/vra-temp/\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let repository = try TranscriptRepository(database: RecapDatabase(path: root.appendingPathComponent("db.sqlite").path), root: root)
        let store = SpeakerStore(database: repository.database, now: { 1_800_000_000_000 })
        store.processingEnabled = { true }
        return VoiceClusterTests.Fixture(repository: repository, store: store)
    }
    private func vector(_ cosine: Float, axis: Int = 1) -> [Float] {
        var result = [Float](repeating: 0, count: 256)
        result[0] = cosine; result[axis] = sqrt(1 - cosine * cosine)
        if cosine == 0.5 { result[0] = 0.5; result[1] = 0.5; result[2] = 0.5; result[3] = 0.5 }
        return result
    }
    private func seeded(_ f: VoiceClusterTests.Fixture) throws -> Int64 {
        let person = try f.person("Nora")
        let turn = try f.batch(at: 0, [vector(1)])
        let conversation = try f.conversation(start: 0, end: 12_000)
        try f.store.tag(f.speaker(conversation, containing: turn[0]), as: person)
        return person
    }
    /// Direct persisted fixtures isolate selection from the clusterer's separately tested decisions.
    @discardableResult private func voice(_ f: VoiceClusterTests.Fixture, at: Int64, cosine: Float, cluster: Int64,
                                          person: Int64? = nil, axis: Int = 1) throws -> Int64 {
        let segment = try f.segment()
        _ = try f.conversation(start: at, end: at + 12_000)
        return try f.database.queue.write { db in
            try db.execute(sql: "INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,embedding,voice_cluster,person_id,assignment,confidence) VALUES(?,?,?,?,?,?,?,?,?,?)",
                           arguments: [segment, at, at + 12_000, at, "S1", VoiceMath.encode(vector(cosine, axis: axis)), cluster, person, person == nil ? "none" : "auto", person == nil ? nil : Double(cosine)])
            let id = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(?,?,?,?,'fixture')", arguments: [segment, Double(at) / 1000, Double(at + 12_000) / 1000, "Words from voice \(id)"])
            return id
        }
    }
    func testBothSourcesFloorAutoMatchExclusionOrderAndCap() throws {
        let f = try fixture(), person = try seeded(f)
        let auto = try voice(f, at: 100_000, cosine: 0.68, cluster: 10, person: person)
        let low = try voice(f, at: 200_000, cosine: 0.49, cluster: 11)
        let floor = try voice(f, at: 300_000, cosine: 0.5, cluster: 12)
        let match = try voice(f, at: 400_000, cosine: 0.65, cluster: 13)
        let sure = try voice(f, at: 500_000, cosine: 0.75, cluster: 14, person: person)
        let choices = try f.store.suggestions(personID: person)
        XCTAssertEqual(choices.map(\.id), [auto, floor])
        XCTAssertFalse(choices.map(\.id).contains(low)); XCTAssertFalse(choices.map(\.id).contains(match)); XCTAssertFalse(choices.map(\.id).contains(sure))
        for index in 0..<15 { try voice(f, at: 600_000 + Int64(index) * 20_000, cosine: 0.58, cluster: Int64(100 + index), axis: index + 2) }
        let capped = try f.store.suggestions(personID: person)
        XCTAssertEqual(capped.count, 12); XCTAssertEqual(capped[0].id, auto)
        XCTAssertEqual(capped.dropFirst().map(\.at), capped.dropFirst().map(\.at).sorted(by: >))
        XCTAssertEqual(try f.store.suggestions(personID: person, limit: 100).count, 17)
    }
    /// VT1: Confirm All also settles any questions the rematch raises about old audio. The recap shows a sure name,
    /// new recordings can still prompt questions, and Undo restores the settled list.
    func testAConfirmationSettlesTheQuestionsItRaisesItself() throws {
        let f = try fixture(), person = try seeded(f)
        let asked = try voice(f, at: 100_000, cosine: 0.68, cluster: 10, person: person)
        // A clear match of the only profile, not yet named: not a question until a rematch names it at 0.66.
        let raised = try voice(f, at: 200_000, cosine: 0.66, cluster: 11, axis: 2)
        XCTAssertEqual(try f.store.suggestions(personID: person, limit: 100).map(\.id), [asked])
        let undo = try f.store.editingVoice { db -> VoiceReviewUndo in
            let before = try VoiceReviewUndo.capture(db)
            try f.store.settlingNewQuestions(db, personID: person) {
                try db.execute(sql: "UPDATE speaker_turn SET person_id=?,assignment='auto',confidence=0.66 WHERE id=?", arguments: [person, raised])
            }
            return .difference(before, try VoiceReviewUndo.capture(db))
        }
        XCTAssertEqual(try f.store.suggestions(personID: person, limit: 100).map(\.id), [asked], "the confirmation's own new question is settled")
        let conversation = try XCTUnwrap(f.database.queue.read { try Int64.fetchOne($0, sql: "SELECT id FROM conversation WHERE start_time=200000") })
        let named = try XCTUnwrap(f.store.speakers(conversationID: conversation).first { $0.turnIDs.contains(raised) })
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(named.confidence), VoiceLabels.sureAt, "the recap shows the settled name as sure")
        let recorded = try voice(f, at: 300_000, cosine: 0.67, cluster: 12, person: person)
        XCTAssertEqual(Set(try f.store.suggestions(personID: person, limit: 100).map(\.id)), [asked, recorded], "new recordings are still asked")
        try f.store.editingVoice { db in try undo.restore(db) }
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM setting WHERE key=?", [SpeakerStore.settledKey(person)]), 0)
        // Bugbot: Forget resets what a confirmation settled.
        try f.store.editingVoice { db in
            try f.store.settlingNewQuestions(db, personID: person) {
                try db.execute(sql: "UPDATE speaker_turn SET person_id=?,assignment='auto',confidence=0.66 WHERE id=?", arguments: [person, raised])
            }
        }
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM setting WHERE key=?", [SpeakerStore.settledKey(person)]), 1)
        try f.store.forgetVoice(personID: person)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM setting WHERE key=?", [SpeakerStore.settledKey(person)]), 0)
    }
    func testMarginFailureIsSuggestedAndNP1RejectedMixedNamedClustersAreExcluded() throws {
        let f = try fixture(), person = try seeded(f), other = try f.person("Dan")
        // Same profile: every 0.6+ voice fails the required 0.05 lead.
        try f.database.queue.write { db in
            try db.execute(sql: "INSERT INTO voice_profile(person_id,created_at,updated_at) VALUES(?,1,1)", arguments: [other])
            try db.execute(sql: "INSERT INTO voice_sample(profile_id,kind,embedding,weight,created_at) VALUES(?,'tagged',?,1,1)", arguments: [db.lastInsertedRowID, VoiceMath.encode(vector(1))])
        }
        let margin = try voice(f, at: 100_000, cosine: 0.67, cluster: 20)
        let rejected = try voice(f, at: 200_000, cosine: 0.55, cluster: 21)
        let media = try voice(f, at: 300_000, cosine: 0.56, cluster: 22)
        let dismissed = try voice(f, at: 400_000, cosine: 0.57, cluster: 23)
        let mixed = try voice(f, at: 500_000, cosine: 0.58, cluster: 24)
        try voice(f, at: 600_000, cosine: 0.54, cluster: 25)
        let named = try voice(f, at: 700_000, cosine: 0.54, cluster: 25, person: other)
        try f.database.queue.write { db in try db.execute(sql: "UPDATE speaker_turn SET assignment='owner' WHERE id=?", arguments: [named]) }
        try f.database.queue.write { db in
            try db.execute(sql: "INSERT INTO voice_rejection(turn_id,person_id) VALUES(?,?)", arguments: [rejected, person])
        }
        func speaker(_ turn: Int64) throws -> ConversationSpeaker { try XCTUnwrap(f.store.suggestions(personID: person, limit: 100).first { $0.id == turn }?.speaker) }
        let mediaSpeaker = try speaker(media), dismissedSpeaker = try speaker(dismissed)
        try f.store.suppress(mediaSpeaker, reason: .media)
        try f.database.queue.write { db in
            try db.execute(sql: "UPDATE speaker_turn SET suppressed_profile_id=NULL,suppression_owned=0 WHERE id=?", arguments: [dismissed])
        }
        try f.store.suppress(dismissedSpeaker, reason: nil)
        // NP1 may recognize other fixtures during rematch; only the margin fixture is reset here.
        try f.database.queue.write { db in
            try db.execute(sql: "UPDATE speaker_turn SET person_id=NULL,assignment='none',confidence=NULL,suppressed_profile_id=NULL WHERE id=?", arguments: [margin])
        }
        try f.database.queue.write { db in try db.execute(sql: "UPDATE speaker_turn SET mixed_clip=1 WHERE id=?", arguments: [mixed]) }
        XCTAssertEqual(try f.store.suggestions(personID: person).map(\.id), [margin])
    }
    func testLeftoversOfAVoiceTheOwnerNamedAreStillAskedOnThatPersonsPage() throws {
        let f = try fixture(), person = try seeded(f), other = try f.person("Dan"), kim = try f.person("Kim")
        // VOICE2: naming one batch of a voice used to hide its unclear leftovers for good.
        let named = try voice(f, at: 100_000, cosine: 0.9, cluster: 90, person: person)
        let leftover = try voice(f, at: 200_000, cosine: 0.55, cluster: 90)
        // Release review M1: a leftover the owner's answer clearly reached (it sounds like Nora and like no one
        // else) is answered with the voice, even though it is below the automatic bar: it is not asked again.
        let answered = try voice(f, at: 250_000, cosine: 0.55, cluster: 90, axis: 5)
        let danVoice = try voice(f, at: 300_000, cosine: 0.9, cluster: 91, person: other)
        let danLeftover = try voice(f, at: 400_000, cosine: 0.55, cluster: 91)
        try f.database.queue.write { db in try db.execute(sql: "UPDATE speaker_turn SET assignment='owner' WHERE id IN (?,?)", arguments: [named, danVoice]) }
        // Kim's voice sits right on `leftover`, so the answer for Nora did not clearly reach it: it is still asked.
        try f.database.queue.write { db in
            try db.execute(sql: "INSERT INTO voice_profile(person_id,created_at,updated_at) VALUES(?,1,1)", arguments: [kim])
            try db.execute(sql: "INSERT INTO voice_sample(profile_id,kind,embedding,weight,created_at) VALUES(?,'tagged',?,1,1)",
                           arguments: [db.lastInsertedRowID, VoiceMath.encode(vector(0.55))])
        }
        let checks = try f.store.suggestions(personID: person)
        let ids = checks.flatMap(\.speaker.turnIDs)
        XCTAssertTrue(ids.contains(leftover))
        XCTAssertFalse(ids.contains(answered), "M1: a clear leftover of an answered voice is not asked again")
        XCTAssertFalse(ids.contains(danLeftover), "a voice the owner named as someone else is not asked here")
    }
    func testAutoMatchExclusionHonorsRejectionsOfACompetingPerson() throws {
        let f = try fixture(), person = try seeded(f), other = try f.person("Dan")
        try f.database.queue.write { db in
            try db.execute(sql: "INSERT INTO voice_profile(person_id,created_at,updated_at) VALUES(?,1,1)", arguments: [other])
            try db.execute(sql: "INSERT INTO voice_sample(profile_id,kind,embedding,weight,created_at) VALUES(?,'tagged',?,1,1)", arguments: [db.lastInsertedRowID, VoiceMath.encode(vector(1))])
        }
        let turn = try voice(f, at: 100_000, cosine: 0.68, cluster: 28)
        XCTAssertEqual(try f.store.suggestions(personID: person).count, 1, "tied profiles fail the existing margin")
        try f.database.queue.write { db in
            try db.execute(sql: "INSERT INTO voice_rejection(turn_id,person_id) VALUES(?,?)", arguments: [turn, other])
        }
        XCTAssertTrue(try f.store.suggestions(personID: person).isEmpty, "the rejected competitor cannot defeat an automatic match")
    }
    func testNewestConversationLongestClipAndOneRowPerCluster() throws {
        let f = try fixture(), person = try seeded(f)
        let first = try voice(f, at: 100_000, cosine: 0.55, cluster: 30)
        let newest = try voice(f, at: 200_000, cosine: 0.55, cluster: 30)
        let suggestion = try XCTUnwrap(f.store.suggestions(personID: person).first)
        XCTAssertEqual(suggestion.speaker.turnIDs, [newest], "assign expands the sampled batch through clusterTag")
        XCTAssertEqual(suggestion.speaker.clusters, [30])
        XCTAssertNotEqual(first, newest)
        XCTAssertEqual(suggestion.clip.start, 200_000); XCTAssertEqual(suggestion.clip.end - suggestion.clip.start, 8_000)
        XCTAssertTrue(suggestion.text.contains("Words from voice")); XCTAssertNotNil(suggestion.conversationID)
        XCTAssertEqual(try f.store.suggestions(personID: person).count, 1)
    }
    func testAutoClusterClipAndConversationComeFromTheSameNewestConversation() throws {
        let f = try fixture(), person = try seeded(f)
        try voice(f, at: 100_000, cosine: 0.68, cluster: 33, person: person)
        let newest = try voice(f, at: 200_000, cosine: 0.68, cluster: 33, person: person)
        let check = try XCTUnwrap(f.store.suggestions(personID: person).first)
        XCTAssertEqual(check.speaker.turnIDs, [newest]); XCTAssertEqual(check.clip.start, 200_000)
        let start = try f.database.queue.read { try Int64.fetchOne($0, sql: "SELECT start_time FROM conversation WHERE id=?", arguments: [check.conversationID]) }
        XCTAssertEqual(start, 200_000)
    }
    func testMixedClipLeavesAnotherUsableSampleOfTheClusterToReview() throws {
        let f = try fixture(), person = try seeded(f)
        let a = try voice(f, at: 100_000, cosine: 0.55, cluster: 34)
        let b = try voice(f, at: 200_000, cosine: 0.55, cluster: 34)
        let check = try XCTUnwrap(f.store.suggestions(personID: person).first)
        try f.store.mixedVoices(check.clip, speaker: check.speaker)
        let remaining = try XCTUnwrap(f.store.suggestions(personID: person).first)
        XCTAssertEqual(remaining.speaker.turnIDs, [a]); XCTAssertFalse(remaining.speaker.turnIDs.contains(b))
        XCTAssertEqual(remaining.clip.start, 100_000)
    }
    func testHiddenAndMergedConversationsCannotSupplyTheReviewClip() throws {
        let f = try fixture(), person = try seeded(f)
        try voice(f, at: 100_000, cosine: 0.55, cluster: 35)
        try voice(f, at: 200_000, cosine: 0.55, cluster: 35)
        try f.database.queue.write { db in try db.execute(sql: "UPDATE conversation SET ambient=1 WHERE start_time=200000") }
        XCTAssertEqual(try f.store.suggestions(personID: person).first?.clip.start, 100_000)
        try f.database.queue.write { db in try db.execute(sql: "UPDATE conversation SET state='merged' WHERE start_time=100000") }
        XCTAssertTrue(try f.store.suggestions(personID: person).isEmpty)
    }
    func testConfirmTrainsAcrossClusterAndRejectSurvivesRematchAndUndo() throws {
        let f = try fixture(), person = try seeded(f)
        let a = try voice(f, at: 100_000, cosine: 0.55, cluster: 40)
        let b = try voice(f, at: 200_000, cosine: 0.55, cluster: 40)
        let suggestion = try XCTUnwrap(f.store.suggestions(personID: person).first)
        XCTAssertEqual(suggestion.speaker.turnIDs, [b], "the newest conversation's clip is the one heard")
        let change = try f.store.assign(suggestion.speaker, to: person)
        XCTAssertEqual(try f.samples(person), 2)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM speaker_turn WHERE id=? AND assignment='owner' AND owner_confirmed=1 AND person_id=?", [b, person]), 1,
                       "M1: the heard clip is the owner's answer")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM speaker_turn WHERE id=? AND assignment='auto' AND owner_confirmed=0 AND person_id=?", [a, person]), 1,
                       "M1: the voice's other clear batch is an automatic match, not an owner confirmation")
        try f.store.undo(change)
        let no = try f.store.notThem(suggestion.speaker, personID: person)
        try f.database.queue.write { try f.store.rematch($0) }
        XCTAssertTrue(try f.store.suggestions(personID: person).isEmpty)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM voice_rejection WHERE person_id=?", [person]), 1)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM speaker_turn WHERE id IN (?,?) AND person_id=?", [a, b, person]), 0)
        try f.store.undo(no)
        XCTAssertEqual(try f.store.suggestions(personID: person).count, 1)
    }
    func testConfirmAllAndUndoRestoreEveryVoiceTableIncludingPrunedSamplesAndOwnerSetting() throws {
        let f = try fixture(), person = try seeded(f)
        f.store.tuning.maxSamples = 2
        try f.database.queue.write { db in
            try db.execute(sql: "UPDATE person SET is_self=0 WHERE is_self=1")
            try db.execute(sql: "UPDATE person SET is_self=1 WHERE id=?", arguments: [person])
            try db.execute(sql: "INSERT INTO setting(key,value) VALUES(?,'off')", arguments: [SpeakerStore.ownerLearningKey])
        }
        try voice(f, at: 100_000, cosine: 0.55, cluster: 50)
        try voice(f, at: 200_000, cosine: 0.56, cluster: 51, axis: 2)
        try voice(f, at: 300_000, cosine: 0.68, cluster: 52, person: person)
        let tables = ["person", "speaker_turn", "voice_profile", "voice_sample", "voice_rejection", "setting"]
        func snapshot() throws -> [[Row]] {
            try f.database.queue.read { db in
                try tables.map { table in
                    // COST1 markers are job accounting, which Undo must retain for spend and
                    // throttling. Every voice row and every other setting remains exact.
                    try Row.fetchAll(db, sql: "SELECT * FROM \(table)" + (table == "setting" ? " WHERE key NOT LIKE 'cost1.voice_edit.%'" : "") + " ORDER BY rowid")
                }
            }
        }
        let before = try snapshot(), checks = try f.store.suggestions(personID: person)
        let changes = try f.store.assign(checks.map(\.speaker), to: person)
        XCTAssertEqual(changes.count, 3)
        XCTAssertTrue(try f.store.suggestions(personID: person).isEmpty)
        try f.store.undo(changes)
        XCTAssertEqual(try snapshot(), before)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM setting WHERE key LIKE 'cost1.voice_edit.%'"), 0, "v2 step 9: voice edits queue no paid refresh")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM setting s WHERE s.key LIKE 'cost1.voice_edit.%' AND NOT EXISTS(SELECT 1 FROM job j WHERE s.key='cost1.voice_edit.' || j.generation)"), 0, "Every retained accounting marker belongs to a real generation")
        let queued = try f.count("SELECT COUNT(*) FROM job WHERE kind='extract' AND desired=1")
        XCTAssertEqual(queued, 0, "v2 step 9: confirmation and Undo only update names and hints")
    }
    func testConfirmationUsesExistingBest24ClusterTrainingLimit() throws {
        let f = try fixture(), person = try seeded(f)
        for index in 0..<30 { try voice(f, at: 100_000 + Int64(index) * 20_000, cosine: 0.55, cluster: 65) }
        let check = try XCTUnwrap(f.store.suggestions(personID: person).first)
        let change = try f.store.assign(check.speaker, to: person)
        XCTAssertEqual(change.turnIDs.count, 30, "VM2: one answer names the whole voice")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM speaker_turn WHERE voice_cluster=65 AND assignment='owner'"), 1,
                       "M1: only the heard clip is owner-confirmed; the rest are automatic matches")
        XCTAssertEqual(try f.samples(person), 2, "only the seed and chosen clip teach at full weight")
        XCTAssertTrue(try f.store.suggestions(personID: person).isEmpty, "VM2: the answered voice is not asked again")
    }
    func testAutoRejectionReachesClusterNeverAutoMatchesAgainAndUndoRestoresIt() throws {
        let f = try fixture(), person = try seeded(f)
        let a = try voice(f, at: 100_000, cosine: 0.68, cluster: 70, person: person)
        let b = try voice(f, at: 200_000, cosine: 0.68, cluster: 70, person: person)
        let check = try XCTUnwrap(f.store.suggestions(personID: person).first)
        let rejection = try f.store.notThem(check.speaker)
        try f.database.queue.write { try f.store.rematch($0) }
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM speaker_turn WHERE id IN (?,?) AND person_id=?", [a, b, person]), 0)
        XCTAssertTrue(try f.store.suggestions(personID: person).isEmpty)
        try f.store.undo(rejection)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM speaker_turn WHERE id IN (?,?) AND person_id=? AND assignment='auto'", [a, b, person]), 2)
        XCTAssertEqual(try f.store.suggestions(personID: person).count, 1)
    }
    func testBatchFailureRollsBackItsEarlierConfirmation() throws {
        let f = try fixture(), person = try seeded(f)
        try voice(f, at: 100_000, cosine: 0.55, cluster: 80)
        let check = try XCTUnwrap(f.store.suggestions(personID: person).first)
        var missing = check.speaker
        missing = ConversationSpeaker(number: 0, turnIDs: [-100], personID: nil, personName: nil, isOwner: false,
                                      assignment: .none, confidence: nil, seconds: 0, firstStart: 0)
        let before = try f.database.queue.read { try VoiceReviewUndo.capture($0) }
        XCTAssertThrowsError(try f.store.assign([check.speaker, missing], to: person))
        XCTAssertEqual(try f.database.queue.read { try VoiceReviewUndo.capture($0) }, before)
    }
    @MainActor func testConfirmAllModelUsesOneToastAndUndoReloadsBothSources() async throws {
        let f = try fixture(), person = try seeded(f)
        try voice(f, at: 100_000, cosine: 0.55, cluster: 60)
        try voice(f, at: 200_000, cosine: 0.68, cluster: 61, person: person)
        let model = PersonVoiceModel(personID: person, store: f.store, name: "Nora")
        await model.reload(); XCTAssertEqual(model.checks.count, 2, "VOICE2: unsure matches and close unnamed voices are asked")
        await model.confirm(try f.store.suggestions(personID: person))
        XCTAssertTrue(model.checks.isEmpty)
        let undo = try XCTUnwrap(model.toasts.current?.undo)
        await undo(); XCTAssertEqual(try f.store.suggestions(personID: person).count, 2)
    }
    /// Audit: every tag snapshots whole tables for Undo. A library of months of pendant audio
    /// (about 120 turns per 10-minute batch) must still confirm a voice without a multi-second hang;
    /// the old row-by-row diff took about 13 s here, holding the database's write lock.
    func testConfirmAndUndoStayFastInALargeLibrary() throws {
        let f = try fixture(), person = try seeded(f)
        let segment = try f.segment()
        try f.database.queue.write { db in
            for index in 0..<8_000 {
                try db.execute(sql: "INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,voice_cluster,assignment) VALUES(?,?,?,?,?,?,'none')",
                               arguments: [segment, 1_000_000 + Int64(index) * 1_000, 1_000_000 + Int64(index) * 1_000 + 900,
                                           1_000_000 + Int64(index / 20) * 20_000, "S\(index % 20)", Int64(1_000 + index % 50)])
            }
        }
        let turn = try voice(f, at: 100_000, cosine: 0.55, cluster: 70)
        let check = try XCTUnwrap(f.store.suggestions(personID: person, limit: 100).first { $0.id == turn })
        let start = Date()
        let change = try f.store.assign(check.speaker, to: person)
        XCTAssertLessThan(Date().timeIntervalSince(start), 4, "one ✓ must not hang at library scale")
        XCTAssertEqual(try f.count("SELECT count(*) FROM speaker_turn WHERE id=? AND person_id=? AND assignment='owner'", [turn, person]), 1)
        try f.store.undo(change)
        XCTAssertEqual(try f.count("SELECT count(*) FROM speaker_turn WHERE id=? AND person_id IS NULL", [turn]), 1)
    }

    // MARK: VM2: matching the owner's voice does not reopen settled questions

    /// Several turns of one diarizer pass under one label: one batch voice. Seconds weigh the centroid.
    @discardableResult private func batch(_ f: VoiceClusterTests.Fixture, segment: Int64, at: Int64, label: String = "S1",
                                          turns: [(cosine: Float, seconds: Int64)], cluster: Int64, person: Int64? = nil, axis: Int = 1) throws -> [Int64] {
        _ = try f.conversation(start: at, end: at + turns.reduce(0) { $0 + $1.seconds * 1_000 })
        return try f.database.queue.write { db in
            var start = at, ids: [Int64] = []
            for turn in turns {
                let end = start + turn.seconds * 1_000
                try db.execute(sql: "INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,embedding,voice_cluster,person_id,assignment,confidence) VALUES(?,?,?,?,?,?,?,?,?,?)",
                               arguments: [segment, start, end, at, label, VoiceMath.encode(vector(turn.cosine, axis: axis)), cluster, person,
                                           person == nil ? "none" : "auto", person == nil ? nil : Double(turn.cosine)])
                ids.append(db.lastInsertedRowID)
                try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(?,?,?,?,'fixture')",
                               arguments: [segment, Double(start) / 1000, Double(end) / 1000, "Words \(db.lastInsertedRowID)"])
                start = end
            }
            return ids
        }
    }
    func testAutoMatchRefusesANewSecondNameInOnePass() throws {
        let f = try fixture(), person = try seeded(f), segment = try f.segment()
        let closer = try batch(f, segment: segment, at: 100_000, label: "S1", turns: [(0.95, 10)], cluster: 190)[0]
        let second = try batch(f, segment: segment, at: 100_000, label: "S2", turns: [(0.85, 10)], cluster: 191)[0]

        try f.database.queue.write { try f.store.rematch($0) }

        XCTAssertEqual(try f.count("SELECT count(*) FROM speaker_turn WHERE id=? AND person_id=?", [closer, person]), 1)
        XCTAssertEqual(try f.count("SELECT count(*) FROM speaker_turn WHERE id=? AND person_id IS NULL", [second]), 1,
                       "a new automatic guess cannot give the person a second label in the pass")
    }
    func testAutoMatchLeavesAnAlreadyStoredDuplicateNameUntouched() throws {
        let f = try fixture(), person = try seeded(f), segment = try f.segment()
        let closer = try batch(f, segment: segment, at: 100_000, label: "S1", turns: [(0.95, 10)], cluster: 192, person: person)[0]
        let existing = try batch(f, segment: segment, at: 100_000, label: "S2", turns: [(0.85, 10)], cluster: 193, person: person)[0]

        try f.database.queue.write { try f.store.rematch($0) }

        XCTAssertEqual(try f.count("SELECT count(*) FROM speaker_turn WHERE id IN (?,?) AND person_id=? AND assignment='auto'",
                                   [closer, existing, person]), 2,
                       "the rule refuses only new names and never clears an existing duplicate")
    }
    func testAutoMatchDoesNotLetACloserNewClaimDuplicateAnExistingName() throws {
        let f = try fixture(), person = try seeded(f), segment = try f.segment()
        let existing = try batch(f, segment: segment, at: 100_000, label: "S1", turns: [(0.85, 10)], cluster: 194, person: person)[0]
        let closer = try batch(f, segment: segment, at: 100_000, label: "S2", turns: [(0.95, 10)], cluster: 195)[0]

        try f.database.queue.write { try f.store.rematch($0) }

        XCTAssertEqual(try f.count("SELECT count(*) FROM speaker_turn WHERE id=? AND person_id=? AND assignment='auto'",
                                   [existing, person]), 1, "the existing automatic name reserves its label in the pass")
        XCTAssertEqual(try f.count("SELECT count(*) FROM speaker_turn WHERE id=? AND person_id IS NULL", [closer]), 1,
                       "a closer new match cannot introduce a duplicate of a preserved name")
    }
    func testAutoMatchReassignsANameReservedOnlyByAGroupBeingCleared() throws {
        let f = try fixture(), person = try seeded(f), segment = try f.segment()
        let stale = try batch(f, segment: segment, at: 100_000, label: "S1", turns: [(0.1, 10)], cluster: 196,
                              person: person, axis: 7)[0]
        let matching = try batch(f, segment: segment, at: 100_000, label: "S2", turns: [(0.95, 10)], cluster: 197)[0]

        try f.database.queue.write { try f.store.rematch($0) }

        XCTAssertEqual(try f.count("SELECT count(*) FROM speaker_turn WHERE id=? AND person_id IS NULL", [stale]), 1,
                       "an old automatic name with no current match is cleared")
        XCTAssertEqual(try f.count("SELECT count(*) FROM speaker_turn WHERE id=? AND person_id=? AND assignment='auto'",
                                   [matching, person]), 1,
                       "the cleared label does not reserve the person against another label in the same pass")
    }
    // MARK: Release review L2 (#443): a label this match moves to another person does not reserve its old name

    /// A second person whose voice lies on `axis` alone, so it scores 0 against Nora's.
    private func voiceOnAxis(_ f: VoiceClusterTests.Fixture, _ name: String, axis: Int) throws -> Int64 {
        let other = try f.person(name)
        try f.database.queue.write { db in
            try db.execute(sql: "INSERT INTO voice_profile(person_id,created_at,updated_at) VALUES(?,1,1)", arguments: [other])
            try db.execute(sql: "INSERT INTO voice_sample(profile_id,kind,embedding,weight,created_at) VALUES(?,'tagged',?,1,1)",
                           arguments: [db.lastInsertedRowID, VoiceMath.encode(vector(0, axis: axis))])
        }
        return other
    }
    func testAutoMatchLetsALabelTakeANameAnotherLabelOfThePassMovesAwayFrom() throws {
        let f = try fixture(), person = try seeded(f), segment = try f.segment()
        let dan = try voiceOnAxis(f, "Dan", axis: 20)
        // S1 was stored as Nora, but its voice is Dan's; S2 is Nora's voice and still unnamed.
        let moving = try batch(f, segment: segment, at: 100_000, label: "S1", turns: [(0, 10)], cluster: 230, person: person, axis: 20)[0]
        let matching = try batch(f, segment: segment, at: 100_000, label: "S2", turns: [(0.95, 10)], cluster: 231)[0]

        try f.database.queue.write { try f.store.rematch($0) }

        XCTAssertEqual(try f.count("SELECT count(*) FROM speaker_turn WHERE id=? AND person_id=? AND assignment='auto'", [moving, dan]), 1,
                       "the stale name moves to the voice it matches")
        XCTAssertEqual(try f.count("SELECT count(*) FROM speaker_turn WHERE id=? AND person_id=? AND assignment='auto'", [matching, person]), 1,
                       "the name it moves away from does not refuse the label that matches it in the same pass")
    }
    func testAutoMatchKeepsAStoredNameReservedWhenItsMoveIsRefused() throws {
        let f = try fixture(), person = try seeded(f), segment = try f.segment()
        let dan = try voiceOnAxis(f, "Dan", axis: 20)
        // The owner tagged Dan under S3 of this pass, so S1's move to Dan is refused and S1 keeps Nora.
        let tagged = try batch(f, segment: segment, at: 100_000, label: "S3", turns: [(0, 10)], cluster: 232, person: dan, axis: 21)[0]
        try f.database.queue.write { try $0.execute(sql: "UPDATE speaker_turn SET assignment='owner',owner_confirmed=1,confidence=1 WHERE id=?", arguments: [tagged]) }
        let stored = try batch(f, segment: segment, at: 100_000, label: "S1", turns: [(0, 10)], cluster: 233, person: person, axis: 20)[0]
        let closer = try batch(f, segment: segment, at: 100_000, label: "S2", turns: [(0.95, 10)], cluster: 234)[0]

        try f.database.queue.write { try f.store.rematch($0) }

        XCTAssertEqual(try f.count("SELECT count(*) FROM speaker_turn WHERE id=? AND person_id=? AND assignment='auto'", [stored, person]), 1,
                       "a refused move never clears the name already stored")
        XCTAssertEqual(try f.count("SELECT count(*) FROM speaker_turn WHERE id=? AND person_id IS NULL", [closer]), 1,
                       "so that name still reserves its label: no second Nora in the pass")
        XCTAssertEqual(try f.count("SELECT count(*) FROM speaker_turn WHERE id=? AND person_id=? AND assignment='owner'", [tagged, dan]), 1)
    }
    func testABatchWhoseVoiceClearlyMatchesIsNotAskedForOneWeakShortTurn() throws {
        let f = try fixture(), person = try seeded(f)
        // Two long clear turns and a short "yeah": the matcher named the batch on its whole voice.
        try batch(f, segment: try f.segment(), at: 100_000, turns: [(0.95, 10), (0.95, 10), (0.62, 1)], cluster: 200, person: person)
        XCTAssertTrue(try f.store.suggestions(personID: person).isEmpty, "a clear voice is a clear match, not a question")
        // A batch voice that is unsure as a whole is still asked.
        let unsure = try batch(f, segment: try f.segment(), at: 200_000, turns: [(0.66, 10), (0.66, 10)], cluster: 201, person: person)
        XCTAssertEqual(try f.store.suggestions(personID: person).map(\.id), [unsure[0]])
    }
    func testOneConfirmAnswersTheVoiceItsOtherAutomaticBatchesAreNotAskedAgain() throws {
        let f = try fixture(), person = try seeded(f)
        let batches = try (0..<4).map { index in
            try voice(f, at: 100_000 + Int64(index) * 20_000, cosine: 0.68, cluster: 210, person: person)
        }
        let checks = try f.store.suggestions(personID: person)
        XCTAssertEqual(checks.count, 1, "one question per voice")
        let change = try f.store.assign(checks[0].speaker, to: person)
        XCTAssertTrue(try f.store.suggestions(personID: person).isEmpty, "the answered voice never comes back with its next batch")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM speaker_turn WHERE id IN (\(batches.map { _ in "?" }.joined(separator: ","))) AND person_id=?",
                                   StatementArguments(batches) + [person]), 4, "its other batches keep the name")
        try f.store.undo(change)
        XCTAssertEqual(try f.store.suggestions(personID: person).count, 1, "Undo asks again")
    }
    func testConfirmNamesTheVoicesClearLeftoversTrainsOnlyTheHeardClipAndSkipsUnclearOnes() throws {
        let f = try fixture(), person = try seeded(f)
        let a = try voice(f, at: 100_000, cosine: 0.55, cluster: 220)
        let b = try voice(f, at: 200_000, cosine: 0.56, cluster: 220)
        let c = try voice(f, at: 300_000, cosine: 0.57, cluster: 220)
        // Older audio, so the heard clip is `c`, the newest.
        let weak = try voice(f, at: 30_000, cosine: 0.1, cluster: 220, axis: 7)
        // A pass that already holds Nora under another label holds someone else under this one.
        let segment = try f.segment()
        try batch(f, segment: segment, at: 50_000, label: "S2", turns: [(0.95, 12)], cluster: 221, person: person)
        let sharedPass = try batch(f, segment: segment, at: 50_000, label: "S1", turns: [(0.58, 12)], cluster: 220)[0]
        let check = try XCTUnwrap(f.store.suggestions(personID: person).first { $0.speaker.clusters == [220] })
        XCTAssertEqual(check.speaker.turnIDs, [c])
        XCTAssertEqual(check.speaker.alsoNames, [a, b])
        let change = try f.store.assign(check.speaker, to: person)
        let named = try f.count("SELECT COUNT(*) FROM speaker_turn WHERE id IN (?,?,?) AND person_id=?", [a, b, c, person])
        XCTAssertEqual(named, 3, "one answer names the voice's clear batches")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM speaker_turn WHERE id=? AND assignment='owner'", [c]), 1)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM speaker_turn WHERE id IN (?,?) AND assignment='auto' AND owner_confirmed=0", [a, b]), 2,
                       "M1: the leftovers are automatic matches")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM speaker_turn WHERE id=? AND person_id IS NULL", [weak]), 1, "an unclear batch is never named")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM speaker_turn WHERE id=? AND person_id IS NULL", [sharedPass]), 1, "the diarizer said that is someone else")
        XCTAssertEqual(try f.samples(person), 2, "only the seed and the heard clip teach")
        try f.store.undo(change)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM speaker_turn WHERE id IN (?,?,?) AND person_id IS NULL", [a, b, c]), 3)
    }
    // MARK: Release review M1: one "Yes" confirms only the clip the owner heard

    func testAYesConfirmsOnlyTheHeardClipAndCarriesOverOnlyWhereTheOwnerListened() throws {
        let f = try fixture(), person = try seeded(f)
        let a = try voice(f, at: 100_000, cosine: 0.55, cluster: 300)
        let b = try voice(f, at: 150_000, cosine: 0.55, cluster: 300)
        let c = try voice(f, at: 200_000, cosine: 0.57, cluster: 300)
        // Another, unnamed voice in a's recap, which the owner never opened. It sits between the in-conversation bar (0.5)
        // and the automatic bar (0.6) for the trained profile, so only Issue 150's carry-over could name it.
        let bystander = try voice(f, at: 100_000, cosine: 0.62, cluster: 301, axis: 3)
        let check = try XCTUnwrap(f.store.suggestions(personID: person).first { $0.speaker.clusters == [300] })
        XCTAssertEqual(check.speaker.turnIDs, [c])
        XCTAssertEqual(check.speaker.alsoNames, [a, b])
        try f.store.assign(check.speaker, to: person)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM speaker_turn WHERE id=? AND person_id=? AND assignment='owner' AND owner_confirmed=1", [c, person]), 1)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM speaker_turn WHERE id IN (?,?) AND person_id=? AND assignment='owner'", [a, b, person]), 0,
                       "a clip the owner never heard is never an owner confirmation")
        XCTAssertEqual(try f.count("""
            SELECT COUNT(*) FROM speaker_turn WHERE id IN (?,?) AND person_id=? AND assignment='auto' AND owner_confirmed=0
            AND confidence>=0.6 AND confidence<1
            """, [a, b, person]), 2, "the voice's other batches are automatic matches with their own score")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM speaker_turn WHERE id=? AND person_id IS NULL", [bystander]), 1,
                       "no carry-over runs in a recap the owner did not review")
        XCTAssertEqual(try f.samples(person), 2, "only the seed and the heard clip teach as the owner's evidence")
        XCTAssertFalse(try f.store.suggestions(personID: person, limit: 100).contains { $0.speaker.clusters.contains(300) },
                       "the answered voice is not asked again")
    }
    func testAnswerNamesOtherBatchesOnlyAtTheAutomaticBarAndDoesNotAskThemAgain() throws {
        let f = try fixture(), person = try seeded(f)
        let a = try voice(f, at: 100_000, cosine: 0.55, cluster: 310)
        let c = try voice(f, at: 200_000, cosine: 0.57, cluster: 310)
        let check = try XCTUnwrap(f.store.suggestions(personID: person).first { $0.speaker.clusters == [310] })
        XCTAssertEqual(check.speaker.turnIDs, [c])
        XCTAssertEqual(check.speaker.alsoNames, [a])
        // An automatic bar above `a`'s score against the trained profile (about 0.87): the answer can't name it.
        f.store.tuning.matchThreshold = 0.95
        let change = try f.store.assign(check.speaker, to: person)
        XCTAssertFalse(change.turnIDs.contains(a))
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM speaker_turn WHERE id=? AND person_id IS NULL", [a]), 1,
                       "the in-conversation bar no longer names another recap's voice")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM speaker_turn WHERE id=? AND person_id=? AND assignment='owner'", [c, person]), 1)
        XCTAssertFalse(try f.store.suggestions(personID: person, limit: 100).contains { $0.speaker.clusters.contains(310) },
                       "VM2 kept: the answered voice's clear leftover is not asked again and again")
        try f.store.undo(change)
        XCTAssertEqual(try f.store.suggestions(personID: person, limit: 100).filter { $0.speaker.clusters.contains(310) }.count, 1, "Undo asks again")
    }
    func testNotThisPersonAnswersOnlyTheHeardClip() throws {
        let f = try fixture(), person = try seeded(f)
        let a = try voice(f, at: 100_000, cosine: 0.55, cluster: 230)
        let b = try voice(f, at: 200_000, cosine: 0.55, cluster: 230)
        let check = try XCTUnwrap(f.store.suggestions(personID: person).first)
        XCTAssertEqual(check.speaker.alsoNames, [a])
        try f.store.notThem(check.speaker, personID: person)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM voice_rejection WHERE person_id=? AND turn_id IN (?,?)", [person, a, b]), 1)
        XCTAssertTrue(try f.store.suggestions(personID: person).isEmpty, "a rejection closes the voice's question")
    }
    func testRecapLabelsAskWithTheSameRuleAsTheVoicePage() throws {
        let f = try fixture(), person = try seeded(f)
        func style(_ turn: Int64) throws -> SpeakerLabelStyle {
            let conversation = try XCTUnwrap(f.database.queue.read { db in
                try Int64.fetchOne(db, sql: "SELECT c.id FROM conversation c JOIN speaker_turn t ON t.id=? WHERE c.start_time<=t.start_time AND c.end_time>=t.end_time ORDER BY c.id DESC", arguments: [turn])
            })
            return VoiceLabels.style(try XCTUnwrap(f.store.speakers(conversationID: conversation).first { $0.turnIDs.contains(turn) }))
        }
        let clear = try batch(f, segment: try f.segment(), at: 100_000, turns: [(0.95, 10), (0.95, 10), (0.62, 1)], cluster: 240, person: person)
        XCTAssertEqual(try style(clear[0]), .named, "one short weak turn no longer makes a clear voice \"Nora?\"")
        let unsure = try batch(f, segment: try f.segment(), at: 200_000, turns: [(0.66, 10)], cluster: 241, person: person)
        XCTAssertEqual(try style(unsure[0]), .unsure)
        try voice(f, at: 300_000, cosine: 0.9, cluster: 241, person: person)
        try f.database.queue.write { db in try db.execute(sql: "UPDATE speaker_turn SET assignment='owner' WHERE start_time=300000") }
        XCTAssertEqual(try style(unsure[0]), .named, "a voice the owner confirmed is not asked again in a recap")
        // Codex review: a confirmed voice never vouches for another voice's unsure batch in the same conversation.
        let segment = try f.segment()
        let mixed = try batch(f, segment: segment, at: 400_000, label: "S1", turns: [(0.66, 10)], cluster: 241, person: person)
        let other = try batch(f, segment: segment, at: 400_000, label: "S2", turns: [(0.66, 10)], cluster: 242, person: person, axis: 3)
        XCTAssertEqual(try style(mixed[0]), .unsure, "an even split is not mostly sure")
        // Per stretch: only the unsure batch voice's own turns carry the "?".
        let conversation = try XCTUnwrap(f.database.queue.read { db in
            try Int64.fetchOne(db, sql: "SELECT id FROM conversation WHERE start_time<=400000 AND end_time>=410000 ORDER BY id DESC")
        })
        let speaker = try XCTUnwrap(f.store.speakers(conversationID: conversation).first { $0.turnIDs.contains(mixed[0]) })
        XCTAssertEqual(speaker.unsureTurnIDs, Set(other))
    }
    /// The conversation label is sure when most of the matched speech is sure. Only the unsure stretch's lines show
    /// "Name?".
    func testOneUnsureStretchDoesNotDoubtAMostlySureVoice() throws {
        let f = try fixture(), person = try seeded(f)
        try voice(f, at: 50_000, cosine: 0.9, cluster: 261, person: person)
        try f.database.queue.write { db in try db.execute(sql: "UPDATE speaker_turn SET assignment='owner' WHERE start_time=50000") }
        let segment = try f.segment(), other = try f.segment()
        let sure = try batch(f, segment: segment, at: 400_000, turns: [(0.66, 30)], cluster: 261, person: person)
        let doubtful = try batch(f, segment: other, at: 400_000, turns: [(0.66, 5)], cluster: 262, person: person, axis: 3)
        let conversation = try XCTUnwrap(f.database.queue.read { db in
            try Int64.fetchOne(db, sql: "SELECT id FROM conversation WHERE start_time<=400000 AND end_time>=430000 ORDER BY id DESC")
        })
        let speaker = try XCTUnwrap(f.store.speakers(conversationID: conversation).first { $0.turnIDs.contains(sure[0]) })
        XCTAssertEqual(VoiceLabels.style(speaker), .named, "30 s sure against 5 s unsure is mostly sure")
        XCTAssertEqual(speaker.unsureTurnIDs, Set(doubtful))
        let lines = [TranscriptChunk(id: 1, segmentID: segment, start: 410, end: 420, text: "sure", audioPath: ""),
                     TranscriptChunk(id: 2, segmentID: other, start: 401, end: 404, text: "unsure", audioPath: "")]
        let labeled = try f.store.lineSpeakers(conversationID: conversation, lines: lines)
        let named = try XCTUnwrap(labeled.speakers.first { $0.turnIDs.contains(sure[0]) })
        XCTAssertEqual(labeled.numbers[1], named.number); XCTAssertEqual(labeled.numbers[2], named.number)
        XCTAssertEqual(VoiceLabels.style(named, line: 1), .named)
        XCTAssertEqual(VoiceLabels.style(named, line: 2), .unsure, "only the unsure stretch shows \"Name?\"")
    }
    func testAnAutomaticQuestionNeverWidensIntoAVoiceNamedAsSomeoneElse() throws {
        let f = try fixture(), person = try seeded(f), other = try f.person("Dan")
        try voice(f, at: 100_000, cosine: 0.68, cluster: 250, person: person)
        let leftover = try voice(f, at: 200_000, cosine: 0.55, cluster: 250)
        let dan = try voice(f, at: 300_000, cosine: 0.2, cluster: 250, person: other, axis: 4)
        try f.database.queue.write { db in try db.execute(sql: "UPDATE speaker_turn SET assignment='owner' WHERE id=?", arguments: [dan]) }
        let check = try XCTUnwrap(f.store.suggestions(personID: person).first { $0.speaker.clusters.contains(250) })
        XCTAssertFalse(check.speaker.alsoNames.contains(leftover))
    }

    // MARK: VM3 (#306): confirming voices settles old questions; new recordings can still prompt questions

    func testAProfileKeepsEveryConfirmedVoiceNotOnlyTheLastFew() throws {
        let f = try fixture(), person = try seeded(f)
        // 30 confirmed batch voices of 8 turns each. At 64 samples the profile was only the last eight of them.
        for index in 0..<30 {
            let ids = try batch(f, segment: try f.segment(), at: 100_000 + Int64(index) * 100_000,
                                turns: (1...8).map { (cosine: Float(0.9), seconds: Int64($0)) }, cluster: Int64(700 + index), axis: 2 + index % 5)
            try f.database.queue.write { try f.store.tag($0, turnIDs: ids, as: person) }
        }
        XCTAssertEqual(try f.samples(person), 1 + 30 * 4, "the seed and the four longest turns of every confirmed voice")
        XCTAssertEqual(try f.count("""
            SELECT COUNT(*) FROM (SELECT DISTINCT t.segment_id,t.batch_start,t.batch_label FROM voice_sample v JOIN speaker_turn t ON t.id=v.turn_id
              JOIN voice_profile p ON p.id=v.profile_id WHERE p.person_id=? AND v.kind='tagged')
            """, [person]), 31, "every confirmed voice still shapes the profile")
        XCTAssertEqual(try f.count("""
            SELECT COUNT(*) FROM voice_sample v JOIN speaker_turn t ON t.id=v.turn_id JOIN voice_profile p ON p.id=v.profile_id
            WHERE p.person_id=? AND v.kind='tagged' AND t.end_time-t.start_time<5000
            """, [person]), 0, "the longest turns are the ones kept")
    }
    func testAnEstablishedVoiceIsSureWhenItClearlyLeadsEveryOtherVoice() throws {
        let f = try fixture(), person = try seeded(f)
        func style(_ turn: Int64) throws -> SpeakerLabelStyle {
            let conversation = try XCTUnwrap(f.database.queue.read { db in
                try Int64.fetchOne(db, sql: "SELECT c.id FROM conversation c JOIN speaker_turn t ON t.id=? WHERE c.start_time<=t.start_time AND c.end_time>=t.end_time ORDER BY c.id DESC", arguments: [turn])
            })
            return VoiceLabels.style(try XCTUnwrap(f.store.speakers(conversationID: conversation).first { $0.turnIDs.contains(turn) }))
        }
        func profile(_ name: String, cosine: Float, axis: Int) throws {
            let other = try f.person(name)
            try f.database.queue.write { db in
                try db.execute(sql: "INSERT INTO voice_profile(person_id,created_at,updated_at) VALUES(?,1,1)", arguments: [other])
                try db.execute(sql: "INSERT INTO voice_sample(profile_id,kind,embedding,weight,created_at) VALUES(?,'tagged',?,1,1)",
                               arguments: [db.lastInsertedRowID, VoiceMath.encode(vector(cosine, axis: axis))])
            }
        }
        let clear = try voice(f, at: 100_000, cosine: 0.7, cluster: 800, person: person)
        let close = try voice(f, at: 200_000, cosine: 0.64, cluster: 801, person: person, axis: 30)
        let nearMiss = try voice(f, at: 300_000, cosine: 0.55, cluster: 802, axis: 31)
        try profile("Dan", cosine: 0.3, axis: 20)
        XCTAssertEqual(Set(try f.store.suggestions(personID: person).map(\.id)), [clear, close, nearMiss], "a new voice is asked below 0.75 until it is established")
        XCTAssertEqual(try style(clear), .unsure)
        // Five confirmed batch voices make her established: every match that clearly leads every other voice is sure,
        // and a voice under the naming bar is no longer asked on her page (it stays an unknown voice).
        for index in 0..<5 { try voice(f, at: 1_000_000 + Int64(index) * 100_000, cosine: 0.9, cluster: Int64(810 + index), person: person, axis: 2 + index) }
        try f.database.queue.write { db in
            try db.execute(sql: "UPDATE speaker_turn SET assignment='owner',owner_confirmed=1,confidence=1 WHERE voice_cluster BETWEEN 810 AND 814")
        }
        XCTAssertEqual(Set(try f.store.suggestions(personID: person).map(\.id)), [clear, close],
                       "release review #522: one other voice is too little to call any match clear; the near miss stays unknown")
        try profile("Lee", cosine: 0.2, axis: 21)
        XCTAssertTrue(try f.store.suggestions(personID: person).isEmpty, "clear matches of an established voice name themselves")
        // A leftover of an automatically named voice stays an unknown voice; one of a voice the owner tagged as her
        // (which leaves unknown voices) and that her answer did not clearly cover is still asked.
        let autoLeftover = try voice(f, at: 400_000, cosine: 0.55, cluster: 800, axis: 32)
        XCTAssertTrue(try f.store.suggestions(personID: person).isEmpty)
        let taggedLeftover = try voice(f, at: 450_000, cosine: 0.55, cluster: 814, axis: 20)
        XCTAssertEqual(try f.store.suggestions(personID: person).map(\.id), [taggedLeftover])
        try f.database.queue.write { db in
            try db.execute(sql: "DELETE FROM speaker_turn WHERE id IN (?,?)", arguments: [autoLeftover, taggedLeftover])
        }
        XCTAssertEqual(try style(clear), .named)
        XCTAssertEqual(try style(close), .named, "just over the 0.6 bar, but nobody else sounds close")
        // Kim sounds close to one batch voice: only that one is asked.
        try profile("Kim", cosine: 0.3, axis: 30)
        XCTAssertEqual(try f.store.suggestions(personID: person).map(\.id), [close], "a voice near someone else is still a question")
        XCTAssertEqual(try style(close), .unsure)
        XCTAssertEqual(try style(clear), .named)
        // "Not Nora" for a voice unlike this batch leaves it sure; one that sounds like it makes it a question again.
        let far = try voice(f, at: 5_000_000, cosine: 0.7, cluster: 850, axis: 40)
        try reject(f, far, person, vector(0.7, axis: 40))
        XCTAssertEqual(try f.store.suggestions(personID: person).map(\.id), [close])
        let near = try voice(f, at: 5_100_000, cosine: 0.65, cluster: 851)
        try reject(f, near, person, vector(0.65))
        XCTAssertEqual(Set(try f.store.suggestions(personID: person).map(\.id)), [clear, close])
        XCTAssertEqual(try style(clear), .unsure)
    }
    func testLabelSkipsSurenessQueriesWhilePreservingLabelsAndDefaultUISureness() throws {
        let f = try fixture(), nora = try seeded(f), maya = try f.person("Maya")
        func addProfile(_ personID: Int64, vector: [Float]) throws {
            try f.database.queue.write { db in
                try db.execute(sql: "INSERT INTO voice_profile(person_id,created_at,updated_at) VALUES(?,1,1)", arguments: [personID])
                try db.execute(sql: "INSERT INTO voice_sample(profile_id,kind,embedding,weight,created_at) VALUES(?,'tagged',?,1,1)",
                               arguments: [db.lastInsertedRowID, VoiceMath.encode(vector)])
            }
        }
        func makeVector(_ primaryAxis: Int, _ primary: Float, secondaryAxis: Int) -> [Float] {
            var values = [Float](repeating: 0, count: 256)
            values[primaryAxis] = primary
            values[secondaryAxis] = sqrt(1 - primary * primary)
            return values
        }
        try addProfile(try f.person("Dan"), vector: vector(0.3, axis: 20))
        try addProfile(try f.person("Lee"), vector: vector(0.2, axis: 21))
        try addProfile(maya, vector: makeVector(40, 1, secondaryAxis: 41))
        for index in 0..<5 {
            try voice(f, at: 1_000_000 + Int64(index) * 100_000, cosine: 0.9, cluster: Int64(910 + index), person: nora, axis: 2 + index)
        }
        let segment = try f.segment()
        _ = try f.conversation(start: 100_000, end: 148_000)
        var noraTurn: Int64 = 0
        var mayaTurn: Int64 = 0
        var unnamedTurn: Int64 = 0
        var mediaTurn: Int64 = 0
        try f.database.queue.write { db in
            try db.execute(sql: "UPDATE speaker_turn SET assignment='owner',owner_confirmed=1,confidence=1 WHERE voice_cluster BETWEEN 910 AND 914")
            try db.execute(sql: "INSERT INTO voice_profile(person_id,kind,reason,created_at,updated_at) VALUES(NULL,'non_person','media',1,1)")
            let mediaProfile = db.lastInsertedRowID
            try db.execute(sql: """
                INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,embedding,voice_cluster,person_id,assignment,confidence)
                VALUES(?,100000,112000,100000,'S1',?,920,?,'auto',0.7)
                """, arguments: [segment, VoiceMath.encode(vector(0.7, axis: 1)), nora])
            noraTurn = db.lastInsertedRowID
            try db.execute(sql: """
                INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,embedding,voice_cluster,person_id,assignment,confidence)
                VALUES(?,112000,124000,100000,'S2',?,921,?,'auto',0.64)
                """, arguments: [segment, VoiceMath.encode(makeVector(40, 0.64, secondaryAxis: 41)), maya])
            mayaTurn = db.lastInsertedRowID
            try db.execute(sql: """
                INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,embedding,voice_cluster,person_id,assignment,confidence)
                VALUES(?,124000,136000,100000,'S3',?,922,NULL,'none',NULL)
                """, arguments: [segment, VoiceMath.encode(makeVector(50, 1, secondaryAxis: 51))])
            unnamedTurn = db.lastInsertedRowID
            try db.execute(sql: """
                INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,embedding,suppressed_profile_id,person_id,assignment,confidence)
                VALUES(?,136000,148000,100000,'S4',?,?,NULL,'none',NULL)
                """, arguments: [segment, VoiceMath.encode(makeVector(52, 1, secondaryAxis: 53)), mediaProfile])
            mediaTurn = db.lastInsertedRowID
        }
        let lines = [
            ProcessingStore.TranscriptLine(segmentID: segment, segmentUID: "seg-label", startTime: 100_000, endTime: 112_000, text: "Nora speaking"),
            ProcessingStore.TranscriptLine(segmentID: segment, segmentUID: "seg-label", startTime: 112_000, endTime: 124_000, text: "Maya speaking"),
            ProcessingStore.TranscriptLine(segmentID: segment, segmentUID: "seg-label", startTime: 124_000, endTime: 136_000, text: "Visitor speaking"),
            ProcessingStore.TranscriptLine(segmentID: segment, segmentUID: "seg-label", startTime: 136_000, endTime: 148_000, text: "Radio playing")
        ]
        func isSurenessQuery(_ sql: String) -> Bool {
            sql.contains("voice_sample")
                || sql.contains("SELECT DISTINCT voice_cluster FROM speaker_turn")
                || sql.contains("owner_confirmed=1")
                || sql.contains("WHERE p.kind IS NOT 'pet'")
        }
        try f.database.queue.read { db in
            defer { db.trace() }
            var labelQueries: [String] = []
            db.trace { event in
                if case let .statement(statement) = event { labelQueries.append(statement.sql) }
            }
            let labeled = try f.store.label(db, lines: lines, start: 100_000, end: 148_000, importID: nil)
            db.trace()
            XCTAssertEqual(labeled.map(\.speaker), ["Nora", "Maya", "Voice 922", nil])
            XCTAssertEqual(labeled.map(\.nonPersonReason), [nil, nil, nil, .media])
            XCTAssertEqual(labelQueries.filter(isSurenessQuery), [], "label should skip AutoSureness queries for weak automatic matches")

            let turns = try f.store.turns(db, start: 100_000, end: 148_000, importID: nil)
            var uiQueries: [String] = []
            db.trace { event in
                if case let .statement(statement) = event { uiQueries.append(statement.sql) }
            }
            let uiSpeakers = try f.store.speakers(db, turns: turns)
            db.trace()
            XCTAssertTrue(uiQueries.contains(where: isSurenessQuery), "default UI speakers path still evaluates AutoSureness")
            let noraSpeaker = try XCTUnwrap(uiSpeakers.first { $0.turnIDs.contains(noraTurn) })
            let mayaSpeaker = try XCTUnwrap(uiSpeakers.first { $0.turnIDs.contains(mayaTurn) })
            let unnamedSpeaker = try XCTUnwrap(uiSpeakers.first { $0.turnIDs.contains(unnamedTurn) })
            let mediaSpeaker = try XCTUnwrap(uiSpeakers.first { $0.turnIDs.contains(mediaTurn) })
            let noraConfidence = try XCTUnwrap(noraSpeaker.confidence)
            let mayaConfidence = try XCTUnwrap(mayaSpeaker.confidence)
            XCTAssertEqual(noraSpeaker.label, "Nora")
            XCTAssertGreaterThanOrEqual(noraConfidence, VoiceLabels.sureAt)
            XCTAssertTrue(noraSpeaker.unsureTurnIDs.isEmpty)
            XCTAssertEqual(VoiceLabels.style(noraSpeaker), .named)
            XCTAssertEqual(mayaSpeaker.label, "Maya")
            XCTAssertLessThan(mayaConfidence, VoiceLabels.sureAt)
            XCTAssertEqual(mayaSpeaker.unsureTurnIDs, [mayaTurn])
            XCTAssertEqual(VoiceLabels.style(mayaSpeaker), .unsure)
            XCTAssertEqual(unnamedSpeaker.label, "Voice 922")
            XCTAssertEqual(mediaSpeaker.nonPersonReason, .media)
        }
    }
    private func reject(_ f: VoiceClusterTests.Fixture, _ turn: Int64, _ person: Int64, _ embedding: [Float]) throws {
        try f.database.queue.write { db in
            try db.execute(sql: "INSERT INTO voice_rejection(turn_id,person_id) VALUES(?,?)", arguments: [turn, person])
            try db.execute(sql: "INSERT INTO voice_sample(profile_id,turn_id,kind,embedding,weight,created_at) SELECT id,?,'negative',?,1,1 FROM voice_profile WHERE person_id=?",
                           arguments: [turn, VoiceMath.encode(embedding), person])
        }
    }
}
