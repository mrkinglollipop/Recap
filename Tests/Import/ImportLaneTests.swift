import XCTest
import GRDB
@testable import Recap

/// IM3: the import lane. One conversation per `ready` import (IR1), closed by the sealed rule (C2,
/// IR4), read back only through its own segments, kept apart from every pendant reader that finds
/// conversations by time (C3), and removed safely by Delete this import. Real `RecapDatabase`,
/// `ConversationBuilder`, `TranscriptRepository`, `ProcessingForget`, `OwnerJournal`, `KeywordSearch`,
/// `ProcessingQueue` and `OutsideAudioPlacement`; only time and the provider are faked.
final class ImportLaneTests: ForgetTestCase {
    private static let base: Int64 = 1_794_405_720_000 // 2026-11-11 14:02 UTC
    private func at(_ seconds: Int64) -> Int64 { Self.base + seconds * 1000 }

    /// An in-memory database with the real repository (for `coverage(in:)`), a UTC store and a builder
    /// that closes against `coverage` when `useCoverage` is set, otherwise against a far-future `now`.
    private final class Lanes {
        let root: URL
        let database: RecapDatabase
        let repository: TranscriptRepository
        let store: ProcessingStore
        var now: Int64 = 9_000_000_000_000
        var useCoverage = false
        lazy var builder = ConversationBuilder(store: store, coverage: { [unowned self] db in self.useCoverage ? try self.repository.coverage(in: db) : nil },
                                               now: { [unowned self] in self.now },
                                               settings: { .init(provider: "xai", model: "grok-4.7", effort: "low") })
        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("im3-lanes-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            database = try RecapDatabase(path: ":memory:")
            repository = try TranscriptRepository(database: database, root: root, isFileOpen: { _ in false })
            repository.firstListingFinished()
            var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(secondsFromGMT: 0)!
            store = ProcessingStore(database: database, calendar: calendar, now: { 9_000_000_000_000 })
        }
        deinit { try? FileManager.default.removeItem(at: root) }
        func write(_ body: (Database) throws -> Void) throws { try database.queue.write(body) }
        func count(_ sql: String, _ arguments: StatementArguments = []) throws -> Int { try database.queue.read { try Int.fetchOne($0, sql: sql, arguments: arguments)! } }
        func rows(_ sql: String, _ arguments: StatementArguments = []) throws -> [Row] { try database.queue.read { try Row.fetchAll($0, sql: sql, arguments: arguments) } }
        func drain() throws { try builder.drain() }
        /// A pendant chunk on `segment` (created sealed unless `sealed` is false), with its outbox row.
        func pendant(_ text: String, _ start: Int64, _ end: Int64, segment: Int64 = 1, sealed: Bool = true, announce: Bool = true) throws {
            try write { db in
                if try !Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM segment WHERE id=?)", arguments: [segment])! {
                    try db.execute(sql: "INSERT INTO segment(id,start_time,uid,audio_path) VALUES(?,?,?,?)",
                                   arguments: [segment, Double(start) / 1000, String(format: "00000000-0000-0000-0000-%012ld", Int(segment)), "audio/live/\(segment).opuslog"])
                    try db.execute(sql: "INSERT INTO transcription_progress(segment_id,sealed) VALUES(?,?)", arguments: [segment, sealed ? 1 : 0])
                }
                try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(?,?,?,?,'fixture')",
                               arguments: [segment, Double(start) / 1000, Double(end) / 1000, text])
                if announce {
                    try db.execute(sql: "INSERT INTO transcript_change(segment_id,kind,start_time,end_time,words_changed,created_at) VALUES(?,'added',?,?,1,0)", arguments: [segment, start, end])
                }
            }
        }
        /// An import row and one segment (with a progress row unless `sealed` is nil), as registration leaves them.
        func addImport(id: Int64, kind: String = "audio", state: String = "ready", recordedAt: Int64, duration: Int64, segment: Int64,
                       sealed: Bool? = true, timing: String? = nil, timeKnown: Bool = true) throws {
            try write { db in
                try db.execute(sql: """
                    INSERT INTO outside_import(id,uid,kind,door,recorded_at,time_source,time_known,timing,duration_ms,state,created_at)
                    VALUES(?,?,?,?,?,'owner',?,?,?,?,0)
                    """, arguments: [id, "imp-\(id)", kind, kind == "text" ? "paste" : "picker", recordedAt, timeKnown ? 1 : 0, timing, duration, state])
                try addSegment(db, importID: id, kind: kind, segment: segment, start: recordedAt, end: recordedAt + duration, sealed: sealed)
            }
        }
        func addSegment(_ db: Database, importID: Int64, kind: String = "audio", segment: Int64, start: Int64, end: Int64, sealed: Bool?) throws {
            try db.execute(sql: "INSERT INTO segment(id,start_time,end_time,uid,kind,import_id,audio_path) VALUES(?,?,?,?,?,?,?)",
                           arguments: [segment, Double(start) / 1000, Double(end) / 1000, String(format: "10000000-0000-0000-0000-%012ld", Int(segment)),
                                       kind, importID, kind == "text" ? nil : "audio/external/imp-\(importID)/\(segment).opuslog"])
            if let sealed { try db.execute(sql: "INSERT INTO transcription_progress(segment_id,sealed) VALUES(?,?)", arguments: [segment, sealed ? 1 : 0]) }
        }
        func importChunk(_ text: String, _ start: Int64, _ end: Int64, segment: Int64, announce: Bool = true) throws {
            try write { db in
                try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(?,?,?,?,'fixture')",
                               arguments: [segment, Double(start) / 1000, Double(end) / 1000, text])
                if announce {
                    try db.execute(sql: "INSERT INTO transcript_change(segment_id,kind,start_time,end_time,words_changed,created_at) VALUES(?,'added',?,?,1,0)", arguments: [segment, start, end])
                }
            }
        }
        func outbox(_ segment: Int64, kind: String, _ start: Int64, _ end: Int64, words: Bool) throws {
            try write { try $0.execute(sql: "INSERT INTO transcript_change(segment_id,kind,start_time,end_time,words_changed,created_at) VALUES(?,?,?,?,?,0)",
                                       arguments: [segment, kind, start, end, words ? 1 : 0]) }
        }
        func lane(_ importID: Int64) throws -> Row? { try rows("SELECT * FROM conversation WHERE import_id=?", [importID]).first }
        func jobs(_ conversation: Int64) throws -> [ProcessingQueue.Job] {
            try database.queue.read { try Row.fetchAll($0, sql: "SELECT * FROM job WHERE target=? ORDER BY id", arguments: [String(conversation)]).map(ProcessingQueue.Job.init) }
        }
        /// Every non-merged pendant conversation as its span and the texts `transcriptLines` gives it.
        func pendantSets() throws -> [String] {
            try database.queue.read { db in
                try Row.fetchAll(db, sql: "SELECT start_time,end_time FROM conversation WHERE state!='merged' AND import_id IS NULL ORDER BY start_time").map { row in
                    let start: Int64 = row["start_time"], end: Int64 = row["end_time"]
                    return "\(start)-\(end):" + (try store.transcriptLines(db, startTime: start, endTime: end + 1).map(\.text).sorted().joined(separator: ","))
                }
            }
        }
        func importSets() throws -> [String] {
            try rows("SELECT import_id,start_time,end_time,state FROM conversation WHERE import_id IS NOT NULL ORDER BY import_id").map {
                "\($0["import_id"] as Int64):\($0["start_time"] as Int64)-\($0["end_time"] as Int64):\($0["state"] as String)"
            }
        }
        func runRow() throws {
            try write { try $0.execute(sql: "INSERT OR IGNORE INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(1,'journal_replay','journal',0,'journal','journal',1,1,'journal',0)") }
        }
    }

    /// A seeded generator for the arrival orders (xorshift64*).
    private struct LaneOrder: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 { state ^= state >> 12; state ^= state << 25; state ^= state >> 27; return state &* 2_685_821_657_736_338_717 }
    }

    // MARK: - Lanes (R50, IR1, C2)

    /// Catches lane leakage and order dependence: pendant chunks plus imports that overlap a pendant
    /// conversation, sit next to it at 0 s, 30 s and 300 s, and lie wholly inside it, fed in 50 seeded
    /// arrival orders of four or five batches with a drain after each, give the same pendant chunk sets
    /// and exactly one conversation per import with the same span.
    func testEveryArrivalOrderGivesTheSameLanes() throws {
        let pendant: [(String, Int64, Int64)] = [("p one", at(0), at(5)), ("p two", at(20), at(25)), ("p three", at(50), at(60)),
                                                 ("p four", at(400), at(405)), ("p five", at(430), at(440))]
        let imports: [(id: Int64, recorded: Int64, duration: Int64, chunks: [(String, Int64, Int64)])] = [
            (1, at(15), 30_000, [("overlap a", at(15), at(18)), ("overlap b", at(30), at(33))]),
            (2, at(60), 20_000, [("adjacent zero", at(60), at(62))]),
            (3, at(90), 20_000, [("adjacent thirty", at(90), at(92))]),
            (4, at(360), 20_000, [("adjacent three hundred", at(360), at(362))]),
            (5, at(21), 2_000, [("inside", at(21), at(22))])]
        enum Event { case pendant(String, Int64, Int64), imported(String, Int64, Int64, Int64) }
        var events = pendant.map { Event.pendant($0.0, $0.1, $0.2) }
        for lane in imports { events += lane.chunks.map { Event.imported($0.0, $0.1, $0.2, 100 + lane.id) } }
        var reference: (pendant: [String], imports: [String])?
        for seed in 1...50 {
            let f = try Lanes()
            for lane in imports { try f.addImport(id: lane.id, recordedAt: lane.recorded, duration: lane.duration, segment: 100 + lane.id) }
            var order = LaneOrder(state: UInt64(seed) &* 0x9E37_79B9_7F4A_7C15 | 1)
            let shuffled = events.shuffled(using: &order)
            let batches = 4 + Int(order.next() % 2)
            for batch in 0..<batches {
                for event in shuffled.enumerated().filter({ $0.offset % batches == batch }).map(\.element) {
                    switch event {
                    case .pendant(let text, let start, let end): try f.pendant(text, start, end)
                    case .imported(let text, let start, let end, let segment): try f.importChunk(text, start, end, segment: segment)
                    }
                }
                try f.drain()
            }
            let result = (try f.pendantSets(), try f.importSets())
            if let reference {
                XCTAssertEqual(result.0, reference.pendant, "seed \(seed)"); XCTAssertEqual(result.1, reference.imports, "seed \(seed)")
            } else { reference = result }
            XCTAssertEqual(try f.count("SELECT count(*) FROM conversation WHERE import_id IS NOT NULL AND state='merged'"), 0)
        }
        XCTAssertEqual(reference?.pendant, ["\(at(0))-\(at(60)):p one,p three,p two", "\(at(400))-\(at(440)):p five,p four"])
        XCTAssertEqual(reference?.imports, imports.map { "\($0.id):\($0.recorded)-\($0.recorded + $0.duration):closed" })
    }

    /// Catches the 120 s rule or the merge path reaching an import: an import whose chunks are 3 minutes
    /// apart stays one conversation; pendant chunks at the same times make two, and a later pendant chunk
    /// joins those two while the import row is never merged and its item never moves (nor does an item
    /// move into it).
    func testAnImportNeverSplitsJoinsOrTradesItems() throws {
        let f = try Lanes()
        try f.addImport(id: 1, recordedAt: at(0), duration: 400_000, segment: 101)
        try f.importChunk("import early", at(0), at(5), segment: 101)
        try f.importChunk("import late", at(185), at(190), segment: 101)
        try f.pendant("pendant early", at(0), at(5)); try f.pendant("pendant late", at(185), at(190))
        try f.drain()
        let lane = try XCTUnwrap(try f.lane(1))
        let laneID: Int64 = lane["id"]
        XCTAssertEqual(try f.count("SELECT count(*) FROM conversation WHERE import_id=1"), 1)
        XCTAssertEqual([lane["start_time"] as Int64, lane["end_time"] as Int64], [at(0), at(400)])
        XCTAssertEqual(try f.pendantSets().count, 2, "the pendant lane splits at the same 3-minute gap")
        let later: Int64 = try XCTUnwrap(f.rows("SELECT id FROM conversation WHERE import_id IS NULL AND start_time=?", [at(185)]).first?["id"])
        try f.runRow()
        try f.write { db in
            try db.execute(sql: "INSERT INTO item(id,uid,conversation_id,run_id,kind,text,confidence) VALUES(1,'import-item',?,1,'fact','i','high'),(2,'pendant-item',?,1,'fact','p','high')",
                           arguments: [laneID, later])
            try db.execute(sql: "INSERT INTO item_source(item_id,segment_id,start_time,end_time,quote) VALUES(1,101,?,?,'i'),(2,1,?,?,'p')",
                           arguments: [at(185), at(186), at(186), at(187)])
        }
        try f.pendant("pendant bridge", at(90), at(95))
        try f.importChunk("import much later", at(390), at(395), segment: 101)
        try f.drain()
        XCTAssertEqual(try f.pendantSets(), ["\(at(0))-\(at(190)):pendant bridge,pendant early,pendant late"])
        XCTAssertEqual(try f.count("SELECT count(*) FROM conversation WHERE import_id=1 AND state!='merged'"), 1)
        XCTAssertEqual(try f.count("SELECT count(*) FROM conversation WHERE state='merged' AND (import_id IS NOT NULL OR merged_into=?)", [laneID]), 0)
        XCTAssertEqual(try f.count("SELECT conversation_id FROM item WHERE id=1"), Int(laneID), "the import's item stays")
        let pendantOwner = try f.count("SELECT conversation_id FROM item WHERE id=2")
        XCTAssertNotEqual(Int64(pendantOwner), laneID, "no pendant item moves into the import")
        XCTAssertEqual(try f.count("SELECT count(*) FROM conversation WHERE id=? AND import_id IS NULL AND state!='merged'", [pendantOwner]), 1)
    }

    /// Catches an import holding back today (IR4): a 3-hour unsealed import dated today leaves the same drain
    /// closing the same pendant rows against the real `TranscriptRepository.coverage(in:)`.
    func testAnUnsealedImportLeavesTodaysClosesUnchanged() throws {
        func closes(withImport: Bool) throws -> (closed: [Int64], open: [Int64], coverage: Int64?) {
            let f = try Lanes()
            f.useCoverage = true
            f.now = at(3 * 3600)
            try f.pendant("morning", at(0), at(10), segment: 1)
            try f.pendant("midday", at(3600), at(3610), segment: 2)
            try f.pendant("still going", at(9000), at(9010), segment: 3, sealed: false)
            try f.write { try $0.execute(sql: "UPDATE transcription_progress SET consumed_through_ms=? WHERE segment_id=3", arguments: [self.at(9050)]) }
            if withImport {
                try f.addImport(id: 9, recordedAt: at(-600), duration: 3 * 3_600_000, segment: 900, sealed: false)
                try f.importChunk("imported lecture", at(-600), at(-590), segment: 900)
                try f.write { try $0.execute(sql: "UPDATE transcription_progress SET consumed_through_ms=? WHERE segment_id=900", arguments: [self.at(-590)]) }
            }
            try f.drain()
            if withImport { XCTAssertEqual(try f.lane(9)?["state"] as String?, "open", "an unsealed import stays open") }
            let rows = try f.rows("SELECT start_time,state FROM conversation WHERE import_id IS NULL ORDER BY start_time")
            return (rows.filter { ($0["state"] as String) == "closed" }.map { $0["start_time"] }, rows.filter { ($0["state"] as String) == "open" }.map { $0["start_time"] },
                    try f.repository.coverage())
        }
        let without = try closes(withImport: false), with = try closes(withImport: true)
        XCTAssertEqual(with.closed, without.closed); XCTAssertEqual(with.open, without.open); XCTAssertEqual(with.coverage, without.coverage)
        XCTAssertEqual(without.closed, [at(0), at(3600)]); XCTAssertEqual(without.open, [at(9000)])
    }

    /// Catches an import built early, or never: nothing while `converting` or `failed`; at `ready` the next
    /// drain builds its span, local day, no place and its `import_id`; a `ready` import with no outbox row is
    /// built on the first drain (the backfill); `rebuildAll` builds it too and closes and queues nothing.
    func testAnImportIsBuiltOnlyOnceReady() throws {
        let f = try Lanes()
        try f.addImport(id: 1, state: "converting", recordedAt: at(0), duration: 90_000, segment: 101)
        try f.addImport(id: 2, state: "failed", recordedAt: at(0), duration: 90_000, segment: 102)
        try f.importChunk("words", at(1), at(3), segment: 101)
        try f.drain()
        XCTAssertNil(try f.lane(1)); XCTAssertNil(try f.lane(2))
        XCTAssertEqual(try f.count("SELECT count(*) FROM transcript_change"), 0, "the outbox row goes; the build reads outside_import")
        try f.write { try $0.execute(sql: "UPDATE outside_import SET state='ready' WHERE id=1") }
        try f.drain()
        let lane = try XCTUnwrap(try f.lane(1))
        XCTAssertEqual(lane["start_time"] as Int64, at(0)); XCTAssertEqual(lane["end_time"] as Int64, at(90))
        XCTAssertEqual(lane["day"] as String, "2026-11-11"); XCTAssertNil(lane["place_id"] as Int64?)
        XCTAssertEqual(lane["transcript_rev"] as Int64, 0)
        XCTAssertNil(try f.lane(2))

        let backfill = try Lanes()
        try backfill.addImport(id: 3, recordedAt: at(0), duration: 0, segment: 103)
        try backfill.drain()
        XCTAssertEqual(try backfill.importSets(), ["3:\(at(0))-\(at(0)):closed"], "no speech: built and closed with no job")
        XCTAssertEqual(try backfill.count("SELECT count(*) FROM job"), 0)

        let rebuilt = try Lanes()
        try rebuilt.addImport(id: 4, recordedAt: at(0), duration: 60_000, segment: 104)
        try rebuilt.importChunk("spoken", at(1), at(3), segment: 104, announce: false)
        try rebuilt.pendant("pendant", at(500), at(505), announce: false)
        try rebuilt.builder.rebuildAll()
        XCTAssertEqual(try rebuilt.importSets(), ["4:\(at(0))-\(at(60)):open"])
        XCTAssertEqual(try rebuilt.count("SELECT count(*) FROM conversation WHERE state!='open'"), 0)
        XCTAssertEqual(try rebuilt.count("SELECT count(*) FROM job"), 0)
    }

    func testFeedAudioSubjectAfterAcknowledgementAndLateWords() throws {
        let f = try Lanes()
        try f.addImport(id: 7, recordedAt: at(0), duration: 60_000, segment: 101, sealed: false)
        try f.drain()
        let id: Int64 = try XCTUnwrap(f.lane(7))["id"]
        let item = ClaudeFeedItem(id: 14, kind: "import_audio", payload: ClaudeFeedPayload(url: "https://fixture.invalid/a.wav"))
        try f.write { try ClaudeFeedStore.record($0, account: "fixture", item: item, importID: 7) }
        let feed = ClaudeFeedStore(database: f.database)
        try feed.advance(account: "fixture", id: 14)
        func mirrored() throws -> Data? {
            try f.database.queue.read { try MirrorDocument.readAll($0, store: f.store).documents[String(id)] }
        }
        XCTAssertNil(try mirrored())
        XCTAssertTrue(try f.repository.recapConversations().isEmpty)
        try f.importChunk("Garden", at(1), at(3), segment: 101)
        try f.write { try $0.execute(sql: "UPDATE transcription_progress SET sealed=1 WHERE segment_id=101") }
        try f.drain()
        XCTAssertEqual(try f.jobs(id).count, 1)
        try f.runRow()
        try f.write { db in
            try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation',?,?,0,1)",
                           arguments: [String(id), #"{"title":"Seed exchange","gist":"Plan the spring garden."}"#])
        }
        let document = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(mirrored())) as? [String: Any])
        let card = try XCTUnwrap(f.repository.recapConversations().first)
        XCTAssertEqual(card.conversationID, id)
        XCTAssertEqual(card.homeTitle, "Seed exchange")
        XCTAssertEqual(document["title"] as? String, card.homeTitle)
        XCTAssertNotEqual(try feed.activity(account: "fixture").first?.title, card.homeTitle)
        try f.write { try $0.execute(sql: "UPDATE claude_feed_application SET title='Chosen title' WHERE import_id=7") }
        XCTAssertEqual(try f.repository.recapConversations().first?.homeTitle, "Chosen title")
        try f.write { try $0.execute(sql: "UPDATE summary SET title_owner_edited=1 WHERE scope='conversation'") }
        XCTAssertEqual(try f.repository.recapConversations().first?.homeTitle, "Seed exchange")
    }

    @MainActor func testAudioImportTitleProvenanceOnHomeAndOpenRecap() throws {
        for supplied in [nil, "Audio recording", "Orchard visit"] as [String?] {
            let f = try Lanes()
            try f.addImport(id: 7, recordedAt: at(0), duration: 60_000, segment: 101)
            try f.importChunk("Garden", at(1), at(3), segment: 101)
            try f.drain()
            let id: Int64 = try XCTUnwrap(f.lane(7))["id"]
            let item = ClaudeFeedItem(id: 14, kind: "import_audio", payload: .init(title: supplied))
            try f.runRow()
            try f.write { db in
                try ClaudeFeedStore.record(db, account: "fixture", item: item, importID: 7)
                try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation',?,?,0,1)",
                               arguments: [String(id), #"{"title":"Seed exchange","gist":"Plan the spring garden."}"#])
            }
            let feed = ClaudeFeedStore(database: f.database)
            try feed.advance(account: "fixture", id: 14)
            let card = try XCTUnwrap(f.repository.recapConversations().first)
            XCTAssertEqual(card.homeTitle, supplied ?? "Seed exchange")
            XCTAssertEqual(RecapView.title(card), card.homeTitle)
            XCTAssertEqual(try feed.activity(account: "fixture").first?.title, supplied ?? ClaudeFeedStore.audioActivityTitle)
            try f.write { db in
                try db.execute(sql: "UPDATE summary SET title_owner_edited=1,body=? WHERE scope='conversation'",
                               arguments: [#"{"title":"My spring notes","gist":"Plan the spring garden."}"#])
            }
            let renamed = try XCTUnwrap(f.repository.recapConversations().first)
            XCTAssertEqual(renamed.homeTitle, "My spring notes")
            XCTAssertEqual(RecapView.title(renamed), renamed.homeTitle)
        }
    }

    func testImportedPhoneFailureReachesHome() throws {
        let f = try Lanes()
        try f.addImport(id: 7, recordedAt: at(0), duration: 60_000, segment: 101)
        try f.importChunk("Garden", at(1), at(3), segment: 101)
        try f.drain()
        try f.write { try $0.execute(sql: "UPDATE job SET state='failed', attempts=5, error='incomplete' WHERE kind='extract'") }
        let card = try XCTUnwrap(f.repository.recapConversations().first)
        let detail = try f.store.recapDetail(for: card)
        XCTAssertNotNil(detail.failure)
        XCTAssertFalse(detail.serverRecapFailed)
        XCTAssertTrue(card.recapFailed)
        XCTAssertEqual(card.homeGist, RecapConversation.recapFailedNote)
    }

    /// A personal-model wait is the same first-recap state on Home's imported row and on its recap page.
    func testImportedOwnModelWaitReachesHomeAndRecapPage() throws {
        let f = try Lanes()
        try f.addImport(id: 7, recordedAt: at(0), duration: 60_000, segment: 101)
        try f.importChunk("Garden", at(1), at(3), segment: 101)
        try f.drain()
        let laneID: Int64 = try XCTUnwrap(try f.lane(7)?["id"])
        let job = try XCTUnwrap(try f.database.queue.read { db in
            try Row.fetchOne(db, sql: "SELECT id FROM job WHERE kind='extract' AND target=? AND desired=1 AND part<=parts ORDER BY id DESC LIMIT 1",
                             arguments: [String(laneID)])
        })
        let jobID: Int64 = job["id"]
        try f.write { try $0.execute(sql: "UPDATE job SET state='queued', error=? WHERE id=?", arguments: [OwnModelRecapRetry.waiting, jobID]) }
        let card = try XCTUnwrap(f.repository.recapConversations().first)
        let detail = try f.store.recapDetail(for: card)
        XCTAssertTrue(detail.waitingOnOwnModel)
        XCTAssertTrue(card.waitingOnOwnModel)
        XCTAssertEqual(card.homeGist, RecapConversation.waitingForComputerNote)
        XCTAssertEqual(RecapView.writingState(card, detail: detail), card.homeGist)
        // A stale list snapshot yields to the page's live detail instead of saying the recap is being written.
        var stale = card
        stale.waitingOnOwnModel = false
        XCTAssertEqual(RecapView.writingState(stale, detail: detail), RecapConversation.waitingForComputerNote)
    }

    /// Catches the wrong close trigger or duplicate jobs (C2): an audio import stays open until every segment
    /// is sealed, then closes with exactly one live `import` job at its revision; a text import closes and
    /// queues on its first drain whatever its progress row; a sealed import with no chunks closes with no job,
    /// and a later `added` row queues `late_audio`; a second drain changes nothing.
    func testTheSealedRuleClosesAnImport() throws {
        let f = try Lanes()
        try f.addImport(id: 1, recordedAt: at(0), duration: 60_000, segment: 101, sealed: false)
        try f.write { try f.addSegment($0, importID: 1, segment: 111, start: at(30), end: at(60), sealed: true) }
        try f.importChunk("audio words", at(1), at(3), segment: 101)
        try f.addImport(id: 2, kind: "text", recordedAt: at(100), duration: 60_000, segment: 102, sealed: nil, timing: "given")
        try f.importChunk("Dana: text words", at(101), at(103), segment: 102)
        try f.addImport(id: 3, recordedAt: at(200), duration: 60_000, segment: 103)
        try f.drain()
        let audio: Int64 = try XCTUnwrap(f.lane(1))["id"], text: Int64 = try XCTUnwrap(f.lane(2))["id"], silent: Int64 = try XCTUnwrap(f.lane(3))["id"]
        XCTAssertEqual(try f.lane(1)?["state"] as String?, "open", "one segment unsealed")
        XCTAssertEqual(try f.jobs(audio).count, 0)
        XCTAssertEqual(try f.lane(2)?["state"] as String?, "closed")
        XCTAssertEqual(try f.jobs(text).map { "\($0.kind)|\($0.reason)|\($0.route)|\($0.inputRev)" }, ["extract|import|live|0"])
        XCTAssertEqual(try f.lane(3)?["state"] as String?, "closed")
        XCTAssertEqual(try f.jobs(silent).count, 0, "no speech, no job")

        try f.write { try $0.execute(sql: "UPDATE transcription_progress SET sealed=1 WHERE segment_id=101") }
        try f.drain()
        XCTAssertEqual(try f.lane(1)?["state"] as String?, "closed")
        XCTAssertEqual(try f.jobs(audio).map { "\($0.kind)|\($0.reason)|\($0.route)|\($0.inputRev)|\($0.state)" }, ["extract|import|live|0|queued"])

        try f.importChunk("late words", at(201), at(203), segment: 103)
        try f.drain()
        XCTAssertEqual(try f.lane(3)?["transcript_rev"] as Int64?, 1)
        XCTAssertEqual(try f.jobs(silent).map { "\($0.reason)|\($0.route)|\($0.inputRev)" }, ["late_audio|live|1"])

        let before = try f.rows("SELECT * FROM conversation ORDER BY id").map(\.description) + (try f.rows("SELECT * FROM job ORDER BY id").map(\.description))
        try f.drain()
        XCTAssertEqual(try f.rows("SELECT * FROM conversation ORDER BY id").map(\.description) + (try f.rows("SELECT * FROM job ORDER BY id").map(\.description)), before)
    }

    /// Catches an import's later rows handled unlike the pendant lane, or touching a pendant row: after close,
    /// a `replaced` row with no word change bumps nothing (R8); changed words bump and queue `transcript_replaced`
    /// on the batch route; `added` bumps and queues `late_audio`. Once the recap is written (WRITE1 #143) later
    /// rows still bump the revision but never clear the recap or queue an automatic rewrite.
    /// A pendant conversation in the same minutes is unchanged throughout.
    func testAfterCloseAnImportMirrorsThePendantRules() throws {
        let f = try Lanes()
        try f.pendant("pendant same minutes", at(0), at(30))
        try f.addImport(id: 1, recordedAt: at(0), duration: 60_000, segment: 101)
        try f.importChunk("imported same minutes", at(1), at(20), segment: 101)
        try f.drain()
        let lane: Int64 = try XCTUnwrap(f.lane(1))["id"]
        let pendantBefore = try f.rows("SELECT * FROM conversation WHERE import_id IS NULL").map(\.description)
        let pendantJobs = try f.rows("SELECT * FROM job WHERE target IN (SELECT CAST(id AS TEXT) FROM conversation WHERE import_id IS NULL)").map(\.description)
        try f.runRow()
        func summaries() throws -> Int { try f.count("SELECT count(*) FROM summary WHERE scope_key=?", [String(lane)]) }

        try f.outbox(101, kind: "replaced", at(1), at(20), words: false)
        try f.drain()
        XCTAssertEqual(try f.lane(1)?["transcript_rev"] as Int64?, 0); XCTAssertEqual(try f.jobs(lane).count, 1)

        try f.outbox(101, kind: "replaced", at(1), at(20), words: true)
        try f.drain()
        XCTAssertEqual(try f.lane(1)?["transcript_rev"] as Int64?, 1)
        XCTAssertEqual(try f.jobs(lane).last.map { "\($0.reason)|\($0.route)|\($0.inputRev)" }, "transcript_replaced|batch|1")

        try f.importChunk("imported added later", at(40), at(45), segment: 101)
        try f.drain()
        XCTAssertEqual(try f.lane(1)?["transcript_rev"] as Int64?, 2)
        XCTAssertEqual(try f.jobs(lane).last.map { "\($0.reason)|\($0.route)|\($0.inputRev)" }, "late_audio|live|2")
        XCTAssertEqual(try f.jobs(lane).filter { $0.desired && $0.state != "superseded" }.count, 1, "one desired generation")

        // WRITE1: the recap is written; later rows of the import keep it and buy no automatic rewrite.
        try f.write { try $0.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation',?,'{\"title\":\"t\",\"gist\":\"g\"}',2,1)", arguments: [String(lane)]) }
        let jobsWithRecap = try f.jobs(lane).count
        try f.outbox(101, kind: "replaced", at(1), at(20), words: true)
        try f.drain()
        XCTAssertEqual(try f.lane(1)?["transcript_rev"] as Int64?, 3)
        XCTAssertEqual(try f.jobs(lane).count, jobsWithRecap, "changed words after the recap queue nothing")
        XCTAssertEqual(try summaries(), 1)

        try f.importChunk("imported added after the recap", at(50), at(55), segment: 101)
        try f.drain()
        XCTAssertEqual(try f.lane(1)?["transcript_rev"] as Int64?, 4)
        XCTAssertEqual(try f.jobs(lane).count, jobsWithRecap, "added words after the recap queue nothing")
        XCTAssertEqual(try summaries(), 1, "the written recap is kept")

        XCTAssertEqual(try f.rows("SELECT * FROM conversation WHERE import_id IS NULL").map(\.description), pendantBefore)
        XCTAssertEqual(try f.rows("SELECT * FROM job WHERE target IN (SELECT CAST(id AS TEXT) FROM conversation WHERE import_id IS NULL)").map(\.description), pendantJobs)
    }

    // MARK: - Forget and journal lanes (C3)

    /// Catches a pendant Forget deleting an import's conversation as "wholly covered" (line 134): a Forget
    /// over a range that covers the import's whole span leaves its row, summary and revision as they were,
    /// and deletes the wholly covered pendant conversation as before.
    func testAPendantForgetLeavesAnImportConversationAlone() async throws {
        let f = try ForgetFixture()
        let pendant = try f.conversation([("pendant to forget", at(0), at(10))])
        try f.write { db in
            try db.execute(sql: "INSERT INTO outside_import(id,uid,kind,door,recorded_at,time_source,duration_ms,state,created_at) VALUES(1,'imp-1','audio','picker',?,'owner',5000,'ready',0)", arguments: [self.at(1)])
            try db.execute(sql: "INSERT INTO segment(id,start_time,end_time,uid,import_id) VALUES(70,?,?,'10000000-0000-0000-0000-000000000070',1)", arguments: [Double(self.at(1)) / 1000, Double(self.at(6)) / 1000])
            try db.execute(sql: "INSERT INTO transcription_progress(segment_id,sealed) VALUES(70,1)")
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(70,?,?,'imported words','fixture')", arguments: [Double(self.at(2)) / 1000, Double(self.at(4)) / 1000])
        }
        try f.builder.drain()
        let lane: Int64 = try XCTUnwrap(f.value("SELECT id FROM conversation WHERE import_id=1"))
        try f.write { db in
            try db.execute(sql: "INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(900,'journal_replay','journal',0,'journal','journal',1,1,'journal',0)")
            try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation',?,'{\"title\":\"Imported\",\"gist\":\"g\"}',0,900)", arguments: [String(lane)])
        }
        let before = try f.rows("SELECT * FROM conversation WHERE id=?", [lane]).map(\.description)
        try await f.forget(at(-1), at(60))
        XCTAssertEqual(try f.rows("SELECT * FROM conversation WHERE id=?", [lane]).map(\.description), before)
        XCTAssertEqual(try f.count("SELECT count(*) FROM summary WHERE scope='conversation' AND scope_key=?", [String(lane)]), 1)
        XCTAssertEqual(try f.count("SELECT count(*) FROM conversation WHERE id=?", [pendant]), 0, "the wholly covered pendant conversation goes as before")
        XCTAssertEqual(try f.count("SELECT count(*) FROM transcript_chunk WHERE segment_id=70"), 1)
    }

    /// Catches journal replay choosing a conversation by time across lanes: an item whose first source is an
    /// import segment goes on the import's conversation, and one whose source is a pendant segment in the same
    /// minutes goes on the pendant conversation, although the import starts earlier and spans that time.
    func testJournalReplayPutsItemsInTheirOwnLane() throws {
        let f = try ForgetFixture()
        try f.chunk("pendant words", at(0), at(10))
        try f.write { db in
            try db.execute(sql: "INSERT INTO outside_import(id,uid,kind,door,recorded_at,time_source,duration_ms,state,created_at) VALUES(1,'imp-1','audio','picker',?,'owner',20000,'ready',0)", arguments: [self.at(-5)])
            try db.execute(sql: "INSERT INTO segment(id,start_time,end_time,uid,import_id) VALUES(80,?,?,'imp-seg-80',1)", arguments: [Double(self.at(-5)) / 1000, Double(self.at(15)) / 1000])
            try db.execute(sql: "INSERT INTO transcription_progress(segment_id,sealed) VALUES(80,1)")
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(80,?,?,'imported words','fixture')", arguments: [Double(self.at(2)) / 1000, Double(self.at(4)) / 1000])
        }
        try f.builder.drain()
        let lane: Int64 = try XCTUnwrap(f.value("SELECT id FROM conversation WHERE import_id=1"))
        let pendant: Int64 = try XCTUnwrap(f.value("SELECT id FROM conversation WHERE import_id IS NULL"))
        func payload(_ uid: String, _ segment: String) -> [String: Any] {
            ["uid": uid, "kind": "fact", "text": uid, "evidence": "e", "direction": "none", "person_name": "", "thread_title": "", "due_date": "",
             "confidence": "high", "owner_state": "confirmed", "owner_at": 500,
             "sources": [["segment_uid": segment, "start_time": at(2), "end_time": at(3), "quote": "q"]]]
        }
        try f.journal(kind: "confirm", itemUID: "from-import", payload: payload("from-import", "imp-seg-80"), replayed: false, uid: "j1")
        try f.journal(kind: "confirm", itemUID: "from-pendant", payload: payload("from-pendant", ForgetFixture.segmentUID(1)), replayed: false, uid: "j2")
        let journal = OwnerJournal(database: f.database, repository: f.repository, builder: f.builder, store: f.store,
                                   settings: { [unowned f] in f.settings }, now: { [unowned f] in f.now })
        try journal.replay()
        XCTAssertEqual(try f.store.item(uid: "from-import")?.conversationID, lane)
        XCTAssertEqual(try f.store.item(uid: "from-pendant")?.conversationID, pendant)
    }

    // MARK: - Reading back

    /// Catches a reader that reads by time across lanes: a pendant conversation overlapping an import reads exactly
    /// `transcriptLines(start, end + 1)`, with no import line; the import conversation reads only its own segments'
    /// lines, an untimed text chunk and one outside its span included; `source` carries kind, timing and "Me".
    func testTheReaderKeepsEachLaneToItsOwnLines() throws {
        let f = try Lanes()
        try f.pendant("pendant one", at(0), at(10)); try f.pendant("pendant two", at(30), at(60))
        try f.addImport(id: 1, kind: "text", recordedAt: at(10), duration: 20_000, segment: 101, timing: "estimated")
        try f.importChunk("Me: inside the span", at(12), at(14), segment: 101)
        try f.importChunk("Lee: past the span", at(100), at(104), segment: 101)
        try f.addImport(id: 2, recordedAt: at(40), duration: 10_000, segment: 102, timeKnown: false)
        try f.importChunk("Me: audio words", at(41), at(43), segment: 102)
        try f.drain()
        let pendant: Int64 = try XCTUnwrap(f.rows("SELECT id FROM conversation WHERE import_id IS NULL").first?["id"])
        let text: Int64 = try XCTUnwrap(f.lane(1))["id"], audio: Int64 = try XCTUnwrap(f.lane(2))["id"]
        try f.database.queue.read { db in
            let read = try XCTUnwrap(ConversationTranscript.read(db, conversationID: pendant, store: f.store))
            XCTAssertEqual(read.lines, try f.store.transcriptLines(db, startTime: self.at(0), endTime: self.at(60) + 1))
            XCTAssertEqual(read.lines.map(\.text), ["pendant one", "pendant two"])
            XCTAssertNil(read.importID); XCTAssertNil(read.source)

            let imported = try XCTUnwrap(ConversationTranscript.read(db, conversationID: text, store: f.store))
            XCTAssertEqual(imported.lines.map(\.text), ["Me: inside the span", "Lee: past the span"])
            XCTAssertEqual(imported.lines.map(\.segmentID), [101, 101])
            XCTAssertEqual(imported.lines.first?.startTime, self.at(12))
            XCTAssertEqual(imported.importID, 1)
            XCTAssertEqual(imported.source, .init(kind: .text, timed: false, timeKnown: true, ownerIsMe: true))

            let unknown = try XCTUnwrap(ConversationTranscript.read(db, conversationID: audio, store: f.store))
            XCTAssertEqual(unknown.lines.map(\.text), ["Me: audio words"])
            XCTAssertEqual(unknown.source, .init(kind: .audio, timed: false, timeKnown: false, ownerIsMe: false), "time_known=0: untimed; audio has no owner label")
            XCTAssertNil(try ConversationTranscript.read(db, conversationID: 9_999, store: f.store))
        }
    }

    /// Catches today's draft coordinator reading text: `pendingSegmentsSQL` never returns a text segment, even
    /// with an unsealed progress row, while pendant and imported audio stay pending.
    func testDraftsNeverPickUpATextSegment() throws {
        let f = try Lanes()
        try f.pendant("pendant", at(0), at(5), segment: 1, sealed: false)
        try f.addImport(id: 1, kind: "text", recordedAt: at(10), duration: 1_000, segment: 101, sealed: false, timing: "given")
        try f.addImport(id: 2, recordedAt: at(20), duration: 1_000, segment: 102, sealed: false)
        let pending = try f.rows(TranscriptRepository.pendingSegmentsSQL).map { $0["id"] as Int64 }
        XCTAssertEqual(pending, [1, 102])
    }

    // MARK: - Search

    /// Catches a pendant line mapped to an import conversation by time (the `owners` filter), an import hit given
    /// a conversation, and an import card that never shows its lane's title: built after a drain, so the import
    /// conversation exists and starts after the pendant one; `SearchOpening` opens the import card by its uid.
    func testSearchKeepsTheLanesApartAfterADrain() throws {
        let f = try SearchFixture()
        try f.chunk("maple early talk", f.t(-60), f.t(-55)); try f.chunk("maple late talk", f.t(30), f.t(35))
        let importID = try f.importLane(uid: "imp-s", recordedAt: f.t(0), duration: 600_000)
        try f.importChunk("maple imported words. More", f.t(5), importID: importID, segment: 90)
        try f.drain()
        let ids = try f.conversationIDs()
        XCTAssertEqual(ids.count, 2, "one pendant conversation and the import's own")
        let lane = try XCTUnwrap(try f.database.queue.read { try Int64.fetchOne($0, sql: "SELECT id FROM conversation WHERE import_id=?", arguments: [importID]) })
        let pendant = try XCTUnwrap(ids.first { $0 != lane })
        let hits = try f.search.lines(for: "maple", within: .everything, limit: nil)
        XCTAssertEqual(hits.filter { $0.importUID == nil }.map(\.conversationID), [pendant, pendant], "a pendant line after the import's start stays pendant")
        let imported = try XCTUnwrap(hits.first { $0.importUID != nil })
        XCTAssertNil(imported.conversationID); XCTAssertEqual(imported.importUID, "imp-s")

        var group = try XCTUnwrap(f.search.ownerSearch("maple").groups.first { $0.kind == .importFile })
        XCTAssertEqual(group.id, "import-imp-s"); XCTAssertNil(group.summaryTitle); XCTAssertEqual(group.title, "maple imported words")
        try f.summary(lane, body: "{\"title\":\"Maple lecture\",\"gist\":\"g\"}")
        group = try XCTUnwrap(f.search.ownerSearch("maple").groups.first { $0.kind == .importFile })
        XCTAssertEqual(group.summaryTitle, "Maple lecture"); XCTAssertEqual(group.title, "Maple lecture")
        XCTAssertEqual(try f.search.ownerSearch("maple").groups.filter { $0.kind == .conversation }.map(\.conversationID), [pendant])

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("im3-search-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let cards = try TranscriptRepository(database: f.database, root: root, isFileOpen: { _ in false }).recapConversations()
        XCTAssertEqual(SearchOpening.conversation(segmentID: imported.anchor.segmentID, startMilliseconds: imported.anchor.start, importUID: imported.importUID, in: cards)?.id,
                       "import-imp-s")
    }

    // MARK: - Delete this import (IM3's part)

    private func drainedImport(_ f: ImportFixture) throws -> (row: OutsideImport, segment: Int64, conversation: Int64, pendant: Int64) {
        let row = try f.add(), sid = try f.scalar("SELECT id FROM segment WHERE import_id IS NOT NULL")
        try f.repository.commit(segment: sid, frameCount: 1, results: [TimedTranscript(startUnixMilliseconds: UInt64(row.start), endUnixMilliseconds: UInt64(row.start + 20),
                                                                                         text: "imported words", engine: "test", isFinal: true)])
        try f.storage.database.queue.write { try $0.execute(sql: "UPDATE transcription_progress SET sealed=1 WHERE segment_id=?", arguments: [sid]) }
        let pendantSegment = try f.segment(start: Double(row.start) / 1000, end: Double(row.start) / 1000 + 1, text: "pendant kept")
        try f.storage.database.queue.write { db in
            try db.execute(sql: "UPDATE transcription_progress SET sealed=1 WHERE segment_id=?", arguments: [pendantSegment])
            try db.execute(sql: "INSERT INTO transcript_change(segment_id,kind,start_time,end_time,created_at) VALUES(?,'added',?,?,0)", arguments: [pendantSegment, row.start, row.start + 1000])
        }
        let builder = ConversationBuilder(store: ProcessingStore(database: f.storage.database), coverage: { _ in nil }, now: { 9_000_000_000_000 },
                                          settings: { .init(provider: "xai", model: "grok-4.7", effort: "low") })
        try builder.drain()
        let conversation = try f.scalar("SELECT id FROM conversation WHERE import_id=\(row.id)")
        let pendant = try f.scalar("SELECT id FROM conversation WHERE import_id IS NULL")
        return (row, sid, conversation, pendant)
    }
    private func counts(_ f: ImportFixture) throws -> [String: Int64] {
        try f.storage.database.queue.read { db in
            var counts: [String: Int64] = [:]
            for table in try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'transcript_fts%'") {
                counts[table] = try Int64.fetchOne(db, sql: "SELECT count(*) FROM \(table)")
            }
            return counts
        }
    }

    /// Catches Delete failing (foreign keys) or leaving an import's derived rows once its conversation exists:
    /// after a drain and a built job, Delete removes the conversation, stops the generation (no bodies, no inputs,
    /// marked for purge), deletes the row and the folder, and leaves the pendant conversation in the same minutes.
    func testDeleteAfterADrainRemovesTheLaneConversationAndStopsItsJobs() throws {
        let f = try ImportFixture()
        let (row, sid, conversation, pendant) = try drainedImport(f)
        let pendantBefore = try f.storage.database.queue.read { try Row.fetchAll($0, sql: "SELECT * FROM conversation WHERE id=?", arguments: [pendant]).map(\.description) }
        let pendantJobs = try f.storage.database.queue.read { try Row.fetchAll($0, sql: "SELECT * FROM job WHERE target=?", arguments: [String(pendant)]).map(\.description) }
        let uploads = f.base.appendingPathComponent("uploads", isDirectory: true)
        let queue = ProcessingQueue(store: ProcessingStore(database: f.storage.database), uploads: uploads, now: { 9_000_000_000_000 }, snapshot: { _, _ in nil })
        let job = try f.scalar("SELECT id FROM job WHERE target='\(conversation)'")
        XCTAssertNotNil(try queue.prepare(jobID: job, gate: { true }))
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM job_input WHERE job_id=\(job) AND segment_id=\(sid)"), 1)
        XCTAssertEqual(try f.scalar("SELECT request_body IS NOT NULL FROM job WHERE id=\(job)"), 1)

        try f.placement.delete(id: row.id)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM conversation WHERE id=\(conversation)"), 0)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM job WHERE target='\(conversation)' AND (desired=1 OR request_body IS NOT NULL OR response_body IS NOT NULL OR source_map IS NOT NULL)"), 0)
        XCTAssertEqual(try f.scalar("SELECT purge_files FROM job WHERE id=\(job)"), 1, "the built part is marked for purge")
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM job_input WHERE job_id IN (SELECT id FROM job WHERE target='\(conversation)')"), 0)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM outside_import"), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.placement.externalRoot.appendingPathComponent(row.uid).path))
        XCTAssertEqual(try f.storage.database.queue.read { try Row.fetchAll($0, sql: "PRAGMA foreign_key_check") }, [])
        XCTAssertEqual(try f.storage.database.queue.read { try Row.fetchAll($0, sql: "SELECT * FROM conversation WHERE id=?", arguments: [pendant]).map(\.description) }, pendantBefore)
        XCTAssertEqual(try f.storage.database.queue.read { try Row.fetchAll($0, sql: "SELECT * FROM job WHERE target=?", arguments: [String(pendant)]).map(\.description) }, pendantJobs)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM transcript_chunk WHERE text='pendant kept'"), 1)
    }

    @MainActor func testDeletingAnImportClearsDerivedTextButKeepsUnrelatedDerivedText() async throws {
        let f = try ImportFixture()
        let (row, sid, conversation, pendant) = try drainedImport(f)
        let database = f.storage.database
        let person = try PeopleTopicsStore(database: database).addPerson(name: "Nora")
        let (shared, unrelated) = try await database.queue.write { db -> (Int64, Int64) in
            try db.execute(sql: "INSERT INTO thread(title,topic_summary,summary_fingerprint,summary_claim) VALUES('Garden','Nora planted a maple','old','pending')")
            let shared = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO thread(title,topic_summary,summary_fingerprint) VALUES('Rowing','The club practices Saturday','keep')")
            let unrelated = db.lastInsertedRowID
            for (id, text) in [(conversation, "Nora planted a maple"), (pendant, "The club practices Saturday")] {
                try db.execute(sql: """
                    INSERT INTO run(kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at)
                    VALUES('extract',?,0,'xai','grok-4.7',2,1,'cloud',0)
                    """, arguments: [String(id)])
                let run = db.lastInsertedRowID
                let body = #"{"title":"\#(text)","gist":"\#(text)"}"#
                try db.execute(sql: "UPDATE conversation SET run_id=? WHERE id=?", arguments: [run, id])
                try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation',?,?,0,?)",
                               arguments: [String(id), body, run])
                try db.execute(sql: "INSERT INTO conversation_thread(conversation_id,thread_id,run_id) VALUES(?,?,?)", arguments: [id, shared, run])
                if id == pendant {
                    try db.execute(sql: "INSERT INTO conversation_thread(conversation_id,thread_id,run_id) VALUES(?,?,?)", arguments: [id, unrelated, run])
                }
                try db.execute(sql: "INSERT INTO recap_version(conversation_id,created_at,source,body) VALUES(?,1,'Redo',?)", arguments: [id, body])
                try db.execute(sql: """
                    INSERT INTO template_result(conversation_id,template_uid,template_name,outline,fingerprint,body,model,created_at)
                    VALUES(?,'garden-notes','Notes','Outline','test',?,'grok-4.7',1)
                    """, arguments: [id, body])
                try db.execute(sql: """
                    INSERT INTO recap_link(conversation_id,position,kind,title,why,url,site,created_at)
                    VALUES(?,1,'web','Reference',?,'https://example.com','Example',1)
                    """, arguments: [id, text])
                try db.execute(sql: "INSERT INTO recap_link_state(conversation_id,fingerprint) VALUES(?,'test')", arguments: [id])
            }
            let revision = try XCTUnwrap(Int64.fetchOne(db, sql: "SELECT transcript_rev FROM conversation WHERE id=?", arguments: [conversation]))
            let source = ProfileStore.Source(conversationID: conversation, transcriptRev: revision, segmentID: sid, start: row.start, end: row.start + 20,
                                             lineKey: "c1", sentence: "Nora planted a maple.", speakerLabel: nil)
            _ = try ProfileStore(database: database).applyLearned(db, conversationID: conversation, transcriptRev: revision, candidates: [
                ProfileStore.Candidate(personID: person, field: "note", displayValue: "Planted a maple", normalizedValue: nil, unit: nil,
                                       observedOn: nil, observedPrecision: nil, source: source)
            ])
            try ProfileSummaries.save(db, person: person, ProfileSummary(hash: "old", sections: ["about": "Nora planted a maple."], placements: [:]))
            return (shared, unrelated)
        }
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM profile_fact_evidence WHERE conversation_id=\(conversation)"), 1)
        let coordinator = TranscriptionCoordinator(repository: f.repository) { throw TranscriptionError.unavailable }
        let model = TranscriptsModel(storage: f.storage, repository: f.repository, coordinator: coordinator,
                                     isActive: { false }, scheduler: NoTimer())

        try await model.deleteImport(id: row.id)

        try await database.queue.read { db in
            let topic = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT * FROM thread WHERE id=?", arguments: [shared]))
            XCTAssertEqual(topic["topic_summary"] as String, "")
            XCTAssertNil(topic["summary_fingerprint"] as String?)
            XCTAssertNil(topic["summary_claim"] as String?)
            XCTAssertNil(try ProfileSummaries.stored(db, person: person))
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT topic_summary FROM thread WHERE id=? AND summary_fingerprint='keep'",
                                               arguments: [unrelated]), "The club practices Saturday")
            for table in ["recap_version", "template_result", "recap_link", "recap_link_state"] {
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM \(table) WHERE conversation_id=?", arguments: [conversation]), 0, table)
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM \(table) WHERE conversation_id=?", arguments: [pendant]), 1, table)
            }
        }
    }

    func testDeletingAnImportDropsOnlyItsUnsupportedPeopleAndTopics() throws {
        let f = try ImportFixture()
        let (row, segment, conversation, pendant) = try drainedImport(f)
        let database = f.storage.database
        try database.queue.write { db in
            try db.execute(sql: """
                INSERT INTO person(id,name,owner_named) VALUES
                  (701,'Ivy',0),(702,'Dana',1),(703,'Nora',0),(704,'Kai',0),(705,'Priya',0),(706,'Lee',0),(707,'Alex',0),
                  (708,'Robin',0),(709,'Elliot',0);
                INSERT INTO thread(id,title,owner_named) VALUES
                  (801,'Greenhouse',0),(802,'Workshop',1),(803,'Rowing',0),(804,'Pottery',0),(805,'Birdwatching',0);
                """)
            try db.execute(sql: """
                INSERT INTO run(kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at)
                VALUES('extract',?,0,'xai','grok-4.7',2,1,'cloud',0)
                """, arguments: [String(conversation)])
            let run = db.lastInsertedRowID
            try db.execute(sql: "UPDATE conversation SET run_id=? WHERE id=?", arguments: [run, conversation])
            try db.execute(sql: "INSERT INTO person(id,name,run_id) VALUES(710,'Remy',?)", arguments: [run])
            try db.execute(sql: "INSERT INTO thread(id,title,run_id) VALUES(806,'Orchestra',?)", arguments: [run])
            for person in [701, 702, 703, 705, 708] {
                try db.execute(sql: "INSERT INTO conversation_person(conversation_id,person_id,run_id) VALUES(?,?,?)",
                               arguments: [conversation, person, run])
            }
            try db.execute(sql: "INSERT INTO conversation_person(conversation_id,person_id,run_id) VALUES(?,703,?)", arguments: [pendant, run])
            try db.execute(sql: """
                INSERT INTO conversation_person(conversation_id,person_id,run_id,owner_added) VALUES(?,709,?,1)
                """, arguments: [conversation, run])
            try db.execute(sql: """
                INSERT INTO profile_fact(person_id,field,display_value,normalized_value,author,created_at,updated_at)
                VALUES(708,'note','Runs the book club','runs the book club','learned',1,1)
                """)
            try db.execute(sql: """
                INSERT INTO profile_fact_evidence(fact_id,conversation_id,transcript_rev,line_key,sentence,created_at)
                VALUES(?,?,0,'c1','Robin runs the book club.',1)
                """, arguments: [db.lastInsertedRowID, pendant])
            for topic in [801, 802, 803] {
                try db.execute(sql: "INSERT INTO conversation_thread(conversation_id,thread_id,run_id) VALUES(?,?,?)",
                               arguments: [conversation, topic, run])
            }
            try db.execute(sql: "INSERT INTO conversation_thread(conversation_id,thread_id,run_id) VALUES(?,803,?)", arguments: [pendant, run])
            try db.execute(sql: """
                INSERT INTO item(uid,conversation_id,run_id,kind,text,evidence,person_id,thread_id,confidence)
                VALUES('import-only-item',?,?,'fact','Learned a new glaze','glaze',706,805,'high')
                """, arguments: [conversation, run])
            let otherSegment = try XCTUnwrap(Int64.fetchOne(db, sql: "SELECT id FROM segment WHERE import_id IS NULL"))
            for (sid, person) in [(otherSegment, 705), (segment, 707)] {
                try db.execute(sql: """
                    INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,person_id,assignment)
                    VALUES(?,?,?,?, 'S1',?,'auto')
                    """, arguments: [sid, row.start, row.start + 20, row.start, person])
            }
        }

        try f.placement.delete(id: row.id, prepareRows: {
            try ClaudeFeedApplier.removeImportRecapRows($0, repository: f.repository, importID: row.id)
        })

        try database.queue.read { db in
            XCTAssertEqual(try Int.fetchAll(db, sql: "SELECT id FROM person WHERE id BETWEEN 701 AND 710 ORDER BY id"), [702, 703, 704, 705, 708, 709])
            XCTAssertEqual(try Int.fetchAll(db, sql: "SELECT id FROM thread WHERE id BETWEEN 801 AND 806 ORDER BY id"), [802, 803, 804])
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT person_id FROM speaker_turn"), 705)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM profile_fact_evidence WHERE conversation_id=?", arguments: [pendant]), 1)
            XCTAssertEqual(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check"), [])
        }
    }

    func testDeleteImportScrubsCorrectionWordsFromJournal() throws {
        let f = try ImportFixture()
        let (row, _, conversation, _) = try drainedImport(f)
        try f.storage.database.queue.write { db in
            let chunk = try Int64.fetchOne(db, sql: """
                SELECT tc.id FROM transcript_chunk tc JOIN segment s ON s.id=tc.segment_id
                WHERE s.import_id=?
                """, arguments: [row.id])!
            try TranscriptCorrections.apply(db, conversation: conversation, chunkID: chunk,
                                            oldWords: "imported", newWords: "private",
                                            scope: .line, now: 9_000_000_000_000)
        }

        try f.placement.delete(id: row.id)

        let payloads = try f.storage.database.queue.read {
            try String.fetchAll($0, sql: "SELECT payload FROM owner_action ORDER BY id")
        }
        XCTAssertFalse(payloads.joined().contains("imported"))
        XCTAssertFalse(payloads.joined().contains("private"))
    }

    @MainActor private final class NoTimer: TranscriptCatchUpScheduling {
        func after(_ seconds: TimeInterval, _ action: @escaping @MainActor () -> Void) -> () -> Void { {} }
    }

    @MainActor func testDeletingARecappedImportKeepsThePendantRecap() async throws {
        let f = try ImportFixture()
        let (row, sid, conversation, pendant) = try drainedImport(f)
        let marker = "orchidimportmarker"
        try await f.storage.database.queue.write { db in
            for (id, text) in [(conversation, marker), (pendant, "Pendant recap")] {
                try db.execute(sql: """
                    INSERT INTO run(kind,target,input_rev,provider,model,prompt_version,schema_version,origin,applied,finished_at)
                    VALUES('extract',?,0,'xai','grok-4.7',2,1,'cloud',1,0)
                    """, arguments: [String(id)])
                let run = db.lastInsertedRowID
                try db.execute(sql: "UPDATE conversation SET run_id=? WHERE id=?", arguments: [run, id])
                try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation',?,?,0,?)",
                               arguments: [String(id), #"{"title":"\#(text)","gist":"Plans for the day"}"#, run])
                try db.execute(sql: "INSERT INTO item(uid,conversation_id,run_id,kind,text,confidence) VALUES(?,?,?,'fact',?,'high')",
                               arguments: ["item-\(id)", id, run, text])
                if id == conversation {
                    try db.execute(sql: "INSERT INTO item_source(item_id,segment_id,start_time,end_time,quote) VALUES(?,?,?,?,?)",
                                   arguments: [db.lastInsertedRowID, sid, row.start, row.start + 20, marker])
                }
            }
        }
        let coordinator = TranscriptionCoordinator(repository: f.repository) { throw TranscriptionError.unavailable }
        let model = TranscriptsModel(storage: f.storage, repository: f.repository, coordinator: coordinator,
                                     isActive: { false }, scheduler: NoTimer())

        try await model.deleteImport(id: row.id)

        XCTAssertEqual(try f.scalar("SELECT count(*) FROM outside_import WHERE id=\(row.id)"), 0)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM transcript_chunk WHERE segment_id=\(sid)"), 0)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM item_source WHERE segment_id=\(sid)"), 0)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM job_input WHERE segment_id=\(sid)"), 0)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM conversation WHERE id=\(conversation)"), 0)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM item WHERE conversation_id=\(conversation)"), 0)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM summary WHERE scope='conversation' AND scope_key='\(conversation)'"), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.placement.externalRoot.appendingPathComponent(row.uid).path))
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM item WHERE conversation_id=\(pendant) AND text='Pendant recap'"), 1)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM summary WHERE scope='conversation' AND scope_key='\(pendant)' AND json_extract(body,'$.title')='Pendant recap'"), 1)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM transcript_chunk WHERE text='pendant kept'"), 1)
    }

    @MainActor func testDeletingAPublicImportKeepsAskContentButRemovesItsLinks() async throws {
        for table in ["ask_exchange_source", "ask_exchange_input", "made_item_source", "made_item_input"] {
            let f = try ImportFixture()
            let (row, sid, conversation, _) = try drainedImport(f)
            try await f.storage.database.queue.write { db in
                try Self.saveAskImportDependency(db, table: table, segment: sid, start: row.start)
                try db.execute(sql: """
                    INSERT INTO run(kind,target,input_rev,provider,model,prompt_version,schema_version,origin,applied,finished_at)
                    VALUES('extract',?,0,'xai','grok-4.7',2,1,'cloud',1,0)
                    """, arguments: [String(conversation)])
                let run = db.lastInsertedRowID
                try db.execute(sql: "UPDATE conversation SET run_id=? WHERE id=?", arguments: [run, conversation])
                try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation',?,?,0,?)",
                               arguments: [String(conversation), #"{"title":"Garden","gist":"A maple"}"#, run])
                try db.execute(sql: """
                    INSERT INTO recap_link(conversation_id,position,kind,title,why,url,site,created_at)
                    VALUES(?,1,'web','Reference','Garden','https://example.com','Example',1)
                    """, arguments: [conversation])
            }
            let coordinator = TranscriptionCoordinator(repository: f.repository) { throw TranscriptionError.unavailable }
            let model = TranscriptsModel(storage: f.storage, repository: f.repository, coordinator: coordinator,
                                         isActive: { false }, scheduler: NoTimer())

            try await model.deleteImport(id: row.id)

            XCTAssertEqual(try f.scalar("SELECT count(*) FROM \(table) WHERE segment_id=\(sid)"), 0, table)
            XCTAssertEqual(try f.scalar("SELECT count(*) FROM outside_import WHERE id=\(row.id)"), 0)
            XCTAssertEqual(try f.scalar("SELECT count(*) FROM segment WHERE id=\(sid)"), 0)
            XCTAssertEqual(try f.scalar("SELECT count(*) FROM transcript_chunk WHERE segment_id=\(sid)"), 0)
            XCTAssertEqual(try f.scalar("SELECT count(*) FROM conversation WHERE id=\(conversation)"), 0)
            XCTAssertEqual(try f.scalar("SELECT count(*) FROM summary WHERE scope='conversation' AND scope_key='\(conversation)'"), 0)
            XCTAssertEqual(try f.scalar("SELECT count(*) FROM recap_link WHERE conversation_id=\(conversation)"), 0)
            XCTAssertEqual(try f.scalar("SELECT count(*) FROM ask_exchange WHERE answer='A maple.'"), 1)
            XCTAssertEqual(try f.scalar("SELECT count(*) FROM made_item WHERE spec='A maple.'"), 1)
            XCTAssertEqual(try f.scalar("SELECT count(*) FROM pragma_foreign_key_check"), 0)
            XCTAssertFalse(FileManager.default.fileExists(atPath: f.placement.externalRoot.appendingPathComponent(row.uid).path))
            try await f.storage.database.queue.read { db in
                let files = try MirrorAskFiles.files(db)
                XCTAssertEqual(files.compactMap { $0["uid"] as? String }, ["garden-notes"])
            }
        }
    }

    nonisolated private static func saveAskImportDependency(_ db: Database, table: String, segment: Int64,
                                                           start: Int64, saveFile: Bool = true) throws {
        try db.execute(sql: """
            INSERT INTO ask_thread(id,title,created_at,updated_at) VALUES(1,'Garden',1,1);
            INSERT INTO ask_exchange(id,uid,thread_id,scope_kind,question,answer,state,asked_at)
            VALUES(1,'garden-question',1,'everything','What was planted?','A maple.','answered',1);
            """)
        let belongsToExchange = table.hasPrefix("ask_")
        let exchange: Int64? = belongsToExchange ? 1 : nil
        if saveFile {
            try db.execute(sql: """
                INSERT INTO made_item(id,uid,kind,title,spec,spec_version,created_at,exchange_id)
                VALUES(1,'garden-notes','document','Garden','A maple.',1,1,?)
                """, arguments: [exchange])
        }
        let owner = belongsToExchange ? "exchange_id" : "made_item_id"
        if table.hasSuffix("_source") {
            try db.execute(sql: """
                INSERT INTO \(table)(\(owner),ref,segment_id,start_time,end_time,quote)
                VALUES(1,'a1',?,?,?,'A maple.')
                """, arguments: [segment, start, start + 20])
        } else {
            try db.execute(sql: "INSERT INTO \(table)(\(owner),segment_id,start_time,end_time) VALUES(1,?,?,?)",
                           arguments: [segment, start, start + 20])
        }
    }

    @MainActor func testDeletingAPrivateImportKeepsAnAnswerWithoutAMadeFile() async throws {
        let f = try ImportFixture()
        let (row, sid, conversation, _) = try drainedImport(f)
        try await f.storage.database.queue.write { db in
            try Self.saveAskImportDependency(db, table: "ask_exchange_source", segment: sid, start: row.start, saveFile: false)
            try db.execute(sql: """
                INSERT INTO rule_processing_interval(rule_id,start_time,end_time,private_level,priority)
                    VALUES('kept-private',?,?,'noCloudAIOrClaude',0);
                INSERT INTO made_item(uid,kind,title,spec,spec_version,created_at)
                    VALUES('public-notes','document','Notes','Unrelated notes',1,2);
                """, arguments: [row.start, row.start + 20])
            XCTAssertFalse(try MirrorDocument.shareable(db, conversationID: conversation))
        }
        let coordinator = TranscriptionCoordinator(repository: f.repository) { throw TranscriptionError.unavailable }
        let model = TranscriptsModel(storage: f.storage, repository: f.repository, coordinator: coordinator,
                                     isActive: { false }, scheduler: NoTimer())

        try await model.deleteImport(id: row.id)

        XCTAssertEqual(try f.scalar("SELECT count(*) FROM outside_import WHERE id=\(row.id)"), 0)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM ask_exchange_source WHERE segment_id=\(sid)"), 0)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM ask_exchange WHERE answer='A maple.'"), 1)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM made_item WHERE uid='public-notes'"), 1)
    }

    @MainActor func testDeletingAPrivateOrHiddenImportWaitsForTheDependentFileToBeDeleted() async throws {
        for (table, privateLevel) in [("ask_exchange_source", "noCloudAIOrClaude"), ("made_item_source", ""),
                                      ("ask_exchange_input", "noCloudAI"), ("made_item_input", "noCloudAIOrClaude")] {
            let f = try ImportFixture()
            let (row, sid, conversation, _) = try drainedImport(f)
            try await f.storage.database.queue.write { db in
                try Self.saveAskImportDependency(db, table: table, segment: sid, start: row.start)
                try db.execute(sql: """
                    INSERT INTO made_item(uid,kind,title,spec,spec_version,created_at)
                        VALUES('public-notes','document','Notes','Unrelated notes',1,2)
                    """)
                if privateLevel.isEmpty {
                    try db.execute(sql: """
                        INSERT INTO claude_feed_application(account_id,change_id,kind,title,import_id)
                        VALUES('fixture',1,'add_recording','Private notes',?)
                        """, arguments: [row.id])
                } else {
                    try db.execute(sql: """
                        INSERT INTO rule_processing_interval(rule_id,start_time,end_time,private_level,priority)
                        VALUES('kept-private',?,?,?,0)
                        """, arguments: [row.start, row.start + 20, privateLevel])
                }
                XCTAssertEqual(try MirrorDocument.shareable(db, conversationID: conversation), privateLevel == "noCloudAI")
                if table.hasSuffix("_source") {
                    XCTAssertEqual(try MirrorAskFiles.files(db).compactMap { $0["uid"] as? String }, ["public-notes"])
                }
            }
            let coordinator = TranscriptionCoordinator(repository: f.repository) { throw TranscriptionError.unavailable }
            let model = TranscriptsModel(storage: f.storage, repository: f.repository, coordinator: coordinator,
                                         isActive: { false }, scheduler: NoTimer())

            do {
                try await model.deleteImport(id: row.id)
                XCTFail("A private file still depends on \(table)")
            } catch {
                let refusal = try XCTUnwrap(error as? ImportLaneError)
                XCTAssertEqual(refusal, .privateMadeFile, table)
                XCTAssertEqual(refusal.message, "This import is private, and a file made from it is saved. Delete the file in Files first.")
            }
            XCTAssertEqual(try f.scalar("SELECT count(*) FROM outside_import WHERE id=\(row.id)"), 1)
            XCTAssertEqual(try f.scalar("SELECT count(*) FROM conversation WHERE id=\(conversation)"), 1)
            XCTAssertEqual(try f.scalar("SELECT count(*) FROM \(table) WHERE segment_id=\(sid)"), 1)
            XCTAssertTrue(FileManager.default.fileExists(atPath: f.placement.externalRoot.appendingPathComponent(row.uid).path))

            try AskStore(database: f.storage.database).delete(uid: "garden-notes")
            try await model.deleteImport(id: row.id)

            XCTAssertEqual(try f.scalar("SELECT count(*) FROM outside_import WHERE id=\(row.id)"), 0)
            XCTAssertEqual(try f.scalar("SELECT count(*) FROM \(table) WHERE segment_id=\(sid)"), 0)
            XCTAssertEqual(try f.scalar("SELECT count(*) FROM made_item WHERE uid='garden-notes'"), 0)
            XCTAssertEqual(try f.scalar("SELECT count(*) FROM ask_exchange WHERE answer='A maple.'"), 1)
            try await f.storage.database.queue.read { db in
                XCTAssertEqual(try MirrorAskFiles.files(db).compactMap { $0["uid"] as? String }, ["public-notes"], table)
            }
        }
    }

    @MainActor func testDeletingAnImportBlanksItsLocalHandoffButKeepsTheExternalReminder() async throws {
        let f = try ImportFixture()
        let (row, sid, conversation, _) = try drainedImport(f)
        let pendantSegment = try f.scalar("SELECT id FROM segment WHERE import_id IS NULL")
        try await f.storage.database.queue.write { db in
            try db.execute(sql: """
                INSERT INTO handoff(id,uid,item_uid,destination,target_id,state,external_id,sent_text,created_at) VALUES
                  (1,'sent-import','import-item','reminders','list','sent','reminder-import','Imported task',1),
                  (2,'sent-pendant','pendant-item','reminders','list','sent','reminder-pendant','Pendant task',2);
                """)
            try db.execute(sql: "INSERT INTO handoff_source VALUES(1,?,?,?), (2,?,?,?)",
                           arguments: [sid, row.start, row.start + 20, pendantSegment, row.start, row.start + 20])
            try db.execute(sql: """
                INSERT INTO run(kind,target,input_rev,provider,model,prompt_version,schema_version,origin,applied,finished_at)
                VALUES('extract',?,0,'xai','grok-4.7',2,1,'cloud',1,0)
                """, arguments: [String(conversation)])
            try db.execute(sql: "INSERT INTO item(uid,conversation_id,run_id,kind,text,confidence) VALUES('unanchored-item',?,?,'promise','An unanchored task','high')",
                           arguments: [conversation, db.lastInsertedRowID])
            try db.execute(sql: """
                INSERT INTO handoff(id,uid,item_id,item_uid,destination,target_id,state,external_id,sent_text,created_at)
                VALUES(3,'sent-unanchored',?,'unanchored-item','reminders','list','sent','reminder-unanchored','An unanchored task',3)
                """, arguments: [db.lastInsertedRowID])
        }
        let coordinator = TranscriptionCoordinator(repository: f.repository) { throw TranscriptionError.unavailable }
        let model = TranscriptsModel(storage: f.storage, repository: f.repository, coordinator: coordinator,
                                     isActive: { false }, scheduler: NoTimer())

        try await model.deleteImport(id: row.id)

        XCTAssertEqual(try f.scalar("SELECT count(*) FROM handoff WHERE id=1 AND sent_text='' AND external_id='reminder-import' AND state='sent'"), 1)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM handoff_source WHERE handoff_id=1"), 0)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM handoff WHERE id=2 AND sent_text='Pendant task' AND external_id='reminder-pendant'"), 1)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM handoff_source WHERE handoff_id=2"), 1)
        XCTAssertEqual(try f.scalar("""
            SELECT count(*) FROM handoff WHERE id=3 AND sent_text='' AND item_id IS NULL
              AND external_id='reminder-unanchored' AND state='sent'
            """), 1)
    }

    /// Catches a Delete refused after the folder moved (R137): an applied extraction landing after the busy
    /// check and before the write (the old separate-read window, `beforeWrite`) makes Delete throw
    /// `derivedRowsExist` with the folder still in place, nothing in the deleting folder and every row kept.
    func testARefusalLandingBeforeTheWriteMovesNoFile() throws {
        let f = try ImportFixture()
        let (row, _, conversation, _) = try drainedImport(f)
        let folder = f.placement.externalRoot.appendingPathComponent(row.uid)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))
        var before: [String: Int64] = [:]
        XCTAssertThrowsError(try f.placement.delete(id: row.id, beforeWrite: {
            // An extraction apply commits in the window: the conversation now has an applied run.
            try f.storage.database.queue.write { db in
                try db.execute(sql: "INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,applied,finished_at) VALUES(88,'extract',?,0,'xai','grok-4.7',2,1,'cloud',1,0)", arguments: [String(conversation)])
                try db.execute(sql: "UPDATE conversation SET run_id=88 WHERE id=?", arguments: [conversation])
            }
            before = try self.counts(f)
        })) { XCTAssertEqual($0 as? ImportLaneError, .derivedRowsExist) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path), "a refused Delete moves no file")
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: f.placement.deletingRoot.path)) ?? [], [])
        XCTAssertEqual(try counts(f), before)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM outside_import WHERE id=\(row.id)"), 1)
    }

    // MARK: - R137: conversation ids are never reused

    private func laneBuilder(_ f: ImportFixture) -> ConversationBuilder {
        ConversationBuilder(store: ProcessingStore(database: f.storage.database), coverage: { _ in nil }, now: { 9_000_000_000_000 },
                            settings: { .init(provider: "xai", model: "grok-4.7", effort: "low") })
    }

    /// Catches a deleted import's id being reissued (R137): import A's conversation is the newest row and its
    /// request is out (`sending`). After Delete, import B's conversation gets a new, higher id and its own
    /// `import` job; A's late response is drained (no body stored, no applied run, no item), and B's job is
    /// unchanged and still sends B's words.
    func testADeletedImportsConversationIdIsNeverReissued() throws {
        let f = try ImportFixture()
        let (row, _, a, pendant) = try drainedImport(f)
        XCTAssertGreaterThan(a, pendant, "the import's conversation is the newest row")
        let queue = ProcessingQueue(store: ProcessingStore(database: f.storage.database), uploads: f.base.appendingPathComponent("uploads", isDirectory: true),
                                    now: { 9_000_000_000_000 }, snapshot: { _, _ in nil })
        let late = try XCTUnwrap(queue.prepare(jobID: try f.scalar("SELECT id FROM job WHERE target='\(a)'"), gate: { true }))
        try f.placement.delete(id: row.id)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM conversation WHERE id=\(a)"), 0)

        let importB: Int64 = try f.storage.database.queue.write { db in
            try db.execute(sql: "INSERT INTO outside_import(uid,kind,door,recorded_at,time_source,duration_ms,state,created_at) VALUES('imp-b','audio','picker',?,'owner',5000,'ready',0)", arguments: [row.start])
            let id = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO segment(start_time,end_time,uid,import_id) VALUES(?,?,'imp-b-segment',?)", arguments: [Double(row.start) / 1000, Double(row.start + 5000) / 1000, id])
            let segment = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO transcription_progress(segment_id,sealed) VALUES(?,1)", arguments: [segment])
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(?,?,?,'words of import b','fixture')",
                           arguments: [segment, Double(row.start + 100) / 1000, Double(row.start + 900) / 1000])
            return id
        }
        try laneBuilder(f).drain()
        let b = try f.scalar("SELECT id FROM conversation WHERE import_id=\(importB)")
        XCTAssertGreaterThan(b, a, "a new id, never the deleted one")
        func jobsOfB() throws -> [String] {
            try f.storage.database.queue.read { try Row.fetchAll($0, sql: "SELECT * FROM job WHERE target=? ORDER BY id", arguments: [String(b)]).map(\.description) }
        }
        let bBefore = try jobsOfB()
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM job WHERE target='\(b)' AND reason='import' AND state='queued' AND desired=1"), 1)

        let receipt = try queue.receive(late, .response(status: 200, data: xai(extraction(title: "Deleted import", items: [XItem(text: "deleted words")])), headers: [:]),
                                        pauses: MemoryPauses())
        XCTAssertEqual(receipt, .drained)
        try queue.applyReady()
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM job WHERE response_body IS NOT NULL"), 0, "the deleted import's response is never stored")
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM run WHERE applied=1"), 0)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM item"), 0)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM summary"), 0)
        XCTAssertEqual(try jobsOfB(), bBefore, "B's job is unaffected")
        let sent = try XCTUnwrap(queue.prepare(jobID: try f.scalar("SELECT id FROM job WHERE target='\(b)'"), gate: { true }))
        XCTAssertTrue(input(of: sent.body).contains("words of import b"))
        XCTAssertFalse(input(of: sent.body).contains("imported words"))
    }

    /// Catches a forgotten conversation's id being reissued (R137): pendant conversation A is the newest row
    /// with its request out; a Forget deletes it wholly; the next pendant conversation B gets a new, higher id
    /// and its own `new` job; A's late response is drained (no body, no applied run, no item) and B's job is
    /// unchanged.
    func testAForgottenConversationsIdIsNeverReissued() async throws {
        let f = try ForgetFixture()
        let a = try f.conversation([("words to forget", at(0), at(10))])
        let late = try f.prepare(try XCTUnwrap(f.desired(a).first))
        _ = try await f.forget(at(-1), at(20))
        XCTAssertEqual(try f.count("SELECT count(*) FROM conversation WHERE id=?", [a]), 0)
        let b = try f.conversation([("later words", at(600), at(610))])
        XCTAssertGreaterThan(b, a, "a new id, never the forgotten one")
        let bBefore = try f.rows("SELECT * FROM job WHERE target=? ORDER BY id", [String(b)]).map(\.description)
        XCTAssertEqual(try f.desired(b).map { "\($0.reason)|\($0.state)" }, ["new|queued"])
        XCTAssertEqual(try f.respond(late, extraction(title: "Forgotten", items: [XItem(text: "forgotten words")])), .drained)
        try f.queue.applyReady()
        XCTAssertEqual(try f.count("SELECT count(*) FROM job WHERE response_body IS NOT NULL"), 0, "the forgotten response is never stored")
        XCTAssertEqual(try f.count("SELECT count(*) FROM run WHERE applied=1"), 0)
        XCTAssertEqual(try f.count("SELECT count(*) FROM item"), 0)
        XCTAssertEqual(try f.rows("SELECT * FROM job WHERE target=? ORDER BY id", [String(b)]).map(\.description), bBefore, "B's job is unaffected")
    }
}
