import XCTest
import GRDB
@testable import Recap

/// Owner barometers, synthetic from encoded audio through transcription, grouping, queue,
/// extraction validation/apply and persisted recap. Neither fake can access the network.
private struct BarometerLine {
    let start: Int64
    let end: Int64
    let text: String
}
private final class BarometerSTT: STTEngine {
    let results: AsyncThrowingStream<TimedTranscript, Error>
    private let continuation: AsyncThrowingStream<TimedTranscript, Error>.Continuation
    private let lines: [BarometerLine]
    private let offset: Int64
    private var samples = 0
    init(lines: [BarometerLine], offset: Int64) {
        self.lines = lines; self.offset = offset
        let pair = AsyncThrowingStream<TimedTranscript, Error>.makeStream()
        results = pair.stream; continuation = pair.continuation
    }
    func ingest(_ pcm: PCMChunk) async throws { samples += pcm.samples.count }
    func finish() async throws {
        let end = offset + Int64(samples / 16)
        for line in lines where line.start >= offset && line.end <= end {
            continuation.yield(.init(startUnixMilliseconds: UInt64(line.start - offset),
                endUnixMilliseconds: UInt64(line.end - offset), text: line.text, engine: "bar1-fake", isFinal: true))
        }
        continuation.finish()
    }
}

final class BAR1Tests: XCTestCase {
    // Arbitrary synthetic epoch, not an owner's recording.
    private let base = t0

    private func capture(_ f: QueueFixture, lines: [BarometerLine], duration: Int64) async throws -> TranscriptRepository {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bar1-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("synthetic.opus")
        // Standard 20 ms Opus silence packet: acoustics are deliberately outside this test.
        // The fake supplies timestamped words; every quiet interval supplies no transcript.
        let packet = Data([0xF8, 0xFF, 0xFE])
        XCTAssertEqual(try OpusDecoder().decode(packet).count, 320)
        var bytes = CaptureStore.magic
        bytes.appendInteger(CaptureStore.version); bytes.append(OmiGATT.cv1Codec); bytes.appendInteger(UInt64(base))
        for index in 0..<Int(duration / 20) {
            bytes.appendInteger(UInt64(base + Int64(index) * 20))
            bytes.appendInteger(UInt16(truncatingIfNeeded: index)); bytes.appendInteger(UInt16(truncatingIfNeeded: index))
            bytes.appendInteger(UInt64(1)); bytes.append(CaptureSource.live.rawValue)
            bytes.appendInteger(UInt32(packet.count)); bytes.append(packet)
        }
        try bytes.write(to: url)
        let repository = try TranscriptRepository(database: f.database, root: root, rewriteAfterCommit: false)
        try repository.register(url: url)
        var batch: Int64 = 0
        let coordinator = TranscriptionCoordinator(repository: repository, now: { Date(timeIntervalSince1970: Double(f.now) / 1000) }) {
            defer { batch += 600_000 }
            return BarometerSTT(lines: lines, offset: batch)
        }
        try await coordinator.catchUp()
        XCTAssertEqual(try f.count("SELECT count(*) FROM transcript_chunk"), lines.count)
        return repository
    }
    private func builder(_ f: QueueFixture, repository: TranscriptRepository) -> ConversationBuilder {
        var settle = ConversationRules.Settle.standard
        settle.aim = { .none } // Fake transcription is final: no model download/upgrade.
        return ConversationBuilder(store: f.store, coverage: { try repository.coverage(in: $0) }, now: { f.now },
            settings: { f.settings }, tuning: .init(brief: ConversationRules.Brief.captureDefault, settle: settle))
    }
    private func rows(_ f: QueueFixture) throws -> [Row] {
        try f.rows("SELECT * FROM conversation WHERE state!='merged' ORDER BY start_time,id")
    }
    private func reply(title: String, gist: String, item: String, person: String? = nil,
                       split: Int = 0) throws -> String {
        var object = try JSONSerialization.jsonObject(with: Data(extraction(
            people: person.map { [("np1", $0)] } ?? [],
            items: [XItem(kind: item.contains("book") ? "promise" : "decision", text: item, chunks: ["c1"], person: person == nil ? "" : "np1")]).utf8)) as! [String: Any]
        object["title"] = title; object["gist"] = gist
        object.removeValue(forKey: "ambient")
        object["classification"] = "conversation"; object["split_at_line"] = split
        object["looks_like_two"] = split > 0; object["topic_shift"] = false
        return String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }
    private func extractor() -> FakeProcessingHTTP {
        FakeProcessingHTTP { _, body in
            let text = input(of: body)
            // A deterministic semantic fake: unrelated encounters must request a split just
            // as the production prompt instructs. Split children get their own fresh recaps.
            let transcript = text.components(separatedBy: "TRANSCRIPT:\n").last ?? ""
            let birthday = transcript.contains("birthday"), neighbour = transcript.contains("roof")
            let split: Int
            if birthday && neighbour {
                let lines = transcript.components(separatedBy: "\n").filter { $0.hasPrefix("[c") }
                let firstBirthday = lines.first?.contains("birthday") == true
                let index = lines.firstIndex { $0.contains(firstBirthday ? "roof" : "birthday") }!
                split = index + 1
            } else { split = 0 }
            let person = text.contains("with Dana Example") ? "Dana Example" : nil
            let attendee = person ?? "Someone"
            return (xai(try self.reply(title: birthday ? "Birthday at the park" : neighbour ? "Roof repair Friday" : "Launch budget agreed",
                gist: birthday ? "You chose the park for the birthday. You will book it." : neighbour ? "The roof repair is Friday." : "\(attendee) agreed to the launch budget.",
                item: birthday ? "You will book the park for the birthday" : neighbour ? "Roof repair is Friday" : "\(attendee) agreed to the launch budget",
                person: person, split: split)), 200, [:])
        }
    }
    func testCalendarLateStartsAndOverrunKeepEventAndAttendeeThroughRecap() async throws {
        for minutes in [0, 5, 10, 15] {
            let f = try QueueFixture()
            try AccountSettings(database: f.database).set(true, forKey: CalendarPreferences.enabledKey)
            let start: Int64 = 60_000, eventEnd = start + 20 * 60_000, end = eventEnd + 20 * 60_000
            try f.write { db in
                try ConversationHints.storeCalendar(db, [.init(id: "bar1-event", occurrence: base + start, title: "Launch budget with Dana",
                    start: base + start, end: base + eventEnd, others: 1, attendees: ["Dana Example"])], from: base, to: base + end)
            }
            let talkStart = start + Int64(minutes) * 60_000
            // Continuous encounter, turns every minute; no line crosses a transcription batch.
            let lines = stride(from: talkStart, to: end, by: 60_000).map { time in
                BarometerLine(start: time, end: time + 50_000, text: "Dana, we agree the launch budget includes the venue and all supplies for the whole project.")
            }
            f.now = base + end + 900_000
            let repository = try await capture(f, lines: lines, duration: end + 720_000)
            let b = builder(f, repository: repository)
            try b.drain()
            let row = try XCTUnwrap(rows(f).first)
            XCTAssertEqual(try rows(f).count, 1, "\(minutes) min late")
            XCTAssertNotNil(row["calendar_event_id"] as Int64?, "\(minutes) min late plus overrun")
            let id: Int64 = row["id"]
            XCTAssertEqual(try f.rows("SELECT e.event_id FROM calendar_event e JOIN conversation c ON c.calendar_event_id=e.id WHERE c.id=?", [id]).first?["event_id"] as String?, "bar1-event")
            let job = try XCTUnwrap(f.desired(id).first)
            let request = input(of: try f.prepare(job).body)
            XCTAssertTrue(request.contains("CALENDAR: \"Launch budget with Dana\""))
            XCTAssertTrue(request.contains("with Dana Example"), "Invite must reach the extractor for naming")
            try await f.transport(extractor()).launch()
            let recap = try XCTUnwrap(f.store.summary(scope: "conversation", key: String(id)))
            XCTAssertTrue(recap.body.contains("Dana Example"))
            XCTAssertEqual(try f.jobs(id).last?.state, "done")
            try b.rebuildAll()
            XCTAssertNotNil(try rows(f).first?["calendar_event_id"] as Int64?, "Link survives replay")
        }
    }
    private func shortExchange(seconds: Int64, neighbourGap: Int64? = nil, neighbourFirst: Bool = false) async throws {
        let f = try QueueFixture()
        let start: Int64 = 720_000
        let neighbourDuration: Int64 = 120_000
        let birthdayStart = neighbourFirst ? start + neighbourDuration + (neighbourGap ?? 0) : start
        let half = seconds * 500
        // Deliberately fewer than 20 words: sparse speech is still a useful exchange.
        var lines = [BarometerLine(start: birthdayStart, end: birthdayStart + half, text: "Let's plan the birthday at the park?"),
                     BarometerLine(start: birthdayStart + half, end: birthdayStart + seconds * 1000, text: "Yes. I'll book it.")]
        if let gap = neighbourGap {
            let other = neighbourFirst ? start : birthdayStart + seconds * 1000 + gap
            lines += [BarometerLine(start: other, end: other + 60_000, text: "The roof repair will happen Friday morning and we agreed the contractor will bring every tool and all supplies."),
                      BarometerLine(start: other + 60_000, end: other + neighbourDuration, text: "Yes the roof repair is confirmed for Friday and I will make sure the driveway is clear before breakfast.")]
        }
        lines.sort { $0.start < $1.start }
        let end = lines.map(\.end).max()!
        f.now = base + end + 900_000
        let repository = try await capture(f, lines: lines, duration: end + 720_000)
        let b = builder(f, repository: repository)
        try b.drain()
        // With a 5 min gap, extraction first sees the settled chain, then applies its split
        // and queues both children. Run again to consume those new generations.
        let http = extractor(), transport = f.transport(http)
        try await transport.launch()
        try await transport.launch()
        let conversations = try rows(f)
        XCTAssertEqual(conversations.count, neighbourGap == nil ? 1 : 2)
        let birthday = try XCTUnwrap(conversations.first { ($0["start_time"] as Int64) == base + birthdayStart })
        XCTAssertEqual(birthday["end_time"] as Int64, base + birthdayStart + seconds * 1000)
        XCTAssertFalse(birthday["ambient"] as Bool, "Short useful speech must stay visible")
        let id: Int64 = birthday["id"]
        XCTAssertFalse(try f.jobs(id).isEmpty, "Own recap was queued")
        XCTAssertEqual(try f.jobs(id).last?.state, "done")
        let recap = try XCTUnwrap(f.store.summary(scope: "conversation", key: String(id)))
        XCTAssertTrue(recap.body.contains("Birthday at the park"))
        XCTAssertEqual(try f.items(id).map(\.text), ["You will book the park for the birthday"])
        try b.rebuildAll()
        XCTAssertEqual(try rows(f).count, conversations.count, "Replay cannot swallow the short exchange")
        XCTAssertFalse(try rows(f).first { ($0["id"] as Int64) == id }?["ambient"] as Bool? ?? true)
    }
    func testThirtySecondExchangeBetweenLongSilencesGetsOwnRecap() async throws { try await shortExchange(seconds: 30) }
    func testSixtySecondExchangeBetweenLongSilencesGetsOwnRecap() async throws { try await shortExchange(seconds: 60) }
    func testShortExchangeFiveMinutesBeforeAndAfterNeighbour() async throws {
        for seconds: Int64 in [30, 60] {
            for first in [false, true] { try await shortExchange(seconds: seconds, neighbourGap: 300_000, neighbourFirst: first) }
        }
    }
    func testShortExchangeFifteenMinutesBeforeAndAfterNeighbour() async throws {
        for seconds: Int64 in [30, 60] {
            for first in [false, true] { try await shortExchange(seconds: seconds, neighbourGap: 900_000, neighbourFirst: first) }
        }
    }
    func testAutomaticCaptureNeverUsesLengthToDiscardSpeech() {
        XCTAssertNil(ConversationRules.Brief.captureDefault, "Production and tests must both retain short speech for content classification")
    }
    func testCalendarLateArrivalGraceRequiresPositiveOverlap() throws {
        let f = try QueueFixture()
        try f.write { db in
            try ConversationHints.storeCalendar(db, [.init(id: "ended", occurrence: base, title: "Ended meeting",
                start: base, end: base + 600_000, others: 1, attendees: ["Dana Example"])], from: base, to: base + 600_000)
        }
        let id = try f.conversation([("A separate conversation after the meeting ended", base + 600_000, base + 630_000)])
        XCTAssertNil(try f.rows("SELECT calendar_event_id FROM conversation WHERE id=?", [id]).first?["calendar_event_id"] as Int64?)
    }
    func testPromptKeepsShortUsefulConversationAndAllowsEncounterSplit() {
        XCTAssertTrue(ExtractionContract.prompt.contains("When unsure, use conversation"))
        XCTAssertTrue(ExtractionContract.prompt.contains("nothing worth keeping"))
        XCTAssertTrue(ExtractionContract.prompt.contains("This request may hold more than one conversation"))
        XCTAssertFalse(ExtractionContract.prompt.contains("too short to recap"))
        XCTAssertTrue(LocalExtractionContract.windowInstructions.contains("When unsure, conversation"))
        XCTAssertFalse(LocalExtractionContract.windowInstructions.contains("too short to recap"))
    }
    /// BAR1 audit: once the length filter is gone, the next drain shows the short exchanges it hid and queues
    /// their first recap. Hides from the owner or from model classification stay in place.
    func testLengthOnlyHidesFromAnEarlierBuildAreShownAndRecapped() throws {
        let f = try QueueFixture()
        let earlier = ConversationBuilder(store: f.store, coverage: { _ in nil }, now: { f.now }, settings: { f.settings },
                                          tuning: .init(brief: .standard))
        try f.chunk("Party Saturday at two? Yes. Book the bounce house.", base, base + 30_000)
        try f.chunk("Thanks.", base + 1_800_000, base + 1_801_000)
        try f.chunk("Excuse me.", base + 3_600_000, base + 3_601_000)
        try earlier.drain()
        let ids = try f.store.conversations().map(\.id)
        XCTAssertEqual(ids.count, 3)
        let (birthday, modelBrief, ownerHidden) = (ids[0], ids[1], ids[2])
        XCTAssertEqual(try f.count("SELECT count(*) FROM conversation WHERE ambient=1 AND hidden_reason='brief'"), 3, "Fixture: the old filter hid all three")
        XCTAssertEqual(try f.desired(birthday).count, 0)
        try ConversationOperations(store: f.store, settings: { f.settings }, now: { f.now }).markNotConversation(ownerHidden, reason: .brief)
        // The model's own "brief" judgment, recorded as extraction apply records it (origin model).
        try f.write { db in
            let row = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT start_time,end_time FROM conversation WHERE id=?", arguments: [modelBrief]))
            try db.execute(sql: "INSERT INTO conversation_adjustment(kind,origin,start_time,end_time,value,previous_value,reason,created_at) VALUES('ambient','model',?,?,1,1,'brief',?)",
                           arguments: [row["start_time"] as Int64, row["end_time"] as Int64, f.now])
            try ConversationOperations.applyAmbient(db)
        }

        // This build: no length filter.
        try lengthFree(f).drain()
        func state(_ id: Int64) throws -> (Bool, String?) {
            let row = try XCTUnwrap(f.rows("SELECT ambient,hidden_reason FROM conversation WHERE id=?", [id]).first)
            return (row["ambient"] as Bool, row["hidden_reason"] as String?)
        }
        XCTAssertEqual(try state(birthday).0, false, "A length-only hide from an earlier build must be lifted")
        XCTAssertEqual(try f.desired(birthday).count, 1, "and the short conversation queued for its first recap")
        XCTAssertEqual(try state(ownerHidden).0, true, "The owner's own hide stands")
        XCTAssertEqual(try f.desired(ownerHidden).count, 0)
        XCTAssertEqual(try state(modelBrief).0, true, "A content classification stands")
        XCTAssertEqual(try state(modelBrief).1, "brief")
        // Idempotent: another drain and a full replay record nothing new.
        let ledger = try f.count("SELECT count(*) FROM conversation_adjustment")
        try lengthFree(f).drain(); try lengthFree(f).rebuildAll(); try lengthFree(f).drain()
        XCTAssertEqual(try f.count("SELECT count(*) FROM conversation_adjustment"), ledger)
        XCTAssertEqual(try state(birthday).0, false)
        XCTAssertEqual(try f.desired(birthday).count, 1)
    }
    private func lengthFree(_ f: QueueFixture) -> ConversationBuilder {
        ConversationBuilder(store: f.store, coverage: { _ in nil }, now: { f.now }, settings: { f.settings },
                            tuning: .init(brief: ConversationRules.Brief.captureDefault))
    }
}
