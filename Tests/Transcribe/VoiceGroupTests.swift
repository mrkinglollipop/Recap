import XCTest
import GRDB
@testable import Recap

final class VoiceGroupTests: XCTestCase {
    final class Fixture {
        let database: RecapDatabase
        let store: SpeakerStore
        final class Trace {
            var statements: [String] = []
            func reset() { statements = [] }
            var rematches: Int { statements.filter { $0.contains("SELECT * FROM speaker_turn WHERE suppression_owned=0") }.count }
            var begins: Int { statements.filter { $0.hasPrefix("BEGIN") }.count }
        }
        let trace: Trace
        init() throws {
            let trace = Trace(); self.trace = trace
            database = try RecapDatabase(path: ":memory:", onStatement: { trace.statements.append($0) })
            store = SpeakerStore(database: database, now: { 1_000_000 })
            store.processingEnabled = { false }
            // A newly-created library has no legacy backlog. Keep the one-time upgrade marker
            // out of snapshots that verify voice-edit Undo restores only user data.
            try database.queue.write {
                try $0.execute(sql: "INSERT INTO setting(key,value) VALUES(?,'on')", arguments: [SpeakerStore.noisyVoiceBacklogKey])
            }
        }
        func write(_ body: (Database) throws -> Void) throws { try database.queue.write(body) }
        func rows(_ sql: String) throws -> [Row] { try database.queue.read { try Row.fetchAll($0, sql: sql) } }
        func count(_ sql: String) throws -> Int { try database.queue.read { try Int.fetchOne($0, sql: sql)! } }
        func person(_ name: String = "Nora") throws -> Int64 {
            try database.queue.write { db in
                try db.execute(sql: "INSERT INTO person(name,owner_named) VALUES(?,0)", arguments: [name]); return db.lastInsertedRowID
            }
        }
        @discardableResult func conversation(_ at: Int64, state: String = "closed", ambient: Bool = false) throws -> Int64 {
            try database.queue.write { db in
                try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state,ambient) VALUES(?,?,'2026-11-13',?,?)", arguments: [at, at + 99_999, state, ambient])
                return db.lastInsertedRowID
            }
        }
        @discardableResult func turn(_ cluster: Int64, at: Int64, seconds: Int64 = 30, axis: Int = 0, words: String = "Bring the plans") throws -> Int64 {
            try database.queue.write { db in
                try db.execute(sql: "INSERT INTO segment(start_time,audio_path) VALUES(?,?)", arguments: [at, "fixture-\(UUID().uuidString).opuslog"])
                let segment = db.lastInsertedRowID
                var vector = [Float](repeating: 0, count: 256); vector[axis] = 1
                try db.execute(sql: "INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,embedding,loudness,voice_cluster) VALUES(?,?,?,?,'S1',?,-20,?)",
                    arguments: [segment, at, at + seconds * 1000, at, VoiceMath.encode(vector), cluster])
                let turn = db.lastInsertedRowID
                try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(?,?,?,?,'fixture')",
                    arguments: [segment, Double(at) / 1000, Double(at + seconds * 1000) / 1000, words])
                return turn
            }
        }
        /// Another diarizer voice inside the same segment and batch as `turnID`.
        @discardableResult func overlap(_ turnID: Int64, start: Int64, end: Int64, axis: Int = 9) throws -> Int64 {
            try database.queue.write { db in
                var vector = [Float](repeating: 0, count: 256); vector[axis] = 1
                try db.execute(sql: """
                    INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,embedding,loudness)
                    SELECT segment_id,?,?,batch_start,'S2',?,-20 FROM speaker_turn WHERE id=?
                    """, arguments: [start, end, VoiceMath.encode(vector), turnID])
                return db.lastInsertedRowID
            }
        }
        /// New audio that has not been clustered yet; the next `voiceGroups()` clusters it.
        @discardableResult func newTurn(at: Int64, seconds: Int64 = 30, axis: Int = 0) throws -> Int64 {
            let id = try turn(0, at: at, seconds: seconds, axis: axis)
            try write { try $0.execute(sql: "UPDATE speaker_turn SET voice_cluster=NULL WHERE id=?", arguments: [id]) }
            return id
        }
        func snapshot() throws -> [[Row]] {
            try ["person", "voice_profile", "voice_sample", "voice_rejection", "speaker_turn", "setting"].map { table in
                let key = table == "voice_rejection" ? "turn_id,person_id" : table == "setting" ? "key" : "id"
                return try rows("SELECT * FROM \(table) ORDER BY \(key)")
            }
        }
    }

    func testOneGroupPerEntirelyUnnamedClusterConversationCountsLongestClipsAndSections() throws {
        let f = try Fixture()
        let first = try f.conversation(0), newest = try f.conversation(1_000_000)
        try f.turn(48, at: 0, seconds: 10, words: "Short")
        let best = try f.turn(48, at: 20_000, seconds: 40, words: "The longest sample")
        try f.turn(48, at: 1_000_000, words: "Newest conversation")
        try f.turn(12, at: 0, seconds: 60)
        try f.turn(12, at: 1_000_000, seconds: 60)
        try f.turn(7, at: 1_000_000, seconds: 25)
        try f.conversation(2_000_000, state: "merged"); try f.turn(48, at: 2_000_000)
        try f.conversation(3_000_000, ambient: true); try f.turn(48, at: 3_000_000)
        try f.turn(99, at: 4_000_000) // No visible conversation.
        let groups = try f.store.voiceGroups()
        XCTAssertEqual(groups.map(\.id), [12, 48, 7], "several first, then conversation count and talk time")
        let group = try XCTUnwrap(groups.first { $0.id == 48 })
        XCTAssertEqual(group.conversations.map(\.id), [newest, first])
        XCTAssertEqual(group.conversations.count, 2)
        XCTAssertEqual(group.conversations.last?.text, "The longest sample")
        XCTAssertTrue(group.conversations.last?.turnIDs.contains(best) == true)
        XCTAssertEqual(group.conversations.last?.clip?.start, 20_000)
        XCTAssertTrue(group.conversations.allSatisfy { $0.clip!.end - $0.clip!.start == 8_000 })
        XCTAssertEqual(group.seconds, 80)
        XCTAssertEqual(groups.filter(\.heardSeveralTimes).map(\.id), [12, 48])
        XCTAssertEqual(groups.filter { !$0.heardSeveralTimes }.map(\.id), [7])
        let scoped = try f.store.voiceGroups(conversationID: first)
        XCTAssertEqual(scoped.map(\.id), [12, 48])
        XCTAssertEqual(scoped.first { $0.id == 48 }?.conversations.count, 2, "scoping limits groups, not their history")
    }

    func testLibraryReviewOffersFiveMostHeardWhileConversationReviewKeepsEveryVoice() throws {
        let f = try Fixture()
        let first = try f.conversation(0), second = try f.conversation(1_000_000)
        for cluster in 1...5 {
            try f.turn(Int64(cluster), at: Int64(cluster) * 1_000, seconds: 1, axis: cluster)
            try f.turn(Int64(cluster), at: 1_000_000 + Int64(cluster) * 1_000, seconds: 1, axis: cluster)
        }
        try f.turn(100, at: 20_000, seconds: 60, axis: 6)
        try f.turn(101, at: 1_020_000, seconds: 60, axis: 7)

        XCTAssertEqual(try f.store.voiceGroups().map(\.id), [100, 101], "short voices ranked first cannot hide the reviewable backlog")
        XCTAssertEqual(try f.store.voiceGroups(conversationID: first).map(\.id), [1, 2, 3, 4, 5, 100])
        XCTAssertEqual(try f.store.voiceGroups(conversationID: second).map(\.id), [1, 2, 3, 4, 5, 101])
    }

    func testConversationWindowsIncludeEndBoundaryAndKeepImportsOnTheirOwnLane() throws {
        let f = try Fixture()
        let pendant = try f.conversation(0), imported = try f.conversation(1_000_000)
        try f.write { db in
            try db.execute(sql: "INSERT INTO outside_import(id,uid,kind,door,recorded_at,time_source,state,created_at) VALUES(1,'vrb-import','audio','picker',1000000,'owner','ready',0)")
            try db.execute(sql: "UPDATE conversation SET import_id=1 WHERE id=?", arguments: [imported])
        }
        let boundary = try f.turn(1, at: 99_999)
        let importTurn = try f.turn(2, at: 0)
        try f.write { db in
            try db.execute(sql: "UPDATE segment SET import_id=1 WHERE id=(SELECT segment_id FROM speaker_turn WHERE id=?)", arguments: [importTurn])
        }
        XCTAssertEqual(try f.store.voiceGroups(conversationID: pendant).map(\.id), [1])
        let importedGroups = try f.store.voiceGroups(conversationID: imported)
        XCTAssertEqual(importedGroups.map(\.id), [2], "import identity wins over wall-clock overlap")
        XCTAssertEqual(importedGroups.first?.conversations.map(\.id), [imported])
        let split = try f.store.split(cluster: 1, conversations: [pendant])
        XCTAssertEqual(split.clusters, [boundary: 1])
    }

    func testMixedClipIsExcludedFromSamplesAndCanBeRestoredWithNP1Undo() throws {
        let f = try Fixture()
        try f.conversation(0)
        try f.turn(48, at: 0, seconds: 10, words: "Usable sample")
        try f.turn(48, at: 20_000, seconds: 40, words: "Two people speaking")
        let group = try XCTUnwrap(f.store.voiceGroups().first)
        let clip = try XCTUnwrap(group.conversations.first?.clip)
        let edit = try f.store.mixedVoices(clip, speaker: nil)
        XCTAssertEqual(try f.store.voiceGroups().first?.conversations.first?.text, "Usable sample")
        try f.store.undoVoiceEdit(edit)
        XCTAssertEqual(try f.store.voiceGroups().first?.conversations.first?.text, "Two people speaking")
    }

    /// "Mixed voices" covers the whole cluster, including later audio, not just the selected clip.
    func testMixedVoicesOnAReviewRowRemovesTheWholeClusterIncludingLaterAudioAndUndoRestoresIt() throws {
        let f = try Fixture()
        let first = try f.conversation(0)
        try f.conversation(1_000_000); try f.conversation(2_000_000); try f.conversation(3_000_000)
        try f.turn(218, at: 0, seconds: 40); try f.turn(218, at: 1_000_000); try f.turn(218, at: 2_000_000)
        let group = try XCTUnwrap(f.store.voiceGroups().first)
        XCTAssertEqual(group.id, 218)
        let edit = try f.store.mixedVoices(cluster: 218)
        XCTAssertTrue(try f.store.voiceGroups().isEmpty, "no other clip of voice 218 is asked next")
        XCTAssertTrue(try f.store.voiceGroups(conversationID: first).isEmpty)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM speaker_turn WHERE voice_cluster=218 AND (mixed_clip=0 OR training_blocked=0)"), 0)
        let later = try f.newTurn(at: 3_000_000)
        XCTAssertTrue(try f.store.voiceGroups().isEmpty, "new audio of the same voice does not re-queue it")
        XCTAssertEqual(try f.count("SELECT voice_cluster FROM speaker_turn WHERE id=\(later)"), 218, "it keeps its number instead of becoming a new voice")
        XCTAssertEqual(try f.count("SELECT training_blocked FROM speaker_turn WHERE id=\(later)"), 1)
        try f.store.undoVoiceEdit(edit)
        XCTAssertEqual(try f.store.voiceGroups().first?.conversations.count, 4, "Undo restores the cluster and the audio that joined it")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM speaker_turn WHERE mixed_clip=1 OR training_blocked=1"), 0)
    }

    @MainActor func testMixedVoicesFromTheReviewModelHidesTheClusterWithOneUndo() async throws {
        let f = try Fixture()
        try f.conversation(0); try f.conversation(1_000_000)
        try f.turn(218, at: 0); try f.turn(218, at: 1_000_000)
        let model = UnknownVoicesModel(store: f.store)
        await model.reload()
        let group = try XCTUnwrap(model.groups.first)
        await model.mixed(group)
        XCTAssertTrue(model.groups.isEmpty)
        XCTAssertEqual(model.toasts.current?.title, "Mixed voices removed")
        await (try XCTUnwrap(model.toasts.current?.undo))()
        XCTAssertEqual(model.groups.map(\.id), [218])
        model.toasts.dismiss()
    }

    /// Naming answers the cluster: leftover turns that did not match automatically, and new audio
    /// that joins the cluster, are not asked again. A cluster heard in 3 conversations is one row.
    func testNamedClusterLeavesTheQueueAndNewAudioOfItIsNotAskedAgain() throws {
        let f = try Fixture()
        for at in [0, 1_000_000, 2_000_000, 3_000_000] as [Int64] { try f.conversation(at) }
        // Every clip is cut to 8 s, so the row plays (and the owner names) the newest conversation's turn.
        let named = try f.turn(218, at: 2_000_000, axis: 0)
        try f.turn(218, at: 0, axis: 1); try f.turn(218, at: 1_000_000, axis: 1)
        let groups = try f.store.voiceGroups()
        XCTAssertEqual(groups.map(\.id), [218], "one row per cluster")
        XCTAssertEqual(groups.first?.conversations.count, 3)
        XCTAssertEqual(groups.first?.speaker.turnIDs, [named], "the owner names the clip the row plays")
        let changes = try f.store.assign([try XCTUnwrap(groups.first).speaker], to: try f.person())
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM speaker_turn WHERE voice_cluster=218 AND person_id IS NULL"), 2, "precondition: leftovers did not auto-match")
        XCTAssertTrue(try f.store.voiceGroups().isEmpty)
        let later = try f.newTurn(at: 3_000_000, axis: 1)
        XCTAssertTrue(try f.store.voiceGroups().isEmpty)
        XCTAssertEqual(try f.count("SELECT voice_cluster FROM speaker_turn WHERE id=\(later)"), 218)
        try f.store.undo(changes)
        XCTAssertEqual(try f.store.voiceGroups().map(\.id), [218], "Undo re-opens the question")
    }

    /// `commit` matches new audio to people before it clusters it. Audio of a voice marked "Mixed voices"
    /// as a whole that also sounds like a known person must stay mixed: not named after them, not trained.
    func testNewAudioOfAMixedClusterIsNotMatchedToAPersonOrTrained() throws {
        let f = try Fixture()
        try f.conversation(0); let later = try f.conversation(2_000_000)
        try f.turn(218, at: 0); try f.turn(218, at: 100_000)
        _ = try f.store.mixedVoices(cluster: 218)
        let person = try f.person()
        var vector = [Float](repeating: 0, count: 256); vector[0] = 1
        let segment: Int64 = try f.database.queue.write { db in
            try db.execute(sql: "INSERT INTO voice_profile(person_id,created_at,updated_at) VALUES(?,1,1)", arguments: [person])
            try db.execute(sql: "INSERT INTO voice_sample(profile_id,kind,embedding,weight,created_at) VALUES(?,'tagged',?,10,1)",
                           arguments: [db.lastInsertedRowID, VoiceMath.encode(vector)])
            try db.execute(sql: "INSERT INTO segment(start_time,audio_path) VALUES(2000000,'fixture.opuslog')")
            return db.lastInsertedRowID
        }
        let ids = try f.store.commit(segmentID: segment, batchStart: 2_000_000,
                                     turns: [.init(start: 2_000_000, end: 2_030_000, label: "S1", embedding: vector, loudness: -20)],
                                     through: 2_030_000, expectedForgetRevision: 0)
        let id = try XCTUnwrap(ids.first)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM speaker_turn WHERE id=\(id) AND person_id IS NULL AND voice_cluster=218 AND mixed_clip=1 AND training_blocked=1"), 1)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM voice_sample WHERE turn_id=\(id)"), 0, "it trains nobody")
        XCTAssertTrue(try f.store.voiceGroups().isEmpty)
        XCTAssertTrue(try f.store.voiceGroups(conversationID: later).isEmpty)
    }

    /// A long turn can pass the 25% overlap rule with a second voice inside its first 8 s. The row plays
    /// the longest turn whose excerpt is clean, and a cluster with no clean excerpt is not queued.
    func testReviewClipSkipsAnExcerptWithASecondVoiceAndHidesAClusterWithNoCleanExcerpt() throws {
        let f = try Fixture()
        let conversation = try f.conversation(0)
        let long = try f.turn(48, at: 0, seconds: 60, words: "Talking over each other")
        try f.overlap(long, start: 2_000, end: 6_000)
        let clean = try f.turn(48, at: 70_000, seconds: 20, words: "Only one voice")
        let onlyMixed = try f.turn(50, at: 0, seconds: 30, axis: 5)
        try f.overlap(onlyMixed, start: 1_000, end: 4_000, axis: 8)
        try f.write { try $0.execute(sql: "UPDATE speaker_turn SET voice_cluster=99 WHERE batch_label='S2'") }
        let group = try XCTUnwrap(f.store.voiceGroups().first { $0.id == 48 })
        XCTAssertEqual(group.conversations.first?.clip?.start, 70_000)
        XCTAssertEqual(group.conversations.first?.text, "Only one voice")
        XCTAssertEqual(group.speaker.turnIDs, [clean], "the owner confirms the batch they heard")
        XCTAssertFalse(try f.store.voiceGroups().contains { $0.id == 50 })
        let scoped = try XCTUnwrap(f.store.voiceGroups(conversationID: conversation).first { $0.id == 50 })
        XCTAssertNil(scoped.conversations.first?.clip)
    }

    /// Several voices merged into one cluster are not asked as one person.
    func testClusterWhoseMembersAreDifferentVoicesIsNotQueued() throws {
        let f = try Fixture()
        for axis in 1...4 {
            let at = Int64(axis) * 1_000_000
            try f.conversation(at); try f.turn(60, at: at, axis: axis)
        }
        try f.conversation(0); try f.turn(61, at: 0, axis: 7)
        XCTAssertEqual(try f.store.voiceGroups().map(\.id), [61])
    }

    func testNP1AndNamedClustersAreExcludedShortVoicesFoldUsingSB5Rule() throws {
        let f = try Fixture()
        let first = try f.conversation(0)
        try f.turn(1, at: 0, seconds: 90, axis: 1)
        try f.turn(2, at: 0, seconds: 5, axis: 2)
        try f.turn(3, at: 0, seconds: 1, axis: 3)
        // #135: the library queue leaves short voices out; the recap's own review still lists them, marked short.
        var groups = try f.store.voiceGroups(conversationID: first)
        XCTAssertFalse(try XCTUnwrap(groups.first { $0.id == 2 }).isShort, "five percent is meaningful")
        XCTAssertTrue(try XCTUnwrap(groups.first { $0.id == 3 }).isShort)
        XCTAssertEqual(try f.store.voiceGroups().map(\.id), [1, 2], "a short voice is not queued in the library review")
        let second = try f.conversation(1_000_000)
        try f.turn(3, at: 1_000_000, seconds: 20, axis: 3)
        XCTAssertFalse(try XCTUnwrap(f.store.voiceGroups().first { $0.id == 3 }).isShort, "meaningful in any conversation keeps a group unfolded")
        groups = try f.store.voiceGroups()
        let edit = try f.store.suppress(try XCTUnwrap(groups.first { $0.id == 1 }).speaker, reason: .media)
        let dismissed = try f.store.suppress(try XCTUnwrap(groups.first { $0.id == 2 }).speaker, reason: nil)
        XCTAssertEqual(try f.store.voiceGroups().map(\.id), [3])
        XCTAssertEqual(try f.store.suppressedVoices().count, 2)
        try f.store.undoVoiceEdits([edit, dismissed])
        XCTAssertEqual(try f.store.voiceGroups().count, 3)
        let person = try f.person()
        try f.write { try $0.execute(sql: "UPDATE speaker_turn SET person_id=?,assignment='owner' WHERE voice_cluster=3 AND start_time>=1000000", arguments: [person]) }
        XCTAssertFalse(try f.store.voiceGroups(conversationID: second).contains { $0.id == 3 }, "named turns are not part of the unknown voice")
    }

    /// Audit: SPK1 "Not Nora" leaves the voice unknown ("Voice 48") in that recap while the rest of cluster 48
    /// stays Nora. The recap's "+N other voices" chip counts it, so its review, and Unknown voices, must list it.
    func testVoiceCorrectedToUnknownStaysReviewableWhileItsClusterIsNamedElsewhere() throws {
        let f = try Fixture()
        let first = try f.conversation(0)
        try f.conversation(1_000_000)
        let matched = try f.turn(48, at: 0, seconds: 40)
        let tagged = try f.turn(48, at: 1_000_000, seconds: 40)
        let nora = try f.person()
        // #142: the row plays (and the owner names) the newest conversation's clip; the older one matches automatically.
        let row = try XCTUnwrap(f.store.voiceGroups().first)
        XCTAssertEqual(row.speaker.turnIDs, [tagged])
        try f.store.assign(row.speaker, to: nora)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM speaker_turn WHERE id=\(matched) AND person_id=\(nora) AND assignment='auto'"), 1, "precondition: the other conversation matched")
        XCTAssertTrue(try f.store.voiceGroups().isEmpty)
        try f.store.notThem(try XCTUnwrap(f.store.speakers(conversationID: first).first { $0.personID == nora }))
        let unknown = try XCTUnwrap(f.store.speakers(conversationID: first).first { $0.personID == nil }, "the recap shows an unknown voice")
        XCTAssertEqual(unknown.clusters, [48])
        let groups = try f.store.voiceGroups(conversationID: first)
        XCTAssertEqual(groups.map(\.id), [48], "the chip's review lists the voice its header counts")
        XCTAssertEqual(groups.first?.conversations.map(\.id), [first], "Nora's conversations are not part of the unknown voice")
        XCTAssertEqual(groups.first?.seconds, 40)
        XCTAssertEqual(try f.store.voiceGroups().map(\.id), [48])
        let dan = try f.person("Dan")
        try f.store.assign([try XCTUnwrap(groups.first).speaker], to: dan)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM speaker_turn WHERE person_id=\(nora)"), 1, "naming it leaves Nora's turns alone")
        XCTAssertEqual(try f.count("SELECT person_id FROM speaker_turn WHERE id=\(tagged)"), Int(nora))
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM speaker_turn WHERE person_id=\(dan)"), 1)
        XCTAssertTrue(try f.store.voiceGroups().isEmpty)
    }

    func testSplitGivesEachConversationFreshNumbersDoesNotRejoinAndUndoRestores() throws {
        let f = try Fixture()
        let a = try f.conversation(0), b = try f.conversation(1_000_000), c = try f.conversation(2_000_000)
        let t1 = try f.turn(48, at: 0), t2 = try f.turn(48, at: 1_000_000)
        let t3 = try f.turn(48, at: 1_050_000), t4 = try f.turn(48, at: 2_000_000)
        let before = try f.snapshot()
        let change = try f.store.split(cluster: 48, conversations: [b, c])
        XCTAssertEqual(change.clusters, [t2: 48, t3: 48, t4: 48])
        XCTAssertEqual(try f.rows("SELECT voice_cluster FROM speaker_turn ORDER BY id").map { $0[0] as Int64 }, [48, 49, 49, 50])
        try f.write { try f.store.rematch($0) }
        XCTAssertEqual(try f.store.voiceGroups().count, 3, "existing numbers do not get clustered again")
        XCTAssertEqual(try f.store.voiceGroups(conversationID: a).first?.id, 48)
        try f.store.undo(change)
        XCTAssertEqual(try f.snapshot(), before)
        XCTAssertEqual(try f.store.voiceGroups().first?.conversations.count, 3)
        XCTAssertEqual(try f.count("SELECT voice_cluster FROM speaker_turn WHERE id=\(t1)"), 48)
    }

    func testNameThreeThenUndoRestoresAllVoiceTablesIncludingPrunedSamplesAndRejections() throws {
        let f = try Fixture()
        try f.conversation(0)
        for id in 1...3 { try f.turn(Int64(id), at: Int64(id) * 10_000, axis: id) }
        let person = try f.person()
        // Existing samples can be evicted by a batch; exact Undo must bring their IDs and bytes back.
        try f.write { db in
            try db.execute(sql: "INSERT INTO voice_profile(person_id,created_at,updated_at) VALUES(?,1,1)", arguments: [person])
            let profile = db.lastInsertedRowID
            var vector = [Float](repeating: 0, count: 256); vector[10] = 1
            try db.execute(sql: "INSERT INTO voice_sample(profile_id,kind,embedding,weight,created_at) VALUES(?,'tagged',?,1,1)", arguments: [profile, VoiceMath.encode(vector)])
            var negative = [Float](repeating: 0, count: 256); negative[1] = 1
            try db.execute(sql: "INSERT INTO voice_sample(profile_id,turn_id,kind,embedding,weight,created_at) VALUES(?,(SELECT MIN(id) FROM speaker_turn),'negative',?,1,1)", arguments: [profile, VoiceMath.encode(negative)])
            try db.execute(sql: "INSERT INTO voice_rejection(turn_id,person_id) SELECT id,? FROM speaker_turn", arguments: [person])
        }
        f.store.tuning.maxSamples = 1
        let before = try f.snapshot()
        let groups = try f.store.voiceGroups()
        f.trace.reset()
        let changes = try f.store.assign(groups.map(\.speaker), to: person)
        XCTAssertEqual(f.trace.rematches, 1)
        XCTAssertEqual(f.trace.begins, 1)
        XCTAssertEqual(changes.count, 3)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM speaker_turn WHERE assignment='owner'"), 3)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM voice_sample"), 1)
        f.trace.reset()
        try f.store.undo(changes)
        XCTAssertEqual(f.trace.rematches, 1)
        XCTAssertEqual(f.trace.begins, 1)
        XCTAssertEqual(try f.snapshot(), before)
        let newChanges = try f.store.assign(groups.map(\.speaker), toNewPersonNamed: "Jen")
        XCTAssertEqual(Set(newChanges.map(\.personID)).count, 1, "one picker creates one person for all three")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM person WHERE name='Jen'"), 1)
        try f.store.undo(newChanges)
        XCTAssertEqual(try f.snapshot(), before)
    }

    func testBatchNP1ThenUndoAndFailureAreAtomic() throws {
        let f = try Fixture()
        try f.conversation(0)
        try f.turn(1, at: 0, axis: 1); try f.turn(2, at: 30_000, axis: 2)
        let groups = try f.store.voiceGroups()
        let before = try f.snapshot()
        let edits = try f.store.suppress(groups.map(\.speaker), reason: .background)
        XCTAssertTrue(try f.store.voiceGroups().isEmpty)
        try f.store.undoVoiceEdits(edits)
        XCTAssertEqual(try f.snapshot(), before)
        let missing = ConversationSpeaker(number: 99, turnIDs: [-1], personID: nil, personName: nil, isOwner: false, assignment: .none, confidence: nil, seconds: 0, firstStart: 0)
        XCTAssertThrowsError(try f.store.assign([groups[0].speaker, missing], toNewPersonNamed: "Rollback"))
        XCTAssertEqual(try f.snapshot(), before)
    }

    func testBatchNamesTrainAcrossHistoriesAndRefreshEachConversationOnce() throws {
        let f = try QueueFixture()
        let first = try f.conversation([("Bring the plans", t0, t0 + 90_000)])
        let second = try f.conversation([("I can bring them", t0 + 1_000_000, t0 + 1_030_000)])
        let store = SpeakerStore(database: f.database, now: { f.now })
        store.processingEnabled = { true }; store.extractionSettings = { f.settings }
        try f.write { db in
            for (conversation, cluster, axis) in [(first, 1, 1), (first, 2, 2), (first, 3, 3), (second, 1, 1)] {
                let row = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT segment_id,start_time FROM transcript_chunk WHERE start_time*1000=(SELECT start_time FROM conversation WHERE id=?) LIMIT 1", arguments: [conversation]))
                let at = Int64((row["start_time"] as Double) * 1000) + Int64(cluster - 1) * 30_000, segment: Int64 = row["segment_id"]
                var vector = [Float](repeating: 0, count: 256); vector[1] = 1; vector[axis] += 0.08
                try db.execute(sql: "INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,embedding,loudness,voice_cluster) VALUES(?,?,?,?,'S1',?,-20,?)",
                               arguments: [segment, at, at + 30_000, at, VoiceMath.encode(vector), cluster])
            }
            try db.execute(sql: "UPDATE job SET state='done'")
            // #135: the library queue offers only voices with a clip to play, so the fixture's audio needs a file.
            try db.execute(sql: "UPDATE segment SET audio_path='fixture.opuslog' WHERE audio_path IS NULL")
        }
        let before = try f.rows("SELECT transcript_rev FROM conversation ORDER BY id").map { $0[0] as Int }
        let groups = try store.voiceGroups()
        XCTAssertEqual(groups.count, 3, "each named cluster is one review row")
        let changes = try store.assign(groups.map(\.speaker), toNewPersonNamed: "Nora")
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM speaker_turn WHERE assignment='owner'"), 3)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM voice_sample WHERE kind='tagged'"), 3)
        // PPL3 names only the selected turns; the other history is recognized by rematch, which COST1 keeps local (no paid refresh).
        XCTAssertEqual(try f.rows("SELECT transcript_rev FROM conversation ORDER BY id").map { $0[0] as Int }, before, "v2 step 9: naming never advances a published recap")
        XCTAssertEqual(try f.desired(first).count, 0, "v2 step 9: naming records an update hint instead of buying extraction")
        XCTAssertEqual(try f.desired(second).count, 0, "A rematch side effect in another conversation must not buy work")
        try store.undo(changes)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM speaker_turn WHERE person_id IS NOT NULL"), 0)
        XCTAssertEqual(try f.count("SELECT COUNT(*) FROM voice_sample"), 0)
    }

    @MainActor func testNameThreeUsesOneNP1ToastAndUndoInOneStep() async throws {
        let f = try Fixture()
        try f.conversation(0)
        for id in 1...3 { try f.turn(Int64(id), at: Int64(id) * 10_000, axis: id) }
        let before = try f.snapshot()
        let model = UnknownVoicesModel(store: f.store)
        await model.reload()
        await model.name(model.groups, newName: "Nora")
        XCTAssertEqual(model.toasts.current?.title, "3 voices are now Nora")
        XCTAssertTrue(model.groups.isEmpty)
        await (try XCTUnwrap(model.toasts.current?.undo))()
        XCTAssertEqual(try f.snapshot(), before)
        XCTAssertEqual(model.groups.count, 3)
        model.toasts.dismiss()
    }

    /// The TV review keeps a voice (with its Undo and "Name…") after ✕; the page only drops it on the next reload.
    @MainActor func testKeepingATVVoiceSavesAtOnceButOnlyLeavesTheGroupOnReload() async throws {
        let f = try Fixture()
        try f.conversation(0)
        try f.turn(1, at: 10_000, axis: 9)
        try f.write { db in
            try db.execute(sql: "INSERT INTO voice_profile(kind,reason,created_at,updated_at) VALUES('non_person','media',1,1)")
            var vector = [Float](repeating: 0, count: 256); vector[9] = 1
            try db.execute(sql: "INSERT INTO voice_sample(profile_id,kind,embedding,weight,created_at) VALUES(?,'tagged',?,1,1)",
                           arguments: [db.lastInsertedRowID, VoiceMath.encode(vector)])
        }
        let model = UnknownVoicesModel(store: f.store)
        await model.reload()
        let group = try XCTUnwrap(model.groups.first)
        XCTAssertTrue(model.backlog.media.contains(group.id))
        await model.keep(group, asPerson: true)
        XCTAssertTrue(model.backlog.media.contains(group.id), "the open review still lists it, so its Undo can be used")
        await model.reload()
        XCTAssertFalse(model.backlog.media.contains(group.id), "the keep was saved at once")
        await model.keep(group, asPerson: false)
        await model.reload()
        XCTAssertTrue(model.backlog.media.contains(group.id))
    }
}
