import Foundation
import GRDB

/// BNDS6 (boundaries scope, section 3): the local, no-pause encounter boundary.
///
/// Fuses the evidence interfaces of slices 2-5 at a candidate line transition. Motion (BNDS3)
/// and place (BNDS2) are ONE departure family, never two votes. A cut needs a credible departure
/// AND a sustained interaction change (BNDS5: meeting speakers give way to confidently matched
/// owner speech). Music (BNDS4) or walking alone never cuts; sound can only contradict.
/// Missing or contradictory evidence leaves the candidate unresolved: no cut, nothing released.
///
/// The cut is a reversible `signal` split in the CS1 ledger (reason `context:…`, coarse words
/// only), so grouping honours it at a zero gap and the owner's Separate/Combine/Undo win.
/// Prospective only: candidates are read inside OPEN pendant chains; closed history is never
/// regrouped. Until the left side settles, every drain re-reads the same recording-time evidence
/// and retracts or records cuts, so late turns/places in any arrival order give the same cuts.
enum ContextBoundary {
    /// Ledger `reason` prefix of a contextual cut. The words after it are the coarse reasons.
    static let reasonPrefix = "context:"

    struct Tuning: Equatable {
        /// The 60 s before and after observation windows (calibration default).
        var window: Int64 = 60_000
        /// A stable speaker-set change and explicit assistant intent do not cut without a departure.
        /// Intent only corroborates a cut.
        var intentWithoutDeparture = false
    }

    /// Only these words leave the fusion (into the local ledger; slice 7 owns the model contract).
    enum Reason: String, Equatable { case departure, meetingToOwner = "meeting_to_owner", assistantIntent = "assistant_directed_intent" }

    enum Departure: Equatable {
        /// Automotive motion at medium/high confidence, or a reliable place departure.
        case credible
        /// Walking/running/cycling or low-confidence automotive only: never sufficient.
        case weak
        case none
        /// Location says the device left while motion says it stood still throughout (drift).
        case contradictory
    }

    enum Unresolved: Equatable { case interactionIncomplete, overlap, ambiguousExchange, noDeparture, departureContradicted, soundContradicts, intentOnly }

    enum Decision: Equatable {
        case cut([Reason])
        /// The evidence says the same encounter continues (no interaction change).
        case continues
        case unresolved(Unresolved)
        var reasons: [Reason]? { if case .cut(let reasons) = self { return reasons }; return nil }
    }

    struct Inputs {
        /// Motion event starts in [at - window, at + window].
        var motion: [BoundaryMotionEvent] = []
        /// Place departures in [at - window, at + window].
        var places: [BoundaryPlaceDeparture] = []
        var interaction: BoundaryInteractionSignals.Evidence?
        /// Six-second sound windows around `at`; nil when not read. Supporting evidence only.
        var sound: [BoundarySoundWindows.Window]?
    }

    // MARK: - Fusion policy (pure)

    static func departure(at: Int64, motion: [BoundaryMotionEvent], places: [BoundaryPlaceDeparture], tuning: Tuning = .init()) -> Departure {
        let lo = at - tuning.window, hi = at + tuning.window
        let events = motion.filter { let t = BoundaryMotionSnapshot.milliseconds($0.start); return t >= lo && t <= hi }
        let left = places.contains { $0.time >= lo && $0.time <= hi }
        let moving: BoundaryMotionEvent.Flags = [.walking, .running, .automotive, .cycling]
        // Stationary + automotive (a red light) still counts as automotive.
        let drove = events.contains { $0.flags.contains(.automotive) && $0.confidence != .low }
        let stoodStill = !events.isEmpty && events.allSatisfy { $0.flags.isDisjoint(with: moving) }
            && events.contains { $0.flags.contains(.stationary) && $0.confidence == .high }
        if left && stoodStill { return .contradictory }
        if drove || left { return .credible }
        return events.contains { !$0.flags.isDisjoint(with: moving) } ? .weak : .none
    }

    static func decide(at: Int64, inputs: Inputs, tuning: Tuning = .init()) -> Decision {
        guard let interaction = inputs.interaction, interaction.at == at,
              interaction.before.diarizationComplete, interaction.after.diarizationComplete else { return .unresolved(.interactionIncomplete) }
        // Never inside a line or through overlapping speech: defer to a supported transition.
        guard interaction.nonOverlappingTransition else { return .unresolved(.overlap) }
        if interaction.ambiguousExchange { return .unresolved(.ambiguousExchange) }
        guard interaction.supportsInteractionChange else { return .continues }
        var reasons: [Reason] = [.departure, .meetingToOwner]
        if interaction.explicitAssistantIntent { reasons.append(.assistantIntent) }
        switch departure(at: at, motion: inputs.motion, places: inputs.places, tuning: tuning) {
        case .contradictory: return .unresolved(.departureContradicted)
        case .credible: break
        case .weak, .none:
            guard tuning.intentWithoutDeparture, interaction.explicitAssistantIntent else {
                return .unresolved(interaction.explicitAssistantIntent ? .intentOnly : .noDeparture)
            }
            reasons.removeFirst()
        }
        // Sound can contradict owner dictation (every after-window clip known and music only);
        // it can never supply a missing signal, and unknown audio is not silence.
        if let sound = inputs.sound {
            let after = sound.filter { $0.start >= at && $0.start < at + tuning.window }
            if !after.isEmpty, after.allSatisfy({ $0.kind == .music }) { return .unresolved(.soundContradicts) }
        }
        return .cut(reasons)
    }

    // MARK: - Evidence sources

    /// Where the builder reads evidence. Recording wall milliseconds throughout.
    struct Source {
        var tuning = Tuning()
        var motion: (_ lo: Int64, _ hi: Int64) -> [BoundaryMotionEvent]
        var places: (Database, _ lo: Int64, _ hi: Int64) throws -> [BoundaryPlaceDeparture]
        var interaction: (Database, _ at: Int64) throws -> BoundaryInteractionSignals.Evidence?
        var sound: ((Database, _ root: URL?, _ at: Int64) throws -> [BoundarySoundWindows.Window]?)?

        func inputs(_ db: Database, root: URL?, at: Int64, motion all: [BoundaryMotionEvent], places allPlaces: [BoundaryPlaceDeparture]) throws -> Inputs {
            let lo = at - tuning.window, hi = at + tuning.window
            return Inputs(motion: all.filter { let t = BoundaryMotionSnapshot.milliseconds($0.start); return t >= lo && t <= hi },
                          places: allPlaces.filter { $0.time >= lo && $0.time <= hi },
                          interaction: try interaction(db, at), sound: nil)
        }
    }

    // MARK: - The ledger

    /// Active contextual cuts in [lo, hi] that still take effect: not undone, and not overridden by
    /// an owner Combine/join or a later automatic combine across the same point (as grouping reads it).
    /// `prefix` picks another family of automatic cuts kept the same way (`SoftMaximum.reasonPrefix`).
    static func cuts(_ db: Database, from lo: Int64, to hi: Int64, prefix: String = reasonPrefix) throws -> [Int64] {
        try Int64.fetchAll(db, sql: """
            SELECT a.at_time FROM conversation_adjustment a
            WHERE a.kind='split' AND a.origin='signal' AND substr(a.reason,1,?)=? AND a.undone_at IS NULL
              AND a.at_time>=? AND a.at_time<=?
              AND NOT EXISTS(SELECT 1 FROM conversation_adjustment b WHERE b.kind='combine' AND b.undone_at IS NULL
                             AND b.start_time<a.at_time AND a.at_time<b.end_time AND (b.origin='manual' OR b.id>a.id))
              AND NOT EXISTS(SELECT 1 FROM conversation_join j WHERE j.start_time<a.at_time AND a.at_time<j.end_time)
            ORDER BY a.at_time
            """, arguments: [prefix.count, prefix, lo, hi])
    }

    static func reason(_ reasons: [Reason]) -> String { reasonPrefix + reasons.map(\.rawValue).joined(separator: ",") }

    /// Any recorded decision at this point (including an Undo) is the owner's or an earlier judgment: an automatic
    /// cut never repeats or overrides it. Owner joins and Combines across it win too. Shared by every automatic cut
    /// (contextual, `PlaceBoundary`, `SoftMaximum`).
    static func decided(_ db: Database, at point: Int64) throws -> Bool {
        // SEP5: no automatic cut beside one the owner made.
        if try ConversationOperations.nearOwnerCut(db, point) { return true }
        return try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM conversation_adjustment WHERE at_time=? AND kind!='ambient')
              OR EXISTS(SELECT 1 FROM conversation_adjustment WHERE kind='combine' AND origin='manual' AND undone_at IS NULL AND start_time<? AND ?<end_time)
              OR EXISTS(SELECT 1 FROM conversation_join WHERE start_time<? AND ?<end_time)
              OR EXISTS(SELECT 1 FROM conversation_separation WHERE at_time=?)
            """, arguments: [point, point, point, point, point, point])!
    }

    /// One encounter change, one cut. Consecutive line transitions less than a window apart read
    /// overlapping evidence (the owner's own closing line can already look "owner only"), so they
    /// are one cluster: it waits while any of its transitions is still short of diarization, then
    /// cuts at the first transition carrying explicit assistant intent, otherwise its earliest.
    static func choose(_ decisions: [(point: Int64, decision: Decision)], window: Int64) -> [(point: Int64, reasons: [Reason])] {
        let sorted = decisions.sorted { $0.point < $1.point }
        var keep: [(point: Int64, reasons: [Reason])] = [], index = 0
        while index < sorted.count {
            guard sorted[index].decision.reasons != nil else { index += 1; continue }
            let first = sorted[index].point
            let cluster = sorted[index...].prefix { $0.point - first < window }
            var next = first + window
            if !cluster.contains(where: { $0.decision == .unresolved(.interactionIncomplete) }) {
                let cuts = cluster.compactMap { item in item.decision.reasons.map { (point: item.point, reasons: $0) } }
                let chosen = cuts.first { $0.reasons.contains(.assistantIntent) } ?? cuts[0]
                // A later transition in the same cluster that reads the exchange continuing
                // contradicts the change: unresolved, no cut.
                if !cluster.contains(where: { $0.point > chosen.point && $0.decision == .continues }) {
                    keep.append(chosen)
                    next = max(next, chosen.point + window)
                }
            }
            while index < sorted.count && sorted[index].point < next { index += 1 }
        }
        return keep
    }

    /// One prospective pass over the open pendant chains (ignoring existing cuts, so both sides of
    /// an unsettled cut are re-read). Records supported cuts and retracts automatic cuts the
    /// current evidence no longer supports. Returns the [lo, hi] spans whose grouping changed.
    static func detect(_ db: Database, source: Source, root: URL?, publishedEnds: [Int64: Int64] = [:],
                       record: (_ start: Int64, _ end: Int64, _ point: Int64, _ reason: String) throws -> Void) throws -> [(lo: Int64, hi: Int64)] {
        let window = source.tuning.window
        var changed: [(lo: Int64, hi: Int64)] = []
        for chain in try ConversationRules.boundaryChains(db, respectingCuts: false, publishedEnds: publishedEnds) {
            let firstCandidate = max(chain.start + 1, chain.publishedEnd ?? .min)
            let existing = try Row.fetchAll(db, sql: """
                SELECT id,at_time FROM conversation_adjustment WHERE kind='split' AND origin='signal' AND reason LIKE 'context:%'
                  AND undone_at IS NULL AND at_time>=? AND at_time<=?
                """, arguments: [firstCandidate, chain.end])
            let motion = source.motion(chain.start - window, chain.end + window)
            let places = try source.places(db, chain.start - window, chain.end + window)
            let lines = try ConversationBuilder.chunks(db, from: chain.start, to: chain.end)
            // A settled cut at (or just before) this chain's start is the same encounter change:
            // transitions within a window after it are never cut again.
            let anchors = try Int64.fetchAll(db, sql: """
                SELECT at_time FROM conversation_adjustment WHERE kind='split' AND origin='signal' AND reason LIKE 'context:%'
                  AND undone_at IS NULL AND at_time<=? AND at_time>?
                """, arguments: [chain.start, chain.start - window])
            // Only where a departure-family observation is near can the policy cut (bounded work);
            // existing cuts are always re-read.
            let points = Set(lines.map(\.start)).filter { point in
                point >= firstCandidate && !anchors.contains { point - $0 < window }
            }.filter { point in
                existing.contains { ($0["at_time"] as Int64) == point }
                    || places.contains { abs($0.time - point) <= window }
                    || motion.contains { abs(BoundaryMotionSnapshot.milliseconds($0.start) - point) <= window }
            }.sorted()
            var decisions: [(point: Int64, decision: Decision)] = []
            for point in points {
                var inputs = try source.inputs(db, root: root, at: point, motion: motion, places: places)
                var decision = decide(at: point, inputs: inputs, tuning: source.tuning)
                if decision.reasons != nil, let sound = source.sound {
                    // Sound is read (bounded decode) only where every other signal already agrees.
                    inputs.sound = try sound(db, root, point)
                    decision = decide(at: point, inputs: inputs, tuning: source.tuning)
                }
                decisions.append((point, decision))
            }
            let keep = choose(decisions, window: window)
            for row in existing where !keep.contains(where: { $0.point == (row["at_time"] as Int64) }) {
                try db.execute(sql: "DELETE FROM conversation_adjustment WHERE id=?", arguments: [row["id"] as Int64])
                changed.append((chain.start, chain.end))
            }
            for cut in keep where !existing.contains(where: { ($0["at_time"] as Int64) == cut.point }) {
                guard try !decided(db, at: cut.point) else { continue }
                try record(chain.start, chain.end, cut.point, reason(cut.reasons))
                changed.append((chain.start, chain.end))
            }
        }
        return changed
    }
}

extension ContextBoundary.Source {
    /// The conversation builder's default. The device source (`automatic`) lives in App, so the phone keeps
    /// it unchanged; the Mac logic lane, which has no App code, builds without context.
    static var builderDefault: ContextBoundary.Source? {
        #if os(iOS)
        return automatic
        #else
        return nil
        #endif
    }
}
