import Foundation

/// #443 H1: when this app could see the pendant's charging state, and which pauses a pendant-charging rule may hold.
///
/// A charging rule's pause is only as true as that sight. An unplug while the pendant is out of reach, or while the app
/// is not running, is not seen until the next report, and the rule's pause is still open until then. So such a pause
/// drops pendant audio only from stretches the app saw (connected, with a charging report on that connection); audio
/// from any other stretch is kept, even inside the pause. Kept in preferences, so a relaunch still knows what was seen
/// before it; an open stretch is written at most once a minute, and what a kill loses of it is kept, never dropped.
struct ChargingSight {
    static let pausesKey = "capture.chargingRulePauses"
    static let spansKey = "capture.chargingSeen"
    /// Hunt 2, routines-rules-5: the pendant's battery level is seen the same way (only while connected), so a
    /// pendant-battery rule's pause keeps its own sight under these keys.
    static let batteryPausesKey = "capture.batteryRulePauses"
    static let batterySpansKey = "capture.batterySeen"
    static let limit = 500
    /// Pause ids opened while an enabled rule read pendant charging. Ids only grow; the oldest are forgotten first.
    private(set) var pauses: [Int64]
    /// Seen stretches as [from, until], oldest first. While `live`, the last one is still being seen.
    private(set) var spans: [[UInt64]]
    private(set) var live = false
    private var persistedAt: UInt64 = 0
    private let preferences: UserDefaults
    private let pausesKey: String
    private let spansKey: String

    init(preferences: UserDefaults, pausesKey: String = ChargingSight.pausesKey, spansKey: String = ChargingSight.spansKey) {
        self.preferences = preferences; self.pausesKey = pausesKey; self.spansKey = spansKey
        pauses = (preferences.array(forKey: pausesKey) as? [NSNumber])?.map(\.int64Value) ?? []
        spans = ((preferences.array(forKey: spansKey) as? [[NSNumber]]) ?? []).compactMap { pair in
            guard pair.count == 2, pair[0].uint64Value <= pair[1].uint64Value else { return nil }
            return [pair[0].uint64Value, pair[1].uint64Value]
        }
    }
    func holds(_ pause: Int64) -> Bool { pauses.contains(pause) }
    mutating func pauseOpened(_ id: Int64) {
        guard !pauses.contains(id) else { return }
        pauses = Array((pauses + [id]).suffix(Self.limit))
        preferences.set(pauses.map { NSNumber(value: $0) }, forKey: pausesKey)
    }
    /// A charging report on this connection: the state is seen from now on.
    mutating func reported(at now: UInt64) {
        guard !live else { seen(at: now); return }
        spans.append([now, now]); live = true; persist(now)
    }
    /// Any wake while the state is seen: the open stretch reaches now.
    mutating func seen(at now: UInt64) {
        guard live, let last = spans.last, now > last[1] else { return }
        spans[spans.count - 1][1] = now
        if now >= persistedAt + 60_000 { persist(now) }
    }
    /// The link ended (or the pendant was forgotten): nothing is seen from now on.
    mutating func lost(at now: UInt64) {
        guard live else { return }
        seen(at: now); live = false; persist(now)
    }
    /// Whether one seen stretch covers both times and everything between them, in either order (a pendant stamp can be
    /// earlier than the phone time it is compared with).
    func saw(from first: UInt64, through second: UInt64) -> Bool {
        let low = min(first, second), high = max(first, second)
        return spans.indices.contains { index in
            let end = live && index == spans.count - 1 ? UInt64.max : spans[index][1]
            return spans[index][0] <= low && high <= end
        }
    }
    private mutating func persist(_ now: UInt64) {
        persistedAt = now
        spans = Array(spans.suffix(Self.limit))
        preferences.set(spans.map { $0.map { NSNumber(value: $0) } }, forKey: spansKey)
    }
}
