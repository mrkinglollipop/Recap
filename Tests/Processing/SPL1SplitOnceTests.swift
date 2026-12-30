import XCTest
import GRDB
@testable import Recap

/// SPL1: one recap reply names every part of its stretch, each with its own title, gist and classification.
/// The app applies all cuts and saves each part's recap from that reply without queuing more work. A part
/// does not split again until new audio reaches it, preventing cuts and first recaps from repeating.
final class SPL1SplitOnceTests: XCTestCase {
    // SPL2 joins parts under three minutes; these tests check other split mechanics with seconds-long parts.
    private var savedShortPart: Int64 = 0
    override func setUp() { super.setUp(); savedShortPart = ConversationOperations.shortPart; ConversationOperations.shortPart = 0 }
    override func tearDown() { ConversationOperations.shortPart = savedShortPart; super.tearDown() }

    private struct Part { var line: Int; var title: String; var gist = "A part gist."; var classification = "conversation" }

    /// A schema 5 reply.
    private func reply(title: String = "The whole stretch", classification: String = "conversation", continues: Bool = false,
                       parts: [Part] = [], items: [XItem] = []) -> String {
        var object = try! JSONSerialization.jsonObject(with: Data(extraction(title: title, gist: "The whole gist.", items: items).utf8)) as! [String: Any]
        object["ambient"] = nil; object["looks_like_two"] = nil
        object["classification"] = classification; object["continues_previous"] = continues; object["sections"] = []
        object["parts"] = parts.map { ["start_line": $0.line, "title": $0.title, "gist": $0.gist, "classification": $0.classification] }
        return String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }
    private func spans(_ f: QueueFixture) throws -> [[Int64]] { try f.store.conversations().map { [$0.startTime, $0.endTime] } }
    private func title(_ f: QueueFixture, _ id: Int64) throws -> String? {
        guard let body = try f.store.summary(scope: "conversation", key: String(id))?.body,
              let object = try JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any] else { return nil }
        return object["title"] as? String
    }
    private func openExtractJobs(_ f: QueueFixture) throws -> Int {
        try f.count("SELECT count(*) FROM job WHERE kind='extract' AND desired=1 AND state NOT IN ('done','superseded')")
    }
    /// Four lines 20 s apart: one stretch the builder keeps together.
    private func stretch(_ f: QueueFixture) throws -> Int64 {
        try f.conversation([("Me: two coffees please", t0, t0 + 10_000), ("Me: thanks, have a good one", t0 + 30_000, t0 + 40_000),
                            ("Dana: hi, it's Dana calling", t0 + 60_000, t0 + 70_000), ("Host: welcome back to the show", t0 + 90_000, t0 + 100_000)])
    }
    private func threeParts() -> String {
        reply(parts: [Part(line: 1, title: "Coffee order"), Part(line: 3, title: "Dana calls about Friday"),
                      Part(line: 4, title: "Podcast episode", classification: "media")],
              items: [XItem(text: "Two coffees ordered", chunks: ["c1"]), XItem(text: "Cafe closes early", chunks: ["c2"]),
                      XItem(text: "Dana moves dinner to Friday", chunks: ["c3"], person: "np1"),
                      XItem(text: "Episode on sleep", chunks: ["c4"])])
            .replacingOccurrences(of: "\"people\":[]", with: "\"people\":[{\"name\":\"Dana\",\"ref\":\"np1\"}]")
    }

    func testOneReplyAppliesEveryCutAndWritesEachPartsRecapWithoutNewJobs() throws {
        let f = try QueueFixture()
        let id = try stretch(f)
        try f.extract(id, threeParts())
        XCTAssertEqual(try spans(f), [[t0, t0 + 40_000], [t0 + 60_000, t0 + 70_000], [t0 + 90_000, t0 + 100_000]], "Both cuts from one reply")
        let ids = try f.store.conversations().map(\.id)
        XCTAssertEqual(ids.first, id, "The first part keeps the conversation the reply was for")
        XCTAssertEqual(try ids.map { try title(f, $0) }, ["Coffee order", "Dana calls about Friday", "Podcast episode"])
        XCTAssertEqual(try openExtractJobs(f), 0, "No part is read again")
        XCTAssertEqual(try f.count("SELECT count(*) FROM run WHERE kind='extract'"), 1, "One paid read for the stretch")
        XCTAssertEqual(try f.items(ids[0]).map(\.text).sorted(), ["Cafe closes early", "Two coffees ordered"])
        XCTAssertEqual(try f.items(ids[1]).map(\.text), ["Dana moves dinner to Friday"])
        XCTAssertEqual(try f.items(ids[2]).map(\.text), ["Episode on sleep"])
        XCTAssertEqual(try f.store.conversations().map(\.ambient), [false, false, true], "Each part keeps its own classification")
        let dana = try f.rows("SELECT conversation_id FROM conversation_person cp JOIN person p ON p.id=cp.person_id WHERE p.name='Dana'")
        XCTAssertEqual(dana.map { $0["conversation_id"] as Int64 }, [ids[1]], "A person goes with the part that names them")
        XCTAssertEqual(try f.count("SELECT count(*) FROM conversation_adjustment WHERE kind='split' AND origin='model' AND reason=?", [ConversationOperations.oneReadReason]), 2)
        for part in ids.dropFirst() {
            let summary = try XCTUnwrap(f.store.summary(scope: "conversation", key: String(part)))
            let rev = try XCTUnwrap(f.store.conversations().first { $0.id == part }).transcriptRev
            XCTAssertEqual(summary.inputRev, rev, "A part's recap is current for its own transcript")
        }
        // Redo All must not offer to pay for a part whose recap this reply just wrote: the run it
        // shares is the parent's, at the parent's revision.
        try f.database.queue.read { db in
            for part in ids { XCTAssertNil(try Improve.reason(db, conversation: part, settings: f.settings), "conversation \(part)") }
        }
        // Every part is published at once, so a later automatic regroup keeps them apart (the
        // published-card guard): no part is absorbed into another and none loses its recap.
        f.now += 60_000
        try f.builder.rebuildAll()
        XCTAssertEqual(try f.store.conversations().map(\.id), ids)
        XCTAssertEqual(try ids.map { try title(f, $0) }, ["Coffee order", "Dana calls about Friday", "Podcast episode"])
        XCTAssertEqual(try openExtractJobs(f), 0)
        // Once the part's transcript moves on, its recap is stale again, as any other.
        try f.write { db in try db.execute(sql: "UPDATE conversation SET transcript_rev=transcript_rev+1 WHERE id=?", arguments: [ids[1]]) }
        XCTAssertEqual(try f.database.queue.read { try Improve.reason($0, conversation: ids[1], settings: f.settings) }, .newerTranscript)
    }

    /// Applying cuts regroups only the stretch around the conversation, avoiding seconds of CPU across the whole library.
    /// Ungrouped audio three hours away waits for its own drain, and a full regroup finds nothing to change.
    func testAReplysCutsRegroupOnlyTheStretchAroundIt() throws {
        let f = try QueueFixture()
        let id = try stretch(f)
        let far = t0 - 3 * 3_600_000
        try f.chunk("Me: an hour of something else", far, far + 10_000)
        try f.extract(id, threeParts())
        let parts = [[t0, t0 + 40_000], [t0 + 60_000, t0 + 70_000], [t0 + 90_000, t0 + 100_000]]
        XCTAssertEqual(try spans(f), parts, "the far audio is not grouped by this reply; it waits for its own drain")
        try f.builder.drain()
        XCTAssertEqual(try spans(f), [[far, far + 10_000]] + parts)
        let ids = try f.store.conversations().map(\.id)
        try f.builder.rebuildAll()
        XCTAssertEqual(try f.store.conversations().map(\.id), ids, "the stretch rebuild left nothing for a full one")
        XCTAssertEqual(try spans(f), [[far, far + 10_000]] + parts)
    }

    /// The same reply beside a calendar event: an event's rules read speech beyond the stretch, so the whole
    /// library is regrouped as before and the far audio is grouped with it.
    func testAReplyBesideACalendarEventStillRegroupsEverything() throws {
        let f = try QueueFixture()
        let id = try stretch(f)
        let far = t0 - 3 * 3_600_000
        try f.chunk("Me: an hour of something else", far, far + 10_000)
        try f.write { db in
            try db.execute(sql: "INSERT INTO calendar_event(event_id,occurrence,title,start_time,end_time) VALUES('e',0,'Standup',?,?)",
                           arguments: [t0 - 600_000, t0 + 3_600_000])
        }
        try f.extract(id, threeParts())
        XCTAssertEqual(try spans(f).first, [far, far + 10_000], "a full regroup also groups the far audio")
    }

    /// The contract-only retire check in `ProcessingQueue.replaceGenerations` reads a recap as current by
    /// `run.input_rev`, and a later one-read part shares the parent's run at the parent's revision. Catches: a
    /// prompt-contract change buying a paid refresh for an old one-read part whose own recap is current.
    func testContractChangeBuysNoRefreshForAnOldOneReadPart() throws {
        let f = try QueueFixture()
        let id = try stretch(f)
        try f.extract(id, threeParts())
        let ids = try f.store.conversations().map(\.id)
        let shared = "SELECT count(*) FROM conversation c JOIN run r ON r.id=c.run_id WHERE c.id=? AND "
        for part in ids.dropFirst() {
            XCTAssertEqual(try f.count(shared + "r.input_rev<c.transcript_rev", [part]), 1, "the shared run lags the part")
            XCTAssertEqual(try f.count(shared + ConversationOperations.currentRecapSQL, [part]), 1, "its own recap is current")
        }
        f.now = t0 + 30 * 86_400_000
        var next = f.settings; next.promptVersion += 1
        XCTAssertEqual(try f.queue.replaceGenerations(settings: next), 0, "a contract change alone buys nothing")
        for part in ids {
            XCTAssertFalse(try f.database.queue.write { try ProcessingQueue.refreshContract($0, conversation: part, settings: next, now: f.now) })
        }
        XCTAssertEqual(try openExtractJobs(f), 0, "no generation is left for the retire check to judge")
        // Once a part's transcript moves on, it is stale by both rules, so the check and `currentRecapSQL` agree.
        try f.write { db in try db.execute(sql: "UPDATE conversation SET transcript_rev=transcript_rev+1 WHERE id=?", arguments: [ids[1]]) }
        XCTAssertEqual(try f.count(shared + ConversationOperations.currentRecapSQL, [ids[1]]), 0)
        XCTAssertEqual(try f.count(shared + "r.input_rev=c.transcript_rev", [ids[1]]), 0)
    }

    /// Codex on #401: a long recording is read in windows. A part that starts in one window and runs
    /// on into the next keeps what the next window said about it: nothing reads it again.
    func testAPartReadInTwoWindowsKeepsTheLaterWindowsGist() throws {
        let f = try QueueFixture()
        f.estimate = { $0.contains("LONG") ? 50_000 : 1 }
        let id = try f.conversation([("LONG alpha", t0, t0 + 5_000), ("LONG beta", t0 + 10_000, t0 + 15_000),
                                     ("LONG gamma", t0 + 20_000, t0 + 25_000), ("LONG delta", t0 + 30_000, t0 + 35_000)])
        let first = try f.prepare(try XCTUnwrap(f.jobs(id).first))
        let second = try f.prepare(try XCTUnwrap(f.jobs(id).last))
        XCTAssertEqual(try f.respond(first, reply(parts: [Part(line: 1, title: "Alpha", gist: "Alpha gist."), Part(line: 2, title: "Beta", gist: "Beta gist.")])), .received)
        XCTAssertEqual(try f.respond(second, reply()), .received)
        try f.queue.applyReady()
        XCTAssertEqual(try spans(f), [[t0, t0 + 5_000], [t0 + 10_000, t0 + 35_000]])
        let part = try XCTUnwrap(f.store.conversations().last).id
        let body = try XCTUnwrap(f.store.summary(scope: "conversation", key: String(part))).body
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any])
        XCTAssertEqual(object["gist"] as? String, "Beta gist. The whole gist.", "The second window's summary of the part is kept")
        XCTAssertEqual(try title(f, part), "Beta")
        XCTAssertEqual(try openExtractJobs(f), 0)
    }

    /// Codex on #401: with no gap between a media part and the conversation after it, the media
    /// decision's inclusive end reaches the conversation's first line; each part keeps its own.
    func testEachPartKeepsItsClassificationAcrossAZeroGapCut() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("Host: welcome back to the show", t0, t0 + 10_000), ("Me: hi Dana, about Friday", t0 + 10_000, t0 + 20_000)])
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(reply(
            parts: [Part(line: 1, title: "Podcast episode", classification: "media"), Part(line: 2, title: "Dana and Friday")],
            items: [XItem(text: "Dana moved dinner to Friday", chunks: ["c2"], person: "np1")]).utf8)) as? [String: Any])
        object["people"] = [["name": "Dana", "ref": "np1"]]
        object["sections"] = [["heading": "Plans", "items": [1]]]  // 1-based item positions, as the contract says
        try f.extract(id, String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self))
        XCTAssertEqual(try spans(f), [[t0, t0 + 10_000], [t0 + 10_000, t0 + 20_000]])
        XCTAssertEqual(try f.store.conversations().map(\.ambient), [true, false], "The conversation is not hidden by the media part before it")
        let right = try XCTUnwrap(f.store.conversations().last).id
        XCTAssertEqual(try f.items(id), [], "The item at the shared boundary leaves the preceding media card")
        XCTAssertEqual(try f.items(right).map(\.text), ["Dana moved dinner to Friday"])
        let stored = try f.database.queue.read { try String.fetchOne($0, sql: "SELECT layout FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(right)]) }
        let layout = try XCTUnwrap(RecapLayout.decode(stored))
        XCTAssertEqual(layout.groups.map(\.heading), ["Plans"])
        XCTAssertEqual(try f.count("SELECT count(*) FROM conversation_person cp JOIN person p ON p.id=cp.person_id WHERE cp.conversation_id=? AND p.name='Dana'", [right]), 1)
        XCTAssertEqual(try openExtractJobs(f), 0)
    }

    /// SIG3: each part keeps its own rating, including parts with commitments (prompt 47, QN1). A part without
    /// a rating uses the whole reply's rating.
    func testEachPartKeepsItsOwnSignal() throws {
        let f = try QueueFixture()
        let id = try stretch(f)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(threeParts().utf8)) as? [String: Any])
        object["signal"] = "normal"; object["signal_confidence"] = "high"
        var parts = try XCTUnwrap(object["parts"] as? [[String: Any]])
        parts[0]["signal"] = "low"; parts[0]["signal_confidence"] = "high"
        parts[1]["signal"] = "low"; parts[1]["signal_confidence"] = "medium"
        object["parts"] = parts
        var items = try XCTUnwrap(object["items"] as? [[String: Any]])
        items[2]["kind"] = "promise"; items[2]["direction"] = "owed_to_me"  // Dana's part holds a commitment (one with no direction is a fact)
        object["items"] = items
        object["sections"] = [["heading": "Notes", "items": [1, 2, 3, 4]]]
        try f.extract(id, String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self))
        let ids = try f.store.conversations().map(\.id)
        XCTAssertEqual(ids.count, 3)
        let signals = try ids.map { part in
            try f.database.queue.read { db in
                RecapLayout.decode(try String.fetchOne(db, sql: "SELECT layout FROM summary WHERE scope='conversation' AND scope_key=?",
                                                       arguments: [String(part)]))?.signal
            }
        }
        XCTAssertEqual(signals, [RecapSignal(level: "low", confidence: "high"), RecapSignal(level: "low", confidence: "medium"),
                                 RecapSignal(level: "normal", confidence: "high")],
                       "its own low; a low holding a commitment stays low; no rating of its own keeps the reply's")
    }

    /// Codex on #401: a model cut at a speaker piece inside a chunk keeps that chunk whole on the
    /// left, so the right card starts at the next chunk. Its part would describe speech the left card
    /// holds, so the reply takes the old path: each side is read on its own.
    func testCutInsideAChunkReadsEachSideInsteadOfReusingTheParts() throws {
        let f = try QueueFixture()
        try f.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO segment(id,start_time,uid) VALUES(1,0,'00000000-0000-0000-0000-000000000001')")
            let words = [TimedTranscript.Word(startUnixMilliseconds: UInt64(t0 + 1_000), endUnixMilliseconds: UInt64(t0 + 9_000), text: "thanks, bye"),
                         TimedTranscript.Word(startUnixMilliseconds: UInt64(t0 + 13_000), endUnixMilliseconds: UInt64(t0 + 19_000), text: "hello there")]
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine,words) VALUES(1,?,?,'thanks, bye hello there','fixture',?)",
                           arguments: [Double(t0) / 1000, Double(t0 + 20_000) / 1000, try TranscriptWordCodec.encode(words, chunkStart: UInt64(t0))])
            try db.execute(sql: "INSERT INTO transcript_change(segment_id,kind,start_time,end_time,words_changed,created_at) VALUES(1,'added',?,?,1,0)", arguments: [t0, t0 + 20_000])
            let owner = try XCTUnwrap(Int64.fetchOne(db, sql: "SELECT id FROM person WHERE is_self=1"))
            try db.execute(sql: "INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,person_id,assignment,confidence) VALUES(1,?,?,?,'S1',?,'owner',1)",
                           arguments: [t0, t0 + 12_000, t0, owner])
            try db.execute(sql: "INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label) VALUES(1,?,?,?,'S2')", arguments: [t0 + 12_000, t0 + 20_000, t0])
        }
        let id = try f.conversation([("Visitor: so, about the plans", t0 + 30_000, t0 + 40_000)])
        let lines = try XCTUnwrap(f.database.queue.read { try ConversationTranscript.read($0, conversationID: id, store: f.store) }).lines
        XCTAssertEqual(lines.map(\.startTime).dropFirst().first, t0 + 13_000, "Line 2 is the second voice's piece of the first chunk")
        try f.extract(id, reply(parts: [Part(line: 1, title: "Goodbye"), Part(line: 2, title: "New visitor")]))
        XCTAssertEqual(try f.count("SELECT count(*) FROM conversation_adjustment WHERE reason=?", [ConversationOperations.oneReadReason]), 0)
        XCTAssertEqual(try spans(f), [[t0, t0 + 20_000], [t0 + 30_000, t0 + 40_000]], "The chunk stays whole on the left")
        XCTAssertNil(try f.store.summary(scope: "conversation", key: String(id)), "The reply's part for the left side is not kept")
        let right = try XCTUnwrap(f.store.conversations().last).id
        XCTAssertNil(try f.store.summary(scope: "conversation", key: String(right)))
        XCTAssertEqual(try f.desired(id).count, 1)
        XCTAssertEqual(try f.desired(right).count, 1)
    }

    /// Codex on #401: the first recap of a half the owner separated may cut it again in one read.
    /// That half keeps the recap the reply wrote for it; nothing is read again.
    /// SEP5 (#709): no automatic cut stands within `ownerCutClearance` (5 min) of the owner's cut, so the show starts
    /// 6 min later. Lines stay under 2 min apart so nothing else closes the conversation.
    func testOneReadCutInsideAnOwnersSeparateKeepsTheHalfsRecap() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("Me: two coffees please", t0, t0 + 10_000), ("Me: thanks, have a good one", t0 + 30_000, t0 + 40_000),
                                     ("Dana: hi, it's Dana calling", t0 + 60_000, t0 + 70_000), ("Dana: about Friday", t0 + 150_000, t0 + 160_000),
                                     ("Dana: dinner at seven", t0 + 240_000, t0 + 250_000), ("Dana: see you then", t0 + 330_000, t0 + 340_000),
                                     ("Host: welcome back to the show", t0 + 420_000, t0 + 430_000)])
        try f.extract(id, reply())
        let op = ConversationOperations(store: f.store, settings: { f.settings }, now: { f.now })
        f.now += 60_000
        _ = try op.separate(id, at: 3)
        let half = try XCTUnwrap(f.store.conversations().first { $0.startTime == t0 + 60_000 }).id
        try f.extract(half, reply(parts: [Part(line: 1, title: "Dana calls"), Part(line: 5, title: "Show", classification: "media")]))
        XCTAssertEqual(try spans(f).suffix(2), [[t0 + 60_000, t0 + 340_000], [t0 + 420_000, t0 + 430_000]])
        let show = try XCTUnwrap(f.store.conversations().last).id
        XCTAssertEqual(try title(f, half), "Dana calls")
        XCTAssertEqual(try title(f, show), "Show")
        XCTAssertEqual(try f.desired(half).count, 0, "The half is not read again")
        XCTAssertEqual(try f.desired(show).count, 0)
    }

    func testSplitPartIsNotSplitAgainUntilNewAudioReachesIt() throws {
        let f = try QueueFixture()
        let id = try stretch(f)
        try f.extract(id, reply(parts: [Part(line: 1, title: "Coffee order"), Part(line: 3, title: "Dana calls")]))
        let part = try XCTUnwrap(f.store.conversations().last).id
        XCTAssertEqual(try spans(f).count, 2)
        // An owner-requested rewrite of the part (as Forget queues one) with boundaries on.
        func reread() throws {
            f.now += 60_000
            try f.write { db in
                let rev = try Int64.fetchOne(db, sql: "SELECT transcript_rev FROM conversation WHERE id=?", arguments: [part])! + 1
                try db.execute(sql: "UPDATE conversation SET transcript_rev=? WHERE id=?", arguments: [rev, part])
                try ExtractionJobs.queue(db, target: String(part), rev: rev, reason: "late_audio", settings: f.settings, now: f.now, ownerRequested: true)
            }
        }
        try reread()
        try f.extract(part, reply(parts: [Part(line: 1, title: "Dana calls"), Part(line: 2, title: "Show")]))
        XCTAssertEqual(try spans(f).count, 2, "No new audio: the part is not split again")
        XCTAssertEqual(try openExtractJobs(f), 0)
        // New audio reaches the part: it may be split again.
        try f.chunk("Dana: one more thing before I go", t0 + 75_000, t0 + 85_000)
        try f.builder.drain()
        XCTAssertEqual(try spans(f).last, [t0 + 60_000, t0 + 100_000])
        try reread()
        try f.extract(part, reply(parts: [Part(line: 1, title: "Dana calls"), Part(line: 3, title: "Show", classification: "media")]))
        XCTAssertEqual(try spans(f), [[t0, t0 + 40_000], [t0 + 60_000, t0 + 85_000], [t0 + 90_000, t0 + 100_000]])
        XCTAssertEqual(try title(f, try XCTUnwrap(f.store.conversations().last).id), "Show")
    }

    /// Audio that lands while a reply for a one-read part is out is not in that reply: its cut is not
    /// applied, as for a reply that read no new audio. The new audio's own read may split the part.
    func testReplyThatReadNoNewAudioDoesNotSplitThePartWhenAudioLandsWhileItIsOut() throws {
        let f = try QueueFixture()
        let id = try stretch(f)
        try f.extract(id, reply(parts: [Part(line: 1, title: "Coffee order"), Part(line: 3, title: "Dana calls")]))
        let part = try XCTUnwrap(f.store.conversations().last).id
        f.now += 60_000
        try f.write { db in
            let rev = try Int64.fetchOne(db, sql: "SELECT transcript_rev FROM conversation WHERE id=?", arguments: [part])! + 1
            try db.execute(sql: "UPDATE conversation SET transcript_rev=? WHERE id=?", arguments: [rev, part])
            try ExtractionJobs.queue(db, target: String(part), rev: rev, reason: "late_audio", settings: f.settings, now: f.now, ownerRequested: true)
        }
        let job = try XCTUnwrap(try f.desired(part).first { $0.state == "queued" })
        let prepared = try f.prepare(job)
        // New audio reaches the part after the request left; the reply never read it.
        try f.chunk("Dana: one more thing before I go", t0 + 75_000, t0 + 85_000)
        try f.builder.drain()
        XCTAssertEqual(try spans(f).last, [t0 + 60_000, t0 + 100_000])
        XCTAssertEqual(try f.respond(prepared, reply(parts: [Part(line: 1, title: "Dana calls"), Part(line: 2, title: "Show")])), .received)
        try f.queue.applyReady()
        XCTAssertEqual(try spans(f).count, 2, "the reply heard no new audio: the part is not split")
        XCTAssertEqual(try title(f, part), "The whole stretch", "the reply was applied as one recap for the part")
    }

    /// The speech a reply read is measured like the `recap_speech_ms` baseline: whole chunks, each
    /// once. Word-timed speaker lines are narrower than their chunks, and one chunk can send two lines;
    /// measuring the lines themselves under-counted, so a reply that read new audio could look settled.
    func testSpeechReadCountsWholeChunksOnceLikeTheBaseline() throws {
        let f = try QueueFixture()
        let id = try stretch(f)
        let line = { (start: Int64, end: Int64) in ExtractionSource(segmentID: 1, startTime: start, endTime: end, quote: "words") }
        let wordTimed = ["c1": line(t0 + 2_000, t0 + 8_000),                          // inside chunk 1, past its start
                         "c2": line(t0 + 30_000, t0 + 33_000), "c3": line(t0 + 35_000, t0 + 39_000),  // two pieces of chunk 2
                         "c4": line(t0 + 61_000, t0 + 69_000)]                        // inside chunk 3
        let whole = Dictionary(uniqueKeysWithValues: [(t0, t0 + 10_000), (t0 + 30_000, t0 + 40_000), (t0 + 60_000, t0 + 70_000), (t0 + 90_000, t0 + 100_000)]
            .enumerated().map { ("c\($0.offset + 1)", line($0.element.0, $0.element.1)) })
        func judged(_ map: [String: ExtractionSource]) throws -> [(ExtractionResult, [String: ExtractionSource])] {
            let result = try ExtractionValidator().validate(Data(reply().utf8), sourceMap: map, people: [], threads: [], existingPeople: [])
            return [(result, map)]
        }
        let span = try XCTUnwrap(f.store.conversations().first { $0.id == id })
        let (read, all, baseline) = try f.database.queue.read { db -> (Int64?, Int64?, Int64) in
            let read = try ConversationOperations.speechRead(db, judgments: judged(wordTimed), from: span.startTime, to: span.endTime)
            let all = try ConversationOperations.speechRead(db, judgments: judged(whole), from: span.startTime, to: span.endTime)
            let baseline = try ConversationBuilder.speechDuration(db, from: span.startTime, to: span.endTime)
            return (read, all, baseline)
        }
        XCTAssertEqual(read, 30_000, "chunks 1 to 3, whole and each once")
        XCTAssertEqual(all, baseline, "every line of the stretch reads exactly the baseline's speech")
    }

    func testOwnerSeparateAndCombineStillWorkOnOneReadParts() throws {
        let f = try QueueFixture()
        let id = try stretch(f)
        try f.extract(id, threeParts())
        let ids = try f.store.conversations().map(\.id)
        let op = ConversationOperations(store: f.store, settings: { f.settings }, now: { f.now })
        f.now += 60_000
        let joined = try op.combine(ids[1], ids[2])
        XCTAssertEqual(try spans(f), [[t0, t0 + 40_000], [t0 + 60_000, t0 + 100_000]])
        XCTAssertEqual(try f.desired(ids[1]).count, 1, "The owner's Combine queues its recap")
        try op.undo(joined)
        XCTAssertEqual(try spans(f).count, 3, "Undo of the Combine restores the parts")
        f.now += 60_000
        _ = try op.separate(id, at: 2)
        XCTAssertEqual(try spans(f), [[t0, t0 + 10_000], [t0 + 30_000, t0 + 40_000], [t0 + 60_000, t0 + 70_000], [t0 + 90_000, t0 + 100_000]])
        let right = try XCTUnwrap(f.store.conversations().first { $0.startTime == t0 + 30_000 }).id
        XCTAssertEqual(try f.desired(right).count, 1, "The owner's Separate queues a recap for the new half")
    }

    func testOldFormatSingleSplitStillParsesAndQueuesBothSides() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("Me: deck delivery?", t0, t0 + 10_000), ("Me: hello, ready for lunch?", t0 + 30_000, t0 + 40_000)])
        var old = try JSONSerialization.jsonObject(with: Data(extraction(items: []).utf8)) as! [String: Any]
        old["looks_like_two"] = true; old["split_at_line"] = 2; old["topic_shift"] = false
        try f.extract(id, String(decoding: try JSONSerialization.data(withJSONObject: old), as: UTF8.self))
        XCTAssertEqual(try spans(f), [[t0, t0 + 10_000], [t0 + 30_000, t0 + 40_000]])
        XCTAssertNil(try f.store.summary(scope: "conversation", key: String(id)), "A schema 4 split still asks for each side's recap")
        XCTAssertEqual(try f.desired(id).count, 1)
        XCTAssertEqual(try f.desired(try XCTUnwrap(f.store.conversations().last).id).count, 1)
        XCTAssertEqual(try f.count("SELECT count(*) FROM conversation_adjustment WHERE reason=?", [ConversationOperations.oneReadReason]), 0)
    }

    func testValidatorReadsBothFormats() throws {
        let map = Dictionary(uniqueKeysWithValues: (1...4).map { ("c\($0)", ExtractionSource(segmentID: 1, startTime: t0 + Int64($0) * 20_000, endTime: t0 + Int64($0) * 20_000 + 10_000, quote: "line \($0)")) })
        func validate(_ text: String) throws -> ExtractionResult {
            try ExtractionValidator().validate(Data(text.utf8), sourceMap: map, people: [], threads: [], existingPeople: [])
        }
        var old = try JSONSerialization.jsonObject(with: Data(extraction(items: []).utf8)) as! [String: Any]
        old["looks_like_two"] = true; old["split_at_line"] = 3
        let legacy = try validate(String(decoding: try JSONSerialization.data(withJSONObject: old), as: UTF8.self))
        XCTAssertFalse(legacy.hasParts); XCTAssertTrue(legacy.parts.isEmpty)
        XCTAssertTrue(legacy.looksLikeTwo); XCTAssertEqual(legacy.splitAtLine, 3)
        let current = try validate(reply(parts: [Part(line: 1, title: "One"), Part(line: 3, title: "Two"), Part(line: 2, title: "Out of order"),
                                                 Part(line: 9, title: "No such line"), Part(line: 4, title: "Three", classification: "media")]))
        XCTAssertTrue(current.hasParts)
        XCTAssertEqual(current.parts.map(\.line), [1, 3, 4], "Parts keep their order; a line that is out of order or missing is dropped")
        XCTAssertEqual(current.parts.map(\.classification), ["conversation", "conversation", "media"])
        XCTAssertEqual(current.splitAtLine, 3); XCTAssertTrue(current.looksLikeTwo)
        XCTAssertEqual(current.title, "The whole stretch", "The recap's own title still describes the whole request")
        let one = try validate(reply(parts: [Part(line: 1, title: "Only")]))
        XCTAssertTrue(one.hasParts); XCTAssertTrue(one.parts.isEmpty); XCTAssertFalse(one.looksLikeTwo)
        let none = try validate(reply())
        XCTAssertNil(none.splitAtLine)
    }

    func testRewriteThatKeepsOneConversationUsesTheWholeRecap() throws {
        let f = try QueueFixture()
        let id = try stretch(f)
        try f.extract(id, reply())
        try f.reextract(id, model: "fixture-2")
        try f.extract(id, threeParts())
        XCTAssertEqual(try spans(f).count, 1, "Redo never moves a boundary")
        XCTAssertEqual(try title(f, id), "The whole stretch")
    }

    /// The right side of a model cut inside a chunk starts at the next chunk, after the cut's own time.
    /// Its first recap cannot join it back with "continues_previous", even if the left side has no recap yet.
    func testContinuationNeverJoinsBackAcrossTheModelsOwnCut() throws {
        let f = try QueueFixture()
        let left = try f.conversation([("Me: left", t0, t0 + 10_000)])
        try f.write { db in
            // A model cut between them, at a time before the right side's first line.
            try db.execute(sql: "INSERT INTO conversation_adjustment(kind,origin,start_time,end_time,at_time,created_at) VALUES('split','model',?,?,?,?)",
                           arguments: [t0, t0 + 70_000, t0 + 30_000, f.now])
        }
        let right = try f.conversation([("Me: right", t0 + 60_000, t0 + 70_000)])
        XCTAssertNotEqual(left, right)
        try f.extract(right, reply(continues: true))
        XCTAssertEqual(try f.store.conversations().map(\.id), [left, right], "The continuation does not undo the model's cut")
    }
}
