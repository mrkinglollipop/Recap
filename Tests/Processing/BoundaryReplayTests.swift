import XCTest
import GRDB
@testable import Recap

final class BoundaryReplayTests: XCTestCase {
    typealias Replay = BoundaryReplayFixture
    typealias Evidence = ConversationBoundaryEvidence

    private func builder(_ f: QueueFixture, activity: [ConversationBoundarySignals.Activity] = [],
                         settle: Bool = true) -> ConversationBuilder {
        var rule = ConversationRules.Settle.standard
        rule.aim = { .none }
        return ConversationBuilder(store: f.store, coverage: { _ in f.now }, now: { f.now }, settings: { f.settings },
            tuning: .init(brief: nil, settle: settle ? rule : nil), audioSignals: { _, _ in activity })
    }
    private func live(_ f: QueueFixture) throws -> [Row] {
        try f.rows("SELECT id,start_time,end_time,state FROM conversation WHERE state!='merged' ORDER BY start_time,id")
    }
    private func jobs(_ f: QueueFixture) throws -> Int {
        try f.rows("SELECT id FROM job WHERE kind='extract'").count
    }
    private func seed(_ f: QueueFixture, order: [Int]) throws {
        for index in order {
            let line = Replay.lines[index]
            try f.chunk(line.text, line.start, line.end)
        }
    }
    private func chunkSets(_ f: QueueFixture) throws -> [[String]] {
        try live(f).map { row in
            try f.database.queue.read { db in
                try ConversationTranscript.read(db, conversationID: row["id"], store: f.store)!.lines.map(\.text)
            }
        }
    }

    func testCurrentMeetingDriveAndDictationStayOneOpenConversation() throws {
        let f = try QueueFixture()
        try seed(f, order: Array(Replay.lines.indices))
        // Three minutes after the meeting ended, dictation is still arriving. Without contextual
        // evidence (sensing off, or the unit-test host's default) the audio-only rules still apply.
        f.now = Replay.meetingEnd + 180_000
        let b = builder(f, activity: Replay.activity)
        try b.drain()
        XCTAssertEqual(try chunkSets(f), [Replay.lines.map(\.text)])
        XCTAssertEqual(try live(f).map { $0["state"] as String }, ["open"])
        XCTAssertEqual(try jobs(f), 0, "Current failure: right-side dictation prevents left-side extraction")
        XCTAssertEqual(try f.database.queue.read { try ConversationRules.openChains($0).map(\.end) }, [Replay.end])
        let fresh = "Owner: Claude, also remember the watering schedule."
        try f.chunk(fresh, Replay.end, Replay.end + 30_000)
        f.now = Replay.end + 600_000
        try b.drain()
        XCTAssertEqual(try jobs(f), 0, "A fresh line moves the ten-minute settlement horizon")
        f.now = Replay.end + 30_000 + 600_000
        try b.drain()
        XCTAssertEqual(try live(f).map { $0["state"] as String }, ["closed"])
        XCTAssertEqual(try jobs(f), 1, "Today's behavior eventually extracts the entire mixed encounter")
        XCTAssertEqual(try chunkSets(f), [Replay.lines.map(\.text) + [fresh]])
    }

    /// BNDS6: the replay's labelled observations through the fusion seam. Departure family:
    /// automotive motion and the reliable departure (one vote). Interaction: the labelled meeting
    /// set gives way to owner assistant dictation at its recording start. Sound: speech over music.
    private func labelled(_ observations: [Evidence.Observation<Replay.Signal>]) -> ContextBoundary.Source {
        func at(_ point: Int64) -> [Evidence.Observation<Replay.Signal>] {
            Evidence.recorded(observations, in: Replay.window(point - 60_000, point + 60_000))
        }
        return ContextBoundary.Source(
            motion: { lo, hi in
                Evidence.recorded(observations, in: Replay.window(lo, hi + 1)).compactMap { observation in
                    guard observation.value == .automotive, let window = observation.recordingWindow, window.start >= lo else { return nil }
                    return BoundaryMotionEvent(start: Date(timeIntervalSince1970: Double(window.start) / 1000), flags: [.automotive], confidence: .high)
                }
            },
            places: { _, lo, hi in
                Evidence.recorded(observations, in: Replay.window(lo, hi + 1)).compactMap { observation in
                    guard observation.value == .reliableDeparture, let window = observation.recordingWindow else { return nil }
                    return BoundaryPlaceDeparture(id: observation.id, time: window.start, reason: .visitDeparture)
                }
            },
            interaction: { _, point in
                let dictation = at(point).contains { $0.value == .ownerAssistantDictation && $0.recordingWindow?.start == point }
                let meeting = observations.contains {
                    if case .meetingSpeakers(let set) = $0.value, set.count >= 2, let window = $0.recordingWindow { return window.end <= point }
                    return false
                }
                let span = BoundaryInteractionSignals.Span(start: point - 60_000, end: point)
                let after = BoundaryInteractionSignals.Span(start: point, end: point + 60_000)
                let owner = BoundaryInteractionSignals.Identity.person(1)
                let before = BoundaryInteractionSignals.Window(span: span, diarizationComplete: true, speakers: meeting ? [owner, .cluster(9)] : [owner],
                                                               hasUnknownIdentity: meeting, ownerOnly: !meeting, sustainedOwner: false)
                let right = BoundaryInteractionSignals.Window(span: after, diarizationComplete: true, speakers: [owner],
                                                              hasUnknownIdentity: false, ownerOnly: dictation, sustainedOwner: dictation)
                let anchor = Replay.lines.contains { $0.start == point }
                return .init(at: point, before: before, after: right, rightLineID: anchor ? point : nil, nonOverlappingTransition: anchor,
                             explicitAssistantIntent: dictation, ambiguousExchange: false, meetingToOwner: meeting && dictation)
            },
            sound: { _, _, point in
                let mixed = at(point).contains { $0.value == .speechOverMusic }
                return stride(from: point - 60_000, to: point + 60_000, by: 6_000).map {
                    BoundarySoundWindows.Window(start: $0, end: $0 + 6_000, kind: mixed && $0 >= point ? .mixed : .unknown,
                                                speech: nil, media: nil, unknown: mixed && $0 >= point ? nil : .coverage)
                }
            })
    }

    func testSlice6TargetCutsAtDictationAndSettlesMeetingWithoutWaitingForRightSide() throws {
        let f = try QueueFixture()
        try seed(f, order: Array(Replay.lines.indices))
        f.now = Replay.dictationStart + 180_000
        var rule = ConversationRules.Settle.standard
        rule.aim = { .none }
        let b = ConversationBuilder(store: f.store, coverage: { _ in f.now }, now: { f.now }, settings: { f.settings },
                                    tuning: .init(brief: nil, settle: rule), audioSignals: { _, _ in Replay.activity },
                                    context: labelled(Replay.observations))
        try b.drain()
        XCTAssertEqual(try chunkSets(f), [Array(Replay.lines.prefix(5)).map(\.text), Array(Replay.lines.suffix(4)).map(\.text)])
        XCTAssertEqual(try live(f).map { $0["state"] as String }, ["closed", "open"])
        XCTAssertEqual(try jobs(f), 1)
        // The same labelled evidence, delivered in other orders, gives the same result.
        for delivery in [Array(Replay.observations.reversed()), Replay.observations.sorted { $0.receivedAt < $1.receivedAt }] {
            let g = try QueueFixture()
            try seed(g, order: [4, 0, 8, 2, 6, 1, 7, 3, 5])
            g.now = Replay.dictationStart + 180_000
            try ConversationBuilder(store: g.store, coverage: { _ in g.now }, now: { g.now }, settings: { g.settings },
                                    tuning: .init(brief: nil, settle: rule), audioSignals: { _, _ in Replay.activity },
                                    context: labelled(delivery)).drain()
            XCTAssertEqual(try chunkSets(g), try chunkSets(f))
            XCTAssertEqual(try live(g).map { $0["state"] as String }, ["closed", "open"])
        }
        // Walking or music alone: the same lines and sound, no departure family. No cut.
        let g = try QueueFixture()
        try seed(g, order: Array(Replay.lines.indices))
        g.now = Replay.dictationStart + 180_000
        try ConversationBuilder(store: g.store, coverage: { _ in g.now }, now: { g.now }, settings: { g.settings },
                                tuning: .init(brief: nil, settle: rule), audioSignals: { _, _ in Replay.activity },
                                context: labelled(Replay.observations.filter { $0.id != "motion" && $0.id != "departure" })).drain()
        XCTAssertEqual(try chunkSets(g), [Replay.lines.map(\.text)])
        XCTAssertEqual(try jobs(g), 0)
    }

    func testExistingGapThresholdsAndAwakeSoftPauseSettlement() throws {
        for gap: Int64 in [29_999, 30_000, 119_999, 120_000, 599_999, 600_000] {
            let f = try QueueFixture()
            try f.chunk("meeting", t0, t0 + 20_000)
            try f.chunk("dictation", t0 + 20_000 + gap, t0 + 40_000 + gap)
            f.now = t0 + 40_000 + gap
            try builder(f).drain()
            XCTAssertEqual(try live(f).count, gap >= 600_000 ? 2 : 1, "SET1 gap=\(gap)")
            XCTAssertEqual(ConversationRules.boundary(gap: gap), gap >= 600_000 ? .split : gap >= 120_000 ? .soft : .join)
        }
    }

    func testSleepIsNotAwakeSilenceAndDoesNotEraseHardWallClockGap() throws {
        let f = try QueueFixture()
        try f.chunk("before sleep", t0, t0 + 20_000)
        try f.chunk("after sleep", t0 + 200_000, t0 + 220_000)
        try MicSleepStore.save(.init(id: "sleep", start: UInt64(t0 + 20_000), end: UInt64(t0 + 200_000), observedUntil: UInt64(t0 + 200_000)), database: f.database)
        f.now = t0 + 220_000
        try builder(f, settle: false).drain()
        XCTAssertEqual(try live(f).count, 1)
        let slept = try f.database.queue.read { db in
            ConversationRules.slept(try ConversationRules.sleeps(db, from: t0, to: f.now), from: t0 + 20_000, to: t0 + 200_000)
        }
        XCTAssertEqual(slept, 180_000)
        XCTAssertEqual(ConversationRules.boundary(gap: 180_000, slept: slept), .join)
        XCTAssertEqual(ConversationRules.boundary(gap: 600_000, slept: 600_000), .split)
        let sleep = Evidence.Observation(id: "arrival-sleep", time: .unknown(.arrivalClockOnly), receivedAt: f.now, value: true)
        XCTAssertNil(sleep.recordingWindow, "MIC1 arrival-clock spans need independent alignment before contextual use")
    }

    func testMissingOrPartialPCMIsUnknownWhileObservedSilenceCanSplit() throws {
        let gapStart = t0 + 20_000, gapEnd = t0 + 80_000
        let cases: [([ConversationBoundarySignals.Activity], Int)] = [
            ([], 1),
            ([.init(start: gapStart + 1, end: gapEnd, speech: false)], 1),
            ([.init(start: gapStart, end: gapEnd, speech: true)], 1),
            ([.init(start: gapStart, end: gapEnd, speech: false)], 2)
        ]
        for (activity, expected) in cases {
            let f = try QueueFixture()
            try f.chunk("before", t0, gapStart)
            try f.chunk("after", gapEnd, gapEnd + 20_000)
            f.now = gapEnd + 20_000
            try builder(f, activity: activity).drain()
            XCTAssertEqual(try live(f).count, expected)
        }
    }

    func testUnknownRingTimeCannotBorrowRecoveryTimeAsRecordingEvidence() {
        let unknown = Evidence.Observation(id: "ring", time: .unknown(.ringUTCUnavailable), receivedAt: Replay.dictationStart, value: true)
        XCTAssertNil(unknown.recordingWindow)
        XCTAssertTrue(Evidence.recorded([unknown], in: Replay.window(t0, Replay.end)).isEmpty)
        let known = Evidence.Observation(id: "ring-known", time: .recording(Replay.window(t0, t0 + 20)), receivedAt: Replay.end + 86_400_000, value: true)
        XCTAssertEqual(Evidence.recorded([known], in: Replay.window(t0, t0 + 1)).map(\.id), ["ring-known"])
        XCTAssertTrue(Evidence.recorded([known], in: Replay.window(Replay.end, Replay.end + 86_400_001)).isEmpty)
    }

    func testEventTimeWindowsAndPointEdges() throws {
        XCTAssertNil(Evidence.Window(start: 2, end: 1))
        let query = Replay.window(Replay.meetingEnd, Replay.dictationStart)
        XCTAssertEqual(Evidence.recorded(Replay.observations, in: query).map(\.id), ["departure", "motion"])
        XCTAssertTrue(Evidence.recorded(Replay.observations, in: Replay.window(t0 + 1, t0 + 1)).isEmpty)
    }

    func testPermutedChunkAndEvidenceArrivalPreservesBaselineMembership() throws {
        let forward = Array(Replay.lines.indices)
        let orders = [forward, Array(forward.reversed()), [4, 0, 8, 2, 6, 1, 7, 3, 5]]
        let canonical = Evidence.recorded(Replay.observations, in: Replay.window(t0, Replay.end))
        let deliveries = [Replay.observations, Array(Replay.observations.reversed()),
                          Replay.observations.sorted { $0.receivedAt < $1.receivedAt }]
        for (order, delivery) in zip(orders, deliveries) {
            let f = try QueueFixture()
            f.now = Replay.end
            let b = builder(f, activity: Replay.activity)
            // Drain each arrival while the recording-time coverage is held at the start.
            // Otherwise reverse delivery would falsely declare a sparse backlog complete.
            let holding = ConversationBuilder(store: f.store, coverage: { _ in t0 }, now: { f.now }, settings: { f.settings },
                tuning: .init(brief: nil, settle: .standard), audioSignals: { _, _ in Replay.activity })
            for index in order { try seed(f, order: [index]); try holding.drain() }
            try b.drain()
            XCTAssertEqual(try chunkSets(f), [Replay.lines.map(\.text)])
            XCTAssertEqual(try jobs(f), 0)
            try b.rebuildAll()
            XCTAssertEqual(try chunkSets(f), [Replay.lines.map(\.text)])
            XCTAssertEqual(Evidence.recorded(delivery, in: Replay.window(t0, Replay.end)), canonical)
        }
    }
}
