import XCTest
import GRDB
@testable import Recap

final class NonPersonVoiceTests: XCTestCase {
    struct Kit {
        let f: QueueFixture
        let voices: SpeakerStore
        init(onDisk: Bool = false) throws {
            let fixture = try QueueFixture(onDisk: onDisk)
            f = fixture
            voices = SpeakerStore(database: fixture.database, now: { fixture.now })
            voices.extractionSettings = { .init(provider: "xai", model: "grok-4.7", effort: "low") }
            voices.processingEnabled = { true }
        }
        func add(_ at: Int64, axis: Int = 0, text: String = "We should finish the deck before winter") throws -> Int64 {
            let id = try f.conversation([(text, at, at + 24_000)])
            try f.write { try $0.execute(sql: "UPDATE segment SET audio_path='fixture.opuslog' WHERE id=1") }
            try voices.commit(segmentID: 1, batchStart: at,
                              turns: [.init(start: at, end: at + 24_000, label: "S1", embedding: Self.vector(axis), loudness: -20)],
                              through: at + 24_000, expectedForgetRevision: 0)
            return id
        }
        static func vector(_ axis: Int) -> [Float] { var v = [Float](repeating: 0, count: 256); v[axis] = 1; return v }
        func speaker(_ id: Int64) throws -> ConversationSpeaker { try XCTUnwrap(voices.speakers(conversationID: id).first) }
        func lines(_ id: Int64) throws -> [ProcessingStore.TranscriptLine] {
            try f.database.queue.read { try ConversationTranscript.read($0, conversationID: id, store: f.store)!.lines }
        }
        func signal(_ id: Int64) throws -> String? { try f.database.queue.read { try voices.allNonPersonReason($0, conversationID: id) } }
    }

    func testOtherDisplaysAsOtherForPersistedUnnamedCluster() throws {
        let k = try Kit(onDisk: true), cid = try k.add(t0)
        let speaker = try k.speaker(cid)
        XCTAssertTrue(speaker.displayLabel.hasPrefix("Voice "))
        _ = try k.voices.suppress(speaker, reason: .other)
        XCTAssertEqual(try k.speaker(cid).displayLabel, "Other")
        XCTAssertEqual(try k.speaker(cid).turnIDs, speaker.turnIDs)
        XCTAssertEqual(try k.lines(cid).first?.nonPersonReason?.tag, "Other")
        try k.f.reopen()
        let reopened = SpeakerStore(database: k.f.database)
        XCTAssertEqual(try reopened.speakers(conversationID: cid).first?.displayLabel, "Other")
        XCTAssertEqual(try reopened.suppressedVoices().first?.reason?.rawValue, "other")
    }

    func testMarkEveryReasonMatchesFutureVoiceAndUndoRestoresPastAndFuture() throws {
        for reason in NonPersonReason.allCases {
            let k = try Kit(), first = try k.add(t0), earlier = try k.add(t0 + 3_600_000)
            let label = try k.speaker(first).displayLabel
            let edit = try k.voices.suppress(k.speaker(first), reason: reason)
            let later = try k.add(t0 + 7_200_000)
            for id in [first, earlier, later] {
                let speaker = try k.speaker(id)
                XCTAssertEqual(speaker.nonPersonReason, reason)
                XCTAssertNil(speaker.personID); XCTAssertFalse(speaker.offersNaming)
                XCTAssertNil(try k.lines(id).first?.speaker)
                XCTAssertEqual(try k.lines(id).first?.nonPersonReason, reason)
            }
            XCTAssertEqual(try k.f.count("SELECT count(*) FROM person WHERE is_self=0"), 0, "Media never creates a person")
            let other = try k.add(t0 + 10_800_000, axis: 1)
            XCTAssertNil(try k.speaker(other).nonPersonReason)
            XCTAssertEqual(try k.voices.suppressedVoices().map(\.reason), [reason])
            try k.voices.undoVoiceEdit(edit)
            for id in [first, earlier, later] {
                XCTAssertNil(try k.speaker(id).nonPersonReason)
                XCTAssertTrue(try k.speaker(id).offersNaming)
                XCTAssertEqual(try k.lines(id).first?.speaker, label)
            }
            XCTAssertTrue(try k.voices.suppressedVoices().isEmpty)
            XCTAssertEqual(try k.f.count("SELECT count(*) FROM voice_sample"), 0)
        }
    }

    func testDismissStopsAskingForThisVoiceIncludingLaterMatchesButDoesNotBecomeMedia() throws {
        let k = try Kit(), first = try k.add(t0)
        let edit = try k.voices.suppress(k.speaker(first), reason: nil)
        let later = try k.add(t0 + 3_600_000), other = try k.add(t0 + 7_200_000, axis: 1)
        for id in [first, later] {
            XCTAssertTrue(try k.speaker(id).namingDismissed)
            XCTAssertFalse(try k.speaker(id).offersNaming)
            XCTAssertNil(try k.speaker(id).nonPersonReason)
            XCTAssertNotNil(try k.lines(id).first?.speaker)
            XCTAssertNil(try k.signal(id))
        }
        XCTAssertTrue(try k.speaker(other).offersNaming)
        try k.voices.undoVoiceEdit(edit)
        XCTAssertTrue(try k.speaker(first).offersNaming); XCTAssertTrue(try k.speaker(later).offersNaming)
    }

    func testUndoAfterRelaunchRestoresOriginalOwnerTagAndProfileSamples() throws {
        let k = try Kit(onDisk: true), first = try k.add(t0)
        let tag = try k.voices.assign(k.speaker(first), toNewPersonNamed: "Dan")
        let sampleCount = try k.voices.profile(personID: tag.personID)?.samples
        _ = try k.voices.suppress(k.speaker(first), reason: .media)
        XCTAssertEqual(try k.voices.profile(personID: tag.personID)?.samples, 0)
        XCTAssertTrue(try k.voices.voiceClips(personID: tag.personID).isEmpty)
        XCTAssertTrue(try k.voices.voiceChecks(personID: tag.personID).isEmpty)
        try k.f.reopen()
        let relaunched = SpeakerStore(database: k.f.database)
        let saved = try XCTUnwrap(relaunched.suppressedVoices().first)
        try relaunched.undoVoiceEdit(.profile(saved.id))
        let restored = try XCTUnwrap(relaunched.speakers(conversationID: first).first)
        XCTAssertEqual(restored.personName, "Dan"); XCTAssertEqual(restored.assignment, .owner)
        XCTAssertEqual(try relaunched.profile(personID: tag.personID)?.samples, sampleCount)
        XCTAssertEqual(try k.f.database.queue.read { try Row.fetchAll($0, sql: "PRAGMA foreign_key_check") }, [])
    }

    func testPPL3LegacyGrokRestoreRunsOnceAndLeavesOwnerVoiceAssistantChoiceAlone() throws {
        let k = try Kit(), grokConversation = try k.add(t0)
        _ = try k.voices.assign(k.speaker(grokConversation), toNewPersonNamed: "Grok")
        let grokEdit = try k.voices.suppress(k.speaker(grokConversation), reason: .voiceAssistant)
        let manualConversation = try k.add(t0 + 3_600_000, axis: 1)
        _ = try k.voices.assign(k.speaker(manualConversation), toNewPersonNamed: "Dana")
        let manualEdit = try k.voices.suppress(k.speaker(manualConversation), reason: .voiceAssistant)
        try AccountSettings(database: k.f.database).set(true, forKey: "nx6.grokVoiceAssistantReclassified")

        k.voices.restoreAutomaticallyReclassifiedGrokOnce()

        XCTAssertEqual(try k.speaker(grokConversation).personName, "Grok")
        XCTAssertEqual(try k.speaker(manualConversation).nonPersonReason, .voiceAssistant)
        XCTAssertFalse(try AccountSettings(database: k.f.database).bool(forKey: "nx6.grokVoiceAssistantReclassified"))
        XCTAssertFalse(try AccountSettings(database: k.f.database).storedKeys.contains("nx6.grokVoiceAssistantReclassified"))
        XCTAssertEqual(try k.voices.suppressedVoices().map(\.id), [manualEdit].compactMap { edit in
            if case .profile(let id) = edit { return id }; return nil
        })
        if case .profile(let restoredProfile) = grokEdit {
            XCTAssertEqual(try k.f.count("SELECT count(*) FROM voice_profile WHERE id=?", [restoredProfile]), 0)
        }
        k.voices.restoreAutomaticallyReclassifiedGrokOnce()
        XCTAssertEqual(try k.speaker(manualConversation).nonPersonReason, .voiceAssistant)
    }

    func testMixedClipLeavesSampleAndCentroidThenUndoRestoresIt() throws {
        let k = try Kit(), first = try k.add(t0), second = try k.add(t0 + 3_600_000)
        let tag = try k.voices.assign(k.speaker(first), toNewPersonNamed: "Dan")
        let speaker = try k.speaker(first), clip = try XCTUnwrap(k.voices.clip(for: speaker))
        let edit = try k.voices.mixedVoices(clip, speaker: speaker)
        XCTAssertTrue(try k.voices.clips(for: speaker).isEmpty)
        XCTAssertEqual(try k.voices.profile(personID: tag.personID)?.samples, 1)
        XCTAssertEqual(try k.voices.voiceClips(personID: tag.personID).count, 1)
        XCTAssertEqual(try k.voices.mixedClips().count, 1)
        XCTAssertNotNil(try k.voices.clip(for: k.speaker(second)))
        try k.f.database.queue.read { db in
            let turns = try k.voices.turns(db, ids: speaker.turnIDs)
            XCTAssertNil(SpeakerStore.centroid(turns), "Excluded speech cannot feed cluster/profile averages")
        }
        try k.voices.undoVoiceEdit(edit)
        XCTAssertEqual(try k.voices.profile(personID: tag.personID)?.samples, 2)
        XCTAssertEqual(try k.voices.clip(for: speaker), clip)
        XCTAssertTrue(try k.voices.mixedClips().isEmpty)
    }

    func testMixedOnlyTrainingClipCannotRecognizeFutureVoiceAndAnotherSampleIsPicked() throws {
        let k = try Kit(), first = try k.add(t0), second = try k.add(t0 + 3_600_000)
        let speaker = try k.speaker(first)
        let all = ConversationSpeaker(number: 1, turnIDs: speaker.turnIDs + (try k.speaker(second)).turnIDs, personID: nil, personName: nil,
                                      isOwner: false, assignment: .none, confidence: nil, seconds: 48, firstStart: t0)
        let firstClip = try XCTUnwrap(k.voices.clip(for: all))
        let edit = try k.voices.mixedVoices(firstClip, speaker: all)
        XCTAssertNotEqual(try k.voices.clip(for: all), firstClip)
        let isolated = try Kit(), isolatedID = try isolated.add(t0)
        let isolatedSpeaker = try isolated.speaker(isolatedID)
        _ = try isolated.voices.mixedVoices(XCTUnwrap(isolated.voices.clip(for: isolatedSpeaker)), speaker: isolatedSpeaker)
        let named = try isolated.voices.assign(isolatedSpeaker, toNewPersonNamed: "Dan")
        XCTAssertEqual(try isolated.voices.profile(personID: named.personID)?.samples, 0, "Tagging never trains from a mixed clip")
        let later = try isolated.add(t0 + 7_200_000)
        XCTAssertNil(try isolated.speaker(later).personID)
        try k.voices.undoVoiceEdit(edit)
        XCTAssertEqual(try k.voices.clip(for: all), firstClip)
    }

    /// MX1: "Mixed voices" on an unnamed voice in Who Is This covers every stretch of that speaker that sounds like
    /// the clip heard, so the same audio is not asked again; an unlike voice lumped into the same speaker is kept
    /// and asked on its own. Undo brings every turn back.
    func testMixedOnAnUnnamedVoiceCoversWhatSoundsLikeTheClipOnly() throws {
        let k = try Kit(), first = try k.add(t0), second = try k.add(t0 + 3_600_000), other = try k.add(t0 + 7_200_000, axis: 1)
        let one = try k.speaker(first), two = try k.speaker(second), unlike = try k.speaker(other)
        let all = ConversationSpeaker(number: 1, turnIDs: one.turnIDs + two.turnIDs + unlike.turnIDs,
                                      personID: nil, personName: nil, isOwner: false, assignment: .none, confidence: nil, seconds: 72, firstStart: t0)
        let heard = try XCTUnwrap(k.voices.clip(for: one))
        let edit = try k.voices.mixedVoices(speaker: all, clip: heard)
        XCTAssertNil(try k.voices.clip(for: two), "a stretch that sounds like the clip is not asked next")
        XCTAssertNotNil(try k.voices.clip(for: unlike), "an unlike voice in the same speaker is still asked")
        let marked = one.turnIDs + two.turnIDs
        try k.f.database.queue.read { db in
            let turns = try k.voices.turns(db, ids: marked)
            XCTAssertNil(SpeakerStore.centroid(turns), "mixed audio never trains or clusters")
        }
        try k.voices.undoVoiceEdit(edit)
        XCTAssertEqual(try k.voices.clip(for: one), heard)
        XCTAssertTrue(try k.voices.mixedClips().isEmpty)
    }

    /// Bugbot on MX1: Mixed on a dismissed unnamed voice still removes the clip heard instead of failing.
    func testMixedOnADismissedVoiceRemovesTheClipHeard() throws {
        let k = try Kit(), id = try k.add(t0)
        let speaker = try k.speaker(id), heard = try XCTUnwrap(k.voices.clip(for: speaker))
        _ = try k.voices.suppress(speaker, reason: nil)
        let edit = try k.voices.mixedVoices(speaker: speaker, clip: heard)
        XCTAssertEqual(try k.voices.mixedClips().count, 1)
        try k.voices.undoVoiceEdit(edit)
        XCTAssertTrue(try k.voices.mixedClips().isEmpty)
    }

    func testMixedSampleRemovesOnlyTheSelectedVoiceWhenAnotherVoiceOverlaps() throws {
        let k = try Kit(), id = try k.add(t0)
        let first = try k.speaker(id)
        let dan = try k.voices.assign(first, toNewPersonNamed: "Dan")
        // The clip the owner heard and marked, taken while it was clean: since the clip picker skips excerpts another
        // voice is heard in, the overlapping voice that arrives next leaves no clip to offer for this speaker.
        let clip = try XCTUnwrap(k.voices.clip(for: first))
        let otherIDs = try k.voices.commit(segmentID: 1, batchStart: t0,
                                          turns: [.init(start: t0, end: t0 + 24_000, label: "S2", embedding: Kit.vector(1), loudness: -20)],
                                          through: t0 + 24_000, expectedForgetRevision: 0)
        let other = try XCTUnwrap(k.voices.speakers(conversationID: id).first { $0.turnIDs.contains(otherIDs[0]) })
        let ray = try k.voices.assign(other, toNewPersonNamed: "Ray")
        XCTAssertNil(try k.voices.clip(for: first), "an excerpt with another voice in it is never offered as this voice's clip")
        let edit = try k.voices.mixedVoices(clip, speaker: first)
        XCTAssertEqual(try k.voices.profile(personID: dan.personID)?.samples, 0)
        XCTAssertEqual(try k.voices.profile(personID: ray.personID)?.samples, 0, "overlapping audio never teaches a person")
        XCTAssertEqual(try k.voices.speakers(conversationID: id).first { $0.turnIDs.contains(otherIDs[0]) }?.personName, "Ray")
        try k.voices.undoVoiceEdit(edit)
        XCTAssertEqual(try k.voices.profile(personID: dan.personID)?.samples, 0, "Undo does not make inherently overlapping audio clean")
    }

    func testMixedUndoKeepsItsVoiceNumberReservedWhenAnotherVoiceArrives() throws {
        let k = try Kit(), first = try k.add(t0)
        let original = try k.speaker(first)
        let edit = try k.voices.mixedVoices(XCTUnwrap(k.voices.clip(for: original)), speaker: original)
        let later = try k.add(t0 + 3_600_000, axis: 1)
        XCTAssertNotEqual(try k.speaker(later).clusters, original.clusters)
        try k.voices.undoVoiceEdit(edit)
        XCTAssertEqual(try k.speaker(first).clusters, original.clusters)
        XCTAssertNotEqual(try k.speaker(later).clusters, original.clusters, "Undo cannot join an unrelated voice into the old number")
    }

    func testAskAndExtractionExcludeNonPersonSpeakerAndUndoRestoresContext() throws {
        let k = try Kit(), id = try k.add(t0)
        let tag = try k.voices.assign(k.speaker(id), toNewPersonNamed: "Announcer")
        let edit = try k.voices.suppress(k.speaker(id), reason: .media)
        let lines = try k.lines(id)
        let context = ExtractionInputBuilder.Context(startTime: t0, endTime: t0 + 24_000, timeZone: TimeZone(secondsFromGMT: 0)!, people: [], threads: [], keep: [], dropped: [], lines: lines)
        let part = try XCTUnwrap(ExtractionInputBuilder().build(context, identity: .init(target: String(id), inputRevision: 1, provider: "xai", model: "grok-4.7", effort: "low")).first)
        XCTAssertTrue(part.input.contains("[non-person media]")); XCTAssertFalse(part.input.contains("Announcer:"))
        let local = try LocalExtractionInput.build(startTime: t0, endTime: t0 + 24_000, timeZone: TimeZone(secondsFromGMT: 0)!, lines: lines)
        XCTAssertTrue(local.lines.first?.rendered.contains("[non-person media]") == true)
        let tools = AskTools(database: k.f.database, asks: AskStore(database: k.f.database))
        var state = AskTools.State()
        let response = try tools.run(call: .init(callID: "np1", name: "read", arguments: AskTools.json(["what": "conversation", "id": String(id), "parts": ["transcript"], "page": ""])), exchangeID: 0, exchangeUID: "np1", state: &state)
        XCTAssertFalse(response.contains("Announcer:")); XCTAssertFalse(response.contains("\"speaker\""))
        XCTAssertEqual(Set(state.refs.values.map(\.quote)), ["We should finish the deck before winter"])
        try k.voices.undoVoiceEdit(edit)
        XCTAssertEqual(try k.lines(id).first?.speaker, "Announcer")
        XCTAssertEqual(try k.speaker(id).personID, tag.personID)
    }

    func testAllNonPersonSignalClassifiesWithoutOverridingOwnerAndUndoRefreshesHiddenConversation() throws {
        let k = try Kit(), id = try k.add(t0)
        let edit = try k.voices.suppress(k.speaker(id), reason: .media)
        XCTAssertEqual(try k.signal(id), "media")
        k.f.now += 3_600_000
        try k.f.extract(id, extraction(items: []))
        XCTAssertEqual(try k.f.rows("SELECT hidden_reason FROM conversation WHERE id=?", [id]).first?["hidden_reason"] as String?, "media")
        try k.voices.undoVoiceEdit(edit)
        XCTAssertNil(try k.signal(id))
        XCTAssertTrue(try k.f.desired(id).isEmpty, "v2 step 9: Undo changes the voice state without automatically refreshing a published recap")
        XCTAssertEqual(try k.f.count("SELECT ambient FROM conversation WHERE id=?", [id]), 0)
        let operations = ConversationOperations(store: k.f.store)
        _ = try operations.markNotConversation(id, false)
        _ = try k.voices.suppress(k.speaker(id), reason: .background)
        XCTAssertEqual(try k.signal(id), "background")
        // v2 step 9: the new signal buys no re-extraction of the published recap, and the
        // owner's keep still wins over it.
        XCTAssertTrue(try k.f.desired(id).isEmpty, "v2 step 9: a non-person edit never refreshes a published recap")
        XCTAssertEqual(try k.f.count("SELECT ambient FROM conversation WHERE id=?", [id]), 0, "Owner kept this conversation")
    }

    func testMigrationPreservesExistingProfilesSamplesAndForeignKeys() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("np1-upgrade-\(UUID().uuidString).sqlite").path
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) } }
        let old = try RecapDatabase(path: path, stopAfter: "spk1-voice-clusters")
        try old.queue.write { db in
            try db.execute(sql: "INSERT INTO person(id,name) VALUES(20,'Dan'); INSERT INTO segment(id,start_time) VALUES(1,0)")
            try db.execute(sql: "INSERT INTO speaker_turn(id,segment_id,start_time,end_time,batch_start,batch_label,embedding,person_id,assignment,voice_cluster) VALUES(10,1,1000,2000,1000,'S1',?,20,'owner',4)", arguments: [VoiceMath.encode(Kit.vector(0))])
            try db.execute(sql: "INSERT INTO voice_profile(id,person_id,created_at,updated_at) VALUES(30,20,1,1)")
            try db.execute(sql: "INSERT INTO voice_sample(id,profile_id,turn_id,kind,embedding,weight,created_at) VALUES(40,30,10,'tagged',?,1,1)", arguments: [VoiceMath.encode(Kit.vector(0))])
        }
        let upgraded = try RecapDatabase(path: path)
        let store = SpeakerStore(database: upgraded)
        XCTAssertEqual(try store.profile(personID: 20)?.samples, 1, "PPL3 audit: a consistent legacy voice stays learned, as automatic evidence")
        XCTAssertEqual(try store.profile(personID: 20)?.confirmations, 0, "legacy cluster-wide tags are not owner confirmations")
        try upgraded.queue.read { db in
            XCTAssertNil(try Int64.fetchOne(db, sql: "SELECT profile_id FROM voice_sample WHERE id=40"))
            XCTAssertEqual(try Int64.fetchOne(db, sql: "SELECT person_id FROM speaker_turn WHERE id=10"), 20, "the historical owner label is preserved")
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT kind FROM voice_profile WHERE id=30"), "person")
            XCTAssertTrue(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").isEmpty)
        }
    }

    func testOrdinaryPersonRenameDoesNotQueueHiddenConversations() throws {
        let k = try Kit(), id = try k.add(t0)
        let tag = try k.voices.assign(k.speaker(id), toNewPersonNamed: "Dan")
        k.f.now += 3_600_000
        try k.f.extract(id, extraction(items: []))
        _ = try ConversationOperations(store: k.f.store).markNotConversation(id)
        try PeopleTopicsStore(database: k.f.database).renamePerson(id: tag.personID, to: "Daniel")
        XCTAssertTrue(try k.f.desired(id).isEmpty, "Ordinary renames keep SPK2’s visible-only spending scope")
        _ = try k.voices.suppress(k.speaker(id), reason: .media)
        XCTAssertTrue(try k.f.desired(id).isEmpty, "v2 step 9: a non-person edit records local state but never refreshes a published recap")
    }

    func testPartialOrUndiarizedSpeechDoesNotSupplyAllMediaSignal() throws {
        let k = try Kit(), id = try k.add(t0)
        _ = try k.voices.suppress(k.speaker(id), reason: .other)
        try k.f.chunk("A real person says hello", t0 + 25_000, t0 + 35_000)
        try k.f.write { try $0.execute(sql: "UPDATE conversation SET end_time=? WHERE id=?", arguments: [t0 + 35_000, id]) }
        XCTAssertNil(try k.signal(id), "A transcript line without a voice is not media by assumption")
    }
}
