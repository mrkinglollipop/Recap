import Foundation

/// Battery saver capture (sync-only). On custody firmware (3.0.24 or later) the pendant keeps writing audio to its
/// ring while the phone is connected but not subscribed to live audio (transport.c `pusher()`: connected and
/// unsubscribed takes the same storage branch as offline, and the SD card stays powered while a phone is connected).
/// Custody audio is stored only from the ring anyway, so the live stream can stay off and the ring reads keep every frame.
///
/// This type only decides whether live notifications should be on. It holds no I/O and runs on the main queue.
/// Live audio comes back on while something needs it (a hold such as voice enrollment), during a probe, and for the
/// rest of a connection after a fallback.
struct SyncOnlyCapture {
    static let preference = "capture.batterySaver"
    /// An INFO request unanswered this long after its poll was due: syncing has stopped, so live audio returns for
    /// this connection. Counted from the last reply or the poll's expected time, never across a suspension.
    static let stallLimit: UInt64 = 60_000
    /// With batch polling the stall waits for the expected poll plus this much.
    static let stallGrace: UInt64 = 50_000
    /// The ring has been seen still (between INFO replies) for this long: briefly turn live audio on to learn whether
    /// the mic is awake. Each check that finds the mic asleep doubles the wait, up to `silenceCap`; growth resets it.
    static let silenceLimit: UInt64 = 60_000
    static let silenceCap: UInt64 = 30 * 60_000
    static let probeLength: UInt64 = 15_000
    /// Live audio this soon after a probe subscribes means the mic was already awake while the ring stayed still.
    static let promptAudio: UInt64 = 3_000

    enum Fallback: Equatable {
        case syncStalled, ringSilentWhileMicAwake
        var detail: String {
            switch self {
            case .syncStalled: return "pendant storage sync stopped answering"
            case .ringSilentWhileMicAwake: return "the mic was awake but pendant storage did not grow"
            }
        }
    }
    enum Event: Equatable { case probeStarted, probeEnded(heardAudio: Bool), fellBack(Fallback), ringResumed }

    /// The owner's setting.
    var enabled = false
    /// Custody is negotiated on this connection and the setting is on.
    private(set) var engaged = false
    private(set) var holds: Set<String> = []
    private(set) var fallback: Fallback?
    /// When the mic-awake fallback began; ring growth after it ends the fallback.
    private var fallbackSince: UInt64?
    /// When an INFO reply last showed the ring growing. Unlike `lastGrowth`, a pause or a mic check never moves it.
    private var ringGrewAt: UInt64 = 0
    private(set) var probeStart: UInt64?
    private var probeSubscribedAt: UInt64?
    private var probeHeard = false
    private var probeHeardEarly = false
    private(set) var lastInfo: UInt64 = 0
    private(set) var lastGrowth: UInt64 = 0
    /// The session's current ring poll interval (milliseconds), so a batch interval never reads as a stall.
    var pollInterval: UInt64 = 10_000
    /// The stall clock: the last INFO reply, or the expected time of a poll that ran late.
    private var stallSince: UInt64 = 0
    /// An INFO request still waiting for its reply. Only an unanswered request can be a stall: a suspended app asks
    /// nothing, so hours without a reply then are not a fault.
    private(set) var infoAsked: UInt64?
    /// Mic checks in a row that found the mic asleep.
    private(set) var quietChecks = 0
    var silenceRequired: UInt64 { min(Self.silenceCap, Self.silenceLimit << UInt64(min(quietChecks, 10))) }
    private var stallAfter: UInt64 { max(Self.stallLimit, pollInterval + Self.stallGrace) }
    private var writeSequence: UInt64?
    /// When live audio was last turned off; nil while it is on.
    private var liveOffSince: UInt64?

    var wantsLive: Bool { !engaged || !holds.isEmpty || fallback != nil || probeStart != nil }
    var probing: Bool { probeStart != nil }

    mutating func engage(at now: UInt64) {
        guard enabled else { return }
        engaged = true; fallback = nil; fallbackSince = nil; endProbe()
        lastInfo = now; lastGrowth = now; writeSequence = nil; liveOffSince = nil
        stallSince = now; infoAsked = nil; quietChecks = 0
    }
    /// The setting turned off, or the connection ended. Holds belong to screens, so they survive.
    mutating func disengage() {
        engaged = false; fallback = nil; fallbackSince = nil; endProbe(); writeSequence = nil; liveOffSince = nil
    }
    mutating func hold(_ reason: String, active: Bool) {
        if active { holds.insert(reason) } else { holds.remove(reason) }
    }
    /// The session reports what it actually asked the pendant for.
    mutating func liveChanged(on: Bool, at now: UInt64) {
        liveOffSince = on ? nil : (liveOffSince ?? now)
    }
    mutating func liveSubscribed(at now: UInt64) {
        if probeStart != nil, probeSubscribedAt == nil { probeSubscribedAt = now }
    }
    mutating func liveFrame(at now: UInt64) {
        guard probeStart != nil, let subscribed = probeSubscribedAt, !probeHeard else { return }
        probeHeard = true
        probeHeardEarly = now <= subscribed + Self.promptAudio
    }
    /// The session sent an INFO. A poll later than its interval (the app was suspended, or the device slept) restarts
    /// the stall clock at the poll's expected time.
    mutating func infoRequested(at now: UInt64) {
        guard infoAsked == nil else { return }
        infoAsked = now
        if now > stallSince + pollInterval { stallSince = now - pollInterval }
    }
    /// Every INFO reply proves the sync is alive. Growth since the previous reply proves the pendant is recording.
    mutating func ringInfo(writeSequence next: UInt64, at now: UInt64) {
        defer { lastInfo = now; stallSince = now; infoAsked = nil; writeSequence = next }
        guard engaged, let previous = writeSequence, next > previous else { return }
        lastGrowth = now; ringGrewAt = now; quietChecks = 0
    }
    /// A pause began or ended. Ring polling stops while paused, so neither clock may count across it.
    mutating func pauseChanged(at now: UInt64) {
        stallSince = max(stallSince, now); infoAsked = nil; lastGrowth = max(lastGrowth, now)
    }
    /// Called on a timer and on every pendant event. Returns what changed, for the capture log.
    mutating func evaluate(at now: UInt64, paused: Bool) -> Event? {
        // The ring grew again after the mic-awake fallback: it is recording, so storage sync carries the audio and live
        // frames stop being stored, or the same speech would be kept twice for the rest of the connection.
        // Only real ring growth counts: a pause moves `lastGrowth` without the pendant recording anything.
        // The session stores what it holds while live frames are still the only copy, then calls `endFallback()`.
        if engaged, fallback == .ringSilentWhileMicAwake, let since = fallbackSince, ringGrewAt > since { return .ringResumed }
        guard engaged, fallback == nil else { return nil }
        // A pause stops ring polling after its final read: an unanswered or missing poll then proves nothing.
        if paused { stallSince = max(stallSince, now); infoAsked = nil }
        if infoAsked != nil, now >= stallSince + stallAfter { endProbe(); fallback = .syncStalled; return .fellBack(.syncStalled) }
        if let start = probeStart {
            guard now >= start + Self.probeLength else { return nil }
            // Release review L1: speech that starts right as the check subscribes also wakes the mic early. If the ring
            // grew during the check, the pendant was recording (lastGrowth was before `start` when the check began), so
            // that is a mic that woke, not one that was awake while storage stood still.
            let heard = probeHeard, early = probeHeardEarly, ringGrew = lastGrowth >= start
            endProbe(); lastGrowth = now
            // A quiet owner is not a fault: each check that finds the mic asleep waits twice as long for the next.
            quietChecks = heard || ringGrew ? 0 : quietChecks + 1
            if early && !ringGrew { fallback = .ringSilentWhileMicAwake; fallbackSince = now; return .fellBack(.ringSilentWhileMicAwake) }
            return .probeEnded(heardAudio: heard)
        }
        // Live audio is already on for a hold, and a pause records nothing the owner keeps: neither needs a probe.
        if paused || !holds.isEmpty { lastGrowth = max(lastGrowth, now); return nil }
        // Stillness is what INFO replies have seen, so a long batch interval alone never looks like silence.
        guard liveOffSince != nil, lastInfo >= lastGrowth + silenceRequired else { return nil }
        probeStart = now; probeSubscribedAt = nil; probeHeard = false; probeHeardEarly = false
        return .probeStarted
    }
    /// The ring grew again after the mic-awake fallback (`.ringResumed`): storage sync carries the audio from here.
    mutating func endFallback() {
        guard fallback == .ringSilentWhileMicAwake else { return }
        fallback = nil; fallbackSince = nil; liveOffSince = nil
    }
    private mutating func endProbe() {
        probeStart = nil; probeSubscribedAt = nil; probeHeard = false; probeHeardEarly = false
    }
}

/// Release review R1 (#1054): while Battery Saver's mic-awake fallback stores live frames, the ring can start growing
/// again before the fallback ends (INFO is polled every 10 s), and ring sync then also stores the same seconds from
/// its records. This keeps the stretches of stored live audio so a ring record whose whole possible time lies inside
/// one can be skipped as a second copy.
///
/// Dropping a ring record is permanent (CONFIRM frees it on the pendant), so every doubt keeps the record:
/// - a stretch is only live frames actually written, joined while they arrive at most `joinGap` apart; the session
///   breaks it at a missed notification, a discarded fragment, a new stream, a pause, a phone clock step and any
///   storage failure;
/// - the pendant stamps a record in whole UTC seconds when it writes it, so the record may lie anywhere from its frames'
///   length before the stamp to a second after it; `margin` more before it covers drift (live arrival times are never
///   early); `trailingMargin` more after it covers the pendant clock running up to a second plus the write's latency
///   behind the phone (set to whole seconds at connect), its drift, and live frames arriving late on a congested link
///   (release review #1062 B1: the end of a stretch is where a skipped record could hold speech live audio never got);
///   only a record inside one stretch with all of that is skipped;
/// - the session clears the stretches when the link drops and skips only records written after this connection set the
///   pendant's clock, with a real UTC stamp, never one a restarted pendant may have stamped early.
/// What is left is a duplicate of a few seconds at each edge, never a gap.
struct LiveCoverage {
    static let joinGap: UInt64 = 200
    static let margin: UInt64 = 2_000
    static let trailingMargin: UInt64 = 5_000
    static let stampResolution: UInt64 = 1_000
    static let frameMilliseconds: UInt64 = 20
    /// Older stretches are forgotten first; forgetting one only keeps a duplicate.
    static let limit = 64
    private(set) var spans: [ClosedRange<UInt64>] = []
    /// False after a break: the next stored frame starts a new stretch.
    private var open = false

    /// A live frame stamped `time` was written.
    mutating func stored(at time: UInt64) {
        if open, let last = spans.last, time >= last.lowerBound, time <= last.upperBound || time - last.upperBound <= Self.joinGap {
            spans[spans.count - 1] = last.lowerBound...max(last.upperBound, time)
            return
        }
        spans.append(time...time); open = true
        if spans.count > Self.limit { spans.removeFirst(spans.count - Self.limit) }
    }
    /// Something may be missing after the last stored frame: the next one starts a new stretch.
    mutating func breakStretch() { open = false }
    mutating func reset() { spans.removeAll(); open = false }
    /// True only when stored live audio surely holds a ring record stamped `stamp` (milliseconds, whole seconds).
    func covers(recordStampedAt stamp: UInt64, frames: Int) -> Bool {
        guard frames > 0, frames <= 100_000 else { return false }
        let length = UInt64(frames) * Self.frameMilliseconds
        guard stamp >= length + Self.margin, stamp <= UInt64.max / 2 else { return false }
        let from = stamp - length - Self.margin, through = stamp + Self.stampResolution + length + Self.trailingMargin
        return spans.contains { $0.lowerBound <= from && through <= $0.upperBound }
    }
}
