import XCTest
import GRDB
@testable import Recap

/// Differential parity, edge-case, deterministic work-count, and large-fixture timing tests
/// for the `ConversationBuilder.adjustedGroups` inner-loop optimization.
final class ConversationBuilderRegroupCostTests: XCTestCase {
    private static let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }()

    // MARK: - 1. Differential parity across exact boundaries, Undo/Combine, snapped cuts, overlaps, dynamic signal splits

    func testOptimizedAdjustedGroupsMatchesReferenceAcrossEdgeCases() throws {
        // Test with settle disabled and explicitly enabled (`.standard`, since `.automatic` is nil under XCTest),
        // and with dynamic scorePause signal splits enabled.
        var groupsBySettle: [Bool: [[ConversationBuilder.Chunk]]] = [:]
        for settleOn in [false, true] {
            let dbA = try RecapDatabase(path: ":memory:")
            let dbB = try RecapDatabase(path: ":memory:")
            let base: Int64 = 1_800_000_000_000
            for db in [dbA, dbB] {
                try seedDifferentialFixture(db, base: base)
            }

            let tuning = ConversationBoundarySignals.Tuning(
                brief: nil,
                settle: settleOn ? ConversationRules.Settle.standard : nil
            )
            XCTAssertEqual(tuning.settle != nil, settleOn, "settle configuration must match flag under XCTest")
            // Fire a dynamic signal split inside `case .join` at a specific short gap (base + 5_040_000).
            let signalPoint = base + 5_040_000
            let scorer: ([ConversationBoundarySignals.Activity], ConversationBoundarySignals.Tuning) -> ConversationBoundarySignals.PauseScorer = { _, _ in
                { _, start in start == signalPoint }
            }

            let storeA = ProcessingStore(database: dbA, calendar: Self.utc, now: { base + 20_000_000 }, makeUID: { UUID().uuidString.lowercased() })
            let builderA = ConversationBuilder(
                store: storeA, coverage: { _ in nil }, now: { base + 20_000_000 },
                settings: { ConversationBuilder.JobSettings(provider: "xai", model: "fixture", effort: "low") },
                tuning: tuning, makePauseScorer: scorer
            )
            var metrics: ConversationBuilder.AdjustedGroupsMetrics?
            builderA.adjustedGroupsMetricsHandler = { metrics = $0 }
            let storeB = ProcessingStore(database: dbB, calendar: Self.utc, now: { base + 20_000_000 }, makeUID: { UUID().uuidString.lowercased() })
            let builderB = ConversationBuilder(
                store: storeB, coverage: { _ in nil }, now: { base + 20_000_000 },
                settings: { ConversationBuilder.JobSettings(provider: "xai", model: "fixture", effort: "low") },
                tuning: tuning, makePauseScorer: scorer
            )

            // Run optimized production adjustedGroups on dbA and verbatim unoptimized Row reference on dbB.
            let optResult = try dbA.queue.write { db -> ([[ConversationBuilder.Chunk]], [Int64: Int64]) in
                let chunks = try ConversationBuilder.chunks(db, from: -(Int64.max / 4), to: Int64.max / 4)
                return try builderA.adjustedGroups(db, chunks: chunks, removals: [])
            }
            let refResult = try dbB.queue.write { db -> ([[ConversationBuilder.Chunk]], [Int64: Int64]) in
                let chunks = try ConversationBuilder.chunks(db, from: -(Int64.max / 4), to: Int64.max / 4)
                return try Self.referenceAdjustedGroups(
                    db, store: storeB, now: { base + 20_000_000 },
                    settings: { ConversationBuilder.JobSettings(provider: "xai", model: "fixture", effort: "low") },
                    tuning: tuning, chunks: chunks, removals: [], scorePause: scorer([], tuning)
                )
            }

            let firstMetrics = try XCTUnwrap(metrics)
            if settleOn {
                XCTAssertGreaterThan(firstMetrics.closedAllChecks, 0, "settle=.standard must actually exercise closedAll lookups")
            } else {
                XCTAssertEqual(firstMetrics.closedAllChecks, 0, "settle=nil must not exercise closedAll lookups")
            }
            groupsBySettle[settleOn] = optResult.0

            XCTAssertEqual(optResult.0, refResult.0, "groups must match verbatim reference (settle=\(settleOn))")
            XCTAssertEqual(optResult.1, refResult.1, "snapped points must match verbatim reference (settle=\(settleOn))")

            // Dynamic signal split row persisted during `case .join` must match exactly, and a second pass must not duplicate it.
            let adjA = try dbA.queue.read { try Row.fetchAll($0, sql: "SELECT kind,origin,start_time,end_time,at_time FROM conversation_adjustment ORDER BY id") }
            let adjB = try dbB.queue.read { try Row.fetchAll($0, sql: "SELECT kind,origin,start_time,end_time,at_time FROM conversation_adjustment ORDER BY id") }
            XCTAssertEqual(adjA.map(\.description), adjB.map(\.description), "dynamic signal adjustments must match (settle=\(settleOn))")

            let secondPass = try dbA.queue.write { db -> ([[ConversationBuilder.Chunk]], [Int64: Int64]) in
                let chunks = try ConversationBuilder.chunks(db, from: -(Int64.max / 4), to: Int64.max / 4)
                return try builderA.adjustedGroups(db, chunks: chunks, removals: [])
            }
            XCTAssertEqual(secondPass.0, optResult.0, "re-running after dynamic signal split must be idempotent")
            let adjAfter = try dbA.queue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM conversation_adjustment WHERE origin='signal' AND at_time=?", arguments: [signalPoint]) }
            XCTAssertEqual(adjAfter, 1, "raw at_time check must prevent duplicate signal split")
            _ = builderB
        }
        XCTAssertNotEqual(groupsBySettle[false], groupsBySettle[true], "settle=nil and settle=.standard must exercise distinct soft-boundary outcomes")
    }

    // MARK: - 2. Overlapping chunks, late audio arrival orders, and template eligibility preservation

    func testOverlapLateAudioAndTemplateEligibilityUnchanged() throws {
        let base: Int64 = 1_800_000_000_000
        let tap = base + 15_000
        let unrelated = base - 3_600_000

        // Order A: live drain with overlapping chunks -> pendant separation + rebuildAll(preserveExisting: true) -> late audio.
        // Order B: pendant separation before late audio arrives -> live drain.
        for tapFirst in [false, true] {
            let db = try RecapDatabase(path: ":memory:")
            let store = ProcessingStore(database: db, calendar: Self.utc, now: { base + 100_000 }, makeUID: { UUID().uuidString.lowercased() })
            let settings = ConversationBuilder.JobSettings(provider: "xai", model: "fixture", effort: "low")
            let liveBuilder = ConversationBuilder(store: store, coverage: { _ in nil }, now: { base + 100_000 },
                                                  settings: { settings }, markAutomaticTemplateEligible: true)
            let rebuildBuilder = ConversationBuilder(store: store, coverage: { _ in nil }, now: { base + 100_000 },
                                                     settings: { settings }, markAutomaticTemplateEligible: false)

            // Seed unrelated conversation + two overlapping chunks on the left side of the tap + a pendant bookmark.
            try insertChunk(db, segment: 1, start: unrelated, end: unrelated + 2_000, text: "Unrelated")
            try insertChunk(db, segment: 2, start: base, end: base + 6_000, text: "Left primary")
            try insertChunk(db, segment: 3, start: base + 2_000, end: base + 8_000, text: "Left overlap")
            try db.queue.write { conn in
                try conn.execute(sql: "INSERT INTO bookmark(time,label) VALUES(?,'Pendant tap')", arguments: [Double(base + 1_000) / 1000])
            }
            try liveBuilder.drain()

            if tapFirst {
                try db.queue.write { conn in
                    try conn.execute(sql: "INSERT INTO conversation_separation(uid,at_time) VALUES('tap-1',?)", arguments: [tap])
                    try rebuildBuilder.rebuildAll(conn, preserveExistingAutomaticTemplateEligibility: true)
                }
                try insertChunk(db, segment: 4, start: base + 20_000, end: base + 24_000, text: "Right late")
                try liveBuilder.drain()
            } else {
                try insertChunk(db, segment: 4, start: base + 20_000, end: base + 24_000, text: "Right before tap")
                try liveBuilder.drain()
                try db.queue.write { conn in
                    try conn.execute(sql: "INSERT INTO conversation_separation(uid,at_time) VALUES('tap-1',?)", arguments: [tap])
                    try rebuildBuilder.rebuildAll(conn, preserveExistingAutomaticTemplateEligibility: true)
                }
            }

            try db.queue.read { conn in
                let starts = try Int64.fetchAll(conn, sql: "SELECT start_time FROM conversation WHERE state!='merged' ORDER BY start_time")
                XCTAssertEqual(starts, [unrelated, base, base + 20_000], "tapFirst=\(tapFirst)")
                let unrelatedElig = try Int.fetchOne(conn, sql: "SELECT automatic_template_eligible FROM conversation WHERE start_time=?", arguments: [unrelated])
                let leftElig = try Int.fetchOne(conn, sql: "SELECT automatic_template_eligible FROM conversation WHERE start_time=?", arguments: [base])
                let rightElig = try Int.fetchOne(conn, sql: "SELECT automatic_template_eligible FROM conversation WHERE start_time=?", arguments: [base + 20_000])
                let leftBookmarked = try Bool.fetchOne(conn, sql: "SELECT \(ConversationBookmarks.effectiveSQL) FROM conversation c WHERE c.start_time=?", arguments: [base])
                let rightBookmarked = try Bool.fetchOne(conn, sql: "SELECT \(ConversationBookmarks.effectiveSQL) FROM conversation c WHERE c.start_time=?", arguments: [base + 20_000])
                XCTAssertEqual(unrelatedElig, 1, "unrelated eligibility preserved")
                XCTAssertEqual(leftElig, 1, "left eligibility preserved")
                XCTAssertEqual(rightElig, tapFirst ? 1 : 0, "carved row stays ineligible; fresh live row stays eligible")
                XCTAssertEqual(leftBookmarked, true, "left conversation keeps its bookmark")
                XCTAssertEqual(rightBookmarked, !tapFirst, "splitting an already-bookmarked parent carries bookmark; fresh post-tap row does not")
            }
        }
    }

    // MARK: - 3. Deterministic inner-loop work counts (proves sublinear indexed lookups vs O(P * (D + C)))

    func testAdjustedGroupsWorkCountsScaleSublinearlyWithHistory() throws {
        let db = try RecapDatabase(path: ":memory:")
        let base: Int64 = 1_790_000_000_000
        let convCount = 120
        try seedScaledHistory(db, base: base, conversations: convCount, chunksPerConversation: 4,
                              decisionsCount: 120, joinsCount: 40, separationsCount: 40, summariesCount: 100)

        let store = ProcessingStore(database: db, calendar: Self.utc, now: { base + Int64(convCount) * 1_500_000 }, makeUID: { UUID().uuidString.lowercased() })
        let builder = ConversationBuilder(
            store: store, coverage: { _ in nil },
            now: { base + Int64(convCount) * 1_500_000 },
            settings: { ConversationBuilder.JobSettings(provider: "xai", model: "fixture", effort: "low") }
        )
        var captured: ConversationBuilder.AdjustedGroupsMetrics?
        builder.adjustedGroupsMetricsHandler = { captured = $0 }

        try db.queue.write { conn in
            try builder.rebuildAll(conn, preserveExistingAutomaticTemplateEligibility: true)
        }

        let metrics = try XCTUnwrap(captured)
        XCTAssertEqual(metrics.piecePairs, convCount * 4 - 1)
        // Brute-force inner loop would perform 479 * 120 = 57,480 point-decision scans,
        // 57,480 closed-card scans, and 19,160 join/separation scans.
        XCTAssertLessThan(metrics.pointDecisionChecks, 2_500, "pointDecisions must use indexed lookup (got \(metrics.pointDecisionChecks))")
        XCTAssertLessThan(metrics.closedChecks, 3_500, "closed card checks must use bounded prefix-max lookup (got \(metrics.closedChecks))")
        XCTAssertLessThan(metrics.decisionChecks, 4_000, "active decision checks must avoid full-table scans (got \(metrics.decisionChecks))")
        XCTAssertLessThan(metrics.joinChecks, 2_500, "join checks must use bounded prefix-max lookup (got \(metrics.joinChecks))")
        XCTAssertLessThan(metrics.separationChecks, 2_500, "separation checks must use binary search (got \(metrics.separationChecks))")
    }

    // MARK: - 4. Large timing fixture (ready for Studio profiling / regression baseline)

    func testLargeHistoryAdjustedGroupsTimingFixture() throws {
        let db = try RecapDatabase(path: ":memory:")
        let base: Int64 = 1_780_000_000_000
        let convCount = 300
        let chunksPerConv = 10
        try seedScaledHistory(db, base: base, conversations: convCount, chunksPerConversation: chunksPerConv,
                              decisionsCount: 250, joinsCount: 30, separationsCount: 30, summariesCount: 200)

        let tap = base + Int64(convCount - 1) * 1_200_000 + 25_000
        let store = ProcessingStore(database: db, calendar: Self.utc, now: { tap + 60_000 }, makeUID: { UUID().uuidString.lowercased() })
        let builder = ConversationBuilder(
            store: store, coverage: { _ in nil }, now: { tap + 60_000 },
            settings: { ConversationBuilder.JobSettings(provider: "xai", model: "fixture", effort: "low") }
        )
        var captured: ConversationBuilder.AdjustedGroupsMetrics?
        builder.adjustedGroupsMetricsHandler = { captured = $0 }

        let startNs = DispatchTime.now().uptimeNanoseconds
        try db.queue.write { conn in
            try conn.execute(sql: "INSERT INTO conversation_separation(uid,at_time) VALUES('large-tap',?)", arguments: [tap])
            try builder.rebuildAll(conn, preserveExistingAutomaticTemplateEligibility: true)
        }
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000

        let metrics = try XCTUnwrap(captured)
        XCTAssertEqual(metrics.piecePairs, convCount * chunksPerConv - 1)
        // Brute force on 3,000 chunks x 250 decisions = 750,000 row checks per query.
        XCTAssertLessThan(metrics.pointDecisionChecks, 15_000, "elapsed=\(elapsedMs)ms pointChecks=\(metrics.pointDecisionChecks)")
        XCTAssertLessThan(metrics.closedChecks, 20_000, "elapsed=\(elapsedMs)ms closedChecks=\(metrics.closedChecks)")
        let totalConvs = try db.queue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM conversation WHERE state!='merged'") ?? 0 }
        XCTAssertGreaterThan(totalConvs, 200)
    }

    // MARK: - Fixture builders

    private func insertChunk(_ db: RecapDatabase, segment: Int64, start: Int64, end: Int64, text: String,
                             announce: Bool = true, words: String? = nil, ownerEdited: Int = 0) throws {
        try db.queue.write { conn in
            try conn.execute(sql: "INSERT OR IGNORE INTO segment(id,start_time,uid) VALUES(?,?,?)",
                             arguments: [segment, Double(start) / 1000, String(format: "00000000-0000-0000-0000-%012ld", Int(segment))])
            try conn.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine,words,owner_edited) VALUES(?,?,?,?,'fixture',?,?)",
                             arguments: [segment, Double(start) / 1000, Double(end) / 1000, text, words, ownerEdited])
            if announce {
                try conn.execute(sql: "INSERT INTO transcript_change(segment_id,kind,start_time,end_time,words_changed,created_at) VALUES(?,'added',?,?,1,?)",
                                 arguments: [segment, start, end, start])
            }
        }
    }

    private func seedDifferentialFixture(_ db: RecapDatabase, base: Int64) throws {
        // 1. Pendant separation overridden by manual Combine, plus another undone Combine (restores boundary).
        try insertChunk(db, segment: 1, start: base, end: base + 4_000, text: "A1", announce: false)
        try insertChunk(db, segment: 1, start: base + 10_000, end: base + 14_000, text: "A2", announce: false)
        try insertChunk(db, segment: 1, start: base + 20_000, end: base + 24_000, text: "A3", announce: false)

        // 2. Undo-both case: undone signal split + undone manual combine at the same point -> joins.
        try insertChunk(db, segment: 2, start: base + 1_000_000, end: base + 1_004_000, text: "B1", announce: false)
        try insertChunk(db, segment: 2, start: base + 1_010_000, end: base + 1_014_000, text: "B2", announce: false)

        // 3. Undone manual Separate inside span + snapped cut on edited chunk with words=NULL.
        try insertChunk(db, segment: 3, start: base + 2_000_000, end: base + 2_004_000, text: "C1", announce: false)
        try insertChunk(db, segment: 3, start: base + 2_010_000, end: base + 2_020_000, text: "C2 edited", announce: false, words: nil, ownerEdited: 1)
        try insertChunk(db, segment: 3, start: base + 2_025_000, end: base + 2_029_000, text: "C3", announce: false)

        // 4. Touching published cards (left.end == right.start) + overlapping closed card + firstRecapDecision.
        try insertChunk(db, segment: 4, start: base + 3_000_000, end: base + 3_010_000, text: "D1", announce: false)
        try insertChunk(db, segment: 4, start: base + 3_010_000, end: base + 3_020_000, text: "D2", announce: false)
        try insertChunk(db, segment: 4, start: base + 3_025_000, end: base + 3_035_000, text: "D3", announce: false)

        // 5. Calendar meeting edge + phone call split + soft gap (200 s) with settle.
        try insertChunk(db, segment: 5, start: base + 4_000_000, end: base + 4_010_000, text: "E1", announce: false)
        try insertChunk(db, segment: 5, start: base + 4_050_000, end: base + 4_060_000, text: "E2", announce: false)
        try insertChunk(db, segment: 5, start: base + 4_260_000, end: base + 4_270_000, text: "E3", announce: false)

        // 6. Short pause triggering dynamic `scorePause` signal split at base + 5_040_000.
        try insertChunk(db, segment: 6, start: base + 5_000_000, end: base + 5_005_000, text: "F1", announce: false)
        try insertChunk(db, segment: 6, start: base + 5_040_000, end: base + 5_045_000, text: "F2", announce: false)
        try insertChunk(db, segment: 6, start: base + 5_050_000, end: base + 5_055_000, text: "F3", announce: false)

        try db.queue.write { conn in
            // Separations and joins
            try conn.execute(sql: "INSERT INTO conversation_separation(uid,at_time) VALUES('s1',?)", arguments: [base + 8_000])
            try conn.execute(sql: "INSERT INTO conversation_join(uid,start_time,end_time) VALUES('j1',?,?)", arguments: [base + 2_020_000, base + 2_030_000])

            // Active manual combine across A1-A2 (overrides s1), undone manual combine at A2-A3 (restores boundary).
            try conn.execute(sql: "INSERT INTO conversation_adjustment(kind,origin,start_time,end_time,at_time,created_at,undone_at) VALUES('combine','manual',?,?,?,?,NULL)",
                             arguments: [base, base + 14_000, base + 10_000, 10])
            try conn.execute(sql: "INSERT INTO conversation_adjustment(kind,origin,start_time,end_time,at_time,created_at,undone_at) VALUES('combine','manual',?,?,?,?,20)",
                             arguments: [base + 10_000, base + 24_000, base + 20_000, 11])

            // Undo-both on B1-B2: undone signal split + undone manual combine.
            try conn.execute(sql: "INSERT INTO conversation_adjustment(kind,origin,start_time,end_time,at_time,created_at,undone_at) VALUES('split','signal',?,?,?,?,15)",
                             arguments: [base + 1_000_000, base + 1_014_000, base + 1_010_000, 12])
            try conn.execute(sql: "INSERT INTO conversation_adjustment(kind,origin,start_time,end_time,at_time,created_at,undone_at) VALUES('combine','manual',?,?,?,?,16)",
                             arguments: [base + 1_000_000, base + 1_014_000, base + 1_010_000, 13])

            // Snapped manual split inside C2 (mid-chunk cut at base + 2_015_000 on edited chunk with words=NULL -> snaps to base + 2_010_000).
            try conn.execute(sql: "INSERT INTO conversation_adjustment(kind,origin,start_time,end_time,at_time,created_at,undone_at) VALUES('split','manual',?,?,?,?,NULL)",
                             arguments: [base + 2_000_000, base + 2_029_000, base + 2_015_000, 14])

            // Touching published cards D1 [3_000_000..3_010_000] and D2 [3_010_000..3_020_000], plus closed card D3 with firstRecapDecision.
            try conn.execute(sql: "INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(100,'extract','1',0,'xai','fixture',1,1,'cloud',500)")
            try conn.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state,transcript_rev) VALUES(10,?,?,'2027-01-15','closed',0)", arguments: [base + 3_000_000, base + 3_010_000])
            try conn.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state,transcript_rev) VALUES(11,?,?,'2027-01-15','closed',0)", arguments: [base + 3_010_000, base + 3_020_000])
            try conn.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state,transcript_rev) VALUES(12,?,?,'2027-01-15','closed',0)", arguments: [base + 4_000_000, base + 4_060_000])
            try conn.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state,transcript_rev) VALUES(13,?,?,'2027-01-15','closed',0)", arguments: [base + 4_260_000, base + 4_270_000])
            try conn.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation','10','{}',0,100)")
            try conn.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation','11','{}',0,100)")
            // Model decision matching run 100's finished_at=500.
            try conn.execute(sql: "INSERT INTO conversation_adjustment(kind,origin,start_time,end_time,at_time,created_at,undone_at) VALUES('split','model',?,?,?,?,NULL)",
                             arguments: [base + 3_010_000, base + 3_035_000, base + 3_025_000, 500])

            // Calendar event and phone call around E1-E2.
            let cal = ConversationHints.CalendarRecord(
                id: "cal-1", occurrence: base + 4_045_000, title: "Sync",
                start: base + 4_045_000, end: base + 4_300_000, others: 1, attendees: ["Nora"]
            )
            try ConversationHints.storeCalendar(conn, [cal], from: base + 3_900_000, to: base + 4_400_000)
            try conn.execute(sql: "INSERT INTO connection_event(time,kind,detail,app_state) VALUES(?,?,?,'active')",
                             arguments: [Double(base + 4_048_000) / 1000, ConversationHints.callStart, "call-1"])
        }
    }

    private func seedScaledHistory(
        _ db: RecapDatabase, base: Int64, conversations: Int, chunksPerConversation: Int,
        decisionsCount: Int, joinsCount: Int, separationsCount: Int, summariesCount: Int
    ) throws {
        try db.queue.write { conn in
            try conn.execute(sql: "INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(1,'extract','1',0,'xai','fixture',1,1,'cloud',1000)")
            for idx in 0..<conversations {
                let start = base + Int64(idx) * 1_200_000
                let end = start + Int64(chunksPerConversation - 1) * 10_000 + 2_000
                try conn.execute(sql: "INSERT INTO segment(start_time,uid) VALUES(?,?)", arguments: [Double(start) / 1000, UUID().uuidString])
                let seg = conn.lastInsertedRowID
                for part in 0..<chunksPerConversation {
                    let cStart = start + Int64(part) * 10_000
                    let cEnd = cStart + 2_000
                    try conn.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(?,?,?,'Line','fixture')",
                                     arguments: [seg, Double(cStart) / 1000, Double(cEnd) / 1000])
                }
                let state = idx < summariesCount + 20 ? "closed" : "open"
                try conn.execute(sql: "INSERT INTO conversation(start_time,end_time,day,state,transcript_rev,automatic_template_eligible) VALUES(?,?,'2027-01-15',?,0,1)",
                                 arguments: [start, end, state])
                let convID = conn.lastInsertedRowID
                if idx < summariesCount {
                    try conn.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation',?,'{}',0,1)",
                                     arguments: [String(convID)])
                }
            }
            for idx in 0..<decisionsCount {
                let start = base + Int64(idx % conversations) * 1_200_000
                let point = start + 15_000
                let kind = idx.isMultiple(of: 2) ? "split" : "combine"
                let origin = idx.isMultiple(of: 3) ? "manual" : "signal"
                let undone: Int64? = idx.isMultiple(of: 5) ? 999 : nil
                try conn.execute(sql: "INSERT INTO conversation_adjustment(kind,origin,start_time,end_time,at_time,created_at,undone_at) VALUES(?,?,?,?,?,?,?)",
                                 arguments: [kind, origin, start, start + 30_000, point, Int64(idx + 1), undone])
            }
            for idx in 0..<joinsCount {
                let start = base + Int64(idx % conversations) * 1_200_000
                try conn.execute(sql: "INSERT INTO conversation_join(uid,start_time,end_time) VALUES(?,?,?)", arguments: [UUID().uuidString, start, start + 12_000])
            }
            for idx in 0..<separationsCount {
                let start = base + Int64(idx % conversations) * 1_200_000 + 25_000
                try conn.execute(sql: "INSERT INTO conversation_separation(uid,at_time) VALUES(?,?)", arguments: [UUID().uuidString, start])
            }
        }
    }

    private static func referencePieces(_ db: Database, ordered: [ConversationBuilder.Chunk]) throws
        -> ([(chunk: ConversationBuilder.Chunk, index: Int)], [Int64: Int64]) {
        let owned = try TranscriptCut.ownedCuts(db)
        var snapped: [Int64: Int64] = [:]
        var pieces: [(chunk: ConversationBuilder.Chunk, index: Int)] = []
        for (index, chunk) in ordered.enumerated() {
            let inside = TranscriptCut.inside(owned[chunk.id] ?? [], chunkStart: chunk.start, chunkEnd: chunk.end)
            var cuttable = !inside.isEmpty
            if cuttable {
                let stored = try Row.fetchOne(db, sql: "SELECT text,words,owner_edited FROM transcript_chunk WHERE id=?", arguments: [chunk.id])
                cuttable = stored.flatMap { row in
                    TranscriptCut.cutWords(words: TranscriptWordCodec.decode(row["words"], chunkStart: UInt64(clamping: chunk.start)), text: row["text"],
                                           ownerEdited: row["owner_edited"], chunkStart: chunk.start, cuts: inside)
                } != nil
                if !cuttable { for point in inside { snapped[point] = chunk.start } }
            }
            var start = chunk.start
            for point in inside where cuttable {
                pieces.append((ConversationBuilder.Chunk(id: chunk.id, segmentID: chunk.segmentID, segmentUID: chunk.segmentUID, start: start, end: point), start == chunk.start ? index : -1))
                start = point
            }
            pieces.append((ConversationBuilder.Chunk(id: chunk.id, segmentID: chunk.segmentID, segmentUID: chunk.segmentUID, start: start, end: chunk.end), start == chunk.start ? index : -1))
        }
        pieces.sort { ConversationBuilder.order($0.chunk, $1.chunk) }
        return (pieces, snapped)
    }

    /// Verbatim unoptimized Row-based oracle of `ConversationBuilder.adjustedGroups` on `71d544a2`,
    /// used strictly to prove bit-for-bit differential parity in tests.
    private static func referenceAdjustedGroups(
        _ db: Database, store: ProcessingStore, now: @escaping () -> Int64,
        settings: @escaping () -> ConversationBuilder.JobSettings,
        tuning: ConversationBoundarySignals.Tuning, chunks: [ConversationBuilder.Chunk],
        removals: [(lo: Int64, hi: Int64)], scorePause: ConversationBoundarySignals.PauseScorer
    ) throws -> (groups: [[ConversationBuilder.Chunk]], snapped: [Int64: Int64]) {
        let closed = try Row.fetchAll(db, sql: """
            SELECT c.id,c.start_time,c.end_time,r.finished_at AS summary_finished_at
            FROM conversation c
            JOIN summary s ON s.scope='conversation' AND s.scope_key=CAST(c.id AS TEXT)
            LEFT JOIN run r ON r.id=s.run_id
            WHERE c.state='closed' AND c.import_id IS NULL
            ORDER BY c.start_time,c.id
            """)
        let existing = try Row.fetchAll(db, sql: "SELECT id,start_time,end_time,state FROM conversation WHERE state!='merged' AND import_id IS NULL ORDER BY start_time,id")
        let operations = ConversationOperations(store: store, settings: settings, now: now, tuning: tuning)
        var decisions = try Row.fetchAll(db, sql: "SELECT * FROM conversation_adjustment WHERE kind!='ambient' ORDER BY CASE origin WHEN 'manual' THEN 1 ELSE 0 END,id")
        let joins = try Row.fetchAll(db, sql: "SELECT start_time,end_time FROM conversation_join")
        let separations = try Int64.fetchAll(db, sql: "SELECT at_time FROM conversation_separation")
        let ordered = chunks.sorted(by: ConversationBuilder.order)
        let lo = ordered.first?.start ?? 0, hi = ordered.map(\.end).max() ?? 0
        let sleeps = ordered.isEmpty ? [] : try ConversationRules.sleeps(db, from: lo, to: hi)
        let hints = try ConversationHints.plan(db, chunks: ordered)
        let history = hints.calendar.isEmpty ? [] : try Row.fetchAll(db, sql: "SELECT start_time,end_time FROM conversation WHERE state='closed' AND import_id IS NULL ORDER BY start_time,id")
        let (pieces, snapped) = try referencePieces(db, ordered: ordered)
        func pointOf(_ row: Row) -> Int64? { (row["at_time"] as Int64?).map { snapped[$0] ?? $0 } }
        var groups: [[ConversationBuilder.Chunk]] = [], latestEnd = Int64.min
        for (chunk, index) in pieces {
            guard let previous = groups.last?.last else { groups.append([chunk]); latestEnd = chunk.end; continue }
            let pause = chunk.start - latestEnd
            let boundary: ConversationRules.Boundary = pause < ConversationRules.placePause ? .join
                : ConversationRules.boundary(gap: pause, slept: ConversationRules.slept(sleeps, from: latestEnd, to: chunk.start))
            func applies(_ row: Row) -> Bool {
                if (row["kind"] as String) == "split", let point = pointOf(row) { return previous.start < point && point <= chunk.start }
                return (row["start_time"] as Int64) <= previous.start && chunk.start < (row["end_time"] as Int64)
            }
            var choice = decisions.last { ($0["undone_at"] as Int64?) == nil && applies($0) }
            let manual = (choice?["origin"] as String?) == "manual" ? choice?["kind"] as String? : nil
            func publishedCard(at time: Int64) -> Int64? {
                closed.first { ($0["start_time"] as Int64) <= time && time <= ($0["end_time"] as Int64) }?["id"]
            }
            var decisionCard: Int64?
            if (choice?["origin"] as String?) == "model", let stamp: Int64 = choice?["created_at"] {
                decisionCard = closed.first { ($0["summary_finished_at"] as Int64?) == stamp }?["id"]
            }
            let firstRecapDecision = decisionCard.map { card in
                [previous.start, chunk.start].allSatisfy { time in publishedCard(at: time).map { $0 == card } ?? true }
            } ?? false
            let ownerSeparate = (manual != "combine" && separations.contains { previous.start < $0 && $0 <= chunk.start }) || manual == "split"
            let ownerJoin = joins.contains { ($0["start_time"] as Int64) <= previous.start && chunk.start < ($0["end_time"] as Int64) } || manual == "combine"
            let split: Bool
            let removedBridge = pause >= ConversationBuilder.gap && removals.contains { $0.lo < chunk.start && previous.end < $0.hi }
            let pointDecisions = decisions.filter { (row: Row) -> Bool in
                guard ["combine", "split"].contains(row["kind"] as String), let point = pointOf(row) else { return false }
                return previous.start < point && point <= chunk.start
            }
            var undoneOwnerCombine = false
            if let last = pointDecisions.max(by: { ($0["id"] as Int64) < ($1["id"] as Int64) }),
               (last["kind"] as String) == "combine", (last["origin"] as String) == "manual", (last["undone_at"] as Int64?) != nil {
                let undoneCut = pointDecisions.contains { (row: Row) -> Bool in
                    (row["kind"] as String) == "split" && (row["undone_at"] as Int64?) != nil
                }
                undoneOwnerCombine = !undoneCut
            }
            var undoneOwnerSplit = false
            if let last = pointDecisions.max(by: { ($0["id"] as Int64) < ($1["id"] as Int64) }),
               (last["kind"] as String) == "split", (last["origin"] as String) == "manual", (last["undone_at"] as Int64?) != nil,
               (last["start_time"] as Int64) <= previous.start, chunk.start < (last["end_time"] as Int64) {
                undoneOwnerSplit = true
            }
            if ownerSeparate || removedBridge { split = true }
            else if ownerJoin { split = false }
            else if undoneOwnerCombine { split = true }
            else if undoneOwnerSplit { split = false }
            else if !firstRecapDecision,
                    closed.contains(where: {
                        ($0["start_time"] as Int64) <= chunk.start && chunk.start <= ($0["end_time"] as Int64)
                            && !(($0["start_time"] as Int64) <= previous.start && previous.start <= ($0["end_time"] as Int64))
                    }) {
                split = true
            } else if !firstRecapDecision,
                      let recap = closed.last(where: { ($0["start_time"] as Int64) <= previous.start
                          && (previous.start < ($0["end_time"] as Int64) || previous.end <= ($0["end_time"] as Int64)) }) {
                let end: Int64 = recap["end_time"]
                let cutAfterCard = chunk.start >= end && (hints.calls.contains(index) || hints.calendar.contains(index) || decisions.contains {
                    ($0["kind"] as String) == "split" && ($0["origin"] as String) == "signal" && ($0["undone_at"] as Int64?) == nil && applies($0)
                })
                split = chunk.start > end + ConversationBuilder.gap || cutAfterCard
            } else if hints.calls.contains(index) || hints.calendar.contains(index)
                        && (!history.contains { ($0["start_time"] as Int64) <= previous.start && chunk.start <= ($0["end_time"] as Int64) }
                            || decisions.contains { ($0["kind"] as String) == "combine" && ($0["undone_at"] as Int64?) != nil && applies($0) }) { split = true }
            else {
                switch boundary {
                case .split: split = true
                case .soft where tuning.settle == nil && hints.inMeeting(after: latestEnd, before: chunk.start):
                    split = (choice?["kind"] as String?) == "split"
                case .soft:
                    let undoneSplit = decisions.contains { ($0["kind"] as String) == "split" && ($0["undone_at"] as Int64?) != nil && applies($0) }
                    if tuning.settle != nil {
                        let closedAll = existing.filter { ($0["state"] as String) == "closed" }
                        let oldLeft: Int64? = closedAll.first {
                            ($0["start_time"] as Int64) <= previous.start && previous.start <= ($0["end_time"] as Int64)
                        }?["id"]
                        let oldRight: Int64? = closedAll.first {
                            ($0["start_time"] as Int64) <= chunk.start && chunk.start <= ($0["end_time"] as Int64)
                        }?["id"]
                        if oldLeft == nil || oldRight == nil || oldLeft == oldRight || undoneSplit {
                            split = (choice?["kind"] as String?) == "split"
                        } else {
                            split = (choice?["kind"] as String?) != "combine"
                        }
                    } else { split = (choice?["kind"] as String?) != "combine" }
                case .join:
                    if pause < ConversationBuilder.gap, choice == nil,
                       !decisions.contains(where: { ($0["at_time"] as Int64?) == chunk.start }),
                       scorePause(latestEnd, chunk.start) {
                        let token = try operations.record(db, kind: "split", start: groups.last!.first!.start, end: chunk.end, point: chunk.start, origin: .signal)
                        choice = try Row.fetchOne(db, sql: "SELECT * FROM conversation_adjustment WHERE id=?", arguments: [token.id])
                        if let choice { decisions.append(choice) }
                    }
                    split = (choice?["kind"] as String?) == "split"
                }
            }
            if split { groups.append([]) }
            groups[groups.count - 1].append(chunk)
            latestEnd = max(latestEnd, chunk.end)
        }
        return (groups, snapped)
    }
}