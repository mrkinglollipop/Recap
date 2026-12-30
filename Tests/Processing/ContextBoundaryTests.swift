import XCTest
import GRDB
@testable import Recap

/// BNDS6: local boundary + settle. Real builder, ledger, BNDS2 place store and BNDS5 reader over
/// seeded DZ1 turns; motion and sound are injected recording-time observations.
final class ContextBoundaryTests: XCTestCase {
    typealias Fusion = ContextBoundary
    /// Meeting (owner + colleague) until +100 s, then owner dictation with no pause.
    static let cutAt = t0 + 100_000
    static let meeting: [(String, Int64, Int64, Bool)] = [
        ("Let's review the project timeline and what ships this week.", 0, 20, true),
        ("We can finish the drawings tomorrow and send the estimate.", 20, 40, false),
        ("Agreed, the estimate goes out on Friday then.", 40, 60, true),
        ("I'll book the site visit for next Tuesday morning.", 60, 80, false),
        ("Thanks everyone, that wraps up our planning meeting.", 80, 100, true)
    ]
    static let dictation: [(String, Int64, Int64, Bool)] = [
        ("Claude, help me draft a note about an idea for my garden.", 100, 130, true),
        ("Put the herb beds beside the fence and leave a path.", 130, 160, true),
        ("Add a reminder to measure the sunny corner first.", 160, 190, true),
        ("Then turn these thoughts into a short weekend checklist.", 190, 220, true)
    ]
    static var lines: [(String, Int64, Int64, Bool)] { meeting + dictation }

    private var motion: [BoundaryMotionEvent] = []
    private var sound: [BoundarySoundWindows.Window]?

    private func ms(_ seconds: Int64) -> Int64 { t0 + seconds * 1000 }
    private func event(_ seconds: Int64, _ flags: BoundaryMotionEvent.Flags, _ confidence: BoundaryMotionEvent.Confidence = .high) -> BoundaryMotionEvent {
        BoundaryMotionEvent(start: Date(timeIntervalSince1970: Double(ms(seconds)) / 1000), flags: flags, confidence: confidence)
    }
    private func source() -> Fusion.Source {
        Fusion.Source(motion: { [unowned self] lo, hi in self.motion.filter { let t = BoundaryMotionSnapshot.milliseconds($0.start); return t >= lo && t <= hi } },
                      places: { db, lo, hi in try BoundaryPlaceEvidence.departures(db, from: lo, through: hi) },
                      interaction: { db, at in try BoundaryInteractionReader.read(db, at: at) },
                      sound: { [unowned self] _, _, _ in self.sound })
    }
    private func builder(_ f: QueueFixture, coverage: Int64? = nil, aim: UpgradeAim = .none, context: Bool = true) -> ConversationBuilder {
        var rule = ConversationRules.Settle.standard
        rule.aim = { aim }
        return ConversationBuilder(store: f.store, coverage: { _ in coverage ?? f.now }, now: { f.now }, settings: { f.settings },
                                   tuning: .init(brief: nil, settle: rule), context: context ? source() : nil)
    }
    private func operations(_ f: QueueFixture) -> ConversationOperations {
        var rule = ConversationRules.Settle.standard
        rule.aim = { .none }
        return ConversationOperations(store: f.store, settings: { f.settings }, now: { f.now }, tuning: .init(brief: nil, settle: rule))
    }

    // MARK: - Seeding

    private func owner(_ f: QueueFixture) throws -> Int64 {
        try f.database.queue.read { try Int64.fetchOne($0, sql: "SELECT id FROM person WHERE is_self=1")! }
    }
    private func line(_ f: QueueFixture, _ index: Int) throws {
        let line = Self.lines[index]
        try f.chunk(line.0, ms(line.1), ms(line.2))
    }
    private func turn(_ f: QueueFixture, _ start: Int64, _ end: Int64, owner isOwner: Bool) throws {
        let me = try owner(f)
        try f.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO segment(id,start_time,uid) VALUES(1,0.0,'00000000-0000-0000-0000-000000000001')")
            try db.execute(sql: "INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,person_id,assignment,confidence,voice_cluster) VALUES(1,?,?,?,?,?,?,1,?)",
                           arguments: [ms(start), ms(end), t0, isOwner ? "S1" : "S2", isOwner ? me : nil, isOwner ? "owner" : "none", isOwner ? 1 : 9])
        }
    }
    private func turns(_ f: QueueFixture, _ lines: [(String, Int64, Int64, Bool)]) throws {
        for line in lines { try turn(f, line.1, line.2, owner: line.3) }
    }
    private func diarized(_ f: QueueFixture, through seconds: Int64 = 1_000) throws {
        try f.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO segment(id,start_time,uid) VALUES(1,0.0,'00000000-0000-0000-0000-000000000001')")
            try db.execute(sql: "INSERT OR REPLACE INTO diarization_progress(segment_id,through_ms) VALUES(1,?)", arguments: [ms(seconds)])
        }
    }
    /// Two fixes ~1.1 km apart: one significant-change departure at +90 s (BNDS2's own rule).
    private func fixes(_ f: QueueFixture, reversed: Bool = false) throws {
        var values = [BoundaryPlaceObservation(kind: .fix, time: ms(30), latitude: 40.0, longitude: -75.0, accuracy: 10),
                      BoundaryPlaceObservation(kind: .fix, time: ms(90), latitude: 40.01, longitude: -75.0, accuracy: 10)]
        if reversed { values.reverse() }
        for value in values { XCTAssertTrue(try BoundaryPlaceEvidence.save(value, receivedAt: ms(5_000), database: f.database)) }
    }
    private func target(_ f: QueueFixture) throws {
        for index in Self.lines.indices { try line(f, index) }
        try turns(f, Self.lines); try diarized(f); try fixes(f)
        motion = [event(95, [.automotive])]
    }

    // MARK: - Reading

    private func live(_ f: QueueFixture) throws -> [Row] {
        try f.rows("SELECT id,start_time,end_time,state FROM conversation WHERE state!='merged' ORDER BY start_time,id")
    }
    private func chunkSets(_ f: QueueFixture) throws -> [[String]] {
        try live(f).map { row in
            try f.database.queue.read { db in
                try ConversationTranscript.read(db, conversationID: row["id"], store: f.store)!.lines.map(\.text)
            }
        }
    }
    private var split: [[String]] { [Self.meeting.map(\.0), Self.dictation.map(\.0)] }
    private var whole: [[String]] { [Self.lines.map(\.0)] }
    private func jobs(_ f: QueueFixture) throws -> [String] {
        try f.rows("SELECT target FROM job WHERE kind='extract' ORDER BY id").map { $0["target"] as String }
    }
    private func cuts(_ f: QueueFixture) throws -> [Row] {
        try f.rows("SELECT id,at_time,reason,origin,undone_at FROM conversation_adjustment WHERE kind='split' ORDER BY id")
    }

    // MARK: - Target and non-target encounters

    func testContextCanCutALateContinuationExactlyAtTheRecapEnd() throws {
        let f = try QueueFixture(), b = builder(f)
        for index in Self.meeting.indices { try line(f, index) }
        f.now = ms(750)
        try b.drain()
        let first: Int64 = try XCTUnwrap(live(f).first)["id"]
        try f.extract(first, extraction(title: "Original recap", items: []))

        for index in Self.meeting.count..<Self.lines.count { try line(f, index) }
        try b.drain()
        XCTAssertEqual(try chunkSets(f), whole)
        try turns(f, Self.lines)
        try diarized(f)
        try fixes(f)
        motion = [event(95, [.automotive])]
        try b.drain()

        XCTAssertEqual(try chunkSets(f), split)
        XCTAssertEqual(try cuts(f).map { $0["at_time"] as Int64 }, [Self.cutAt])
        XCTAssertEqual(try f.store.summary(scope: "conversation", key: String(first))?.body.contains("Original recap"), true)
    }

    func testMeetingThenDepartureThenDictationCutsWithoutSilenceAndSettlesLeftFromItsLastLine() throws {
        let f = try QueueFixture()
        try target(f)
        f.now = ms(220)
        let b = builder(f)
        try b.drain()
        XCTAssertEqual(try chunkSets(f), split, "Zero-gap cut at the first dictation line")
        XCTAssertEqual(try live(f).map { $0["state"] as String }, ["open", "open"])
        let ledger = try cuts(f)
        XCTAssertEqual(ledger.count, 1, "One encounter change, one cut (the +130 s transition is inside the same change)")
        XCTAssertEqual(ledger.first?["at_time"] as Int64?, Self.cutAt)
        XCTAssertEqual(ledger.first?["origin"] as String?, "signal")
        XCTAssertEqual(ledger.first?["reason"] as String?, "context:departure,meeting_to_owner,assistant_directed_intent",
                       "Only coarse words: no coordinates, motion history, names or text")
        XCTAssertEqual(try f.database.queue.read { try ConversationRules.openChains($0).map(\.ids.count) }, [1, 1], "openChains respects the cut")
        XCTAssertEqual(try jobs(f), [])

        // Right-side dictation keeps arriving; it must not keep the left side open.
        try f.chunk("Also remember to water the seedlings tonight.", ms(220), ms(300))
        try turn(f, 220, 300, owner: true)
        f.now = ms(279)
        try b.drain()
        XCTAssertEqual(try jobs(f), [], "Three minutes are measured from the left side's last line (+100 s)")
        f.now = ms(280)
        try b.drain()
        let rows = try live(f)
        XCTAssertEqual(rows.map { $0["state"] as String }, ["closed", "open"])
        XCTAssertEqual(try jobs(f), [String(rows[0]["id"] as Int64)], "Exactly one extraction, for the left side only")
        XCTAssertEqual(try chunkSets(f), [Self.meeting.map(\.0), Self.dictation.map(\.0) + ["Also remember to water the seedlings tonight."]])
        // The left side is history now: a later drain neither re-reads nor retracts its cut.
        f.now = ms(290)
        try b.drain()
        XCTAssertEqual(try cuts(f).count, 1)
        XCTAssertEqual(try live(f).map { $0["state"] as String }, ["closed", "open"])
    }

    func testRoomChangeWhileTheSameExchangeContinuesDoesNotCut() throws {
        let f = try QueueFixture()
        // Walking to another room; the colleague keeps talking after the transition.
        var after = Self.dictation
        after[1].3 = false
        for (text, start, end, _) in Self.meeting + after { try f.chunk(text, ms(start), ms(end)) }
        try turns(f, Self.meeting + after); try diarized(f)
        motion = [event(95, [.walking])]
        f.now = ms(220)
        try builder(f).drain()
        XCTAssertEqual(try chunkSets(f), whole)
        XCTAssertTrue(try cuts(f).isEmpty)
    }

    func testWalkingOrMusicAloneNeverCutsEvenWhenTheSpeakerSetChanges() throws {
        let f = try QueueFixture()
        for index in Self.lines.indices { try line(f, index) }
        try turns(f, Self.lines); try diarized(f)
        motion = [event(95, [.walking]), event(97, [.automotive], .low)]
        sound = (0..<20).map { BoundarySoundWindows.Window(start: Self.cutAt - 60_000 + Int64($0) * 6_000, end: Self.cutAt - 54_000 + Int64($0) * 6_000, kind: .music, speech: 0, media: 1) }
        f.now = ms(220)
        try builder(f).drain()
        XCTAssertEqual(try chunkSets(f), whole, "Weak motion and loud music cannot supply the missing departure")
        XCTAssertTrue(try cuts(f).isEmpty)
        // A quiet participant with an owner monologue and no departure stays one encounter too.
        motion = []
        sound = nil
        try builder(f).drain()
        XCTAssertEqual(try chunkSets(f), whole)
    }

    func testContinuingConversationInTheCarDoesNotCut() throws {
        let f = try QueueFixture()
        var after = Self.dictation
        after[0].0 = "So about the estimate, do we include the permit fees?"
        after[1].3 = false; after[3].3 = false
        for (text, start, end, _) in Self.meeting + after { try f.chunk(text, ms(start), ms(end)) }
        try turns(f, Self.meeting + after); try diarized(f); try fixes(f)
        motion = [event(90, [.automotive]), event(95, [.automotive, .stationary])]
        f.now = ms(220)
        try builder(f).drain()
        XCTAssertEqual(try chunkSets(f), [(Self.meeting + after).map(\.0)], "Departure with the same participants continuing is one conversation")
        XCTAssertTrue(try cuts(f).isEmpty)
    }

    // MARK: - Missing, contradictory and late evidence

    func testMissingOrContradictoryEvidenceLeavesTheCandidateUnresolvedUntilLateEvidenceArrives() throws {
        let f = try QueueFixture()
        for index in Self.lines.indices { try line(f, index) }
        try turns(f, Self.lines); try fixes(f)
        try diarized(f, through: 150)
        motion = [event(95, [.automotive])]
        f.now = ms(220)
        let b = builder(f, coverage: ms(220))
        try b.drain()
        XCTAssertEqual(try chunkSets(f), whole, "Diarization short of the after-window: unresolved, no cut")
        // GPS says the device moved; motion says it stood still throughout: contradictory.
        motion = [event(80, [.stationary]), event(110, [.stationary])]
        try diarized(f)
        try b.drain()
        XCTAssertEqual(try chunkSets(f), whole, "Place departure contradicted by a stationary device stays unresolved")
        // Late motion evidence resolves the same candidate on the next drain, with no new transcript.
        motion = [event(80, [.stationary]), event(95, [.automotive, .stationary])]
        try b.drain()
        XCTAssertEqual(try chunkSets(f), split)
        // A late colleague turn after the transition withdraws the unsettled automatic cut.
        try turn(f, 140, 145, owner: false)
        try b.drain()
        XCTAssertEqual(try chunkSets(f), whole)
        XCTAssertTrue(try cuts(f).isEmpty, "A retracted unsettled cut leaves no ledger row to block a later one")
    }

    func testAmbiguousCallAndSoundContradictionAreUnresolved() throws {
        let inputs = { (intent: Bool, ambiguous: Bool) -> Fusion.Inputs in
            let span = BoundaryInteractionSignals.Span(start: 0, end: 1)
            let window = BoundaryInteractionSignals.Window(span: span, diarizationComplete: true, speakers: [], hasUnknownIdentity: false, ownerOnly: true, sustainedOwner: true)
            return Fusion.Inputs(motion: [], places: [BoundaryPlaceDeparture(id: "d", time: 1_000, reason: .visitDeparture)],
                                 interaction: .init(at: 1_000, before: window, after: window, rightLineID: 1, nonOverlappingTransition: true,
                                                    explicitAssistantIntent: intent, ambiguousExchange: ambiguous, meetingToOwner: true))
        }
        XCTAssertEqual(Fusion.decide(at: 1_000, inputs: inputs(false, false)), .cut([.departure, .meetingToOwner]))
        XCTAssertEqual(Fusion.decide(at: 1_000, inputs: inputs(true, true)), .unresolved(.ambiguousExchange))
        var music = inputs(false, false)
        music.sound = (0..<10).map { .init(start: 1_000 + Int64($0) * 6_000, end: 7_000 + Int64($0) * 6_000, kind: .music, speech: 0, media: 1) }
        XCTAssertEqual(Fusion.decide(at: 1_000, inputs: music), .unresolved(.soundContradicts), "Known music-only audio contradicts owner dictation")
        music.sound![3].kind = .mixed
        XCTAssertEqual(Fusion.decide(at: 1_000, inputs: music), .cut([.departure, .meetingToOwner]), "Speech over music stays speech-containing")
        music.sound = music.sound!.map { var w = $0; w.kind = .unknown; return w }
        XCTAssertEqual(Fusion.decide(at: 1_000, inputs: music), .cut([.departure, .meetingToOwner]), "Unknown audio is never silence or a contradiction")
        var noDeparture = inputs(true, false)
        noDeparture.places = []
        XCTAssertEqual(Fusion.decide(at: 1_000, inputs: noDeparture), .unresolved(.intentOnly),
                       "Intent without departure is outside the owner's approval; it stays unresolved")
        var wrongAnchor = inputs(false, false)
        wrongAnchor.interaction = nil
        XCTAssertEqual(Fusion.decide(at: 1_000, inputs: wrongAnchor), .unresolved(.interactionIncomplete))
    }

    func testMotionAndPlaceAreOneDepartureFamily() {
        let at: Int64 = 1_000_000
        func motion(_ offset: Int64, _ flags: BoundaryMotionEvent.Flags, _ confidence: BoundaryMotionEvent.Confidence = .high) -> BoundaryMotionEvent {
            .init(start: Date(timeIntervalSince1970: Double(at + offset) / 1000), flags: flags, confidence: confidence)
        }
        let place = BoundaryPlaceDeparture(id: "p", time: at - 10_000, reason: .significantChange)
        XCTAssertEqual(Fusion.departure(at: at, motion: [motion(0, [.automotive, .stationary])], places: []), .credible, "A red light is still driving")
        XCTAssertEqual(Fusion.departure(at: at, motion: [motion(0, [.automotive], .low)], places: []), .weak)
        XCTAssertEqual(Fusion.departure(at: at, motion: [motion(0, [.walking])], places: []), .weak)
        XCTAssertEqual(Fusion.departure(at: at, motion: [], places: []), .none, "Absence is not departure")
        XCTAssertEqual(Fusion.departure(at: at, motion: [motion(-90_000, [.automotive])], places: []), .none, "Outside the 60 s window")
        XCTAssertEqual(Fusion.departure(at: at, motion: [], places: [place]), .credible)
        XCTAssertEqual(Fusion.departure(at: at, motion: [motion(0, [.stationary])], places: [place]), .contradictory, "Drift: location moved, device did not")
        XCTAssertEqual(Fusion.departure(at: at, motion: [motion(0, [.automotive])], places: [place]), .credible, "Two members of one family are still one vote")
        XCTAssertEqual(Fusion.departure(at: at, motion: [motion(0, [.stationary])], places: []), .none, "Phone left behind supplies nothing")
    }

    // MARK: - Settlement gates

    func testRightSideSegmentUpgradeCannotHoldTheLeftSideAtAZeroGapCut() throws {
        let f = try QueueFixture()
        try target(f)
        try f.write { db in
            try db.execute(sql: "INSERT INTO segment(id,start_time,end_time,uid,audio_path) VALUES(2,?,?, 'right-only', 'right.opuslog')",
                           arguments: [Double(ms(100)) / 1000, Double(ms(220)) / 1000])
            try db.execute(sql: "UPDATE segment SET end_time=? WHERE id=1", arguments: [Double(ms(100)) / 1000])
            try db.execute(sql: "UPDATE transcript_chunk SET segment_id=2 WHERE start_time>=?", arguments: [Double(ms(100)) / 1000])
            try db.execute(sql: "UPDATE speaker_turn SET segment_id=2 WHERE start_time>=?", arguments: [ms(100)])
            try db.execute(sql: "INSERT INTO diarization_progress(segment_id,through_ms) VALUES(2,?)", arguments: [ms(1000)])
            try db.execute(sql: "INSERT INTO transcription_progress(segment_id,sealed) VALUES(2,1)")
        }
        f.now = ms(280)
        try builder(f, aim: .engine(.parakeet)).drain()
        XCTAssertEqual(try live(f).map { $0["state"] as String }, ["closed", "open"],
                       "The unfinished upgrade belongs entirely to dictation on the right")
        XCTAssertEqual(try jobs(f).count, 1, "The meeting gets its extraction at its own three-minute horizon")
    }

    func testCoverageAndUpgradeGatesStillHoldTheEarlySettledLeftSide() throws {
        let f = try QueueFixture()
        try target(f)
        f.now = ms(400)
        try builder(f, coverage: ms(279)).drain()
        XCTAssertEqual(try chunkSets(f), split)
        XCTAssertEqual(try jobs(f), [], "Coverage must reach the left side's last line + 3 min")
        try builder(f, coverage: ms(280), aim: .unknown).drain()
        XCTAssertEqual(try live(f).map { $0["state"] as String }, ["open", "open"], "The existing upgrade gate still holds extraction")
        try builder(f, coverage: ms(280), aim: .none).drain()
        XCTAssertEqual(try live(f).map { $0["state"] as String }, ["closed", "open"])
        XCTAssertEqual(try jobs(f).count, 1)
    }

    // MARK: - Owner precedence and reversibility

    func testOwnerCombineAndUndoWinAndAnUndoneCutIsNotRepeated() throws {
        let f = try QueueFixture()
        try target(f)
        f.now = ms(220)
        let b = builder(f)
        try b.drain()
        let ids = try live(f).map { $0["id"] as Int64 }
        XCTAssertEqual(ids.count, 2)
        let ops = operations(f)
        let combine = try ops.combine(ids[0], ids[1])
        XCTAssertEqual(try chunkSets(f), whole)
        try b.drain()
        XCTAssertEqual(try chunkSets(f), whole, "The owner's Combine beats the contextual cut on every later drain")
        XCTAssertEqual(try f.database.queue.read { try ConversationRules.openChains($0).count }, 1)
        try ops.undo(combine)
        XCTAssertEqual(try chunkSets(f), split, "Undo Combine restores the reversible cut")
        try b.drain()
        XCTAssertEqual(try chunkSets(f), split)

        let signal = try XCTUnwrap(try cuts(f).first { ($0["origin"] as String) == "signal" })
        try ops.undo(.init(id: signal["id"] as Int64))
        XCTAssertEqual(try chunkSets(f), whole, "Undo removes the automatic cut")
        try b.drain()
        XCTAssertEqual(try chunkSets(f), whole, "An undone cut is the owner's decision; it is never re-recorded")
        XCTAssertEqual(try cuts(f).count, 1)
        // The meeting then settles on the ordinary ten-minute rule, as one conversation.
        f.now = ms(220 + 600)
        try b.drain()
        XCTAssertEqual(try live(f).map { $0["state"] as String }, ["closed"])
    }

    func testClosedHistoryIsNeverRegrouped() throws {
        let f = try QueueFixture()
        for index in Self.lines.indices { try line(f, index) }
        f.now = ms(220 + 600)
        try builder(f).drain()
        XCTAssertEqual(try live(f).map { $0["state"] as String }, ["closed"])
        // Evidence that would have cut arrives after settlement: prospective only.
        try turns(f, Self.lines); try diarized(f); try fixes(f)
        motion = [event(95, [.automotive])]
        try builder(f).drain()
        XCTAssertEqual(try chunkSets(f), whole)
        XCTAssertTrue(try cuts(f).isEmpty)
    }

    // MARK: - Arrival order

    func testIdenticalEvidenceInAnyArrivalOrderGivesIdenticalChunkSets() throws {
        let forward = Array(Self.lines.indices)
        let orders = [forward, Array(forward.reversed()), [4, 0, 8, 2, 6, 1, 7, 3, 5]]
        for (n, order) in orders.enumerated() {
            let f = try QueueFixture()
            motion = []
            f.now = ms(220)
            let holding = builder(f, coverage: t0)
            func step(_ body: () throws -> Void) throws { try body(); try holding.drain() }
            switch n {
            case 0:
                for index in order { try step { try line(f, index) } }
                try step { try turns(f, Self.lines) }
                try step { try fixes(f) }
                try step { try diarized(f) }
                motion = [event(95, [.automotive])]
            case 1:
                try step { try diarized(f) }
                motion = [event(95, [.automotive])]
                try step { try fixes(f, reversed: true) }
                for index in order { try step { try line(f, index); try turns(f, [Self.lines[index]]) } }
            default:
                try step { try fixes(f) }
                for index in order { try step { try turns(f, [Self.lines[index]]) } }
                try step { motion = [event(95, [.automotive])] }
                for index in order { try step { try line(f, index) } }
                try step { try diarized(f) }
            }
            try holding.drain()
            XCTAssertEqual(try chunkSets(f), split, "order \(n)")
            try builder(f).drain()
            XCTAssertEqual(try chunkSets(f), split, "order \(n)")
            XCTAssertEqual(try cuts(f).map { $0["at_time"] as Int64 }, [Self.cutAt], "order \(n)")
            try builder(f).rebuildAll()
            XCTAssertEqual(try chunkSets(f), split, "rebuild order \(n)")
        }
    }

    // MARK: - Production wiring

    func testZeroGapCutKeepsProductionTranscriptAndExtractionInputsDisjoint() async throws {
        let f = try QueueFixture()
        try target(f)
        f.now = ms(280)
        try builder(f).drain()
        let rows = try live(f)
        let left: Int64 = rows[0]["id"], right: Int64 = rows[1]["id"]
        let texts = try await f.database.queue.read { db in
            try [left, right].map { try ConversationTranscript.read(db, conversationID: $0, store: f.store)!.lines.map(\.text) }
        }
        XCTAssertEqual(texts, split, "The actual reader must assign each zero-gap line to exactly one side")
        let prepared = try f.prepare(XCTUnwrap(f.jobs(left).first))
        let cloud = try await f.database.queue.read { try String.fetchOne($0, sql: "SELECT source_map FROM job WHERE id=?", arguments: [prepared.jobID]) }
        XCTAssertFalse(cloud?.contains("Claude, help me") ?? true, "The meeting request must not cite the first dictation line")
        let extractor = P7FakeExtractor()
        let onDevice = Flag(); onDevice.value = true
        let applied = await f.p7Runner([extractor], onDevice: onDevice, clock: Box(f.now)).pass()
        XCTAssertEqual(applied, 1)
        XCTAssertEqual(extractor.inputs.first?.lines.map { $0.source.quote }, Self.meeting.map(\.0),
                       "On-device extraction must receive the same left-side lines")
    }

    func testMotionReenableDoesNotReuseEvidenceFromBeforeTheNewOptIn() throws {
        let snapshot = BoundaryMotionSnapshot()
        let evidence = BoundaryMotionEvidence(publish: snapshot)
        try evidence.update { $0.enabledAt = Date(timeIntervalSince1970: Double(ms(0)) / 1000) }
        try evidence.ingest([event(95, [.automotive])], from: Date(timeIntervalSince1970: Double(ms(0)) / 1000),
                            through: Date(timeIntervalSince1970: Double(ms(100)) / 1000))
        XCTAssertEqual(snapshot.events(from: ms(0), through: ms(200)).count, 1)
        try evidence.update { $0.enabledAt = nil }
        XCTAssertTrue(snapshot.events(from: ms(0), through: ms(200)).isEmpty)
        try evidence.update { $0.enabledAt = Date(timeIntervalSince1970: Double(ms(150)) / 1000) }
        XCTAssertTrue(snapshot.events(from: ms(0), through: ms(200)).isEmpty,
                      "Re-enabling cannot retrospectively split an open conversation using old activity")
    }

    func testDeviceSourceReadsOnlyOptedInSensorsAndIsOffInTheTestHost() throws {
        XCTAssertNil(Fusion.Source.automatic, "The unit-test host keeps contextual cuts off unless a test passes a source")
        let f = try QueueFixture()
        try fixes(f)
        let suite = "bnds6-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let snapshot = BoundaryMotionSnapshot()
        let evidence = BoundaryMotionEvidence(url: nil, publish: snapshot)
        let source = Fusion.Source.device(placeSince: { BoundaryPlaceSource.optedInSince(defaults) }, motion: snapshot)
        try evidence.ingest([event(95, [.automotive])], from: Date(timeIntervalSince1970: 0), through: Date(timeIntervalSince1970: Double(ms(200)) / 1000))
        XCTAssertTrue(source.motion(ms(0), ms(200)).isEmpty, "Motion off until the owner turns it on")
        try evidence.update { $0.enabledAt = Date(timeIntervalSince1970: 0) }
        XCTAssertEqual(source.motion(ms(0), ms(200)).count, 1)
        XCTAssertTrue(source.motion(ms(96), ms(200)).isEmpty, "Event starts only; the last state is not extended")
        XCTAssertTrue(try f.database.queue.read { try source.places($0, ms(0), ms(200)) }.isEmpty, "Place context off until opted in")
        defaults.set(NSNumber(value: ms(60)), forKey: "boundary.place.enabledSince")
        XCTAssertEqual(try f.database.queue.read { try source.places($0, ms(0), ms(200)) }.map(\.time), [ms(90)])
        defaults.set(NSNumber(value: ms(91)), forKey: "boundary.place.enabledSince")
        XCTAssertTrue(try f.database.queue.read { try source.places($0, ms(0), ms(200)) }.isEmpty, "Nothing from before the opt-in")
        try evidence.update { $0.enabledAt = nil }
        XCTAssertTrue(source.motion(ms(0), ms(200)).isEmpty, "Turning motion off withdraws its evidence")
    }
}
