import XCTest
import GRDB
@testable import Recap

/// Opt-in, counts-only evaluation. Never opens the source database, invokes a provider,
/// prepares a prompt, or writes private strings to diagnostics. Each sweep rolls back.
final class EV1OwnerDataTests: XCTestCase {
    private struct Span { let id: Int64; let start: Int64; let end: Int64 }
    private func count(_ db: Database, _ sql: String) throws -> Int { try Int.fetchOne(db, sql: sql) ?? 0 }
    private func emit(_ values: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: values, options: [.sortedKeys])
        print("EV1 " + String(decoding: data, as: UTF8.self))
    }
    private func spans(_ db: Database) throws -> [Span] {
        try Row.fetchAll(db, sql: "SELECT id,start_time,end_time FROM conversation WHERE state!='merged' AND import_id IS NULL ORDER BY start_time,id")
            .map { Span(id: $0["id"], start: $0["start_time"], end: $0["end_time"]) }
    }
    // Count boundary changes by shared transcript-chunk membership, rather than row IDs
    // (the builder deliberately preserves the left identity on a split or merge).
    private func changes(_ db: Database, before: [Span], after: [Span]) throws -> (Int, Int, Int, Int) {
        let chunks = try Row.fetchAll(db, sql: "SELECT t.id,CAST(round(t.start_time*1000) AS INTEGER) AS start FROM transcript_chunk t JOIN segment s ON s.id=t.segment_id WHERE s.import_id IS NULL")
        var forward: [Int64: Set<Int64>] = [:], backward: [Int64: Set<Int64>] = [:]
        for chunk in chunks {
            let start: Int64 = chunk["start"]
            guard let a = before.first(where: { $0.start <= start && start <= $0.end }),
                  let b = after.first(where: { $0.start <= start && start <= $0.end }) else { continue }
            forward[a.id, default: []].insert(b.id); backward[b.id, default: []].insert(a.id)
        }
        return (forward.values.filter { $0.count > 1 }.count, backward.values.filter { $0.count > 1 }.count,
                forward.values.reduce(0) { $0 + max(0, $1.count - 1) }, backward.values.reduce(0) { $0 + max(0, $1.count - 1) })
    }

    func testOwnerDataCounts() throws {
        guard let supplied = ProcessInfo.processInfo.environment["EV1_DATABASE_COPY"], !supplied.isEmpty else {
            throw XCTSkip("Set EV1_DATABASE_COPY to the disposable worktree build copy to opt in")
        }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let path = URL(fileURLWithPath: supplied).standardizedFileURL.resolvingSymlinksInPath()
        guard path.deletingLastPathComponent() == root.appendingPathComponent("build").standardizedFileURL.resolvingSymlinksInPath(),
              path.lastPathComponent == "recap-ev1.sqlite" else { XCTFail("EV1 requires its disposable build copy"); return }
        // Never let XCTest render a GRDB error with bound private values.
        do { try evaluate(path: path.path) } catch { XCTFail("EV1 evaluation failed; private error details suppressed") }
    }

    private func evaluate(path: String) throws {
        let database = try RecapDatabase(path: path)
        defer { try? database.queue.close() }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let settings = ConversationBuilder.JobSettings(provider: "offline", model: "ev1-no-provider", effort: "low")
        let store = ProcessingStore(database: database, now: { now })
        try database.queue.read { db in
            try emit(["kind": "baseline", "conversations": count(db, "SELECT COUNT(*) FROM conversation WHERE state!='merged' AND import_id IS NULL"),
                      "visible": count(db, "SELECT COUNT(*) FROM conversation WHERE state!='merged' AND import_id IS NULL AND ambient=0"),
                      "chunks": count(db, "SELECT COUNT(*) FROM transcript_chunk"), "turns": count(db, "SELECT COUNT(*) FROM speaker_turn"),
                      "unassigned": count(db, "SELECT COUNT(*) FROM speaker_turn WHERE person_id IS NULL"),
                      "all_batch_voices": count(db, "SELECT COUNT(*) FROM (SELECT segment_id,batch_start,batch_label FROM speaker_turn GROUP BY segment_id,batch_start,batch_label)"),
                      "named_batch_voices": count(db, "SELECT COUNT(*) FROM (SELECT segment_id,batch_start,batch_label FROM speaker_turn WHERE person_id IS NOT NULL GROUP BY segment_id,batch_start,batch_label)"),
                      "batch_voices": count(db, "SELECT COUNT(*) FROM (SELECT segment_id,batch_start,batch_label FROM speaker_turn WHERE person_id IS NULL GROUP BY segment_id,batch_start,batch_label)"),
                      "embedded_unassigned": count(db, "SELECT COUNT(*) FROM speaker_turn WHERE person_id IS NULL AND embedding IS NOT NULL"),
                      "auto_owner": count(db, "SELECT COUNT(*) FROM speaker_turn t JOIN person p ON p.id=t.person_id WHERE p.is_self=1 AND t.assignment='auto'"),
                      "auto_owner_mean": Double.fetchOne(db, sql: "SELECT AVG(confidence) FROM speaker_turn t JOIN person p ON p.id=t.person_id WHERE p.is_self=1 AND t.assignment='auto'") ?? 0,
                      "owner_match_turns_below_075": count(db, "SELECT COUNT(*) FROM speaker_turn t JOIN person p ON p.id=t.person_id WHERE p.is_self=1 AND t.assignment='auto' AND t.confidence<0.75"),
                      "owner_match_batch_voices_below_075": count(db, "SELECT COUNT(*) FROM (SELECT segment_id,batch_start,batch_label FROM speaker_turn t JOIN person p ON p.id=t.person_id WHERE p.is_self=1 AND t.assignment='auto' GROUP BY segment_id,batch_start,batch_label HAVING MIN(t.confidence)<0.75)"),
                      "manual_decisions": count(db, "SELECT COUNT(*) FROM conversation_adjustment WHERE origin='manual' AND undone_at IS NULL")])
        }
        for (speech, words) in [(10_000, 15), (15_000, 20), (20_000, 30)] {
            let builder = ConversationBuilder(store: store, coverage: { _ in nil }, now: { now }, settings: { settings },
                                              tuning: .init(brief: .init(minimumSpeech: Int64(speech), minimumWords: words, salvagesSpeech: false)))
            try database.queue.writeWithoutTransaction { db in
                try db.inTransaction {
                    let before = try self.spans(db)
                    try db.execute(sql: "PRAGMA user_version = \(ConversationRules.reprocessPending)")
                    try builder.drain(db)
                    let after = try self.spans(db)
                    let delta = try self.changes(db, before: before, after: after)
                    var soft = 0, hard = 0
                    if after.count > 1 {
                        for i in 1..<after.count {
                            let a = after[i - 1], b = after[i]
                            let sleeps = try ConversationRules.sleeps(db, from: a.end, to: b.start)
                            let stops = try ConversationRules.stops(db, from: a.end - ConversationRules.hardGap, to: b.start + ConversationRules.hardGap)
                            switch ConversationRules.boundary(gap: b.start - a.end,
                                slept: ConversationRules.slept(sleeps, from: a.end, to: b.start),
                                placeChanged: ConversationRules.placeChanged(stops, before: a.end, after: b.start)) {
                            case .soft: soft += 1
                            case .split: hard += 1
                            case .join: break
                            }
                        }
                    }
                    let queued = try self.count(db, "SELECT COUNT(DISTINCT target) FROM job WHERE kind='extract' AND reason='stale' AND desired=1 AND state='queued' AND model='ev1-no-provider'")
                    try self.emit(["kind": "cleanup", "speech_ms": speech, "words": words, "before": before.count, "after": after.count,
                        "split_conversations": delta.0, "merged_conversations": delta.1, "split_boundaries": delta.2, "merged_boundaries": delta.3,
                        "visible": self.count(db, "SELECT COUNT(*) FROM conversation WHERE state!='merged' AND import_id IS NULL AND ambient=0"),
                        "brief_hidden": self.count(db, "SELECT COUNT(*) FROM conversation WHERE state!='merged' AND import_id IS NULL AND ambient=1 AND hidden_reason='brief'"),
                        "other_hidden": self.count(db, "SELECT COUNT(*) FROM conversation WHERE state!='merged' AND import_id IS NULL AND ambient=1 AND hidden_reason IS NOT 'brief'"),
                        "visible_under_60s": self.count(db, "SELECT COUNT(*) FROM conversation WHERE state!='merged' AND import_id IS NULL AND ambient=0 AND end_time-start_time<60000"),
                        "visible_under_120s": self.count(db, "SELECT COUNT(*) FROM conversation WHERE state!='merged' AND import_id IS NULL AND ambient=0 AND end_time-start_time<120000"),
                        "reextract_targets": queued, "soft_boundaries_model_decides": soft, "hard_boundaries": hard,
                        "classification_targets": queued, "split_assessment_targets": queued,
                        "reprocess_flag_after": self.count(db, "PRAGMA user_version")])
                    return .rollback
                }
            }
        }
        // Re-run the actual production clusterer from the same initial state for each pair.
        for (library, context) in [(0.60,0.50),(0.65,0.50),(0.70,0.50),(0.75,0.50),(0.80,0.50),
                                   (0.70,0.60),(0.75,0.60),(0.80,0.60),(0.70,0.70),(0.80,0.70),(0.90,0.80),(1.01,1.01)] {
            var tuning = SpeakerStore.Tuning()
            tuning.libraryClusterThreshold = Float(library); tuning.contextClusterThreshold = Float(context)
            let speakers = SpeakerStore(database: database, tuning: tuning, now: { now })
            try database.queue.writeWithoutTransaction { db in
                try db.inTransaction {
                    try db.execute(sql: "UPDATE speaker_turn SET voice_cluster=NULL")
                    try speakers.assignPendingClusters(db)
                    let rows = try Row.fetchAll(db, sql: "SELECT * FROM speaker_turn WHERE person_id IS NULL ORDER BY batch_start,segment_id,start_time,id").map(SpeakerStore.Turn.init(row:))
                    let clustered = Dictionary(grouping: rows.filter { $0.cluster != nil }, by: { $0.cluster! })
                    var histogram: [Int: Int] = [:]
                    var multiTurns = 0, minCoherence: [Double] = [], batchCoherence: [Double] = []
                    for turns in clustered.values {
                        let units = Dictionary(grouping: turns, by: \.key)
                        histogram[units.count, default: 0] += 1
                        if units.count > 1 { multiTurns += turns.count }
                        // Diagnostic only: SPK1 does not store cluster match confidence. Use each
                        // batch-voice centroid's cosine to the final duration-weighted centroid.
                        if let center = SpeakerStore.centroid(turns) {
                            let similarities = units.values.compactMap(SpeakerStore.centroid).map { Double(VoiceMath.cosine($0, center)) }
                            batchCoherence += similarities
                            if let minimum = similarities.min() { minCoherence.append(minimum) }
                        }
                    }
                    let distribution = histogram.keys.sorted().map { ["batch_voices": $0, "clusters": histogram[$0]!] }
                    try self.emit(["kind": "clusters", "library": library, "context": context, "clusters": clustered.count,
                        "distribution": distribution, "assigned_turns": rows.filter { $0.cluster != nil }.count,
                        "unassigned_turns": rows.filter { $0.cluster == nil }.count, "multi_voice_cluster_turns": multiTurns,
                        "largest_batch_voice_cluster": histogram.keys.max() ?? 0,
                        "largest_turn_cluster": clustered.values.map(\.count).max() ?? 0,
                        "coherence_below_060": minCoherence.filter { $0 < 0.60 }.count,
                        "coherence_below_070": minCoherence.filter { $0 < 0.70 }.count,
                        "coherence_below_075": minCoherence.filter { $0 < VoiceLabels.sureAt }.count,
                        "coherence_below_080": minCoherence.filter { $0 < 0.80 }.count,
                        "batch_coherence_below_075": batchCoherence.filter { $0 < VoiceLabels.sureAt }.count,
                        "batch_collisions": self.count(db, "SELECT COUNT(*) FROM (SELECT segment_id,batch_start,voice_cluster FROM speaker_turn WHERE person_id IS NULL AND voice_cluster IS NOT NULL GROUP BY segment_id,batch_start,voice_cluster HAVING COUNT(DISTINCT batch_label)>1)")])
                    XCTAssertEqual(rows.count, rows.filter { $0.cluster != nil }.count)
                    XCTAssertEqual(try self.count(db, "SELECT COUNT(*) FROM (SELECT segment_id,batch_start,voice_cluster FROM speaker_turn WHERE person_id IS NULL AND voice_cluster IS NOT NULL GROUP BY segment_id,batch_start,voice_cluster HAVING COUNT(DISTINCT batch_label)>1)"), 0)
                    return .rollback
                }
            }
        }
    }
}
