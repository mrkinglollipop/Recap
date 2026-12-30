import XCTest
import GRDB
@testable import Recap

/// Conversation ending, stage 0: the pure parts (labels, the shadow rules, the log's dedupe, the runner, the
/// settings cache) and the migration with its forget triggers. No UI or iOS-only fixture, so the Mac logic lane
/// runs it too.
final class BoundaryShadowLogicTests: XCTestCase {
    private typealias Observation = BoundaryObservation
    private typealias Shadow = BoundaryShadow
    private typealias Minute = BoundaryObservation.Minute
    /// A minute boundary (2026-11-11 14:02:00 UTC).
    private let base: Int64 = 1_794_405_720_000
    private func at(_ minute: Int, _ second: Int = 0) -> Int64 { base + Int64(minute) * 60_000 + Int64(second) * 1_000 }

    private func minute(_ index: Int, line: (Int, Int)? = (5, 55), owner: Int64 = 0, personVoices: Int = 0, clusterVoices: Int = 0,
                        unidentified: Int64 = 0, diarized: Bool = true, sound: (speech: Double, media: Double)? = nil) -> Minute {
        var m = Minute(start: at(index))
        if let line {
            m.lineMs = Int64(line.1 - line.0) * 1_000; m.words = 8
            m.lineFirst = at(index, line.0); m.lineLast = at(index, line.1)
        }
        m.ownerMs = owner; m.personVoices = personVoices; m.personMs = personVoices > 0 ? 20_000 : 0
        m.clusterVoices = clusterVoices; m.unidentifiedMs = unidentified; m.diarized = diarized
        if let sound { m.soundSpeech = sound.speech; m.soundMedia = sound.media; m.soundState = "scored"; m.soundTries = 1 }
        return m
    }
    private let music = (speech: 0.1, media: 0.9)

    // MARK: - Labels

    func testLabelsAndWhatTheyRestOn() {
        func classify(_ m: Minute) -> (Observation.Label, Observation.Basis?) {
            let result = Observation.classify(m); return (result.label, result.basis)
        }
        XCTAssertTrue(classify(minute(0, line: nil)) == (.quiet, nil))
        XCTAssertTrue(classify(minute(0, clusterVoices: 1, sound: music)) == (.media, nil), "lyrics with an unmatched voice and a music clip")
        XCTAssertTrue(classify(minute(0, clusterVoices: 1, sound: (0.6, 0.8))) == (.unknown, .vocalOverMedia), "mixed counts as speech; the singer is no person")
        XCTAssertTrue(classify(minute(0, owner: 50_000)) == (.dictation, nil))
        XCTAssertTrue(classify(minute(0, owner: 4_000)) == (.dictation, nil), "a short command to an agent is dictation")
        XCTAssertTrue(classify(minute(0, owner: 1_500)) == (.unknown, .ownerBrief))
        XCTAssertTrue(classify(minute(0, owner: 30_000, clusterVoices: 1, sound: music)) == (.dictation, .ownerOverMedia),
                      "a vocal cluster over music is not a second person")
        XCTAssertTrue(classify(minute(0, owner: 30_000, clusterVoices: 1)) == (.people, nil), "without music, an unmatched voice is a person")
        XCTAssertTrue(classify(minute(0, owner: 20_000, personVoices: 1)) == (.people, nil))
        XCTAssertTrue(classify(minute(0, owner: 30_000, personVoices: 1, sound: music)) == (.people, nil), "a matched person is never media")
        XCTAssertTrue(classify(minute(0, diarized: false)) == (.unknown, .undiarized))
        XCTAssertTrue(classify(minute(0, diarized: false, sound: music)) == (.media, .soundOnly), "media needs no diarization")
        XCTAssertTrue(classify(minute(0, owner: 30_000, diarized: false, sound: music)) == (.unknown, .undiarized),
                      "partly diarized: the owner's committed turn already vetoes media")
        XCTAssertTrue(classify(minute(0, personVoices: 1, diarized: false, sound: music)) == (.unknown, .undiarized),
                      "partly diarized: a matched person's committed turn already vetoes media")
        XCTAssertTrue(classify(minute(0)) == (.unknown, .noVoices))
        XCTAssertTrue(classify(minute(0, unidentified: 20_000)) == (.unknown, .unmatched))
    }

    func testAClipIsTriedAtMostThreeTimesOnLaterPasses() {
        var m = minute(0, clusterVoices: 1)
        XCTAssertTrue(m.wantsSound(now: at(1)))
        m.soundState = "failed"; m.soundTries = 1; m.soundAt = at(1)
        XCTAssertFalse(m.wantsSound(now: at(2)), "not again within five minutes")
        XCTAssertTrue(m.wantsSound(now: at(7)))
        m.soundTries = 3
        XCTAssertFalse(m.wantsSound(now: at(60)), "three attempts in all")
        m.soundTries = 1; m.soundState = "scored"
        XCTAssertFalse(m.wantsSound(now: at(60)))
        XCTAssertFalse(minute(0, owner: 40_000).wantsSound(now: at(1)), "a dictating owner needs no clip")
        XCTAssertTrue(minute(0, owner: 40_000, diarized: false).wantsSound(now: at(1)))
    }

    // MARK: - The rules

    /// A synthetic three-hour sequence with music and three spells of dictation.
    private func musicDay(_ count: Int = 180) -> [Minute] {
        let dictation = Set(Array(0..<5) + Array(60..<63) + Array(125..<130))
        return (0..<count).map { index in
            dictation.contains(index) ? minute(index, line: (2, 58), owner: 56_000) : minute(index, line: (10, 40), clusterVoices: 1, sound: music)
        }
    }

    func testMusicStretchesAreEffectiveQuiet() {
        let decisions = Shadow.evaluate(chainStart: at(0, 2), start: at(0, 2), end: at(179, 40), minutes: musicDay(),
                                        now: at(180, 40), open: true)
        XCTAssertEqual(decisions.filter { $0.rule == .quietMedia && $0.verdict == .wouldCut }.map(\.at), [at(60, 2), at(125, 2)])
        let tail = decisions.first { $0.rule == .quietTail }
        XCTAssertEqual(tail?.at, at(129, 58))
        XCTAssertEqual(tail?.verdict, .wouldSettle)
        XCTAssertFalse(decisions.contains { $0.rule == .length }, "under three hours")
    }

    func testTheSoftMaximumIsPinnedToTheChainStart() {
        let day = musicDay(30)
        let first = Shadow.evaluate(chainStart: at(-300), start: at(0), end: at(29, 40), minutes: day, now: at(30), open: true)
        let later = Shadow.evaluate(chainStart: at(-300), start: at(10), end: at(29, 40), minutes: day, now: at(31), open: true)
        let lengths = (first + later).filter { $0.rule == .length }
        XCTAssertEqual(lengths.count, 2)
        XCTAssertEqual(Set(lengths.map(\.at)), [at(-300)], "the same point every pass, so one log line")
    }

    func testParticipantsReplacedIsACandidateAndSomeoneJoiningIsNot() {
        let points = (0..<40).map { at($0) }
        let ready = Set(points + (-10..<0).map { at($0) })
        var replaced: [Int64: [String: Int64]] = [:], joined: [Int64: [String: Int64]] = [:]
        for index in 0..<40 {
            replaced[at(index)] = index < 20 ? ["v1": 20_000] : ["v2": 20_000]
            joined[at(index)] = index < 20 ? ["v1": 20_000] : ["v1": 10_000, "v2": 20_000]
        }
        let cut = Shadow.participantChanges(points: points, others: replaced, ready: ready, observedEnd: at(40), lineStart: [:])
        XCTAssertEqual(cut.map(\.at), [at(20)])
        XCTAssertEqual(cut.first?.verdict, .wouldCut)
        XCTAssertTrue(Shadow.participantChanges(points: points, others: joined, ready: ready, observedEnd: at(40), lineStart: [:]).isEmpty,
                      "one voice more is not a change")
        let early = Shadow.participantChanges(points: points, others: replaced, ready: ready, observedEnd: at(25), lineStart: [:])
        XCTAssertEqual(early.first?.verdict, .pending, "the change has not lasted ten minutes yet")
    }

    /// Forty minutes of music with one singer, then another: the singers are not people, so nothing changes. A
    /// cluster also heard in a minute whose clip says it is not media is a live voice and still counts.
    func testMediaVoicesAreNotParticipants() {
        let points = (0..<40).map { at($0) }
        let ready = Set(points + (-10..<0).map { at($0) })
        var minutes: [Minute] = [], others: [Int64: [String: Int64]] = [:]
        for index in 0..<40 {
            minutes.append(minute(index, clusterVoices: 1, sound: music))
            others[at(index)] = index < 20 ? ["v1": 20_000] : ["v2": 20_000]
        }
        XCTAssertEqual(minutes[0].label(), .media)
        let singers = Observation.Observed(minutes: minutes, others: others)
        XCTAssertTrue(Shadow.participantEvidence(singers).isEmpty)
        XCTAssertTrue(Shadow.participantChanges(points: points, others: Shadow.participantEvidence(singers), ready: ready,
                                                observedEnd: at(40), lineStart: [:]).isEmpty, "a new singer is not a new person")

        // Minute 5 is talk (scored, not media): v1 is a visitor who also spoke over the music, so v1 to v2 still counts.
        minutes[5] = minute(5, clusterVoices: 1, sound: (speech: 0.9, media: 0.1))
        let visitor = Shadow.participantEvidence(Observation.Observed(minutes: minutes, others: others))
        XCTAssertEqual(visitor[at(0)], ["v1": 20_000])
        XCTAssertNil(visitor[at(30)], "v2 is heard only over music")
        // Unscored minutes settle nothing: with no clip anywhere, every voice counts.
        let unscored = (0..<40).map { minute($0, clusterVoices: 1) }
        XCTAssertEqual(Shadow.participantEvidence(Observation.Observed(minutes: unscored, others: others)), others)
    }

    /// While sound checks run, a minute whose clip is still to come is not ready for rule (c); once scored or out
    /// of attempts it is, and with sound checks off nothing waits for a clip.
    func testAPendingClipHoldsRuleCOnlyWhileSoundChecksRun() {
        var m = minute(0, clusterVoices: 1)
        XCTAssertTrue(m.soundPending())
        XCTAssertEqual(Shadow.participantReady([m], clips: true), [])
        XCTAssertEqual(Shadow.participantReady([m], clips: false), [at(0)])
        m.soundState = "failed"; m.soundTries = Observation.Tuning().clipTries
        XCTAssertFalse(m.soundPending(), "attempts spent")
        XCTAssertEqual(Shadow.participantReady([m], clips: true), [at(0)])
        XCTAssertFalse(minute(0, clusterVoices: 1, sound: music).soundPending(), "scored")
    }

    /// A line about a stretch of time goes with any of it that is forgotten, however far from its point: the tail
    /// line counts the music after 129:58, so forgetting minute 160 removes it; a line whose evidence ends earlier
    /// stays, and a malformed line never fails the Forget.
    func testForgetTakesEveryLineWhoseEvidenceCoversTheForgottenTime() throws {
        let database = try RecapDatabase(path: ":memory:"), memory = Shadow.Memory()
        let decisions = Shadow.evaluate(chainStart: at(0, 2), start: at(0, 2), end: at(179, 40), minutes: musicDay(), now: at(180, 40), open: true)
        let tail = try XCTUnwrap(decisions.first { $0.rule == .quietTail })
        XCTAssertEqual(tail.at, at(129, 58))
        XCTAssertLessThan(tail.at + 15 * 60_000, at(160), "far from the forgotten minute")
        var budget = 20
        try database.queue.write { db in
            try memory.load(db)
            for decision in decisions { _ = try Shadow.log(db, decision, labels: "-", mode: .shadow, now: at(181), budget: &budget, memory: memory) }
            try db.execute(sql: "INSERT INTO connection_event(time,kind,detail,app_state) VALUES(1,'boundary_shadow','bs0 odd @x ev_lo=zz ev_hi=','active')")
            try db.execute(sql: "INSERT INTO segment(id,start_time,uid) VALUES(1,0.0,'00000000-0000-0000-0000-000000000001')")
        }
        func lines() throws -> [String] {
            try database.queue.read { try String.fetchAll($0, sql: "SELECT detail FROM connection_event WHERE kind='boundary_shadow'") }
        }
        XCTAssertTrue(try lines().contains { $0.hasPrefix("bs0 quiet_tail @\(at(129, 58)) ") })
        try database.queue.write { try $0.execute(sql: "INSERT INTO forgotten_range(segment_id,start_time,end_time) VALUES(1,?,?)", arguments: [at(160), at(161)]) }
        let left = try lines()
        XCTAssertFalse(left.contains { $0.hasPrefix("bs0 quiet_tail ") }, "its media count covers the forgotten minute")
        XCTAssertTrue(left.contains { $0.hasPrefix("bs0 quiet_media @\(at(60, 2)) ") }, "its evidence ends at 60:02")
        XCTAssertTrue(left.contains { $0.hasPrefix("bs0 odd ") })
    }

    func testTheCloseSummaryIsProvisionalUntilDiarizedThenFinal() {
        var minutes = musicDay(20)
        minutes[3].diarized = false
        let provisional = Shadow.summary(start: at(0, 2), end: at(19, 40), minutes: minutes, decisions: [], settled: false)
        XCTAssertEqual(provisional.verdict, .summary)
        minutes[3].diarized = true
        XCTAssertEqual(Shadow.summary(start: at(0, 2), end: at(19, 40), minutes: minutes, decisions: [], settled: true).verdict, .final)
    }

    // MARK: - The log

    func testTheLogWritesAPointOnceAndAgainOnlyWhenItsVerdictChanges() throws {
        let database = try RecapDatabase(path: ":memory:"), memory = Shadow.Memory()
        let held = Shadow.Decision(rule: .quietMedia, at: at(30), verdict: .held, current: "join", why: "gap=7m<10m")
        let cut = Shadow.Decision(rule: .quietMedia, at: at(30), verdict: .wouldCut, current: "join", why: "gap=12m")
        let pending = Shadow.Decision(rule: .people, at: at(31), verdict: .pending, current: "join", why: "-")
        var budget = 5
        let wrote = try database.queue.write { db -> [Bool] in
            try memory.load(db)
            return try [held, held, pending, cut, cut].map {
                try Shadow.log(db, $0, labels: "-", mode: .shadow, now: at(40), budget: &budget, memory: memory)
            }
        }
        XCTAssertEqual(wrote, [true, false, false, true, false])
        XCTAssertEqual(budget, 3)
        // A relaunch rebuilds what the log says from the database.
        let again = Shadow.Memory()
        let rewrote = try database.queue.write { db -> Bool in
            try again.load(db)
            return try Shadow.log(db, cut, labels: "-", mode: .shadow, now: at(41), budget: &budget, memory: again)
        }
        XCTAssertFalse(rewrote)
        var spent = 0
        let none = try database.queue.write { db -> Bool in
            try Shadow.log(db, Shadow.Decision(rule: .mode, at: at(50), verdict: .held, current: "join", why: "-"),
                           labels: "-", mode: .shadow, now: at(51), budget: &spent, memory: again)
        }
        XCTAssertFalse(none, "no budget, no line")
    }

    func testOffDoesNothingAtAll() throws {
        let database = try RecapDatabase(path: ":memory:")
        var statements: [String] = []
        try database.queue.writeWithoutTransaction { db in db.trace { statements.append($0.expandedDescription) } }
        let report = try Shadow.run(database: database, root: nil, mode: .off, clips: true, now: at(0))
        XCTAssertEqual(report, Shadow.Report())
        XCTAssertEqual(statements, [], "no transaction and no read")
    }

    // MARK: - Runner and settings

    func testTheRunnerNeverBlocksItsCallerAndRunsOnePassAtATime() async {
        let runner = BoundaryShadowRunner(spacing: 0), gate = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
        let task = runner.launch { gate.wait(); done.signal() }
        XCTAssertNotNil(task, "launched, and the caller is already back")
        XCTAssertNil(runner.launch {}, "one pass at a time")
        gate.signal()
        await task?.value
        XCTAssertEqual(done.wait(timeout: .now()), .success)
        let next = runner.launch {}
        XCTAssertNotNil(next)
        await next?.value
        let spaced = BoundaryShadowRunner(spacing: 3_600)
        let once = spaced.launch {}
        await once?.value
        XCTAssertNil(spaced.launch {}, "not again within the spacing")
    }

    func testStopAwaitsThePassAndNothingStartsAfterIt() async {
        let runner = BoundaryShadowRunner(spacing: 0), gate = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
        XCTAssertNotNil(runner.launch { gate.wait(); done.signal() })
        gate.signal()
        await runner.stop()
        XCTAssertEqual(done.wait(timeout: .now()), .success, "stop returns only once the pass has finished")
        XCTAssertNil(runner.launch {}, "no pass after stop")
        XCTAssertNil(runner.prune {}, "nor the launch prune")
    }

    func testTheSettingsAreStoredAsAccountSettingsAndHeldInMemory() throws {
        let stored = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        let settings = ConversationEndingSettings(settings: { stored })
        XCTAssertTrue(AccountSettings.isAccountKey(Observation.Mode.key))
        XCTAssertTrue(AccountSettings.isAccountKey(Observation.Clips.key))
        XCTAssertEqual(settings.mode, .shadow)
        XCTAssertEqual(settings.clips, Observation.Clips.standard)
        settings.set(mode: .off); settings.set(clips: .off)
        XCTAssertEqual(stored.string(forKey: Observation.Mode.key), "off")
        stored.set("on", forKey: Observation.Mode.key)
        XCTAssertEqual(settings.mode, .off, "held in memory: a drain never reads it")
        settings.reload()
        XCTAssertEqual(settings.mode, .on)
        XCTAssertEqual(settings.clips, .off)
        stored.set("cut-everything", forKey: Observation.Mode.key); settings.reload()
        XCTAssertEqual(settings.mode, .shadow, "an unknown value reads as the default")
    }

    // MARK: - Migration and Forget

    func testMigrationIsAdditiveAndForgetTakesMinutesAndShadowLines() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ce0-migration-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("recap.sqlite").path
        let old = try RecapDatabase(path: path, stopAfter: "loc6-place-business-checked")
        try old.queue.write { db in
            XCTAssertFalse(try db.tableExists("boundary_observation"))
            try db.execute(sql: "INSERT INTO segment(id,start_time,uid) VALUES(1,0.0,'00000000-0000-0000-0000-000000000001')")
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(1,1.0,2.0,'kept','fixture')")
            try db.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state) VALUES(1000,2000,'1970-01-01','closed')")
        }
        let tables = ["segment", "transcript_chunk", "conversation"]
        // Later migrations may add columns (IMP1's `conversation.owner_signal`); the old columns' values must not change.
        let oldColumns = try old.queue.read { db in try tables.map { try db.columns(in: $0).map(\.name) } }
        func read(_ db: Database) throws -> [String] {
            try zip(tables, oldColumns).flatMap { table, columns in
                try Row.fetchAll(db, sql: "SELECT \(columns.joined(separator: ",")) FROM \(table) ORDER BY rowid").map(\.description)
            }
        }
        let before = try old.queue.read(read)
        try old.queue.close()
        let migrated = try RecapDatabase(path: path)
        try migrated.queue.write { db in
            XCTAssertEqual(try read(db), before, "old rows are untouched")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM conversation WHERE owner_signal IS NOT NULL"), 0, "an old conversation has no owner mark")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM boundary_observation"), 0)
            try MigrationTestOrder.assertTail(String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid"), from: "loc6-place-business-checked")
            for index in [0, 1, 2, 40] {
                try db.execute(sql: """
                    INSERT INTO boundary_observation(minute_start,label,line_ms,words,owner_ms,person_ms,person_voices,cluster_voices,unidentified_ms,
                      diarized,slept_ms,in_event,version,observed_at) VALUES(?,'quiet',0,0,0,0,0,0,0,1,0,0,2,0)
                    """, arguments: [at(index)])
            }
            for detail in ["bs0 quiet_media @\(at(1, 30)) would_cut t=14:03 cur=join gap=12m labels=- m=shadow",
                           "bs0 mode @\(at(40)) held t=14:42 cur=join from=media:5m labels=- m=shadow",
                           "bs0 close @\(at(-90)) final t=12:32 cur=closed len=1h40m until=\(at(10)) a=0 b=0 c=0 labels=- m=shadow",
                           "bs0 close @\(at(-200)) final t=10:42 cur=closed len=1h until=\(at(-140)) a=0 b=0 c=0 labels=- m=shadow"] {
                try db.execute(sql: "INSERT INTO connection_event(time,kind,detail,app_state) VALUES(1,'boundary_shadow',?,'active')", arguments: [detail])
            }
            try db.execute(sql: "INSERT INTO connection_event(time,kind,detail,app_state) VALUES(1,'kept','@\(at(1))','active')")
            // A forgotten range takes the minutes it overlaps and the shadow lines about them, whichever path writes it.
            try db.execute(sql: "INSERT INTO forgotten_range(id,segment_id,start_time,end_time) VALUES(1,1,?,?)", arguments: [at(1, 10), at(1, 20)])
            XCTAssertEqual(try Int64.fetchAll(db, sql: "SELECT minute_start FROM boundary_observation ORDER BY minute_start"), [at(0), at(2), at(40)])
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT substr(detail,1,9) FROM connection_event WHERE kind='boundary_shadow' ORDER BY id"),
                           ["bs0 mode ", "bs0 close"], "the line near the range and the summary spanning it go; others stay")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM connection_event WHERE kind='kept'"), 1)
            try db.execute(sql: "UPDATE forgotten_range SET end_time=? WHERE id=1", arguments: [at(41)])
            XCTAssertEqual(try Int64.fetchAll(db, sql: "SELECT minute_start FROM boundary_observation"), [at(0)])
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM connection_event WHERE kind='boundary_shadow'"), 1)
        }
        try migrated.queue.close()
        let again = try RecapDatabase(path: path)
        XCTAssertEqual(try again.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM grdb_migrations WHERE identifier='ce0-boundary-observation'") }, 1)
        try again.queue.close()
    }
}
