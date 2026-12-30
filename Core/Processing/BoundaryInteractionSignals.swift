import Foundation
import GRDB

/// BNDS5: local interaction evidence, never a grouping or settlement decision. All times are
/// recording wall milliseconds, matching DZ1, not the time diarization/download finished.
enum BoundaryInteractionSignals {
    struct Tuning {
        var window: Int64 = 60_000
        var sustainedBin: Int64 = 20_000
        var speechPerBin: Int64 = 2_000
        /// Reuse the existing "sure" voice-match bar, rather than DZ1's weaker naming bar.
        var ownerConfidence = VoiceLabels.sureAt
    }

    enum Identity: Hashable {
        case person(Int64)
        case cluster(Int64)
        /// A batch-local S1 is not the next batch's S1, nor proof of an owner match.
        case unknown(segment: Int64, batch: Int64, label: String)
    }
    struct Span: Equatable { let start: Int64; let end: Int64 }
    struct Turn {
        let segmentID: Int64
        let start: Int64
        let end: Int64
        let identity: Identity
        let owner: Bool
        let knownNonPerson: Bool
    }
    struct Line {
        let id: Int64
        let segmentID: Int64
        let start: Int64
        let end: Int64
        let text: String
    }
    struct Window: Equatable {
        let span: Span
        /// Completeness of DZ1 processing only; this does not claim continuous PCM or silence.
        let diarizationComplete: Bool
        let speakers: Set<Identity>
        let hasUnknownIdentity: Bool
        let ownerOnly: Bool
        let sustainedOwner: Bool
    }
    enum Reason: String, Equatable {
        case meetingToOwner = "meeting_to_owner"
        case assistantIntent = "assistant_directed_intent"
    }
    struct Evidence: Equatable {
        let at: Int64
        let before: Window
        let after: Window
        let rightLineID: Int64?
        let nonOverlappingTransition: Bool
        /// A local cue, not a claim about which app is open or who an unheard listener is.
        let explicitAssistantIntent: Bool
        let ambiguousExchange: Bool
        let meetingToOwner: Bool
        /// Candidate evidence for slice 6. Even true cannot cut without the fusion policy.
        var supportsInteractionChange: Bool {
            nonOverlappingTransition && meetingToOwner && !ambiguousExchange
        }
        /// The only context intended for a future summarizer contract: no names, embeddings or text.
        var coarseReasons: [Reason] {
            guard supportsInteractionChange else { return [] }
            return explicitAssistantIntent ? [.meetingToOwner, .assistantIntent] : [.meetingToOwner]
        }
    }

    static func evaluate(at: Int64, turns: [Turn], lines: [Line], coverage: [Span],
                         tuning: Tuning = .init()) -> Evidence {
        // Bound the before and after windows to 60 s each. Invalid tuning supplies no evidence.
        let window = min(60_000, max(1, tuning.window))
        let beforeSpan = Span(start: at - window, end: at)
        let afterSpan = Span(start: at, end: at + window)
        func windowEvidence(_ span: Span) -> Window {
            let human = turns.filter { !$0.knownNonPerson && $0.start < span.end && $0.end > span.start }
            let speakers = Set(human.map(\.identity))
            let complete = covers(span, with: coverage)
            let onlyOwner = complete && !human.isEmpty && human.allSatisfy(isMatchedOwner)
            var sustained = onlyOwner && tuning.sustainedBin > 0 && tuning.speechPerBin > 0
            if sustained {
                var start = span.start
                while start < span.end {
                    let end = min(span.end, start + tuning.sustainedBin)
                    if duration(Span(start: start, end: end), spans: human.map { Span(start: $0.start, end: $0.end) }) < min(tuning.speechPerBin, end - start) {
                        sustained = false; break
                    }
                    start = end
                }
            }
            return Window(span: span, diarizationComplete: complete, speakers: speakers,
                          hasUnknownIdentity: human.contains { if case .person = $0.identity { return false }; return true },
                          ownerOnly: onlyOwner, sustainedOwner: sustained)
        }
        let before = windowEvidence(beforeSpan), after = windowEvidence(afterSpan)
        let rightLines = lines.filter { $0.start >= at && $0.start < afterSpan.end }.sorted {
            ($0.start, $0.end, $0.id) < ($1.start, $1.end, $1.id)
        }
        let anchor = rightLines.first.flatMap { $0.start == at ? $0.id : nil }
        let overlaps = lines.contains { $0.start < at && $0.end > at }
            || turns.contains { !$0.knownNonPerson && $0.start < at && $0.end > at }
        let validTransition = anchor != nil && !overlaps
        // Every after-window line must be attributable to owner turns on its OWN segment.
        // DZ1 gaps, mixed clips and a second stream cannot silently lend an identity to a line.
        let ownerLines = !rightLines.isEmpty && rightLines.allSatisfy { line in
            covers(Span(start: line.start, end: line.end), with: turns.filter {
                $0.segmentID == line.segmentID && isMatchedOwner($0) && !$0.knownNonPerson
            }.map { Span(start: $0.start, end: $0.end) })
        }
        let intent = rightLines.first.map { explicitIntent($0.text) } ?? false
        let ambiguous = lines.filter { $0.start < afterSpan.end && $0.end > beforeSpan.start }
            .contains { ambiguousIntent($0.text) }
        let beforeHuman = turns.filter { !$0.knownNonPerson && $0.start < at && $0.end > beforeSpan.start }
        // A lecture/monologue never establishes a meeting set. A quiet participant dropping out
        // does supply set-change evidence, but is not proof of departure (slice 6 must corroborate).
        let meeting = before.diarizationComplete && before.speakers.count >= 2
            && beforeHuman.contains(where: isMatchedOwner)
            && beforeHuman.contains { !isMatchedOwner($0) && isStable($0.identity) }
        let changed = meeting && after.ownerOnly && after.sustainedOwner && ownerLines
            && before.speakers != after.speakers
        return Evidence(at: at, before: before, after: after, rightLineID: anchor,
                        nonOverlappingTransition: validTransition, explicitAssistantIntent: intent && ownerLines,
                        ambiguousExchange: ambiguous, meetingToOwner: changed)
    }

    private static func isStable(_ identity: Identity) -> Bool {
        if case .unknown = identity { return false }; return true
    }
    private static func isMatchedOwner(_ turn: Turn) -> Bool {
        guard case .person = turn.identity else { return false }
        return turn.owner
    }
    /// Intentionally narrow: direct address followed immediately by an instruction. Merely
    /// mentioning Claude, a monologue, or quoted/rehearsed instructions supplies nothing.
    static func explicitIntent(_ text: String) -> Bool {
        let words = text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        guard !ambiguousIntent(text), !text.contains("\""), !text.contains("“"), !text.contains("”") else { return false }
        var tail = words[...]
        if tail.first == "hey" || tail.first == "okay" || tail.first == "ok" { tail = tail.dropFirst() }
        guard let name = tail.first, ["claude", "chatgpt", "assistant"].contains(name) else { return false }
        tail = tail.dropFirst()
        if tail.first == "please" { tail = tail.dropFirst() }
        if tail.prefix(2).elementsEqual(["can", "you"]) || tail.prefix(2).elementsEqual(["could", "you"]) { tail = tail.dropFirst(2) }
        let verbs: Set<String> = ["summarize", "draft", "write", "rewrite", "remember", "explain", "organize", "translate", "list", "help"]
        return tail.count >= 2 && tail.first.map { verbs.contains($0) } == true
    }
    private static func ambiguousIntent(_ text: String) -> Bool {
        let normalized = " " + text.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ") + " "
        return ["quote", "quoting", "rehearse", "rehearsing", "rehearsal", "roleplay", "on the phone", "phone call", "on a call", "can you hear me", "thanks for calling"]
            .contains { normalized.contains(" " + $0 + " ") }
    }
    private static func covers(_ span: Span, with spans: [Span]) -> Bool {
        span.end > span.start && duration(span, spans: spans) == span.end - span.start
    }
    private static func duration(_ span: Span, spans: [Span]) -> Int64 {
        var end = span.start, total: Int64 = 0
        for part in spans.sorted(by: { ($0.start, $0.end) < ($1.start, $1.end) }) {
            let lo = max(span.start, part.start, end), hi = min(span.end, part.end)
            if hi > lo { total += hi - lo; end = hi }
        }
        return total
    }
}

/// Read-only, bounded adapter over existing DZ1/SPK1 data. Call again for the same recording
/// anchor after late turns, rematches or corrections: no arrival-time cache or new stored state.
/// Slice 6 owns prospective scheduling, recomputation, fusion and every grouping mutation.
enum BoundaryInteractionReader {
    /// Reads bounded only by `start_time<hi` can scan tens of thousands of turns and lines per candidate point,
    /// holding the drain's write transaction and blocking pause or resume on the main thread. Start the index range
    /// `BoundaryObservation.longestSpanMs` before the window (the longest wall time one turn or line can cover),
    /// just as the reads in that file do, to match the same rows without scanning the whole history.
    static let longestRow: Int64 = BoundaryObservation.longestSpanMs

    static func read(_ db: Database, at: Int64,
                     tuning: BoundaryInteractionSignals.Tuning = .init()) throws -> BoundaryInteractionSignals.Evidence {
        typealias Signals = BoundaryInteractionSignals
        let window = min(60_000, max(1, tuning.window)), lo = at - window, hi = at + window
        let rows = try Row.fetchAll(db, sql: """
            SELECT t.*,COALESCE(p.is_self,0) AS is_owner,v.kind AS disposition_kind,v.reason AS disposition_reason
            FROM speaker_turn t JOIN segment s ON s.id=t.segment_id
            LEFT JOIN person p ON p.id=t.person_id LEFT JOIN voice_profile v ON v.id=t.suppressed_profile_id
            WHERE s.import_id IS NULL AND t.start_time<? AND t.start_time>=? AND t.end_time>?
            ORDER BY t.start_time,t.end_time,t.id
            """, arguments: [hi, lo - longestRow, lo])
        let turns = rows.map { row -> Signals.Turn in
            let turn = SpeakerStore.Turn(row: row)
            let knownNonPerson = (row["disposition_kind"] as String?) == "non_person"
                && (row["disposition_reason"] as String?) != nil && !turn.mixedClip
            let sure = !turn.mixedClip && !knownNonPerson &&
                (turn.assignment == .owner || (turn.assignment == .auto && (turn.confidence ?? 0) >= tuning.ownerConfidence))
            let identity: Signals.Identity
            if let person = turn.personID, sure { identity = .person(person) }
            else if let cluster = turn.cluster, !turn.mixedClip { identity = .cluster(cluster) }
            else { identity = .unknown(segment: turn.segmentID, batch: turn.batchStart, label: turn.label) }
            return Signals.Turn(segmentID: turn.segmentID, start: turn.start, end: turn.end, identity: identity,
                                owner: (row["is_owner"] as Bool) && sure, knownNonPerson: knownNonPerson)
        }
        let lines = try Row.fetchAll(db, sql: """
            SELECT t.id,t.segment_id,t.text,CAST(round(t.start_time*1000) AS INTEGER) AS start_ms,
              CAST(round(t.end_time*1000) AS INTEGER) AS end_ms
            FROM transcript_chunk t JOIN segment s ON s.id=t.segment_id
            WHERE s.import_id IS NULL AND t.start_time<? AND t.start_time>=? AND t.end_time>?
            ORDER BY t.start_time,t.end_time,t.id
            """, arguments: [Double(hi)/1000, Double(lo - longestRow)/1000, Double(lo)/1000]).map {
                Signals.Line(id: $0["id"], segmentID: $0["segment_id"], start: $0["start_ms"], end: $0["end_ms"], text: $0["text"])
            }
        // Require completion on EACH contributing segment, not a different stream's progress.
        // Includes empty-turn completed segments. Failed/pending diarization remains unknown.
        let segments = try Row.fetchAll(db, sql: """
            SELECT s.id,CAST(round(s.start_time*1000) AS INTEGER) AS start_ms,
              CAST(round(s.end_time*1000) AS INTEGER) AS end_ms,d.through_ms
            FROM segment s LEFT JOIN diarization_progress d ON d.segment_id=s.id
            WHERE s.import_id IS NULL AND s.start_time<? AND (s.end_time IS NULL OR s.end_time>?)
            """, arguments: [Double(hi)/1000, Double(lo)/1000])
        var coverage: [Signals.Span] = []
        var incomplete = false
        for segment in segments {
            let start: Int64 = max(lo, segment["start_ms"])
            let end = min(hi, (segment["end_ms"] as Int64?) ?? hi)
            let through = (segment["through_ms"] as Int64?) ?? 0
            if through < end { incomplete = true }
            coverage.append(.init(start: start, end: min(end, through)))
        }
        return Signals.evaluate(at: at, turns: turns, lines: lines, coverage: incomplete ? [] : coverage, tuning: tuning)
    }
}
