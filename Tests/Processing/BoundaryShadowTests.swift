import XCTest
import GRDB
@testable import Recap

/// Conversation ending, stage 0, over the database: labels from fixture chunks, speaker turns, sleep spans and
/// clip scores; the shadow pass over a synthetic day; re-evaluation once diarization arrives;
/// and, above all, that conversations come out identical with the setting off, shadow and on, at the level of
/// the app's drain. The pure rules are in `BoundaryShadowLogicTests` (Mac logic lane too).
final class BoundaryShadowTests: XCTestCase {
    private typealias Observation = BoundaryObservation
    private typealias Shadow = BoundaryShadow

    /// The stored mode as this test found it. `ConversationEndingSettings.shared.set` writes the process-wide
    /// `AccountSettings.standard`, so tearDown puts it back (or removes it) rather than leak a mode into later tests.
    private var storedMode: String?
    override func setUp() {
        super.setUp()
        storedMode = AccountSettings.standard.string(forKey: BoundaryObservation.Mode.key)
    }
    override func tearDown() {
        if let storedMode { AccountSettings.standard.set(storedMode, forKey: BoundaryObservation.Mode.key) }
        else { AccountSettings.standard.removeObject(forKey: BoundaryObservation.Mode.key) }
        ConversationEndingSettings.shared.reload()
        super.tearDown()
    }

    /// `t0` is on a minute boundary (2026-11-11 14:02:00 UTC).
    private func at(_ minute: Int, _ second: Int = 0) -> Int64 { t0 + Int64(minute) * 60_000 + Int64(second) * 1_000 }
    private var tuning: Shadow.Tuning {
        var tuning = Shadow.Tuning(); tuning.minutesPerPass = 600; tuning.timeZone = TimeZone(secondsFromGMT: 0)!
        return tuning
    }

    private func owner(_ database: RecapDatabase) throws -> Int64 {
        try XCTUnwrap(try database.queue.read { try Int64.fetchOne($0, sql: "SELECT id FROM person WHERE is_self=1") })
    }
    private func segment(_ db: Database) throws {
        try db.execute(sql: "INSERT OR IGNORE INTO segment(id,start_time,uid) VALUES(1,0.0,'00000000-0000-0000-0000-000000000001')")
    }
    private func chunk(_ database: RecapDatabase, _ text: String, _ start: Int64, _ end: Int64) throws {
        try database.queue.write { db in
            try segment(db)
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(1,?,?,?,'fixture')", arguments: [Double(start) / 1000, Double(end) / 1000, text])
            try db.execute(sql: "INSERT INTO transcript_change(segment_id,kind,start_time,end_time,words_changed,created_at) VALUES(1,'added',?,?,1,0)", arguments: [start, end])
        }
    }
    /// One diarized turn on segment 1. `person` nil with a cluster is an unmatched but carried-over voice.
    private func turn(_ database: RecapDatabase, _ start: Int64, _ end: Int64, person: Int64?, assignment: String = "owner",
                      confidence: Double = 1, cluster: Int64?, label: String) throws {
        try database.queue.write { db in
            try segment(db)
            try db.execute(sql: """
                INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,person_id,assignment,confidence,voice_cluster)
                VALUES(1,?,?,?,?,?,?,?,?)
                """, arguments: [start, end, t0, label, person, person == nil ? "none" : assignment, confidence, cluster])
        }
    }
    private func diarized(_ database: RecapDatabase, through: Int64) throws {
        try database.queue.write { db in
            try segment(db)
            try db.execute(sql: "INSERT OR REPLACE INTO diarization_progress(segment_id,through_ms) VALUES(1,?)", arguments: [through])
        }
    }
    /// What a scored clip stores (the clip path itself needs pendant audio files).
    private func score(_ database: RecapDatabase, _ minutes: [Int64], speech: Double, media: Double, now: Int64) throws {
        try database.queue.write { db in
            try Observation.saveSounds(db, minutes.map { (request: Observation.ClipRequest(minute: $0, start: $0, sources: []),
                                                         scores: ConversationLearningAudio.SoundScores(speech: speech, media: media)) }, now: now)
        }
    }
    private func stored(_ database: RecapDatabase, _ lo: Int64, _ hi: Int64) throws -> [Int64: Observation.Minute] {
        let minutes = try database.queue.read { try Observation.stored($0, from: lo, to: hi) }
        return Dictionary(uniqueKeysWithValues: minutes.map { ($0.start, $0) })
    }
    /// A builder with the settle rule on, as in the app (the test host's default leaves it off; SET1 does the same).
    /// `whole`: no soft maximum, for a test about the log reading one conversation longer than 3 h (still possible,
    /// as the owner's Combine of its parts); `SoftMaximumTests` covers the cut itself.
    private func settling(_ f: QueueFixture, whole: Bool = false) -> ConversationBuilder {
        var settle = ConversationRules.Settle.standard
        settle.aim = { .none }
        settle.eventEnded = nil
        if whole { settle.softMaximum = nil }
        return ConversationBuilder(store: f.store, coverage: { _ in nil }, now: { f.now }, settings: { f.settings },
                                   tuning: .init(brief: nil, settle: settle), context: nil)
    }

    // MARK: - Labels from the database

    func testLabelsFromChunksSpeakersSleepAndSound() throws {
        let f = try QueueFixture(), db = f.database, me = try owner(db)
        try f.write { try $0.execute(sql: "INSERT INTO person(id,name) VALUES(50,'Dan')") }
        // 0: the owner dictating alone.
        try chunk(db, "Me: note for the agent, rename the module and run the tests", at(0, 1), at(0, 59))
        try turn(db, at(0, 1), at(0, 59), person: me, cluster: 1, label: "S1")
        // 1: two people taking turns (the other a sure voice match).
        try chunk(db, "Me: did you book it", at(1, 0), at(1, 25))
        try chunk(db, "Dan: yes for Friday", at(1, 25), at(1, 55))
        try turn(db, at(1, 0), at(1, 25), person: me, cluster: 1, label: "S1")
        try turn(db, at(1, 25), at(1, 55), person: 50, assignment: "auto", confidence: 0.9, cluster: 2, label: "S2")
        // 2: transcribed lyrics with an unmatched voice cluster (the clip will say music).
        try chunk(db, "la la love you baby", at(2, 5), at(2, 50))
        try turn(db, at(2, 5), at(2, 50), person: nil, cluster: 7, label: "S3")
        // 3: the pendant's mic asleep, nobody talking.
        try f.write { try $0.execute(sql: "INSERT INTO mic1_sleep_span(id,start_ms,end_ms,observed_until_ms) VALUES('s',?,?,?)", arguments: [at(3), at(4), at(4)]) }
        // 4: a short command to an agent: still dictation.
        try chunk(db, "Me: run it", at(4, 0), at(4, 4))
        try turn(db, at(4, 0), at(4, 4), person: me, cluster: 1, label: "S1")
        // 5: words, not diarized yet.
        try chunk(db, "something later", at(5, 5), at(5, 30))
        try diarized(db, through: at(5))
        f.now = at(6)
        try settling(f).drain()

        let first = try Shadow.run(database: db, root: nil, mode: .shadow, clips: false, now: at(6), tuning: tuning)
        XCTAssertEqual(first.written, 6)
        try score(db, [at(2)], speech: 0.1, media: 0.9, now: at(6))
        let minutes = try stored(db, at(0), at(6))
        func label(_ minute: Int) -> Observation.Label? { minutes[at(minute)]?.label() }
        XCTAssertEqual(label(0), .dictation)
        XCTAssertEqual(label(1), .people)
        XCTAssertEqual(label(2), .media)
        XCTAssertEqual(label(3), .quiet)
        XCTAssertEqual(minutes[at(3)]?.sleptMs, 60_000)
        XCTAssertEqual(label(4), .dictation)
        XCTAssertEqual(label(5), .unknown)
        XCTAssertEqual(try db.queue.read { try String.fetchOne($0, sql: "SELECT basis FROM boundary_observation WHERE minute_start=?", arguments: [at(5)]) },
                       Observation.Basis.undiarized.rawValue)
        XCTAssertEqual(minutes[at(1)]?.personVoices, 1)
        XCTAssertEqual(minutes[at(2)]?.clusterVoices, 1)
        XCTAssertEqual(minutes[at(0)]?.words, 12)
        XCTAssertEqual(minutes[at(2)]?.soundState, "scored")

        // Diarization arrives later (on screen, or overnight): the minute is observed again and relabelled.
        try turn(db, at(5, 5), at(5, 30), person: me, cluster: 1, label: "S1")
        try diarized(db, through: at(7))
        let later = try Shadow.run(database: db, root: nil, mode: .shadow, clips: false, now: at(30), tuning: tuning)
        XCTAssertGreaterThan(later.written, 0)
        XCTAssertEqual(try stored(db, at(5), at(6))[at(5)]?.label(), .dictation)
    }

    func testAFailedClipIsRetriedAndScoredIsKeptApart() throws {
        let f = try QueueFixture(), db = f.database
        try chunk(db, "la la la", at(0, 10), at(0, 40))
        try turn(db, at(0, 10), at(0, 40), person: nil, cluster: 7, label: "S1")
        try diarized(db, through: at(1))
        f.now = at(2)
        try settling(f).drain()
        try Shadow.run(database: db, root: nil, mode: .shadow, clips: false, now: at(2), tuning: tuning)
        let request = Observation.ClipRequest(minute: at(0), start: at(0, 10), sources: [])
        try f.write { try Observation.saveSounds($0, [(request: request, scores: nil)], now: at(2)) }
        var m = try XCTUnwrap(try stored(db, at(0), at(1))[at(0)])
        XCTAssertEqual(m.soundState, "failed"); XCTAssertEqual(m.soundTries, 1)
        XCTAssertTrue(m.wantsSound(now: at(8)), "tried again on a later pass")
        try f.write { try Observation.saveSounds($0, [(request: request, scores: .init(speech: 0.05, media: 0.95))], now: at(8)) }
        m = try XCTUnwrap(try stored(db, at(0), at(1))[at(0)])
        XCTAssertEqual(m.soundState, "scored"); XCTAssertEqual(m.soundTries, 2)
        XCTAssertEqual(m.label(), .media)
        XCTAssertEqual(try db.queue.read { try String.fetchOne($0, sql: "SELECT label FROM boundary_observation") }, "media")
        // Forgotten audio: the minute goes with it, and a late score is never stored.
        try f.write { try $0.execute(sql: "INSERT INTO forgotten_range(segment_id,start_time,end_time) VALUES(1,?,?)", arguments: [at(0, 5), at(0, 45)]) }
        XCTAssertEqual(try f.count("SELECT count(*) FROM boundary_observation"), 0)
        try f.write { try Observation.saveSounds($0, [(request: request, scores: .init(speech: 0.05, media: 0.95))], now: at(20)) }
        XCTAssertEqual(try f.count("SELECT count(*) FROM boundary_observation"), 0)
    }

    func testAClipThatCanNeverBeMadeIsNotRetried() throws {
        let f = try QueueFixture(), db = f.database
        try chunk(db, "la la la", at(0, 10), at(0, 40))
        try turn(db, at(0, 10), at(0, 40), person: nil, cluster: 7, label: "S1")
        try diarized(db, through: at(1))
        f.now = at(2)
        try settling(f).drain()
        try Shadow.run(database: db, root: nil, mode: .shadow, clips: false, now: at(2), tuning: tuning)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ce0-never-" + UUID().uuidString)
        let recording = Observation.ClipRequest.Source(path: "missing.rcp", start: at(0), end: at(1), forgotten: [], open: true)
        XCTAssertEqual(Observation.clipResult(Observation.ClipRequest(minute: at(0), start: at(0, 10), sources: [recording]), root: root),
                       .failure(.retry), "a recording segment's audio may still arrive")
        let request = Observation.ClipRequest(minute: at(0), start: at(0, 10), sources: [])
        XCTAssertEqual(Observation.clipResult(request, root: root), .failure(.final), "audio missing from closed segments never arrives")
        try f.write { try Observation.saveSounds($0, [(request: request, scores: nil)], exhausted: [at(0)], now: at(2)) }
        let m = try XCTUnwrap(try stored(db, at(0), at(1))[at(0)])
        XCTAssertEqual(m.soundState, "failed")
        XCTAssertEqual(m.soundTries, Observation.Tuning().clipTries, "all attempts spent at once")
        XCTAssertFalse(m.wantsSound(now: at(60)))
    }

    /// A lost packet leaves a hole the decoder fills with invented audio: no evidence, so the clip is not fully
    /// observed (as `BoundarySoundWindows.read`). The same recording without the hole makes a clip.
    func testConcealedAudioNeverCompletesAClip() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ce0-concealed-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        func source(missing: Int?) throws -> Observation.ClipRequest.Source {
            let folder = missing.map { "gap\($0)" } ?? "whole"
            let capture = try CaptureStore(directory: root.appendingPathComponent(folder))
            for index in 0..<600 where index != missing {
                try capture.append(.init(arrivalUnixMilliseconds: 100_000 + UInt64(index * 20), packetID: UInt16(index), source: .live,
                                         opus: CaptureSilence.packet))
            }
            try capture.close()
            let url = try XCTUnwrap(capture.segmentURLs().first)
            return .init(path: folder + "/" + url.lastPathComponent, start: 100_000, end: 112_000, forgotten: [])
        }
        let whole = try source(missing: nil), holed = try source(missing: 200)
        guard case .success(let samples) = Observation.clipResult(Observation.ClipRequest(minute: 60_000, start: 102_000, sources: [whole]), root: root) else {
            return XCTFail("every packet recorded: a clip")
        }
        XCTAssertEqual(samples.count, 96_000)
        XCTAssertEqual(Observation.clipResult(Observation.ClipRequest(minute: 60_000, start: 102_000, sources: [holed]), root: root), .failure(.final),
                       "the packet at 104.000 s was lost; the closed segment will never have it")
    }

    // MARK: - A music-heavy day

    /// Three hours of music with three spells of dictation.
    private func musicDay(_ database: RecapDatabase, minutes range: Range<Int>) throws {
        let me = try owner(database)
        let dictation = Set(Array(0..<5) + Array(60..<63) + Array(125..<130))
        for minute in range {
            if dictation.contains(minute) {
                try chunk(database, "Me: sort the supplies by size \(minute)", at(minute, 2), at(minute, 58))
                try turn(database, at(minute, 2), at(minute, 58), person: me, cluster: 1, label: "S1")
            } else {
                try chunk(database, "lyrics line \(minute)", at(minute, 10), at(minute, 40))
                try turn(database, at(minute, 10), at(minute, 40), person: nil, cluster: 7, label: "S2")
            }
        }
        try diarized(database, through: at(range.upperBound))
    }
    private func musicMinutes(_ range: Range<Int>) -> [Int64] {
        let dictation = Set(Array(0..<5) + Array(60..<63) + Array(125..<130))
        return range.filter { !dictation.contains($0) }.map { at($0) }
    }
    private func liveConversations(_ f: QueueFixture) throws -> [Row] {
        try f.rows("SELECT id,start_time,end_time,state FROM conversation WHERE state!='merged' ORDER BY start_time")
    }

    func testMusicDayStaysOneConversationWhileTheShadowMarksMediaAsEffectiveQuiet() throws {
        let f = try QueueFixture(), b = settling(f), db = f.database
        try musicDay(db, minutes: 0..<180)
        f.now = at(179, 40) + 60_000
        try b.drain()
        XCTAssertEqual(try liveConversations(f).count, 1, "the current rules keep one conversation")
        XCTAssertEqual(try liveConversations(f).first?["state"] as String?, "open")

        try Shadow.run(database: db, root: nil, mode: .shadow, clips: false, now: f.now, tuning: tuning)
        try score(db, musicMinutes(0..<180), speech: 0.1, media: 0.9, now: f.now)
        let report = try Shadow.run(database: db, root: nil, mode: .shadow, clips: false, now: f.now + 30_000, tuning: tuning)
        XCTAssertLessThan(report.observed, 10, "an unchanged chain is observed only at its end")
        let labels = try stored(db, at(0), at(180))
        XCTAssertEqual(labels.count, 180)
        XCTAssertEqual(labels.values.filter { $0.label() == .media }.count, 180 - 13)
        XCTAssertEqual(labels.values.filter { $0.label() == .dictation }.count, 13)

        let cuts = report.decisions.filter { $0.rule == .quietMedia && $0.verdict == .wouldCut }
        XCTAssertEqual(cuts.map(\.at), [at(60, 2), at(125, 2)], "each long music stretch between dictation is effective quiet")
        let tail = try XCTUnwrap(report.decisions.first { $0.rule == .quietTail })
        XCTAssertEqual(tail.at, at(129, 58), "the quiet rule would measure from the last live line")
        XCTAssertEqual(tail.verdict, .wouldSettle)

        // Nothing changed: still one open conversation, no job, no automatic cut.
        XCTAssertEqual(try liveConversations(f).first?["state"] as String?, "open")
        XCTAssertEqual(try f.count("SELECT count(*) FROM job"), 0)
        XCTAssertEqual(try f.count("SELECT count(*) FROM conversation_adjustment"), 0)

        // The log: greppable, bounded, not repeated by a pass with nothing new.
        let lines = try f.rows("SELECT detail FROM connection_event WHERE kind='boundary_shadow'").map { $0["detail"] as String }
        XCTAssertTrue(lines.allSatisfy { $0.hasPrefix("bs0 ") })
        XCTAssertTrue(lines.contains { $0.hasPrefix("bs0 quiet_media @\(at(60, 2)) would_cut ") })
        XCTAssertLessThanOrEqual(report.logged, Shadow.linesPerPass)
        let again = try Shadow.run(database: db, root: nil, mode: .shadow, clips: false, now: f.now + 60_000, tuning: tuning)
        XCTAssertEqual(again.logged, 0)
        XCTAssertEqual(again.written, 0, "unchanged minutes are not rewritten")

        // When the current rules close it: one final summary (everything is diarized).
        f.now = at(179, 40) + 11 * 60_000
        try b.drain()
        XCTAssertEqual(try liveConversations(f).first?["state"] as String?, "closed")
        let closing = try Shadow.run(database: db, root: nil, mode: .shadow, clips: false, now: f.now, tuning: tuning)
        XCTAssertEqual(closing.decisions.filter { $0.rule == .close }.map(\.verdict), [.final])
        XCTAssertEqual(try Shadow.run(database: db, root: nil, mode: .shadow, clips: false, now: f.now + 30_000, tuning: tuning).logged, 0)
    }

    func testAClosedSummaryIsRevisedOnceWhenDiarizationArrives() throws {
        let f = try QueueFixture(), b = settling(f), db = f.database, me = try owner(db)
        try chunk(db, "Me: list for the agent", at(0, 0), at(0, 50))
        try chunk(db, "Me: and the second", at(1, 0), at(1, 50))
        try turn(db, at(0, 0), at(0, 50), person: me, cluster: 1, label: "S1")
        try diarized(db, through: at(1)) // the second minute waits (phone locked)
        f.now = at(1, 50) + 60_000
        try b.drain()
        try Shadow.run(database: db, root: nil, mode: .shadow, clips: false, now: f.now, tuning: tuning)
        f.now = at(1, 50) + 11 * 60_000
        try b.drain()
        let provisional = try Shadow.run(database: db, root: nil, mode: .shadow, clips: false, now: f.now, tuning: tuning)
        XCTAssertEqual(provisional.decisions.filter { $0.rule == .close }.map(\.verdict), [.summary])
        XCTAssertEqual(try Shadow.run(database: db, root: nil, mode: .shadow, clips: false, now: f.now + 30_000, tuning: tuning).logged, 0,
                       "no new line while it still waits")
        try turn(db, at(1, 0), at(1, 50), person: me, cluster: 1, label: "S1")
        try diarized(db, through: at(2))
        let revised = try Shadow.run(database: db, root: nil, mode: .shadow, clips: false, now: f.now + 60_000, tuning: tuning)
        XCTAssertEqual(revised.decisions.filter { $0.rule == .close }.map(\.verdict), [.final])
        XCTAssertEqual(try f.count("SELECT count(*) FROM connection_event WHERE kind='boundary_shadow' AND detail LIKE 'bs0 close %'"), 2)
        let done = try Shadow.run(database: db, root: nil, mode: .shadow, clips: false, now: f.now + 90_000, tuning: tuning)
        XCTAssertTrue(done.decisions.filter { $0.rule == .close }.isEmpty, "final is final")
    }

    /// One shadow pass saw the first two hours of a conversation; Recap was off screen when the current rules closed
    /// it. The rest is observed a pass's worth at a time, and the summary is final only once every minute was read.
    func testAClosedConversationIsObservedInFullBeforeItsSummaryIsFinal() throws {
        let f = try QueueFixture(), b = settling(f, whole: true), db = f.database
        var small = tuning; small.minutesPerPass = Shadow.minutesPerPass
        try musicDay(db, minutes: 0..<260)
        f.now = at(259, 40) + 60_000
        try b.drain()
        try Shadow.run(database: db, root: nil, mode: .shadow, clips: false, now: f.now, tuning: small)
        XCTAssertEqual(try stored(db, at(0), at(260)).count, Shadow.minutesPerPass, "one pass's batch while it was open")
        f.now = at(259, 40) + 11 * 60_000
        try b.drain()
        XCTAssertEqual(try liveConversations(f).map { $0["state"] as String }, ["closed"])
        let first = try Shadow.run(database: db, root: nil, mode: .shadow, clips: false, now: f.now, tuning: small)
        XCTAssertEqual(first.decisions.filter { $0.rule == .close }.map(\.verdict), [.summary], "20 minutes are still unread")
        XCTAssertEqual(try stored(db, at(0), at(260)).count, 2 * Shadow.minutesPerPass, "a pass's worth more")
        let second = try Shadow.run(database: db, root: nil, mode: .shadow, clips: false, now: f.now + 30_000, tuning: small)
        XCTAssertEqual(second.decisions.filter { $0.rule == .close }.map(\.verdict), [.final])
        XCTAssertEqual(try stored(db, at(0), at(260)).count, 260)
    }

    /// The close summary counts rule (c): Dan talks with the owner for 20 minutes, then Eve does.
    func testTheCloseSummaryCountsParticipantChanges() throws {
        let f = try QueueFixture(), b = settling(f), db = f.database, me = try owner(db)
        try f.write { try $0.execute(sql: "INSERT INTO person(id,name) VALUES(50,'Dan'),(51,'Eve')") }
        for minute in 0..<40 {
            let other: Int64 = minute < 20 ? 50 : 51
            try chunk(db, "Me: and then", at(minute, 0), at(minute, 25))
            try chunk(db, "Other: right", at(minute, 25), at(minute, 55))
            try turn(db, at(minute, 0), at(minute, 25), person: me, cluster: 1, label: "S1")
            try turn(db, at(minute, 25), at(minute, 55), person: other, assignment: "auto", confidence: 0.9, cluster: other, label: "S\(other)")
        }
        try diarized(db, through: at(40))
        f.now = at(39, 55) + 60_000
        try b.drain()
        f.now = at(39, 55) + 11 * 60_000
        try b.drain()
        XCTAssertEqual(try liveConversations(f).map { $0["state"] as String }, ["closed"])
        let report = try Shadow.run(database: db, root: nil, mode: .shadow, clips: false, now: f.now, tuning: tuning)
        let close = try XCTUnwrap(report.decisions.first { $0.rule == .close })
        XCTAssertEqual(close.verdict, .final)
        XCTAssertTrue(close.why.split(separator: " ").contains("c=1"), "Dan replaced by Eve: \(close.why)")
    }

    /// Forty minutes of music whose singer's voice cluster changes halfway: not a change of people, live or in the
    /// close summary. While the clips are still to come, rule (c) only waits.
    func testASingerChangeOverMusicIsNotAParticipantChange() throws {
        let f = try QueueFixture(), b = settling(f), db = f.database
        for minute in 0..<40 {
            try chunk(db, "lyrics line \(minute)", at(minute, 10), at(minute, 40))
            try turn(db, at(minute, 10), at(minute, 40), person: nil, cluster: minute < 20 ? 7 : 8, label: "S\(minute < 20 ? 7 : 8)")
        }
        try diarized(db, through: at(40))
        f.now = at(39, 40) + 60_000
        try b.drain()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ce0-singers-" + UUID().uuidString)
        let unscored = try Shadow.run(database: db, root: root, mode: .shadow, clips: true, now: f.now, tuning: tuning)
        XCTAssertFalse(unscored.decisions.contains { $0.rule == .people && $0.verdict != .pending }, "clips still to come: it waits")
        try score(db, (0..<40).map { at($0) }, speech: 0.1, media: 0.9, now: f.now)
        XCTAssertEqual(try stored(db, at(0), at(40)).values.filter { $0.label() == .media }.count, 40)
        let scored = try Shadow.run(database: db, root: root, mode: .shadow, clips: true, now: f.now + 30_000, tuning: tuning)
        XCTAssertFalse(scored.decisions.contains { $0.rule == .people }, "a new singer is not a new person")

        f.now = at(39, 40) + 11 * 60_000
        try b.drain()
        XCTAssertEqual(try liveConversations(f).map { $0["state"] as String }, ["closed"])
        let closing = try Shadow.run(database: db, root: root, mode: .shadow, clips: true, now: f.now, tuning: tuning)
        let close = try XCTUnwrap(closing.decisions.first { $0.rule == .close })
        XCTAssertEqual(close.verdict, .final)
        XCTAssertTrue(close.why.split(separator: " ").contains("c=0"), close.why)
        XCTAssertEqual(try f.count("SELECT count(*) FROM connection_event WHERE kind='boundary_shadow' AND detail LIKE 'bs0 people %'"), 0)
    }

    /// Fifteen minutes of lyrics, closed before any clip: with sound checks on the summary stays provisional until
    /// the clips are scored, then is final with the minutes they settled.
    private func closedLyrics(_ f: QueueFixture) throws {
        for minute in 0..<15 {
            try chunk(f.database, "lyrics line \(minute)", at(minute, 10), at(minute, 40))
            try turn(f.database, at(minute, 10), at(minute, 40), person: nil, cluster: 7, label: "S7")
        }
        try diarized(f.database, through: at(15))
        let b = settling(f)
        f.now = at(14, 40) + 60_000
        try b.drain()
        f.now = at(14, 40) + 11 * 60_000
        try b.drain()
        XCTAssertEqual(try liveConversations(f).map { $0["state"] as String }, ["closed"])
    }

    func testTheCloseSummaryWaitsForPendingSoundChecks() throws {
        let f = try QueueFixture(), db = f.database
        try closedLyrics(f)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ce0-waits-" + UUID().uuidString)
        let before = try Shadow.run(database: db, root: root, mode: .shadow, clips: true, now: f.now, tuning: tuning)
        XCTAssertEqual(before.decisions.filter { $0.rule == .close }.map(\.verdict), [.summary], "the clips are still to come")
        try score(db, (0..<15).map { at($0) }, speech: 0.1, media: 0.9, now: f.now)
        let after = try Shadow.run(database: db, root: root, mode: .shadow, clips: true, now: f.now + 30_000, tuning: tuning)
        let close = try XCTUnwrap(after.decisions.first { $0.rule == .close })
        XCTAssertEqual(close.verdict, .final)
        XCTAssertTrue(close.why.contains("minutes=M=15,"), close.why)
    }

    /// Clips that can never be made (no pendant audio) spend their attempts, and the summary is then final.
    func testTheCloseSummaryIsFinalOnceClipAttemptsAreSpent() throws {
        let f = try QueueFixture(), db = f.database
        try closedLyrics(f)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ce0-spent-" + UUID().uuidString)
        var verdicts: [[Shadow.Verdict]] = []
        for pass in 0..<4 {
            let report = try Shadow.run(database: db, root: root, mode: .shadow, clips: true, now: f.now + Int64(pass) * 6 * 60_000, tuning: tuning)
            verdicts.append(report.decisions.filter { $0.rule == .close }.map(\.verdict))
        }
        XCTAssertEqual(verdicts, [[.summary], [], [], [.final]], "provisional while attempts remain, final once all three are spent")
        XCTAssertTrue(try stored(db, at(0), at(15)).values.allSatisfy { $0.soundTries == Observation.Tuning().clipTries })
    }

    /// Six conversations closed while Recap was off screen: five are caught up per pass, and the next pass moves on
    /// to the sixth once those five are final.
    func testTheCatchUpMovesPastFinishedConversations() throws {
        let f = try QueueFixture(), b = settling(f), db = f.database, me = try owner(db)
        for index in 0..<6 {
            let minute = index * 15
            try chunk(db, "Me: sort the supplies by size \(index)", at(minute, 2), at(minute, 58))
            try turn(db, at(minute, 2), at(minute, 58), person: me, cluster: 1, label: "S1")
            try diarized(db, through: at(minute + 1))
            f.now = at(minute, 58) + 60_000
            try b.drain()
        }
        f.now = at(75, 58) + 11 * 60_000
        try b.drain()
        let starts = try f.rows("SELECT start_time FROM conversation WHERE state='closed' ORDER BY start_time").map { $0["start_time"] as Int64 }
        XCTAssertEqual(starts.count, 6)
        let first = try Shadow.run(database: db, root: nil, mode: .shadow, clips: false, now: f.now, tuning: tuning)
        XCTAssertEqual(Set(first.decisions.filter { $0.rule == .close && $0.verdict == .final }.map(\.at)), Set(starts.dropFirst()))
        let second = try Shadow.run(database: db, root: nil, mode: .shadow, clips: false, now: f.now + 30_000, tuning: tuning)
        XCTAssertEqual(second.decisions.filter { $0.rule == .close }.map(\.at), [starts[0]])
        XCTAssertEqual(second.decisions.first { $0.rule == .close }?.verdict, .final)
        XCTAssertEqual(try f.count("SELECT count(*) FROM connection_event WHERE kind='boundary_shadow' AND detail LIKE 'bs0 close %'"), 6)
    }

    func testForgetRemovesTheMinutesAndTheShadowLinesAboutThem() throws {
        let f = try QueueFixture(), b = settling(f), db = f.database
        try musicDay(db, minutes: 0..<80)
        f.now = at(79, 40) + 60_000
        try b.drain()
        try Shadow.run(database: db, root: nil, mode: .shadow, clips: false, now: f.now, tuning: tuning)
        try score(db, musicMinutes(0..<80), speech: 0.1, media: 0.9, now: f.now)
        try Shadow.run(database: db, root: nil, mode: .shadow, clips: false, now: f.now + 30_000, tuning: tuning)
        XCTAssertGreaterThan(try f.count("SELECT count(*) FROM connection_event WHERE kind='boundary_shadow' AND detail LIKE 'bs0 quiet_media @\(at(60, 2)) %'"), 0)
        // The owner forgets the hour around the second dictation (what deleting a recap does: a forgotten range).
        try f.write { try $0.execute(sql: "INSERT INTO forgotten_range(segment_id,start_time,end_time) VALUES(1,?,?)", arguments: [at(50), at(70)]) }
        XCTAssertEqual(try f.count("SELECT count(*) FROM connection_event WHERE kind='boundary_shadow' AND detail LIKE 'bs0 quiet_media @\(at(60, 2)) %'"), 0)
        XCTAssertEqual(try f.count("SELECT count(*) FROM boundary_observation WHERE minute_start>=? AND minute_start<?", [at(50), at(70)]), 0)
        XCTAssertGreaterThan(try f.count("SELECT count(*) FROM boundary_observation WHERE minute_start<?", [at(30)]), 0)
    }

    func testAForgetThatWidensARangeMidPassLeavesNoMinutesAndLaterPassesWriteNone() throws {
        let f = try QueueFixture(), b = settling(f), db = f.database
        try musicDay(db, minutes: 0..<60)
        f.now = at(59, 40) + 60_000
        try b.drain()
        // An earlier Forget left a small range; forgetting more widens it by UPDATE (same id, same row count).
        try f.write { try $0.execute(sql: "INSERT INTO forgotten_range(id,segment_id,start_time,end_time) VALUES(7,1,?,?)", arguments: [at(10), at(12)]) }
        let raced = try Shadow.run(database: db, root: nil, mode: .shadow, clips: false, now: f.now, tuning: tuning, afterRead: {
            try db.queue.write { try $0.execute(sql: "UPDATE forgotten_range SET end_time=? WHERE id=7", arguments: [at(40)]) }
        })
        XCTAssertTrue(raced.raced, "a widened range is a Forget between the read and the write")
        XCTAssertEqual(try f.count("SELECT count(*) FROM boundary_observation WHERE minute_start>=? AND minute_start<?", [at(10), at(40)]), 0)
        // The chain is still open over that time: the next pass observes it again and keeps no row for forgotten minutes.
        let next = try Shadow.run(database: db, root: nil, mode: .shadow, clips: false, now: f.now + 30_000, tuning: tuning)
        XCTAssertFalse(next.raced)
        XCTAssertGreaterThan(next.written, 0)
        XCTAssertEqual(try f.count("SELECT count(*) FROM boundary_observation WHERE minute_start>=? AND minute_start<?", [at(10), at(40)]), 0)
        XCTAssertGreaterThan(try f.count("SELECT count(*) FROM boundary_observation WHERE minute_start<?", [at(10)]), 0)
    }

    func testThePendingSelectionReachesNewlyDiarizedMinutesBehindOlderOnes() throws {
        let f = try QueueFixture(), b = settling(f), db = f.database, me = try owner(db)
        var small = tuning; small.minutesPerPass = Shadow.minutesPerPass
        // 130 minutes on a recording whose words never get diarized, then five on the next recording.
        try f.write { db in
            try db.execute(sql: "INSERT INTO segment(id,start_time,end_time,uid) VALUES(2,?,?,'00000000-0000-0000-0000-000000000002')",
                           arguments: [Double(at(0)) / 1000, Double(at(130)) / 1000])
            try db.execute(sql: "INSERT INTO segment(id,start_time,uid) VALUES(1,?,'00000000-0000-0000-0000-000000000001')",
                           arguments: [Double(at(130)) / 1000])
            for minute in 0..<130 {
                try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(2,?,?,'words that wait','fixture')",
                               arguments: [Double(at(minute, 10)) / 1000, Double(at(minute, 40)) / 1000])
                try db.execute(sql: "INSERT INTO transcript_change(segment_id,kind,start_time,end_time,words_changed,created_at) VALUES(2,'added',?,?,1,0)",
                               arguments: [at(minute, 10), at(minute, 40)])
            }
        }
        for minute in 130..<135 { try chunk(db, "Me: note number \(minute)", at(minute, 2), at(minute, 58)) }
        try diarized(db, through: at(130))
        f.now = at(135)
        try b.drain()
        for pass in 0..<4 {
            try Shadow.run(database: db, root: nil, mode: .shadow, clips: false, now: f.now + Int64(pass) * 1_000, tuning: small)
        }
        let waiting = try stored(db, at(0), at(135)).values.filter { $0.lineMs > 0 && !$0.diarized }.count
        XCTAssertEqual(waiting, 135, "more than one pass's worth of minutes wait for diarization")
        f.now = at(135) + 11 * 60_000
        try b.drain()
        XCTAssertFalse(try liveConversations(f).contains { ($0["state"] as String) == "open" })

        // Diarization reaches the newer recording only; the older minutes keep waiting.
        for minute in 130..<135 { try turn(db, at(minute, 2), at(minute, 58), person: me, cluster: 1, label: "S1") }
        try diarized(db, through: at(136))
        try Shadow.run(database: db, root: nil, mode: .shadow, clips: false, now: f.now, tuning: small)
        let relabelled = try stored(db, at(130), at(135))
        XCTAssertEqual(relabelled.values.filter(\.diarized).count, 5, "reached past 130 older waiting minutes")
        XCTAssertTrue(relabelled.values.allSatisfy { $0.label() == .dictation })
    }

    func testTheLogCapsBitePerPassAndPerDay() throws {
        let f = try QueueFixture(), b = settling(f, whole: true), db = f.database, me = try owner(db)
        // 25 cycles of three minutes of dictation and twelve of music: far more lines than a pass may write.
        var music: [Int64] = []
        for minute in 0..<375 {
            if minute % 15 < 3 {
                try chunk(db, "Me: sort the supplies by size \(minute)", at(minute, 2), at(minute, 58))
                try turn(db, at(minute, 2), at(minute, 58), person: me, cluster: 1, label: "S1")
            } else {
                try chunk(db, "lyrics line \(minute)", at(minute, 10), at(minute, 40))
                try turn(db, at(minute, 10), at(minute, 40), person: nil, cluster: 7, label: "S2")
                music.append(at(minute))
            }
        }
        try diarized(db, through: at(375))
        f.now = at(374, 40) + 60_000
        try b.drain()
        try Shadow.run(database: db, root: nil, mode: .shadow, clips: false, now: f.now, tuning: tuning)
        try score(db, music, speech: 0.1, media: 0.9, now: f.now)
        let capped = try Shadow.run(database: db, root: nil, mode: .shadow, clips: false, now: f.now + 30_000, tuning: tuning)
        XCTAssertGreaterThan(capped.decisions.filter { $0.verdict != .pending }.count, Shadow.linesPerPass + 10)
        XCTAssertEqual(capped.logged, Shadow.linesPerPass, "the pass cap bites")
        // Fill the day up to three lines short of its cap: the next pass writes three, then none.
        let today = try f.count("SELECT count(*) FROM connection_event WHERE kind='boundary_shadow'")
        let filler = Shadow.linesPerDay - 3 - today, time = Double(f.now) / 1000
        try f.write { db in
            for index in 0..<filler {
                try db.execute(sql: "INSERT INTO connection_event(time,kind,detail,app_state) VALUES(?,'boundary_shadow',?,'active')",
                               arguments: [time, "bs0 filler @\(index) held"])
            }
        }
        XCTAssertEqual(try Shadow.run(database: db, root: nil, mode: .shadow, clips: false, now: f.now + 60_000, tuning: tuning).logged, 3,
                       "the day's cap bites")
        XCTAssertEqual(try Shadow.run(database: db, root: nil, mode: .shadow, clips: false, now: f.now + 90_000, tuning: tuning).logged, 0)
    }

    func testAMinuteWithNoPendantAudioRecordsFailedClipAttempts() throws {
        let f = try QueueFixture(), b = settling(f), db = f.database
        try chunk(db, "la la la", at(0, 10), at(0, 40))
        try turn(db, at(0, 10), at(0, 40), person: nil, cluster: 7, label: "S1")
        try diarized(db, through: at(1))
        f.now = at(1)
        try b.drain()
        // The fixture's segment has no audio file, so no clip can be planned for the minute.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ce0-clipless-" + UUID().uuidString)
        try Shadow.run(database: db, root: root, mode: .shadow, clips: true, now: at(1), tuning: tuning)
        var m = try XCTUnwrap(try stored(db, at(0), at(1))[at(0)])
        XCTAssertEqual(m.soundState, "failed"); XCTAssertEqual(m.soundTries, 1)
        for pass in 0..<5 { try Shadow.run(database: db, root: root, mode: .shadow, clips: true, now: at(7 + 6 * pass), tuning: tuning) }
        m = try XCTUnwrap(try stored(db, at(0), at(1))[at(0)])
        XCTAssertEqual(m.soundTries, Observation.Tuning().clipTries, "attempts stop at the limit")
    }

    func testACancelledPassWritesNothing() async throws {
        let f = try QueueFixture(), b = settling(f), db = f.database
        try musicDay(db, minutes: 0..<20)
        f.now = at(19, 40) + 60_000
        try b.drain()
        let now = f.now, tuning = self.tuning
        // What `BoundaryShadowRunner.stop` does to a pass in flight: its task is cancelled after the read.
        let pass = Task.detached { () -> Bool in
            do {
                try Shadow.run(database: db, root: nil, mode: .shadow, clips: false, now: now, tuning: tuning,
                               afterRead: { _ = withUnsafeCurrentTask { $0?.cancel() } })
                return false
            } catch is CancellationError {
                return true
            } catch {
                return false
            }
        }
        let cancelled = await pass.value
        XCTAssertTrue(cancelled)
        XCTAssertEqual(try f.count("SELECT count(*) FROM boundary_observation"), 0)
        XCTAssertEqual(try f.count("SELECT count(*) FROM connection_event WHERE kind='boundary_shadow'"), 0)
    }

    func testTheBoundedReadsReturnExactlyWhatTheUnboundedReadsDid() throws {
        let f = try QueueFixture(), db = f.database, me = try owner(db)
        let first = at(0), end = at(10), span = Observation.longestSpanMs
        // Rows at every edge of the window and of the lower bound, and one far older that the bounded read skips.
        let rows: [(Int64, Int64)] = [
            (first - span - 120_000, first - span - 60_000),  // older than the bound and ended long ago
            (first - span, first + 1),                        // starts exactly at the bound, reaches 1 ms in: kept
            (first - span + 1, first + 60_000),               // 1 ms inside the bound, ending inside: kept
            (first - 30_000, first),                          // ends exactly where the window starts: never kept
            (first - 1_000, first + 1_000),
            (at(5), at(5, 30)),
            (end - 1, end + 5_000),                           // starts 1 ms before the window ends: kept
            (end, end + 1_000)                                // starts where the window ends: never kept
        ]
        for (index, row) in rows.enumerated() {
            try chunk(db, "line \(index)", row.0, row.1)
            try turn(db, row.0, row.1, person: me, cluster: 1, label: "S1")
        }
        // The queries as they were before the lower bound.
        let unboundedLines = try db.queue.read { db in
            try Row.fetchAll(db, sql: """
                SELECT CAST(round(t.start_time*1000) AS INTEGER) AS lo, CAST(round(t.end_time*1000) AS INTEGER) AS hi, t.text
                FROM transcript_chunk t JOIN segment s ON s.id=t.segment_id
                WHERE s.import_id IS NULL AND t.start_time<? AND t.end_time>? ORDER BY t.start_time,t.id
                """, arguments: [Double(end) / 1000, Double(first) / 1000])
        }.map { "\($0["lo"] as Int64)-\($0["hi"] as Int64) \($0["text"] as String)" }
        let unboundedTurns = try db.queue.read { db in
            try Row.fetchAll(db, sql: """
                SELECT t.start_time,t.end_time FROM speaker_turn t JOIN segment s ON s.id=t.segment_id
                WHERE s.import_id IS NULL AND t.start_time<? AND t.end_time>? ORDER BY t.start_time,t.end_time,t.id
                """, arguments: [end, first])
        }.map { "\($0["start_time"] as Int64)-\($0["end_time"] as Int64)" }

        let lines = try db.queue.read { try Observation.lines($0, from: first, to: end) }
            .map { "\($0["lo"] as Int64)-\($0["hi"] as Int64) \($0["text"] as String)" }
        let voices = try db.queue.read { try Observation.voices($0, from: first, to: end) }.map { "\($0.start)-\($0.end)" }
        XCTAssertEqual(lines, unboundedLines)
        XCTAssertEqual(voices, unboundedTurns)
        XCTAssertEqual(lines.count, 5, "rows 1, 2, 4, 5 and 6")
        XCTAssertEqual(voices.count, 5)
        XCTAssertEqual(lines.first, "\(first - span)-\(first + 1) line 1", "a row starting exactly at the bound is read")
    }

    func testTurningTheLogOffKeepsNoLabelsAndNoLines() throws {
        let f = try QueueFixture(), b = settling(f), db = f.database
        try musicDay(db, minutes: 0..<80)
        f.now = at(79, 40) + 60_000
        try b.drain()
        try Shadow.run(database: db, root: nil, mode: .shadow, clips: false, now: f.now, tuning: tuning)
        try score(db, musicMinutes(0..<80), speech: 0.1, media: 0.9, now: f.now)
        try Shadow.run(database: db, root: nil, mode: .shadow, clips: false, now: f.now + 30_000, tuning: tuning)
        try f.write { try $0.execute(sql: "INSERT INTO connection_event(time,kind,detail,app_state) VALUES(?,'pendant','connected','active')",
                                     arguments: [Double(f.now) / 1000]) }
        XCTAssertGreaterThan(try f.count("SELECT count(*) FROM boundary_observation"), 0)
        XCTAssertGreaterThan(try f.count("SELECT count(*) FROM connection_event WHERE kind='boundary_shadow'"), 0)

        // Off: everything goes, however recent; other capture log lines stay.
        try Shadow.clear(database: db, now: f.now + 45_000)
        XCTAssertEqual(try f.count("SELECT count(*) FROM boundary_observation"), 0)
        XCTAssertEqual(try f.count("SELECT count(*) FROM connection_event WHERE kind='boundary_shadow'"), 0)
        XCTAssertEqual(try f.count("SELECT count(*) FROM connection_event WHERE kind='pendant'"), 1)

        // A pass that started before Off was picked writes nothing once it reaches its write.
        let late = try Shadow.run(database: db, root: nil, mode: .shadow, clips: false, now: f.now + 60_000, tuning: tuning,
                                  stillObserving: { false })
        XCTAssertEqual(late.written, 0)
        XCTAssertEqual(late.logged, 0)
        XCTAssertEqual(try f.count("SELECT count(*) FROM boundary_observation"), 0)
        XCTAssertEqual(try f.count("SELECT count(*) FROM connection_event WHERE kind='boundary_shadow'"), 0)
    }

    /// The app keeps one `Memory` for the session. Off and back on without a restart must not leave it remembering
    /// lines and final summaries the clear deleted: the next pass rebuilds them from the emptied database.
    func testBackOnAfterOffRebuildsWhatTheClearDeleted() throws {
        let f = try QueueFixture(), b = settling(f), db = f.database, memory = Shadow.Memory()
        try musicDay(db, minutes: 0..<30)
        f.now = at(29, 40) + 60_000
        try b.drain()
        try Shadow.run(database: db, root: nil, mode: .shadow, clips: false, now: f.now, memory: memory, tuning: tuning)
        f.now = at(29, 40) + 11 * 60_000
        try b.drain()
        XCTAssertEqual(try liveConversations(f).map { $0["state"] as String }, ["closed"])
        try Shadow.run(database: db, root: nil, mode: .shadow, clips: false, now: f.now, memory: memory, tuning: tuning)
        let closeLines = "SELECT count(*) FROM connection_event WHERE kind='boundary_shadow' AND detail LIKE 'bs0 close %'"
        XCTAssertEqual(try stored(db, at(0), at(30)).count, 30)
        XCTAssertGreaterThan(try f.count(closeLines), 0)

        // Off, then on again: a pass that read before the clear writes nothing, even though the switch is on again.
        let raced = try Shadow.run(database: db, root: nil, mode: .shadow, clips: false, now: f.now + 30_000, memory: memory, tuning: tuning,
                                   afterRead: { try Shadow.clear(database: db, now: f.now + 40_000) })
        XCTAssertEqual(raced.written, 0)
        XCTAssertEqual(try f.count("SELECT count(*) FROM boundary_observation"), 0)
        XCTAssertEqual(try f.count("SELECT count(*) FROM connection_event WHERE kind='boundary_shadow'"), 0)

        // The next pass, with the same memory, rebuilds the minutes and the close summary.
        let rebuilt = try Shadow.run(database: db, root: nil, mode: .shadow, clips: false, now: f.now + 60_000, memory: memory, tuning: tuning)
        XCTAssertGreaterThan(rebuilt.written, 0)
        XCTAssertEqual(try stored(db, at(0), at(30)).count, 30, "every deleted minute of the conversation is observed again")
        XCTAssertGreaterThan(try f.count(closeLines), 0, "the deleted close summary is written again")
    }

    // MARK: - Behaviour is unchanged, at the level of the app's drain

    @MainActor private final class NoScheduler: TranscriptCatchUpScheduling {
        func after(_ seconds: TimeInterval, _ action: @escaping @MainActor () -> Void) -> () -> Void { {} }
    }

    /// The drain's conversations, recap jobs and their inputs, and the content change counter. The model's
    /// builder runs on the real clock, so wall-clock stamps (`…_at`) are left out of the comparison. Nothing else
    /// depends on the clock: the fixture day is long past whenever the test runs, and this init has no
    /// processing runtime (only the app's launch init makes one), so `kick()` sends nothing and no job changes
    /// state between drains. `assertNothingSent` holds the test to that.
    private func outcome(_ database: RecapDatabase) throws -> [String] {
        try database.queue.read { db in
            var out: [String] = []
            for (table, order) in [("conversation", "id"), ("job", "id"), ("job_input", "job_id,start_time,end_time"),
                                   ("conversation_adjustment", "id"), ("transcript_change", "id"), ("change_seq", "id")] {
                out += try Row.fetchAll(db, sql: "SELECT * FROM \(table) ORDER BY \(order)").map { row in
                    "\(table): " + row.columnNames.filter { !$0.hasSuffix("_at") }.map { "\($0)=\(row[$0] as DatabaseValue)" }.joined(separator: " ")
                }
            }
            return out
        }
    }

    /// A send starts with a `job_attempt` row; none means processing touched no job.
    @MainActor
    private func assertNothingSent(_ database: RecapDatabase, _ mode: BoundaryObservation.Mode) async throws {
        let attempts = try await database.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM job_attempt") ?? 0 }
        XCTAssertEqual(attempts, 0, "no recap request was sent (\(mode))")
    }

    @MainActor
    func testTheDrainIsIdenticalWithTheSettingOffShadowAndOnAndNeverAwaitsTheShadowPass() async throws {
        var outcomes: [BoundaryObservation.Mode: [[String]]] = [:]
        for mode in BoundaryObservation.Mode.allCases {
            ConversationEndingSettings.shared.set(mode: mode)
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ce0-drain-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            addTeardownBlock { try? FileManager.default.removeItem(at: root) }
            let storage = try RecapStorage(root: root), repository = try TranscriptRepository(storage: storage)
            let coordinator = TranscriptionCoordinator(repository: repository) { () async throws -> any STTEngine in throw TranscriptionError.unavailable }
            let model = TranscriptsModel(storage: storage, repository: repository, coordinator: coordinator, isActive: { true }, scheduler: NoScheduler())
            var trace: [String] = [], launched: [BoundaryObservation.Mode] = []
            model.drainTrace = { trace.append($0) }
            // The pass is launched, not run: the drain must finish while it has not even started.
            model.launchShadowPass = { launched.append($0) }
            var steps: [[String]] = []
            // This model's drain only: a drain of another model (an earlier mode's) cannot fulfil it.
            func drain() async {
                let drained = expectation(forNotification: TranscriptsModel.didDrain, object: model)
                model.drain()
                await fulfillment(of: [drained], timeout: 10)
            }
            try musicDay(repository.database, minutes: 0..<30)
            await drain()
            XCTAssertFalse(model.isDraining)
            XCTAssertEqual(trace, mode.observes ? ["drained", "didDrain", "kick", "shadow"] : ["drained", "didDrain", "kick"], "\(mode)")
            XCTAssertEqual(launched, mode.observes ? [mode] : [], "off launches nothing")
            // Now let the launched pass run, as the runner would, and drain again.
            if mode.observes {
                try Shadow.run(database: repository.database, root: nil, mode: mode, clips: false, now: at(30), tuning: tuning)
                try score(repository.database, musicMinutes(0..<30), speech: 0.1, media: 0.9, now: at(30))
                try Shadow.run(database: repository.database, root: nil, mode: mode, clips: false, now: at(31), tuning: tuning)
            }
            steps.append(try outcome(repository.database))
            try musicDay(repository.database, minutes: 30..<60)
            await drain()
            if mode.observes { try Shadow.run(database: repository.database, root: nil, mode: mode, clips: false, now: at(61), tuning: tuning) }
            await drain()
            steps.append(try outcome(repository.database))
            try await assertNothingSent(repository.database, mode)
            if mode.observes {
                let observedCount = try await repository.database.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM boundary_observation") ?? 0 }
                XCTAssertGreaterThan(observedCount, 0, "the pass really observed (\(mode))")
            }
            outcomes[mode] = steps
            // Retire the model before the next mode's: with its builder gone it can never drain or post again.
            model.enteredBackground()
            await model.stopForAccountDeletion()
        }
        XCTAssertEqual(outcomes[.shadow], outcomes[.off], "shadow changes no conversation, job or job input")
        XCTAssertEqual(outcomes[.on], outcomes[.off], "in stage 0, on changes none either")
        XCTAssertFalse(outcomes[.off]?.first?.filter { $0.hasPrefix("conversation: ") }.isEmpty ?? true, "the fixture made conversations")
    }

    @MainActor
    func testOffScreenTheDrainStartsNoShadowPass() async throws {
        ConversationEndingSettings.shared.set(mode: .shadow)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ce0-offscreen-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let storage = try RecapStorage(root: root), repository = try TranscriptRepository(storage: storage)
        let coordinator = TranscriptionCoordinator(repository: repository) { () async throws -> any STTEngine in throw TranscriptionError.unavailable }
        let model = TranscriptsModel(storage: storage, repository: repository, coordinator: coordinator, isActive: { false }, scheduler: NoScheduler())
        var launched = 0
        model.launchShadowPass = { _ in launched += 1 }
        try chunk(repository.database, "Me: hello", at(0), at(0, 10))
        let drained = expectation(forNotification: TranscriptsModel.didDrain, object: model)
        model.drain()
        await fulfillment(of: [drained], timeout: 10)
        XCTAssertEqual(launched, 0)
        model.enteredBackground()
        await model.stopForAccountDeletion()
    }
}
