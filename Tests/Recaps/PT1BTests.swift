import XCTest
import GRDB
@testable import Recap

/// PT1b: fixing conversations (combine any two, separate at a line, separate again, Not a conversation),
/// each with Undo; R58 Updating; hidden conversations out of topics (TRV1: Ask reads them, marked hidden); and voice tagging that
/// reaches DZ1's tag/correct (so the voice model learns) with Undo.
final class PT1BOperationsTests: XCTestCase {
    private func operations(_ f: QueueFixture) -> ConversationOperations {
        ConversationOperations(store: f.store, settings: { f.settings }, now: { f.now })
    }
    private func spans(_ f: QueueFixture) throws -> [[Int64]] { try f.store.conversations().map { [$0.startTime, $0.endTime] } }

    func testCombineAnyBridgesAHardGapAndUndoSeparatesAgain() throws {
        let f = try QueueFixture()
        let first = try f.conversation([("Me: the club call", t0, t0 + 10_000)])
        let second = try f.conversation([("Me: one more thing about Thursday", t0 + 190_000, t0 + 200_000)])
        XCTAssertEqual(try spans(f).count, 2)
        let op = operations(f)
        let token = try op.combineAny(second, first)
        XCTAssertEqual(try spans(f), [[t0, t0 + 200_000]], "R34 gap bridged by the owner's combine")
        let joins = try op.joins(start: t0, end: t0 + 200_000)
        XCTAssertEqual(joins.map(\.at), [t0 + 190_000])
        XCTAssertEqual(joins.first?.token, token)
        // The combine survives a full rebuild (a later drain).
        try f.builder.rebuildAll()
        XCTAssertEqual(try spans(f).count, 1)
        try op.separateAgain(try XCTUnwrap(joins.first))
        XCTAssertEqual(try spans(f), [[t0, t0 + 10_000], [t0 + 190_000, t0 + 200_000]])
        XCTAssertEqual(try f.store.conversations().map(\.id), [first, second], "Undo revives the right-hand conversation")
        XCTAssertTrue(try op.joins(start: t0, end: t0 + 200_000).isEmpty)
    }

    func testCombineAnyOfTwoNonNeighboursTakesTheOneBetweenAndUndoRestoresThree() throws {
        let f = try QueueFixture()
        _ = try f.conversation([("a", t0, t0 + 10_000)])
        _ = try f.conversation([("b", t0 + 200_000, t0 + 210_000)])
        let third = try f.conversation([("c", t0 + 400_000, t0 + 410_000)])
        let first = try XCTUnwrap(f.store.conversations().first).id
        let op = operations(f)
        let token = try op.combineAny(first, third)
        XCTAssertEqual(try spans(f), [[t0, t0 + 410_000]])
        try op.undo(token)
        XCTAssertEqual(try spans(f).count, 3)
        XCTAssertThrowsError(try op.combineAny(first, first))
    }

    /// Catches Combine showing "Combined" across a pendant New Conversation tap while the two cards stayed apart:
    /// the owner's Combine wins over the tap (R173), and its Undo brings the tap's boundary back (R50).
    func testCombineAnyJoinsAcrossAPendantNewConversationTapAndUndoSeparatesAgain() throws {
        let f = try QueueFixture()
        let first = try f.conversation([("Me: the club call", t0, t0 + 10_000)])
        try f.write { try $0.execute(sql: "INSERT INTO conversation_separation(uid,at_time) VALUES('pendant-tap',?)", arguments: [t0 + 15_000]) }
        let second = try f.conversation([("Me: one more thing about Thursday", t0 + 20_000, t0 + 30_000)])
        XCTAssertEqual(try spans(f), [[t0, t0 + 10_000], [t0 + 20_000, t0 + 30_000]], "R50: the tap starts a new conversation")
        let op = operations(f)
        let token = try op.combineAny(first, second)
        XCTAssertEqual(try spans(f), [[t0, t0 + 30_000]], "the owner's Combine wins over the tap")
        try f.builder.rebuildAll()
        XCTAssertEqual(try spans(f).count, 1, "and survives a full rebuild")
        try op.undo(token)
        XCTAssertEqual(try spans(f), [[t0, t0 + 10_000], [t0 + 20_000, t0 + 30_000]])
    }

    func testSeparateAtTheTappedLineAndUndo() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("one", t0, t0 + 10_000), ("two", t0 + 20_000, t0 + 30_000), ("three", t0 + 40_000, t0 + 50_000)])
        let op = operations(f)
        let token = try op.separate(id, atTime: t0 + 40_000)
        XCTAssertEqual(try spans(f), [[t0, t0 + 30_000], [t0 + 40_000, t0 + 50_000]])
        try op.undo(token)
        XCTAssertEqual(try spans(f), [[t0, t0 + 50_000]])
        XCTAssertThrowsError(try op.separate(id, atTime: t0 + 90_000))
    }

    func testUpdatingShowsAfterCombineUntilTheNewSummaryArrives() throws {
        let f = try QueueFixture()
        let first = try f.conversation([("Me: the club call", t0, t0 + 10_000)])
        let second = try f.conversation([("Me: a jar for the lab", t0 + 190_000, t0 + 200_000)])
        try f.extract(first, extraction(items: [])); try f.extract(second, extraction(items: []))
        let repository = try TranscriptRepository(database: f.database, root: FileManager.default.temporaryDirectory)
        XCTAssertFalse(try repository.recapSnapshot().conversations.contains(where: \.isUpdating), "A plain closed recap is never Updating")
        let token = try operations(f).combineAny(first, second)
        let combined = try XCTUnwrap(repository.recapSnapshot().conversations.first)
        XCTAssertTrue(combined.isUpdating, "R58: title and summary are being made again")
        XCTAssertEqual(combined.accessibilityLabel.components(separatedBy: ", ").first, "Updating")
        try f.extract(try XCTUnwrap(f.store.conversations().first).id, extraction(title: "Club and the lab", items: []))
        XCTAssertFalse(try XCTUnwrap(repository.recapSnapshot().conversations.first).isUpdating)
        try operations(f).undo(token)
        XCTAssertEqual(try repository.recapSnapshot().conversations.count, 2)
    }

    func testNotAConversationLeavesRecapsAndTopicsAskMarksItAndUndoBringsItBack() throws {
        let f = try AskToolFixture(); var state = AskTools.State()
        func list(_ what: String) throws -> [[String: Any]] {
            try XCTUnwrap(try f.call("list", ["what": what, "query": "", "from": "", "to": "", "person_id": "", "topic_id": "", "collection_id": "", "place_id": "", "page": ""], state: &state)[what] as? [[String: Any]])
        }
        func searchHits() throws -> [[String: Any]] {
            try XCTUnwrap(try f.call("search", ["query": "banana", "kinds": [], "from": "", "to": "", "page": ""], state: &state)["hits"] as? [[String: Any]])
        }
        let shownConversations = try list("conversations").count
        XCTAssertGreaterThan(shownConversations, 0)
        let deck = try XCTUnwrap(try list("topics").first { $0["title"] as? String == "Deck" })
        XCTAssertEqual(deck["conversations"] as? Int64, 1)
        let hits = try searchHits().count
        let id = try f.read { try Int64.fetchOne($0, sql: "SELECT id FROM conversation WHERE import_id IS NULL ORDER BY id LIMIT 1") }
        let conversation = try XCTUnwrap(id)
        let op = ConversationOperations(store: ProcessingStore(database: f.database))
        let token = try op.markNotConversation(conversation)
        // TRV1: Ask still reads hidden results and marks them hidden; Topics leaves them out.
        let listed = try list("conversations")
        XCTAssertEqual(listed.count, shownConversations, "Ask still sees it")
        XCTAssertEqual(listed.first { "\($0["id"] ?? "")" == "\(conversation)" }?["hidden"] as? Int, 1, "marked hidden for Ask")
        XCTAssertEqual(try list("topics").first { $0["title"] as? String == "Deck" }?["conversations"] as? Int64, 0, "out of topics")
        let own = try searchHits().filter { ($0["conversation_id"]).map { "\($0)" } == "\(conversation)" }
        XCTAssertTrue(own.allSatisfy { $0["hidden"] as? Bool == true }, "its hits are marked hidden")
        XCTAssertEqual(try searchHits().count, hits)
        XCTAssertGreaterThan(try f.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM transcript_chunk") ?? 0 }, 0, "audio and words stay")
        XCTAssertEqual(ConversationGrouping.visible([RecapConversation(id: "x", startMilliseconds: 0, endMilliseconds: 1, lines: [], isAmbient: true)]).count, 0, "out of Recaps")
        // This Ask fixture's conversation rows are hand-made (not built from its chunks), so CS1's Undo, which
        // rebuilds from chunks, would regroup them; "Show in Recaps" is the same restore without the rebuild.
        // Undo itself is covered on chunk-built conversations in testRollupsLeaveHiddenConversationsOut.
        _ = token
        try op.markNotConversation(conversation, false)
        XCTAssertEqual(try list("conversations").count, shownConversations)
        XCTAssertEqual(try list("topics").first { $0["title"] as? String == "Deck" }?["conversations"] as? Int64, 1)
    }

    func testRollupsLeaveHiddenConversationsOut() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("TV: tonight's forecast", t0, t0 + 10_000)])
        XCTAssertEqual(try RollupStore(store: f.store).conversations(scope: "2026-11-11").count, 1)
        let token = try operations(f).markNotConversation(id)
        XCTAssertEqual(try RollupStore(store: f.store).conversations(scope: "2026-11-11").count, 0)
        try operations(f).undo(token)
        XCTAssertEqual(try RollupStore(store: f.store).conversations(scope: "2026-11-11").count, 1)
    }
}

final class PT1BVoiceTests: XCTestCase {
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
        /// Two voices, 12 s each, one batch.
        @discardableResult
        func batch(segment: Int64, at start: Int64, _ voices: [[Float]]) throws -> [Int64] {
            let turns = voices.enumerated().map { index, vector in
                SpeakerStore.NewTurn(start: start + Int64(index) * 12_000, end: start + Int64(index + 1) * 12_000, label: "S\(index + 1)", embedding: vector, loudness: -20)
            }
            return try store.commit(segmentID: segment, batchStart: start, turns: turns, through: start + Int64(voices.count) * 12_000, expectedForgetRevision: 0)
        }
        func speaker(_ conversation: Int64, containing turn: Int64) throws -> ConversationSpeaker {
            try XCTUnwrap(try store.speakers(conversationID: conversation).first { $0.turnIDs.contains(turn) })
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

    func testLabelsStylesAndRunStarts() {
        let named = ConversationSpeaker(number: 1, turnIDs: [1], personID: 3, personName: "Dan", isOwner: false, assignment: .owner, confidence: 1, seconds: 1, firstStart: 0)
        let unsure = ConversationSpeaker(number: 2, turnIDs: [2], personID: 4, personName: "Marcus", isOwner: false, assignment: .auto, confidence: 0.65, seconds: 1, firstStart: 0)
        let sure = ConversationSpeaker(number: 2, turnIDs: [2], personID: 4, personName: "Marcus", isOwner: false, assignment: .auto, confidence: 0.9, seconds: 1, firstStart: 0)
        let unknown = ConversationSpeaker(number: 3, turnIDs: [3], personID: nil, personName: nil, isOwner: false, assignment: .none, confidence: nil, seconds: 1, firstStart: 0)
        XCTAssertEqual(VoiceLabels.style(named), .named); XCTAssertEqual(VoiceLabels.text(named), "Dan")
        XCTAssertEqual(VoiceLabels.style(unsure), .unsure); XCTAssertEqual(VoiceLabels.text(unsure), "Marcus?")
        XCTAssertEqual(VoiceLabels.style(sure), .named)
        XCTAssertEqual(VoiceLabels.style(unknown), .unnamed); XCTAssertEqual(VoiceLabels.text(unknown), "Speaker 3")
        let lines = (1...4).map { TranscriptChunk(id: Int64($0), segmentID: 1, start: Double($0), end: Double($0) + 0.5, text: "l\($0)", audioPath: "") }
        XCTAssertEqual(VoiceLabels.runStarts(lines: lines, numbers: [1: 1, 2: 1, 3: 2, 4: 1]), [1, 3, 4])
    }

    func testTagAnUnknownVoiceLabelsItHereAndInEarlierConversationsAndUndoTakesItBack() throws {
        let f = try makeFixture()
        let s1 = try f.segment(), s2 = try f.segment()
        // An earlier conversation, then today's, with the same unknown voice in both.
        let earlier = try f.batch(segment: s1, at: 0, [vector(0), vector(5)])
        let today = try f.batch(segment: s2, at: 100_000, [vector(0, toward: 1, cosine: 0.95), vector(9)])
        let earlierID = try f.conversation(start: 0, end: 24_000), todayID = try f.conversation(start: 100_000, end: 124_000)
        let unknown = try f.speaker(todayID, containing: today[0])
        XCTAssertNil(unknown.personID)
        let change = try f.store.assign(unknown, toNewPersonNamed: "Sarah")
        XCTAssertEqual(try f.speaker(todayID, containing: today[0]).label, "Sarah")
        XCTAssertEqual(try f.speaker(earlierID, containing: earlier[0]).label, "Sarah", "backfill: earlier conversations learn the name")
        // Earlier audio keeps its automatic provenance; only the selected clip is owner-confirmed.
        XCTAssertEqual(try f.speaker(earlierID, containing: earlier[0]).assignment, .auto)
        try f.store.undo(change)
        XCTAssertNil(try f.speaker(todayID, containing: today[0]).personID)
        XCTAssertNil(try f.speaker(earlierID, containing: earlier[0]).personID)
        XCTAssertEqual(try f.count("SELECT count(*) FROM person WHERE name='Sarah'"), 0, "Undo removes the person the tag made")
    }

    @MainActor
    func testCorrectionFromTheSheetReachesDZ1CorrectAndUndoRestoresTheMatch() async throws {
        let f = try makeFixture()
        let dan = try f.person("Dan"), ray = try f.person("Ray")
        let s1 = try f.segment(), s2 = try f.segment()
        let first = try f.batch(segment: s1, at: 0, [vector(0), vector(5)])
        try f.store.tag(try f.speaker(try f.conversation(start: 0, end: 24_000), containing: first[0]), as: dan)
        let second = try f.batch(segment: s2, at: 100_000, [vector(0, toward: 1, cosine: 0.7), vector(9)])
        let conversation = try f.conversation(start: 100_000, end: 124_000)
        let wrong = try f.speaker(conversation, containing: second[0])
        XCTAssertEqual(wrong.personID, dan); XCTAssertEqual(wrong.assignment, .auto)
        XCTAssertEqual(VoiceLabels.text(wrong), "Dan?", "an unsure match shows as Name?")

        // The UI path: the speakers model the recap's "Who is this?" sheet calls.
        let toasts = FixToasts()
        let model = RecapSpeakers(toasts: toasts)
        let line = TranscriptChunk(id: 1, segmentID: s2, start: 100, end: 110, text: "I can bring the mixer", audioPath: "")
        model.configure(store: f.store, conversation: RecapConversation(id: "c", startMilliseconds: 100_000, endMilliseconds: 124_000, lines: [line], conversationID: conversation))
        await model.reload()
        XCTAssertEqual(model.speaker(for: line)?.personID, dan)
        let person = try XCTUnwrap(model.people.first { $0.id == ray })
        await model.assign(try XCTUnwrap(model.speaker(for: line)), to: person)

        // DZ1's correct(): Dan is rejected for these turns and learns them as a counter-example; Ray is enrolled.
        XCTAssertEqual(try f.count("SELECT count(*) FROM voice_rejection WHERE person_id=? AND turn_id=?", [dan, second[0]]), 1)
        XCTAssertEqual(try f.count("SELECT count(*) FROM voice_sample v JOIN voice_profile p ON p.id=v.profile_id WHERE p.person_id=? AND v.kind='negative'", [dan]), 1)
        XCTAssertEqual(try f.count("SELECT count(*) FROM voice_sample v JOIN voice_profile p ON p.id=v.profile_id WHERE p.person_id=? AND v.kind='tagged'", [ray]), 1)
        XCTAssertEqual(model.speaker(for: line)?.personID, ray)
        XCTAssertEqual(toasts.current?.title, "Changed to Ray")
        XCTAssertEqual(toasts.current?.detail, "Recap learns from this")
        XCTAssertNotNil(model.justNamed)

        // Undo from the toast puts the match back.
        let undo = try XCTUnwrap(toasts.current?.undo)
        await undo()
        XCTAssertEqual(try f.count("SELECT count(*) FROM voice_rejection WHERE person_id=?", [dan]), 0)
        XCTAssertEqual(try f.count("SELECT count(*) FROM voice_sample v JOIN voice_profile p ON p.id=v.profile_id WHERE p.person_id=? AND v.kind='negative'", [dan]), 0)
        XCTAssertEqual(model.speaker(for: line)?.personID, dan)
    }

    func testVoicePageClipsRemoveAndForget() throws {
        let f = try makeFixture()
        let dan = try f.person("Dan")
        let s1 = try f.segment()
        let first = try f.batch(segment: s1, at: 0, [vector(0), vector(5)])
        try f.store.tag(try f.speaker(try f.conversation(start: 0, end: 24_000), containing: first[0]), as: dan)
        let clips = try f.store.voiceClips(personID: dan)
        XCTAssertEqual(clips.map(\.turnID), [first[0]])
        XCTAssertEqual(clips.first?.clip.end, 8_000, "8 s clip")
        XCTAssertEqual(try f.store.clips(for: f.speaker(try f.conversation(start: 0, end: 24_000), containing: first[0])).count, 1)
        try f.store.removeClip(turnID: first[0], personID: dan)
        XCTAssertTrue(try f.store.voiceClips(personID: dan).isEmpty)
        XCTAssertEqual(try f.count("SELECT count(*) FROM voice_rejection WHERE person_id=? AND turn_id=?", [dan, first[0]]), 1, "removal goes through correct()")
        try f.store.tag(try f.speaker(try f.conversation(start: 0, end: 24_000), containing: first[0]), as: dan)
        XCTAssertEqual(try f.store.profile(personID: dan)?.samples, 1)
        try f.store.forgetVoice(personID: dan)
        XCTAssertNil(try f.store.profile(personID: dan))
    }
}

@MainActor
final class PT1BFixerTests: XCTestCase {
    func testEachFixShowsUndoAndUndoUsesItsToken() async throws {
        var undone: [Int64] = [], combined: [(Int64, Int64)] = [], separated: [(Int64, Int64)] = [], hidden: [(Int64, Bool)] = []
        let actions = ConversationFixer.Actions(
            combine: { combined.append(($0, $1)); return .init(id: 11) },
            separate: { separated.append(($0, $1)); return .init(id: 12) },
            markNotConversation: { hidden.append(($0, $1)); return .init(id: 13) },
            undo: { undone.append($0.id) },
            joins: { _, _ in [ConversationOperations.Join(token: .init(id: 14), at: 5)] })
        let toasts = FixToasts()
        let fixer = ConversationFixer(actions: actions, toasts: toasts)
        let line = TranscriptChunk(id: 9, segmentID: 1, start: 4.5, end: 5, text: "x", audioPath: "")
        let a = RecapConversation(id: "a", startMilliseconds: 0, endMilliseconds: 10, lines: [line], conversationID: 1)
        let b = RecapConversation(id: "b", startMilliseconds: 20, endMilliseconds: 30, lines: [], conversationID: 2)
        await fixer.combine(a, with: b)
        XCTAssertEqual(toasts.current?.title, "Combined"); XCTAssertEqual(combined.first?.0, 1); XCTAssertEqual(combined.first?.1, 2)
        await toasts.current?.undo?()
        await fixer.separate(a, at: line)
        XCTAssertEqual(toasts.current?.title, "Separated in two"); XCTAssertEqual(separated.first?.1, 4_500)
        await toasts.current?.undo?()
        await fixer.markNotConversation(a)
        XCTAssertEqual(toasts.current?.title, "Hidden from Recaps"); XCTAssertEqual(hidden.first?.1, true)
        await toasts.current?.undo?()
        XCTAssertEqual(undone, [11, 12, 13])
        let joins = await fixer.joins(of: a)
        await fixer.separateAgain(try XCTUnwrap(joins.first))
        XCTAssertEqual(undone.last, 14); XCTAssertEqual(toasts.current?.title, "Separated again")
        XCTAssertTrue(CombineCandidates.list(for: a, in: [a, b, RecapConversation(id: "i", startMilliseconds: 0, endMilliseconds: 1, lines: [], importID: 3, conversationID: 3)]).map(\.id) == ["b"],
                      "any other pendant conversation; imports never")
        var hiddenCard = RecapConversation(id: "h", startMilliseconds: 0, endMilliseconds: 1, lines: [], conversationID: 4); hiddenCard.isAmbient = true
        XCTAssertFalse(CombineCandidates.list(for: a, in: [a, b, hiddenCard]).contains { $0.id == "h" }, "hidden recordings are not offered, as on Home")
    }

    func testSelectCombineIsOneCombineFromTheEarliestToTheLatest() async throws {
        var combined: [(Int64, Int64)] = []
        let actions = ConversationFixer.Actions(
            combine: { combined.append(($0, $1)); return .init(id: 21) },
            separate: { _, _ in .init(id: 0) }, markNotConversation: { _, _ in .init(id: 0) },
            undo: { _ in }, joins: { _, _ in [] })
        let toasts = FixToasts()
        let fixer = ConversationFixer(actions: actions, toasts: toasts)
        let a = RecapConversation(id: "a", startMilliseconds: 0, endMilliseconds: 10, lines: [], conversationID: 1)
        let b = RecapConversation(id: "b", startMilliseconds: 20, endMilliseconds: 30, lines: [], conversationID: 2)
        let c = RecapConversation(id: "c", startMilliseconds: 40, endMilliseconds: 50, lines: [], conversationID: 3)
        await fixer.combine([c, a, b])
        XCTAssertEqual(combined.count, 1, "three conversations, one combine, one recap write")
        XCTAssertEqual(combined.first?.0, 1); XCTAssertEqual(combined.first?.1, 3)
        XCTAssertEqual(toasts.current?.title, "Combined"); XCTAssertNotNil(toasts.current?.undo)
        await fixer.combine([a])
        XCTAssertEqual(combined.count, 1, "one conversation is not a combine")

        XCTAssertEqual(CombineSelection.message([a, b, c], listed: [a, b, c]), "They become one conversation with one recap. You can undo.")
        XCTAssertEqual(CombineSelection.between([a, c], listed: [a, b, c]).map(\.id), ["b"], "an unchecked one between them joins too")
        XCTAssertTrue(CombineSelection.message([a, c], listed: [a, b, c]).contains("is between them and joins too"))
        let note = RecapConversation(id: "n", startMilliseconds: 30, endMilliseconds: 31, lines: [], importID: 5, conversationID: 5)
        XCTAssertTrue(CombineSelection.between([a, b, c], listed: [a, note, b, c]).isEmpty, "an import between them stays apart, so it is not named")
    }

    /// SEP3: two cuts in one Separate are one operation (one rebuild, each part's recap written once) and one Undo.
    func testSeveralCutsAreOneSeparateAndOneUndo() async throws {
        var together: [(Int64, [Int64])] = [], undoneTogether: [[Int64]] = [], single = 0
        var actions = ConversationFixer.Actions(
            combine: { _, _ in .init(id: 0) },
            separate: { _, _ in single += 1; return .init(id: 0) },
            markNotConversation: { _, _ in .init(id: 0) },
            undo: { _ in XCTFail("undone one at a time") }, joins: { _, _ in [] })
        actions.separateAll = { id, points in together.append((id, points)); return [.init(id: 31), .init(id: 32)] }
        actions.undoAll = { tokens in undoneTogether.append(tokens.map(\.id)) }
        let toasts = FixToasts()
        let fixer = ConversationFixer(actions: actions, toasts: toasts)
        let first = TranscriptChunk(id: 1, segmentID: 1, start: 1, end: 2, text: "a", audioPath: "")
        let studio = TranscriptChunk(id: 2, segmentID: 1, start: 720, end: 728, text: "b", audioPath: "")
        let home = TranscriptChunk(id: 3, segmentID: 1, start: 2_100, end: 2_112, text: "c", audioPath: "")
        let workshop = RecapConversation(id: "m", startMilliseconds: 0, endMilliseconds: 2_880_000, lines: [first, studio, home], conversationID: 7)
        await fixer.separate(workshop, at: [home, studio])
        XCTAssertEqual(single, 0)
        XCTAssertEqual(together.count, 1); XCTAssertEqual(together.first?.0, 7); XCTAssertEqual(together.first?.1, [720_000, 2_100_000])
        XCTAssertEqual(toasts.current?.title, "Separated into 3")
        await toasts.current?.undo?()
        XCTAssertEqual(undoneTogether, [[31, 32]])
    }
}
