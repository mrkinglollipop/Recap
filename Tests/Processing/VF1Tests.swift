import GRDB
import XCTest
@testable import Recap

/// VF1, "names later": a first recap still waits up to 30 minutes for the phone to say who spoke (`SpeakerHold`); a person
/// it could still not name reads "someone", and the name fills in when the voice is matched, with no second recap bought.
final class VF1Tests: XCTestCase {
    // SPL2 joins parts under three minutes; these tests check other split mechanics with seconds-long parts.
    private var savedShortPart: Int64 = 0
    override func setUp() { super.setUp(); savedShortPart = ConversationOperations.shortPart; ConversationOperations.shortPart = 0 }
    override func tearDown() { ConversationOperations.shortPart = savedShortPart; super.tearDown() }

    private let source = ExtractionSource(segmentID: 1, startTime: t0, endTime: t0 + 60_000, quote: "I can cover the banner")
    private var map: [String: ExtractionSource] { ["c1": source] }
    private var token: String { "{voice:1:\(t0):\(t0 + 60_000)}" }

    private func gist(_ f: QueueFixture, _ id: Int64) throws -> String? {
        try f.database.queue.read {
            try String.fetchOne($0, sql: "SELECT json_extract(body,'$.gist') FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(id)])
        }
    }
    /// The fixture's segment as pendant audio, transcribed through `transcribed` and diarized through `diarized`.
    private func audio(_ f: QueueFixture, transcribed: Int64, diarized: Int64) throws {
        try f.write { db in
            try db.execute(sql: "UPDATE segment SET audio_path='audio/vf1.rcap', start_time=? WHERE id=1", arguments: [Double(t0) / 1000])
            try db.execute(sql: "INSERT OR IGNORE INTO transcription_progress(segment_id) VALUES(1)")
            try db.execute(sql: "UPDATE transcription_progress SET consumed_through_ms=? WHERE segment_id=1", arguments: [transcribed])
            try db.execute(sql: "INSERT INTO diarization_progress(segment_id,through_ms) VALUES(1,?) ON CONFLICT(segment_id) DO UPDATE SET through_ms=excluded.through_ms",
                           arguments: [diarized])
        }
    }
    @discardableResult
    private func turn(_ db: Database, _ start: Int64, _ end: Int64, label: String, person: Int64?) throws -> Int64 {
        try db.execute(sql: """
            INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,person_id,assignment,confidence) VALUES(1,?,?,?,?,?,?,?)
            """, arguments: [start, end, t0, label, person, person == nil ? "none" : "owner", person == nil ? nil : 1.0])
        return db.lastInsertedRowID
    }
    /// A first recap whose wait for speaker labels runs out: held at its first look, sent at the limit, and applied.
    private func extractAfterTheWait(_ f: QueueFixture, _ id: Int64, _ reply: String) throws {
        let job = try XCTUnwrap(try f.desired(id).first { $0.state == "queued" })
        XCTAssertNil(try f.queue.prepare(jobID: job.id, gate: { true }), "the recap waits for the voices first")
        f.now += SpeakerHold.limit
        let prepared = try XCTUnwrap(try f.queue.prepare(jobID: job.id, gate: { true }), "the wait ran out: the recap goes out")
        XCTAssertEqual(try f.respond(prepared, reply), .received)
        try f.queue.applyReady()
    }
    private func person(_ db: Database, _ name: String) throws -> Int64 {
        try db.execute(sql: "INSERT INTO person(name,owner_named) VALUES(?,1)", arguments: [name])
        return db.lastInsertedRowID
    }

    // MARK: Tokens

    func testALineTokenIsStoredAsSomeoneWithATemplate() throws {
        let split = VoiceFill.split("{c1} offered to cover the banner if you file the permit.", sourceMap: map)
        XCTAssertEqual(split.plain, "Someone offered to cover the banner if you file the permit.")
        let template = try XCTUnwrap(split.template)
        XCTAssertEqual(template, "\(token) offered to cover the banner if you file the permit.")
        XCTAssertEqual(VoiceFill.render(template) { _ in .person(id: 7, name: "Maya") }, "Maya offered to cover the banner if you file the permit.")
        XCTAssertEqual(VoiceFill.render(template) { _ in .owner }, "You offered to cover the banner if you file the permit.")
        XCTAssertEqual(VoiceFill.split("The banner is for {c1}.", sourceMap: map).plain, "The banner is for someone.")
        XCTAssertEqual(VoiceFill.split("Done. **{c1}** pays.", sourceMap: map).plain, "Done. **Someone** pays.")
        XCTAssertEqual(VoiceFill.soleVoice(template), token)
        XCTAssertNil(VoiceFill.soleVoice(template + " Ask {voice:1:1:2} too."), "two voices: no single follow-up owner")
    }

    func testOnlyALineOfThisRequestBecomesAVoice() {
        let unknown = VoiceFill.split("{c9} said no.", sourceMap: map)
        XCTAssertEqual(unknown.plain, "Someone said no.")
        XCTAssertNil(unknown.template)
        let forged = VoiceFill.split("Ask {voice:5:1:2} first.", sourceMap: map)
        XCTAssertEqual(forged.plain, "Ask someone first.", "a stored-looking token in a reply is never trusted")
        XCTAssertNil(forged.template)
        XCTAssertEqual(VoiceFill.split("Call {c1", sourceMap: map).plain, "Call someone", "a token cut off by a length limit")
        XCTAssertEqual(VoiceFill.plain("Banner for {c1} and {voice:1:2:3}"), "Banner for someone and someone")
        XCTAssertFalse(VoiceFill.containsToken("{config} is fine"))
    }

    /// Review of c7d7fb8: no form of a line token the model gets wrong reaches stored text.
    func testAMalformedLineTokenNeverShows() throws {
        let upper = VoiceFill.split("{C1} offered to cover it.", sourceMap: map)
        XCTAssertEqual(upper.plain, "Someone offered to cover it.")
        XCTAssertEqual(upper.template, "\(token) offered to cover it.", "a capital C or spaces still name the line")
        XCTAssertEqual(VoiceFill.split("Ask { c1 } first.", sourceMap: map).template, "Ask \(token) first.")
        XCTAssertEqual(VoiceFill.split("{c1, c2} agreed.", sourceMap: map).plain, "Someone agreed.", "several lines in one")
        XCTAssertEqual(VoiceFill.split("{c1 and c2} agreed.", sourceMap: map).plain, "Someone agreed.")
        XCTAssertEqual(VoiceFill.split("Then {c1 said yes.", sourceMap: map).plain, "Then someone said yes.", "never closed")
        XCTAssertEqual(VoiceFill.split("The banner went to {c", sourceMap: map).plain, "The banner went to someone", "cut right after {c")
        XCTAssertEqual(VoiceFill.split("Ask {voice:12:", sourceMap: map).plain, "Ask someone", "a cut stored-looking token")
        XCTAssertEqual(VoiceFill.plain("{C1}'s list"), "Someone's list")
        XCTAssertEqual(VoiceFill.plain("Notes for {c1, c2}"), "Notes for someone")
        XCTAssertEqual(VoiceFill.plain("Use {config} here"), "Use {config} here")

        let json = """
            {"title":"Banner","gist":"Leo files the permit.","classification":"conversation","continues_previous":false,"looks_like_two":false,
             "split_at_line":0,"topic_shift":false,"people":[],"threads":[],"items":[{"evidence":"I can cover the banner","kind":"promise",
             "text":"Leo files the permit","direction":"none","person_ref":"","due_date":"","thread_ref":"","chunks":["c1"],"confidence":"high",
             "same_as":"","label":"","subpoints":[]}],"sections":[{"heading":"{C1}'s jobs","items":[1]}]}
            """
        let result = try ExtractionValidator().validate(Data(json.utf8), sourceMap: map, people: [], threads: [], existingPeople: [])
        XCTAssertEqual(result.sections.map { $0.heading }, ["Someone's jobs"], "a section heading never shows a token")
    }

    func testValidatorKeepsTokensOnlyInTheGistAndItemText() throws {
        let json = """
            {"title":"{c1} covers the banner","gist":"{c1} offered to cover the banner.","classification":"conversation","continues_previous":false,
             "looks_like_two":false,"split_at_line":0,"topic_shift":false,"people":[{"ref":"np1","name":"{c1}"}],"threads":[],
             "items":[{"evidence":"I can cover the banner","kind":"promise","text":"{c1} will order the banner by Friday","direction":"owed_to_me",
               "person_ref":"","due_date":"","thread_ref":"","chunks":["c1"],"confidence":"high","same_as":"","label":"{c1}",
               "subpoints":["Ask {c1} about the price"]}],"sections":[]}
            """
        let result = try ExtractionValidator().validate(Data(json.utf8), sourceMap: map, people: [], threads: [], existingPeople: [])
        XCTAssertFalse(VoiceFill.containsToken(result.title))
        XCTAssertEqual(result.gist, "Someone offered to cover the banner.")
        XCTAssertEqual(result.gistTemplate, "\(token) offered to cover the banner.")
        XCTAssertTrue(result.people.isEmpty, "a line token is never a person")
        let item = try XCTUnwrap(result.items.first)
        XCTAssertEqual(item.text, "Someone will order the banner by Friday")
        XCTAssertEqual(item.textTemplate, "\(token) will order the banner by Friday")
        XCTAssertEqual(item.ownerVoice, token)
        XCTAssertFalse(VoiceFill.containsToken(item.label))
        XCTAssertEqual(item.subpoints, ["Ask someone about the price"])
    }

    func testARecapWithoutTokensIsUnchanged() throws {
        let json = """
            {"title":"Banner","gist":"Leo files the permit.","classification":"conversation","continues_previous":false,"looks_like_two":false,
             "split_at_line":0,"topic_shift":false,"people":[],"threads":[],"items":[{"evidence":"I'll file it","kind":"promise",
             "text":"Leo files the permit","direction":"none","person_ref":"","due_date":"","thread_ref":"","chunks":["c1"],"confidence":"high",
             "same_as":"","label":"","subpoints":[]}],"sections":[]}
            """
        let result = try ExtractionValidator().validate(Data(json.utf8), sourceMap: map, people: [], threads: [], existingPeople: [])
        XCTAssertEqual(result.gist, "Leo files the permit.")
        XCTAssertNil(result.gistTemplate)
        XCTAssertNil(result.items.first?.textTemplate)
        XCTAssertNil(result.items.first?.ownerVoice)
    }

    // MARK: Filling in

    func testNamesFillInWhenTheVoiceIsMatchedWithoutAnotherRecap() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("I can cover the banner if you do the permit.", t0, t0 + 60_000)])
        try f.extract(id, extraction(gist: "{c1} offered to cover the banner.", items: [XItem(kind: "promise", text: "{c1} will order the banner by Friday")]))
        XCTAssertEqual(try gist(f, id), "Someone offered to cover the banner.")
        XCTAssertEqual(try f.items(id).map(\.text), ["Someone will order the banner by Friday"])
        let jobs = try f.count("SELECT count(*) FROM job"), runs = try f.count("SELECT count(*) FROM run")

        // Diarization labels the line, and the phone matches the voice to Maya.
        var maya: Int64 = 0
        try f.write { db in
            maya = try person(db, "Maya")
            try turn(db, t0, t0 + 60_000, label: "S1", person: maya)
            try VoiceFill.refresh(db, speakers: SpeakerStore(database: f.database), segmentID: 1)
        }
        XCTAssertEqual(try gist(f, id), "Maya offered to cover the banner.")
        let item = try XCTUnwrap(try f.items(id).first)
        XCTAssertEqual(item.text, "Maya will order the banner by Friday")
        XCTAssertEqual(item.personID, maya, "the follow-up's owner fills in too")
        XCTAssertEqual(try f.count("SELECT count(*) FROM job"), jobs, "no recap is queued again")
        XCTAssertEqual(try f.count("SELECT count(*) FROM run"), runs, "and none is bought")

        // A refresh with nothing new writes nothing.
        let before = f.database.queue.writeWithoutTransaction { $0.totalChangesCount }
        try f.write { db in try VoiceFill.refresh(db, speakers: SpeakerStore(database: f.database), conversationID: id) }
        XCTAssertEqual(f.database.queue.writeWithoutTransaction { $0.totalChangesCount }, before)

        // The owner says it was not Maya: the text and the owner follow the voice back.
        try f.write { db in
            try db.execute(sql: "UPDATE speaker_turn SET person_id=NULL,assignment='none',confidence=NULL")
            try VoiceFill.refresh(db, speakers: SpeakerStore(database: f.database), conversationID: id)
        }
        XCTAssertEqual(try gist(f, id), "Someone offered to cover the banner.")
        XCTAssertNil(try XCTUnwrap(try f.items(id).first).personID)
    }

    /// VF2 (prompt 46): a line of a voice set aside as mixed ("Speaker N") carries a token. It reads "someone" until
    /// the owner tags that line, which fills in the word without learning or naming any other line of the voice.
    func testALineTagOnAMixedVoiceFillsInOnlyThatLine() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("Can you pick up groceries today?", t0, t0 + 30_000), ("Turn that down.", t0 + 30_000, t0 + 60_000)])
        try f.extract(id, extraction(gist: "{c1} asked you to pick up groceries today.",
                                     items: [XItem(kind: "fact", text: "{c2} asked for the TV to be turned down")]))
        // Diarization sets both lines' voice aside as mixed (a crying child and a parent, the TV): no one to name yet.
        var mixed: [Int64] = []
        try f.write { db in
            mixed = [try turn(db, t0, t0 + 30_000, label: "S1", person: nil), try turn(db, t0 + 30_000, t0 + 60_000, label: "S2", person: nil)]
            try db.execute(sql: "UPDATE speaker_turn SET mixed_clip=1,training_blocked=1")
            try VoiceFill.refresh(db, speakers: SpeakerStore(database: f.database), segmentID: 1)
        }
        XCTAssertEqual(try gist(f, id), "Someone asked you to pick up groceries today.")
        XCTAssertEqual(try f.items(id).map(\.text), ["Someone asked for the TV to be turned down"])
        let runs = try f.count("SELECT count(*) FROM run")

        // The owner names the first line only.
        let store = SpeakerStore(database: f.database)
        let nora = try f.database.queue.write { db in try person(db, "Nora") }
        let line = TranscriptChunk(id: 1, segmentID: 1, start: Double(t0) / 1000, end: Double(t0 + 30_000) / 1000,
                                   text: "Can you pick up groceries today?", audioPath: "")
        try store.tagLine(line, conversationID: id, as: nora)
        try f.write { db in try VoiceFill.refresh(db, speakers: store, conversationID: id) }
        XCTAssertEqual(try gist(f, id), "Nora asked you to pick up groceries today.")
        XCTAssertEqual(try f.items(id).map(\.text), ["Someone asked for the TV to be turned down"], "the voice's other line stays someone")
        XCTAssertEqual(try f.count("SELECT count(*) FROM voice_sample"), 0, "a mixed line's tag trains no voice print")
        XCTAssertEqual(try f.count("SELECT count(*) FROM speaker_turn WHERE person_id IS NOT NULL"), 1)
        XCTAssertEqual(try f.count("SELECT count(*) FROM speaker_turn WHERE id=\(mixed[0]) AND training_blocked=1"), 1)
        XCTAssertEqual(try f.count("SELECT count(*) FROM run"), runs, "no recap is bought")
    }

    /// Review #715 M2: prose reads "someone" for every voice and is never filled in, so a name arriving for an item it
    /// cites puts that section back to the list; a section citing other items keeps its prose.
    func testANameArrivingReleasesTheProseThatCitesTheItem() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("I can cover the banner if you do the permit.", t0, t0 + 60_000)])
        try f.extract(id, extraction(gist: "{c1} offered to cover the banner.", items: [XItem(kind: "promise", text: "{c1} will order the banner by Friday")]))
        let uid = try XCTUnwrap(try f.items(id).first).uid
        let layout = RecapLayout(groups: [.init(heading: "Plans", items: [uid], body: "Someone will order it[[\(uid)]]."),
                                          .init(heading: "Other", items: ["other"], body: "Unrelated[[other]].")])
        try f.write { db in
            try db.execute(sql: "UPDATE summary SET layout=? WHERE scope='conversation' AND scope_key=?", arguments: [layout.encoded(), String(id)])
            let maya = try person(db, "Maya")
            try turn(db, t0, t0 + 60_000, label: "S1", person: maya)
            try VoiceFill.refresh(db, speakers: SpeakerStore(database: f.database), segmentID: 1)
        }
        let stored = try f.database.queue.read {
            try String.fetchOne($0, sql: "SELECT layout FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(id)])
        }
        let groups = try XCTUnwrap(RecapLayout.decode(stored)).groups
        XCTAssertNil(groups[0].body, "the section citing the named item draws as the list")
        XCTAssertEqual(groups[1].body, "Unrelated[[other]].")
    }

    /// FMT2: prose written with a voice token fills in the name when the voice is matched, like an item's text, even
    /// when no item or gist of the recap names that voice; prose without one is still released (above).
    func testANameArrivingFillsInProseWrittenWithAToken() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("I can cover the banner if you do the permit.", t0, t0 + 60_000)])
        try f.extract(id, extraction(gist: "The banner is covered.", items: [XItem(kind: "promise", text: "The banner gets ordered by Friday")]))
        let uid = try XCTUnwrap(try f.items(id).first).uid
        XCTAssertEqual(try f.count("SELECT count(*) FROM voice_fill WHERE conversation_id=?", [id]), 0)
        let layout = RecapLayout(groups: [.init(heading: "Plans", items: [uid], body: "Someone offered to order it[[\(uid)]].",
                                                bodyTemplate: "\(token) offered to order it[[\(uid)]].")])
        try f.write { db in
            try db.execute(sql: "UPDATE summary SET layout=? WHERE scope='conversation' AND scope_key=?", arguments: [layout.encoded(), String(id)])
            XCTAssertTrue(try VoiceFill.hasRows(db, conversationID: id), "an open recap fills its prose in too")
            let maya = try person(db, "Maya")
            try turn(db, t0, t0 + 60_000, label: "S1", person: maya)
            try VoiceFill.refresh(db, speakers: SpeakerStore(database: f.database), segmentID: 1)
        }
        func stored() throws -> RecapLayout.Group? {
            try RecapLayout.decode(try f.database.queue.read {
                try String.fetchOne($0, sql: "SELECT layout FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(id)])
            })?.groups.first
        }
        XCTAssertEqual(try stored()?.body, "Maya offered to order it[[\(uid)]].")
        try f.write { db in
            try db.execute(sql: "UPDATE speaker_turn SET person_id=NULL,assignment='none',confidence=NULL")
            try VoiceFill.refreshRecent(db, speakers: SpeakerStore(database: f.database), now: t0 + 120_000)
        }
        XCTAssertEqual(try stored()?.body, "Someone offered to order it[[\(uid)]].", "an unnamed voice reads someone again")
    }

    func testTheOwnersOwnWordsAreNeverWrittenOver() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("I can cover the banner if you do the permit.", t0, t0 + 60_000)])
        try f.extract(id, extraction(gist: "{c1} offered to cover the banner.", items: [XItem(kind: "promise", text: "{c1} will order the banner")]))
        try f.write { db in
            try db.execute(sql: "UPDATE item SET text='Maya orders it',owner_state='edited' WHERE conversation_id=?", arguments: [id])
            try db.execute(sql: "UPDATE summary SET body=json_set(body,'$.gist','My own summary'),gist_owner_edited=1 WHERE scope='conversation' AND scope_key=?",
                           arguments: [String(id)])
            let dana = try person(db, "Dana")
            try turn(db, t0, t0 + 60_000, label: "S1", person: dana)
            try VoiceFill.refresh(db, speakers: SpeakerStore(database: f.database), conversationID: id)
        }
        XCTAssertEqual(try gist(f, id), "My own summary")
        XCTAssertEqual(try f.items(id).map(\.text), ["Maya orders it"])
        XCTAssertEqual(try f.count("SELECT count(*) FROM voice_fill WHERE conversation_id=?", [id]), 0, "edited text stops following the voices")
    }

    func testADeletedRecapTakesItsTemplates() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("I can cover the banner if you do the permit.", t0, t0 + 60_000)])
        try f.extract(id, extraction(gist: "{c1} offered to cover the banner.", items: [XItem(kind: "promise", text: "{c1} will order the banner")]))
        XCTAssertEqual(try f.count("SELECT count(*) FROM voice_fill WHERE conversation_id=?", [id]), 2)
        try f.write { db in
            try db.execute(sql: "DELETE FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(id)])
            try db.execute(sql: "DELETE FROM item WHERE conversation_id=?", arguments: [id])
        }
        XCTAssertEqual(try f.count("SELECT count(*) FROM voice_fill"), 0, "no forgotten words outlive the recap in a template")
    }

    func testProfileLearningWaitsForTheVoices() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("I can cover the banner if you do the permit.", t0, t0 + 60_000)])
        try audio(f, transcribed: t0 + 120_000, diarized: t0 + 10_000)
        try extractAfterTheWait(f, id, extraction(gist: "{c1} offered to cover the banner.", items: [XItem(text: "The banner costs $40")]))
        try f.write { db in
            try db.execute(sql: "DELETE FROM profile_learning_job")
            try ProfileLearning.enqueue(db, database: f.database, conversationID: id, now: t0 + 120_000)
        }
        XCTAssertEqual(try f.count("SELECT count(*) FROM profile_learning_job"), 0, "learning needs the names, so it waits for diarization")
        try audio(f, transcribed: t0 + 120_000, diarized: t0 + 120_000)
        try f.write { db in try ProfileLearning.enqueue(db, database: f.database, conversationID: id, now: t0 + 120_000) }
        XCTAssertEqual(try f.count("SELECT count(*) FROM profile_learning_job"), 1)
    }

    // MARK: The wait (SPK3) and the fill-in together

    /// A voice labeled while the recap waits reaches the model in the request. The model writes the name,
    /// nothing is left to fill in and a later diarization commit writes nothing.
    func testAllVoicesLabelledDuringTheWaitLeaveNoTokens() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("I can cover the banner if you do the permit.", t0, t0 + 60_000)])
        try audio(f, transcribed: t0 + 120_000, diarized: t0 + 10_000)
        let job = try XCTUnwrap(try f.desired(id).first { $0.state == "queued" })
        XCTAssertNil(try f.queue.prepare(jobID: job.id, gate: { true }), "the recap waits for the voices")

        // Diarization reaches the audio within the wait and the phone matches the voice to Maya.
        f.now += SpeakerHold.recheck
        try f.write { db in
            let maya = try person(db, "Maya")
            try turn(db, t0, t0 + 60_000, label: "S1", person: maya)
        }
        try audio(f, transcribed: t0 + 120_000, diarized: t0 + 120_000)
        let prepared = try XCTUnwrap(try f.queue.prepare(jobID: job.id, gate: { true }), "labelled: the recap goes out")
        XCTAssertTrue(try XCTUnwrap(RefreshInputs.userInput(prepared.body)).contains("Maya"), "the model sees the name")
        XCTAssertEqual(try f.respond(prepared, extraction(gist: "Maya offered to cover the banner.",
                                                          items: [XItem(kind: "promise", text: "Maya will order the banner by Friday")])), .received)
        try f.queue.applyReady()

        XCTAssertEqual(try gist(f, id), "Maya offered to cover the banner.")
        XCTAssertEqual(try f.count("SELECT count(*) FROM voice_fill"), 0, "no token: nothing follows the voices")
        let runs = try f.count("SELECT count(*) FROM run")
        let before = f.database.queue.writeWithoutTransaction { $0.totalChangesCount }
        try f.write { db in try VoiceFill.refresh(db, speakers: SpeakerStore(database: f.database), segmentID: 1) }
        XCTAssertEqual(f.database.queue.writeWithoutTransaction { $0.totalChangesCount }, before, "a later commit writes nothing")
        XCTAssertEqual(try f.count("SELECT count(*) FROM run"), runs)
    }

    /// The wait ran out with a voice still unlabelled: the recap goes out with "someone", and the name fills in when the
    /// voice is matched, with no second recap.
    func testAVoiceStillUnlabelledWhenTheWaitEndsFillsInLater() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("I can cover the banner if you do the permit.", t0, t0 + 60_000)])
        try audio(f, transcribed: t0 + 120_000, diarized: t0 + 10_000)
        try extractAfterTheWait(f, id, extraction(gist: "{c1} offered to cover the banner.",
                                                  items: [XItem(kind: "promise", text: "{c1} will order the banner by Friday")]))
        XCTAssertEqual(try gist(f, id), "Someone offered to cover the banner.")
        XCTAssertEqual(try f.count("SELECT count(*) FROM voice_fill WHERE conversation_id=?", [id]), 2, "the gist and the item follow the voices")
        let jobs = try f.count("SELECT count(*) FROM job"), runs = try f.count("SELECT count(*) FROM run")

        // A later pass diarizes the line (its commit moves the progress past it) and the phone matches the voice to Maya.
        try audio(f, transcribed: t0 + 120_000, diarized: t0 + 120_000)
        var maya: Int64 = 0
        try f.write { db in
            maya = try person(db, "Maya")
            try turn(db, t0, t0 + 60_000, label: "S1", person: maya)
            try VoiceFill.refresh(db, speakers: SpeakerStore(database: f.database), segmentID: 1)
        }
        XCTAssertEqual(try gist(f, id), "Maya offered to cover the banner.")
        XCTAssertEqual(try f.items(id).map(\.text), ["Maya will order the banner by Friday"])
        XCTAssertEqual(try XCTUnwrap(try f.items(id).first).personID, maya)
        XCTAssertEqual(try f.count("SELECT count(*) FROM job"), jobs, "no recap is queued again")
        XCTAssertEqual(try f.count("SELECT count(*) FROM run"), runs, "and none is bought")
    }

    // MARK: Review of 31840c7f

    /// A diarization batch can stop inside a line. The voice of its first part is not the whole line's: the line is named
    /// only once diarization has reached its end (20 s of Maya in a line whose last 40 s are Dana's is Dana's line).
    func testALineIsNamedOnlyOnceDiarizationReachesItsEnd() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("I can cover the banner if you do the permit.", t0, t0 + 60_000)])
        try audio(f, transcribed: t0 + 120_000, diarized: t0 + 10_000)
        try extractAfterTheWait(f, id, extraction(gist: "{c1} offered to cover the banner.",
                                                  items: [XItem(kind: "promise", text: "{c1} will order the banner by Friday")]))
        let speakers = SpeakerStore(database: f.database)

        // The first batch ends 20 s into the line: those 20 s are Maya's.
        try audio(f, transcribed: t0 + 120_000, diarized: t0 + 20_000)
        var maya: Int64 = 0, dana: Int64 = 0
        try f.write { db in
            maya = try person(db, "Maya"); dana = try person(db, "Dana")
            try turn(db, t0, t0 + 20_000, label: "S1", person: maya)
            try VoiceFill.refresh(db, speakers: speakers, segmentID: 1)
        }
        XCTAssertEqual(try gist(f, id), "Someone offered to cover the banner.", "the rest of the line is not diarized yet")
        XCTAssertNil(try XCTUnwrap(try f.items(id).first).personID)

        // The next batch: the line's last 40 s are Dana's.
        try audio(f, transcribed: t0 + 120_000, diarized: t0 + 120_000)
        try f.write { db in
            try turn(db, t0 + 20_000, t0 + 60_000, label: "S2", person: dana)
            try VoiceFill.refresh(db, speakers: speakers, segmentID: 1)
        }
        XCTAssertEqual(try gist(f, id), "Dana offered to cover the banner.")
        XCTAssertEqual(try XCTUnwrap(try f.items(id).first).personID, dana)
    }

    /// Audio the diarization pass gave up on is never finished: its line is read from the turns it has.
    func testALineOnAudioDiarizationGaveUpOnIsReadAsItStands() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("I can cover the banner if you do the permit.", t0, t0 + 60_000)])
        try audio(f, transcribed: t0 + 120_000, diarized: t0 + 10_000)
        try extractAfterTheWait(f, id, extraction(gist: "{c1} offered to cover the banner.", items: []))
        try audio(f, transcribed: t0 + 120_000, diarized: t0 + 40_000)
        try f.write { db in
            let maya = try person(db, "Maya")
            try turn(db, t0, t0 + 40_000, label: "S1", person: maya)
            try db.execute(sql: "UPDATE diarization_progress SET failures=3 WHERE segment_id=1")
            try VoiceFill.refresh(db, speakers: SpeakerStore(database: f.database), segmentID: 1)
        }
        XCTAssertEqual(try gist(f, id), "Maya offered to cover the banner.")
    }

    /// The owner restores a version whose gist reads as the last one this table wrote (one saved before a title-only
    /// edit). The restored gist is the owner's choice and stops following the voices; the items, not restored, go on.
    func testARestoredGistStopsFollowingTheVoices() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("I can cover the banner if you do the permit.", t0, t0 + 60_000)])
        try f.extract(id, extraction(gist: "{c1} offered to cover the banner.", items: [XItem(kind: "promise", text: "{c1} will order the banner")]))
        try f.write { db in
            try RecapVersionStore.saveCurrent(db, conversationID: id, source: "Ask", now: f.now)
            try db.execute(sql: "UPDATE summary SET body=json_set(body,'$.title','Banner plans') WHERE scope='conversation' AND scope_key=?",
                           arguments: [String(id)])
            let version = try XCTUnwrap(try Int64.fetchOne(db, sql: "SELECT MAX(id) FROM recap_version WHERE conversation_id=?", arguments: [id]))
            try RecapVersionStore.restore(db, versionID: version, conversationID: id, now: f.now + 1)
        }
        XCTAssertEqual(try gist(f, id), "Someone offered to cover the banner.")
        try f.write { db in
            let maya = try person(db, "Maya")
            try turn(db, t0, t0 + 60_000, label: "S1", person: maya)
            try VoiceFill.refresh(db, speakers: SpeakerStore(database: f.database), segmentID: 1)
        }
        XCTAssertEqual(try gist(f, id), "Someone offered to cover the banner.", "Restore wins over a later voice match")
        XCTAssertEqual(try f.items(id).map(\.text), ["Maya will order the banner"])
    }

    /// The owner names a voice as a new person while the recap is open (its follow-up takes that person), then taps Undo.
    /// The Undo deletes the person it created, so the follow-up lets go of them first; both naming paths.
    func testUndoOfANewNameLetsTheFollowUpGoFirst() throws {
        let f = try QueueFixture()
        try FileManager.default.createDirectory(at: f.uploads, withIntermediateDirectories: true)
        let id = try f.conversation([("I can cover the banner if you do the permit.", t0, t0 + 60_000)])
        try f.extract(id, extraction(gist: "{c1} offered to cover the banner.", items: [XItem(kind: "promise", text: "{c1} will order the banner")]))
        let speakers = SpeakerStore(database: f.database, now: { f.now })
        speakers.processingEnabled = { true }
        speakers.extractionSettings = { f.settings }
        var vector = [Float](repeating: 0, count: 256); vector[0] = 1
        try speakers.commit(segmentID: 1, batchStart: t0, turns: [.init(start: t0, end: t0 + 60_000, label: "S1", embedding: vector, loudness: -20)],
                            through: t0 + 60_000, expectedForgetRevision: 0)
        func speaker() throws -> ConversationSpeaker { try XCTUnwrap(speakers.speakers(conversationID: id).first) }
        func openRecap() throws { try f.write { db in try VoiceFill.refresh(db, speakers: speakers, conversationID: id) } }

        // One voice named on its own (a review snapshot Undo).
        let single = try speakers.assign(try speaker(), toNewPersonNamed: "Maya", now: f.now)
        try openRecap()
        XCTAssertEqual(try XCTUnwrap(try f.items(id).first).personID, single.personID)
        try speakers.undo(single)
        XCTAssertEqual(try f.count("SELECT count(*) FROM person WHERE id=?", [single.personID]), 0, "the Undo took the new person away")
        try openRecap()
        XCTAssertNil(try XCTUnwrap(try f.items(id).first).personID)
        XCTAssertEqual(try f.items(id).map(\.text), ["Someone will order the banner"])

        // Voices named as a group (an exact-row Undo).
        f.now += 120_000
        let group = try speakers.assign([try speaker()], toNewPersonNamed: "Dana")
        let dana = try XCTUnwrap(group.first).personID
        try openRecap()
        XCTAssertEqual(try XCTUnwrap(try f.items(id).first).personID, dana)
        try speakers.undo(group)
        XCTAssertEqual(try f.count("SELECT count(*) FROM person WHERE id=?", [dana]), 0)
        try openRecap()
        XCTAssertNil(try XCTUnwrap(try f.items(id).first).personID)
        XCTAssertEqual(try gist(f, id), "Someone offered to cover the banner.")
    }

    /// An automatic regroup carries a written recap to the unrecapped conversation that absorbs its own: the gist's
    /// template goes with it, so its names still fill in there.
    func testACarriedRecapsGistStillFillsIn() throws {
        let f = try QueueFixture()
        let left = try f.conversation([("left", t0, t0 + 10_000)])
        try f.write { db in
            try db.execute(sql: """
                INSERT INTO conversation_adjustment(kind,start_time,end_time,at_time,origin,reason,created_at) VALUES('split',?,?,?,'model','looks_like_two',?)
                """, arguments: [t0, t0 + 80_000, t0 + 70_000, f.now])
        }
        let right = try f.conversation([("I can cover the banner if you do the permit.", t0 + 70_000, t0 + 80_000)])
        try f.extract(right, extraction(gist: "{c1} offered to cover the banner.", items: [XItem(kind: "promise", text: "{c1} will order the banner")]))
        try f.write { db in
            try db.execute(sql: "DELETE FROM conversation_adjustment")
            try db.execute(sql: """
                INSERT INTO conversation_adjustment(kind,start_time,end_time,at_time,origin,reason,created_at) VALUES('combine',?,?,NULL,'model','continues',?)
                """, arguments: [t0, t0 + 80_000, f.now])
            // The left card's first recap is not wanted any more (the applied right one keeps its run).
            try db.execute(sql: "UPDATE job SET desired=0 WHERE state!='done'")
        }
        try f.builder.rebuildAll()
        XCTAssertEqual(try f.rows("SELECT merged_into FROM conversation WHERE id=?", [right]).first?["merged_into"] as Int64?, left)
        XCTAssertEqual(try gist(f, left), "Someone offered to cover the banner.", "the recap is carried")
        XCTAssertEqual(try f.count("SELECT count(*) FROM voice_fill WHERE conversation_id=? AND item_id IS NULL", [left]), 1, "and its gist's template")

        try f.write { db in
            let maya = try person(db, "Maya")
            try turn(db, t0 + 70_000, t0 + 80_000, label: "S1", person: maya)
            try VoiceFill.refresh(db, speakers: SpeakerStore(database: f.database), segmentID: 1)
        }
        XCTAssertEqual(try gist(f, left), "Maya offered to cover the banner.")
        XCTAssertEqual(try f.items(left).map(\.text), ["Maya will order the banner"])
    }

    // MARK: A split's parts (SPL1)

    /// A reply that splits its stretch saves each part's recap from its own entry: a part's gist reads "someone" like
    /// any gist, its row and the rows of the items that move with it go to that part, and the names fill in from that
    /// part's voices.
    func testASplitPartsGistAndItemsFillInFromThatPartsVoices() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("two coffees please", t0, t0 + 10_000), ("thanks, have a good one", t0 + 30_000, t0 + 40_000),
                                     ("hi, it's me calling about Friday", t0 + 60_000, t0 + 70_000)])
        let base = extraction(gist: "Coffee, then {c3} called.",
                              items: [XItem(text: "Two coffees ordered", chunks: ["c1"]), XItem(kind: "promise", text: "{c3} moves dinner to Friday", chunks: ["c3"])])
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(base.utf8)) as? [String: Any])
        object["ambient"] = nil; object["looks_like_two"] = nil
        object["classification"] = "conversation"; object["sections"] = []
        object["parts"] = [["start_line": 1, "title": "Coffee order", "gist": "You ordered two coffees.", "classification": "conversation"],
                           ["start_line": 3, "title": "Call about Friday", "gist": "{c3} called to move dinner to Friday.", "classification": "conversation"]]
        try f.extract(id, String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self))
        let ids = try f.store.conversations().map(\.id)
        XCTAssertEqual(ids.count, 2, "the reply's cut is applied")
        let call = try XCTUnwrap(ids.last)
        XCTAssertEqual(try gist(f, call), "Someone called to move dinner to Friday.")
        XCTAssertEqual(try gist(f, id), "You ordered two coffees.")
        XCTAssertEqual(try f.items(call).map(\.text), ["Someone moves dinner to Friday"])
        XCTAssertEqual(try f.count("SELECT count(*) FROM voice_fill WHERE conversation_id=?", [call]), 2, "the part's gist and the item that moved to it")
        XCTAssertEqual(try f.count("SELECT count(*) FROM voice_fill WHERE conversation_id=?", [id]), 0, "the whole reply's gist is not the first part's")

        var dana: Int64 = 0
        try f.write { db in
            dana = try person(db, "Dana")
            try turn(db, t0 + 60_000, t0 + 70_000, label: "S1", person: dana)
            try VoiceFill.refresh(db, speakers: SpeakerStore(database: f.database), segmentID: 1)
        }
        XCTAssertEqual(try gist(f, call), "Dana called to move dinner to Friday.")
        XCTAssertEqual(try f.items(call).map(\.text), ["Dana moves dinner to Friday"])
        XCTAssertEqual(try XCTUnwrap(try f.items(call).first).personID, dana, "the follow-up's owner fills in too")
        XCTAssertEqual(try gist(f, id), "You ordered two coffees.")
    }

    /// Review of c7d7fb8: a part's gist can cite a line the cut put into the other part. Its name still fills in: the
    /// line's own turns are read, not only those inside the part's span.
    func testAPartCitingALineInTheOtherPartFillsIn() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("two coffees please", t0, t0 + 10_000), ("thanks, have a good one", t0 + 30_000, t0 + 40_000),
                                     ("hi, it's me calling about Friday", t0 + 60_000, t0 + 70_000)])
        let base = extraction(gist: "Coffee, then {c3} called.", items: [XItem(text: "Two coffees ordered", chunks: ["c1"])])
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(base.utf8)) as? [String: Any])
        object["ambient"] = nil; object["looks_like_two"] = nil
        object["classification"] = "conversation"; object["sections"] = []
        object["parts"] = [["start_line": 1, "title": "Coffee order", "gist": "You ordered two coffees before {c3} called.", "classification": "conversation"],
                           ["start_line": 3, "title": "Call about Friday", "gist": "A call to move dinner to Friday.", "classification": "conversation"]]
        try f.extract(id, String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self))
        XCTAssertEqual(try f.store.conversations().count, 2, "the reply's cut is applied")
        XCTAssertEqual(try gist(f, id), "You ordered two coffees before someone called.")

        try f.write { db in
            let dana = try person(db, "Dana")
            try turn(db, t0 + 60_000, t0 + 70_000, label: "S1", person: dana)
            try VoiceFill.refresh(db, speakers: SpeakerStore(database: f.database), segmentID: 1)
        }
        XCTAssertEqual(try gist(f, id), "You ordered two coffees before Dana called.", "the line is in the other part now")
    }

    // MARK: The person glyph

    func testGlyphFillsAsVoicesAreIdentified() {
        XCTAssertEqual(VoiceFill.fill(.waiting), 0)
        XCTAssertEqual(VoiceFill.fill(.identifying(matched: 0, voices: 3)), 0)
        XCTAssertEqual(VoiceFill.fill(.identifying(matched: 1, voices: 2)), 0.5)
        XCTAssertEqual(VoiceFill.fill(.identifying(matched: 2, voices: 2)), 1)
        XCTAssertEqual(VoiceFill.fill(nil), 1, "done is full, then the glyph fades out")
        XCTAssertEqual(VoiceFill.accessibilityLabel(.waiting), "Voices not identified yet")
        XCTAssertEqual(VoiceFill.accessibilityLabel(.identifying(matched: 1, voices: 2)), "Voices: 1 of 2 identified")
        XCTAssertEqual(VoiceFill.statusText(.identifying(matched: 1, voices: 2)), "Identifying voices · 1 of 2")
    }

    func testGlyphStateComesFromDiarizationAndMatches() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("talk", t0, t0 + 60_000)])
        try audio(f, transcribed: t0 + 120_000, diarized: t0 + 10_000)
        let now = t0 + 120_000
        func status() throws -> VoiceFill.Status? {
            try f.database.queue.read { try VoiceFill.status($0, speakers: SpeakerStore(database: f.database), conversationID: id, now: now) }
        }
        XCTAssertEqual(try status(), .waiting)
        try f.write { db in
            let leo = try person(db, "Leo")
            try turn(db, t0, t0 + 5_000, label: "S1", person: leo)
            try turn(db, t0 + 5_000, t0 + 10_000, label: "S2", person: nil)
        }
        XCTAssertEqual(try status(), .identifying(matched: 1, voices: 2))
        try audio(f, transcribed: t0 + 120_000, diarized: t0 + 120_000)
        XCTAssertNil(try status(), "diarized: done, and an unknown voice stays someone")
        let old = try f.database.queue.read {
            try VoiceFill.status($0, speakers: SpeakerStore(database: f.database), conversationID: id, now: now + VoiceFill.statusWindow + 200_000)
        }
        XCTAssertNil(old, "no glyph on an old row")
    }

    func testNamesAndStatusSkipSurenessQueriesForWeakAutoMatches() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("talk", t0, t0 + 60_000)])
        try audio(f, transcribed: t0 + 120_000, diarized: t0 + 20_000)
        let now = t0 + 120_000
        let speakers = SpeakerStore(database: f.database)
        func makeVector(_ primaryAxis: Int, _ primary: Float, secondaryAxis: Int) -> [Float] {
            var values = [Float](repeating: 0, count: 256)
            values[primaryAxis] = primary
            values[secondaryAxis] = sqrt(1 - primary * primary)
            return values
        }
        var maya: Int64 = 0
        var owner: Int64 = 0
        var mayaTurn: Int64 = 0
        var ownerTurn: Int64 = 0
        try f.write { db in
            maya = try person(db, "Maya")
            owner = try XCTUnwrap(try Int64.fetchOne(db, sql: "SELECT id FROM person WHERE is_self=1"))
            try db.execute(sql: "INSERT INTO voice_profile(person_id,created_at,updated_at) VALUES(?,1,1)", arguments: [maya])
            try db.execute(sql: "INSERT INTO voice_sample(profile_id,kind,embedding,weight,created_at) VALUES(?,'tagged',?,1,1)",
                           arguments: [db.lastInsertedRowID, VoiceMath.encode(makeVector(0, 1, secondaryAxis: 2))])
            try db.execute(sql: "INSERT INTO voice_profile(person_id,created_at,updated_at) VALUES(?,1,1)", arguments: [owner])
            try db.execute(sql: "INSERT INTO voice_sample(profile_id,kind,embedding,weight,created_at) VALUES(?,'tagged',?,1,1)",
                           arguments: [db.lastInsertedRowID, VoiceMath.encode(makeVector(1, 1, secondaryAxis: 3))])
            try db.execute(sql: """
                INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,embedding,person_id,assignment,confidence)
                VALUES(1,?,?,?,?,?,?,'auto',0.66)
                """, arguments: [t0, t0 + 6_000, t0, "S1", VoiceMath.encode(makeVector(0, 0.66, secondaryAxis: 2)), maya])
            mayaTurn = db.lastInsertedRowID
            try db.execute(sql: """
                INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,embedding,person_id,assignment,confidence)
                VALUES(1,?,?,?,?,?,?,'auto',0.65)
                """, arguments: [t0 + 6_000, t0 + 12_000, t0, "S2", VoiceMath.encode(makeVector(1, 0.65, secondaryAxis: 3)), owner])
            ownerTurn = db.lastInsertedRowID
            try db.execute(sql: """
                INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,embedding,person_id,assignment,confidence)
                VALUES(1,?,?,?,?,?,NULL,'none',NULL)
                """, arguments: [t0 + 12_000, t0 + 18_000, t0, "S3", VoiceMath.encode(makeVector(4, 1, secondaryAxis: 5))])
        }
        let mayaLine = VoiceFill.Line(segmentID: 1, start: t0, end: t0 + 6_000)
        let ownerLine = VoiceFill.Line(segmentID: 1, start: t0 + 6_000, end: t0 + 12_000)
        let unknownLine = VoiceFill.Line(segmentID: 1, start: t0 + 12_000, end: t0 + 18_000)
        func isSurenessQuery(_ sql: String) -> Bool {
            sql.contains("voice_sample")
                || sql.contains("SELECT DISTINCT voice_cluster FROM speaker_turn")
                || sql.contains("owner_confirmed=1")
                || sql.contains("WHERE p.kind IS NOT 'pet'")
        }
        try f.database.queue.read { db in
            defer { db.trace() }
            var namesQueries: [String] = []
            db.trace { event in
                if case let .statement(statement) = event { namesQueries.append(statement.sql) }
            }
            let resolve = try VoiceFill.names(db, speakers: speakers, conversationID: id, lines: [mayaLine, ownerLine, unknownLine])
            db.trace()
            XCTAssertEqual(resolve(mayaLine), .person(id: maya, name: "Maya"))
            XCTAssertEqual(resolve(ownerLine), .owner)
            XCTAssertEqual(resolve(unknownLine), .someone)
            XCTAssertEqual(namesQueries.filter(isSurenessQuery), [], "VoiceFill.names should skip AutoSureness queries")

            var statusQueries: [String] = []
            db.trace { event in
                if case let .statement(statement) = event { statusQueries.append(statement.sql) }
            }
            let status = try VoiceFill.status(db, speakers: speakers, conversationID: id, now: now)
            db.trace()
            XCTAssertEqual(status, .identifying(matched: 2, voices: 3))
            XCTAssertEqual(statusQueries.filter(isSurenessQuery), [], "VoiceFill.status should skip AutoSureness queries")

            let turns = try speakers.turns(db, conversationID: id)
            var uiQueries: [String] = []
            db.trace { event in
                if case let .statement(statement) = event { uiQueries.append(statement.sql) }
            }
            let uiSpeakers = try speakers.speakers(db, turns: turns)
            db.trace()
            XCTAssertTrue(uiQueries.contains(where: isSurenessQuery), "default UI speakers path still evaluates AutoSureness")
            let mayaSpeaker = try XCTUnwrap(uiSpeakers.first { $0.turnIDs.contains(mayaTurn) })
            let ownerSpeaker = try XCTUnwrap(uiSpeakers.first { $0.turnIDs.contains(ownerTurn) })
            let mayaConfidence = try XCTUnwrap(mayaSpeaker.confidence)
            let ownerConfidence = try XCTUnwrap(ownerSpeaker.confidence)
            XCTAssertLessThan(mayaConfidence, VoiceLabels.sureAt)
            XCTAssertEqual(mayaSpeaker.unsureTurnIDs, [mayaTurn])
            XCTAssertEqual(VoiceLabels.style(mayaSpeaker), .unsure)
            XCTAssertLessThan(ownerConfidence, VoiceLabels.sureAt)
            XCTAssertEqual(ownerSpeaker.unsureTurnIDs, [ownerTurn])
            XCTAssertEqual(VoiceLabels.style(ownerSpeaker), .unsure)
        }
    }
}
