import XCTest
@testable import Recap

/// The battery saver decision alone: when live audio is on, and when a still ring turns it back on.
final class SyncOnlyCaptureTests: XCTestCase {
    private let start: UInt64 = 1_800_000_000_000
    /// Engaged at `start` with live audio off, as the session leaves it after custody negotiation.
    private func engaged() -> SyncOnlyCapture {
        var policy = SyncOnlyCapture(); policy.enabled = true
        policy.engage(at: start); policy.liveChanged(on: false, at: start)
        policy.ringInfo(writeSequence: 10, at: start)
        return policy
    }
    func testLiveAudioIsOffOnlyWhileEngagedWithNothingNeedingIt() {
        var policy = SyncOnlyCapture()
        XCTAssertTrue(policy.wantsLive)
        policy.engage(at: start)
        XCTAssertTrue(policy.wantsLive, "The setting is off, so custody alone never turns live audio off")
        policy.enabled = true; policy.engage(at: start)
        XCTAssertFalse(policy.wantsLive)
        policy.hold("voice sample", active: true); XCTAssertTrue(policy.wantsLive)
        policy.hold("voice sample", active: true); policy.hold("voice sample", active: false)
        XCTAssertFalse(policy.wantsLive, "A hold is a set, so a repeated appear needs one release")
        policy.hold("voice sample", active: true); policy.disengage()
        XCTAssertTrue(policy.wantsLive)
        policy.engage(at: start); XCTAssertTrue(policy.wantsLive, "Holds belong to screens and survive a reconnect")
    }
    func testHealthySyncWithGrowthNeverProbesOrFallsBack() {
        var policy = engaged()
        for step in UInt64(1)...60 {
            let now = start + step * 10_000
            policy.ringInfo(writeSequence: 10 + step, at: now)
            XCTAssertNil(policy.evaluate(at: now, paused: false))
        }
        XCTAssertFalse(policy.wantsLive)
    }
    func testNoInfoForSixtySecondsFallsBackForTheConnection() {
        var policy = engaged()
        policy.infoRequested(at: start + 10_000) // The next poll asks and the pendant never answers.
        XCTAssertNil(policy.evaluate(at: start + 59_999, paused: false))
        XCTAssertEqual(policy.evaluate(at: start + 60_000, paused: false), .fellBack(.syncStalled))
        XCTAssertTrue(policy.wantsLive)
        policy.ringInfo(writeSequence: 11, at: start + 61_000)
        XCTAssertNil(policy.evaluate(at: start + 61_000, paused: false))
        XCTAssertTrue(policy.wantsLive, "Recovered syncing does not turn live audio off again on this connection")
        policy.disengage(); policy.engage(at: start + 70_000)
        XCTAssertFalse(policy.wantsLive)
    }
    func testStillRingProbesAndASleepingMicEndsTheProbe() {
        var policy = engaged()
        for step in UInt64(1)...5 { policy.ringInfo(writeSequence: 10, at: start + step * 10_000) }
        XCTAssertNil(policy.evaluate(at: start + 59_000, paused: false))
        policy.ringInfo(writeSequence: 10, at: start + 60_000)
        XCTAssertEqual(policy.evaluate(at: start + 60_000, paused: false), .probeStarted)
        XCTAssertTrue(policy.wantsLive)
        policy.liveSubscribed(at: start + 60_200)
        XCTAssertNil(policy.evaluate(at: start + 74_999, paused: false))
        XCTAssertEqual(policy.evaluate(at: start + 75_000, paused: false), .probeEnded(heardAudio: false))
        XCTAssertFalse(policy.wantsLive)
        // The silence clock restarts at the end of the probe, and a check that found the mic asleep doubles the wait.
        XCTAssertEqual(policy.silenceRequired, 120_000)
        policy.ringInfo(writeSequence: 10, at: start + 135_000)
        XCTAssertNil(policy.evaluate(at: start + 135_000, paused: false))
        policy.ringInfo(writeSequence: 10, at: start + 195_000)
        XCTAssertEqual(policy.evaluate(at: start + 195_000, paused: false), .probeStarted)
    }
    func testMicChecksBackOffWhileTheOwnerIsQuietAndGrowthResetsThem() {
        var policy = engaged()
        var checks = 0
        for step in UInt64(1)...360 { // Thirty minutes of a still ring, INFO every 10 s, evaluated every 5 s.
            let now = start + step * 5_000
            if step.isMultiple(of: 2) { policy.ringInfo(writeSequence: 10, at: now) }
            if policy.evaluate(at: now, paused: false) == .probeStarted { checks += 1; policy.liveSubscribed(at: now) }
        }
        XCTAssertEqual(checks, 4, "60 s, then 2, 4 and 8 minutes of quiet: not a check every 75 s")
        XCTAssertNil(policy.fallback)
        XCTAssertLessThanOrEqual(policy.silenceRequired, SyncOnlyCapture.silenceCap)
        policy.ringInfo(writeSequence: 11, at: start + 1_810_000)
        XCTAssertEqual(policy.silenceRequired, SyncOnlyCapture.silenceLimit, "the ring grew: the mic is recording")
    }
    func testBatchPollingIsNotAStallAndAnUnansweredBatchStillIs() {
        var policy = engaged(); policy.pollInterval = 300_000
        for batch in UInt64(1)...6 {
            for step in UInt64(1)...60 { XCTAssertNil(policy.evaluate(at: start + (batch - 1) * 300_000 + step * 5_000, paused: false)) }
            let now = start + batch * 300_000
            policy.infoRequested(at: now); policy.ringInfo(writeSequence: 10 + batch, at: now)
        }
        // A batch the pendant does not answer is a stall only after the expected poll plus the grace.
        let asked = start + 7 * 300_000
        policy.infoRequested(at: asked)
        XCTAssertNil(policy.evaluate(at: asked + 49_999, paused: false))
        XCTAssertEqual(policy.evaluate(at: asked + 50_000, paused: false), .fellBack(.syncStalled))
    }
    func testAPollAfterASuspensionIsNotAStall() {
        var policy = engaged(); policy.pollInterval = 300_000
        let woke = start + 3 * 3_600_000
        XCTAssertNil(policy.evaluate(at: woke, paused: false), "nothing was asked while the app was suspended")
        policy.infoRequested(at: woke)
        XCTAssertNil(policy.evaluate(at: woke + 10_000, paused: false))
        XCTAssertEqual(policy.evaluate(at: woke + 50_000, paused: false), .fellBack(.syncStalled),
                       "an unanswered poll after the wake is still a stall, timed from that poll")
    }
    func testAPauseHoldsTheStallClock() {
        var policy = engaged()
        policy.infoRequested(at: start + 10_000)
        policy.pauseChanged(at: start + 20_000) // Polling stops for the pause.
        XCTAssertNil(policy.evaluate(at: start + 4 * 3_600_000, paused: true))
        policy.pauseChanged(at: start + 4 * 3_600_000)
        XCTAssertNil(policy.evaluate(at: start + 4 * 3_600_000 + 5_000, paused: false))
        XCTAssertNil(policy.fallback)
    }
    func testMicThatWakesDuringTheProbeIsNotAFault() {
        var policy = engaged()
        policy.ringInfo(writeSequence: 10, at: start + 60_000)
        XCTAssertEqual(policy.evaluate(at: start + 60_000, paused: false), .probeStarted)
        policy.liveSubscribed(at: start + 60_000)
        policy.liveFrame(at: start + 64_000)
        policy.ringInfo(writeSequence: 12, at: start + 70_000)
        XCTAssertEqual(policy.evaluate(at: start + 75_000, paused: false), .probeEnded(heardAudio: true))
        XCTAssertFalse(policy.wantsLive)
    }
    func testMicAlreadyAwakeWhileTheRingStayedStillFallsBack() {
        var policy = engaged()
        policy.ringInfo(writeSequence: 10, at: start + 60_000)
        XCTAssertEqual(policy.evaluate(at: start + 60_000, paused: false), .probeStarted)
        // A frame before the subscription is confirmed is not counted: only the confirmed stream times the check.
        policy.liveFrame(at: start + 60_050)
        policy.liveSubscribed(at: start + 60_100)
        policy.liveFrame(at: start + 60_150)
        XCTAssertNil(policy.evaluate(at: start + 70_000, paused: false))
        XCTAssertEqual(policy.evaluate(at: start + 75_000, paused: false), .fellBack(.ringSilentWhileMicAwake))
        XCTAssertTrue(policy.wantsLive)
        XCTAssertNil(policy.evaluate(at: start + 500_000, paused: false))
        // Hunt 3 REC-2: live frames are stored during this fallback. Once the ring grows again it is recording, so the
        // fallback ends and live audio goes off; otherwise the same speech would be kept from both paths.
        policy.ringInfo(writeSequence: 10, at: start + 510_000)
        XCTAssertNil(policy.evaluate(at: start + 510_000, paused: false), "a still ring keeps the fallback")
        // A pause moves the growth clock without the ring growing: that is not the ring resuming.
        policy.pauseChanged(at: start + 512_000)
        XCTAssertNil(policy.evaluate(at: start + 513_000, paused: false), "a pause keeps the fallback")
        XCTAssertEqual(policy.fallback, .ringSilentWhileMicAwake)
        policy.ringInfo(writeSequence: 12, at: start + 520_000)
        XCTAssertEqual(policy.evaluate(at: start + 520_000, paused: false), .ringResumed)
        XCTAssertEqual(policy.fallback, .ringSilentWhileMicAwake, "the session ends the fallback once it has stored what it holds")
        policy.endFallback()
        XCTAssertNil(policy.fallback)
        XCTAssertFalse(policy.wantsLive)
    }
    func testSpeechStartingAsTheCheckSubscribesIsNotAFaultWhenTheRingGrew() {
        // Release review L1: the owner starts talking within 3 s of the check, so the first frame is "early", but the
        // pendant stored that speech: the ring grew during the check, so battery saver stays on and no gap is logged.
        var policy = engaged()
        policy.ringInfo(writeSequence: 10, at: start + 60_000)
        XCTAssertEqual(policy.evaluate(at: start + 60_000, paused: false), .probeStarted)
        policy.liveSubscribed(at: start + 60_100)
        policy.liveFrame(at: start + 61_000)
        policy.ringInfo(writeSequence: 14, at: start + 70_000)
        XCTAssertEqual(policy.evaluate(at: start + 75_000, paused: false), .probeEnded(heardAudio: true))
        XCTAssertFalse(policy.wantsLive)
        XCTAssertNil(policy.fallback)
    }
    func testNoProbeWhilePausedHeldOrStreaming() {
        var paused = engaged()
        for step in UInt64(1)...12 {
            let now = start + step * 10_000
            paused.ringInfo(writeSequence: 10, at: now)
            XCTAssertNil(paused.evaluate(at: now, paused: true))
        }
        var held = engaged(); held.hold("voice sample", active: true)
        held.ringInfo(writeSequence: 10, at: start + 90_000)
        XCTAssertNil(held.evaluate(at: start + 90_000, paused: false))
        // Before live audio has actually been turned off there is nothing to check.
        var streaming = SyncOnlyCapture(); streaming.enabled = true; streaming.engage(at: start)
        streaming.ringInfo(writeSequence: 10, at: start + 90_000)
        XCTAssertNil(streaming.evaluate(at: start + 90_000, paused: false))
    }
    func testFirstInfoAfterEngagingIsABaselineNotGrowth() {
        var policy = SyncOnlyCapture(); policy.enabled = true
        policy.ringInfo(writeSequence: 3, at: start - 1_000) // Seen before custody: ignored.
        policy.engage(at: start); policy.liveChanged(on: false, at: start)
        policy.ringInfo(writeSequence: 50, at: start + 1_000)
        XCTAssertEqual(policy.lastGrowth, start)
        policy.ringInfo(writeSequence: 51, at: start + 11_000)
        XCTAssertEqual(policy.lastGrowth, start + 11_000)
    }
    // MARK: Release review R1: ring records already held by stored live audio
    func testLiveCoverageHoldsOnlyRecordsInsideOneUnbrokenStretchWithMargin() {
        var coverage = LiveCoverage()
        let t: UInt64 = 1_800_000_000_000
        // Live frames every 20 ms for 10 s, then a 300 ms hole, then 10 s more.
        for offset in stride(from: UInt64(0), through: 10_000, by: 20) { coverage.stored(at: t + offset) }
        for offset in stride(from: UInt64(10_300), through: 20_300, by: 20) { coverage.stored(at: t + offset) }
        XCTAssertEqual(coverage.spans, [t...(t + 10_000), (t + 10_300)...(t + 20_300)])
        // A record (5 frames, 100 ms) stamped in whole seconds when written may lie from its length before the stamp to a
        // second after it: skipped only with the margin before and the wider trailing margin after all of that.
        XCTAssertTrue(coverage.covers(recordStampedAt: t + 3_000, frames: 5))
        XCTAssertFalse(coverage.covers(recordStampedAt: t + 2_000, frames: 5), "too close to where live audio began")
        // #1062 B1: the pendant clock can trail the phone by a second plus the write's latency and the last live frames can
        // arrive late, so a record stamped 6 s before the stretch's end is kept (a duplicate at worst, never a gap).
        XCTAssertFalse(coverage.covers(recordStampedAt: t + 4_000, frames: 5), "its audio could run past the stretch's end")
        XCTAssertFalse(coverage.covers(recordStampedAt: t + 6_000, frames: 5))
        XCTAssertFalse(coverage.covers(recordStampedAt: t + 7_000, frames: 5))
        // The hole splits the stretches: a record near it is kept, whatever the stretches on either side hold.
        XCTAssertFalse(coverage.covers(recordStampedAt: t + 9_000, frames: 5))
        XCTAssertFalse(coverage.covers(recordStampedAt: t + 10_000, frames: 5))
        XCTAssertTrue(coverage.covers(recordStampedAt: t + 14_000, frames: 5))
        // A long record needs its whole length covered.
        XCTAssertFalse(coverage.covers(recordStampedAt: t + 14_000, frames: 200))
        // Nothing stored, or a record with no frames to compare, is never skipped.
        XCTAssertFalse(coverage.covers(recordStampedAt: t + 40_000, frames: 5))
        XCTAssertFalse(coverage.covers(recordStampedAt: t + 6_000, frames: 0))
        XCTAssertFalse(coverage.covers(recordStampedAt: 1_000, frames: 5))
        coverage.reset()
        XCTAssertFalse(coverage.covers(recordStampedAt: t + 6_000, frames: 5))
    }
    func testLiveCoverageBreaksOnRequestAndWhenTheClockStepsBack() {
        var coverage = LiveCoverage()
        let t: UInt64 = 1_800_000_000_000
        for offset in stride(from: UInt64(0), through: 10_000, by: 20) {
            coverage.stored(at: t + offset)
            if offset == 5_000 { coverage.breakStretch() } // A missed notification after this frame.
        }
        XCTAssertEqual(coverage.spans, [t...(t + 5_000), (t + 5_020)...(t + 10_000)])
        XCTAssertFalse(coverage.covers(recordStampedAt: t + 4_000, frames: 5))
        coverage.stored(at: t - 60_000)
        XCTAssertEqual(coverage.spans.count, 3)
        XCTAssertFalse(coverage.covers(recordStampedAt: t - 58_000, frames: 5))
        for index in 0..<(LiveCoverage.limit + 5) { coverage.stored(at: t + 100_000 + UInt64(index) * 1_000) }
        XCTAssertEqual(coverage.spans.count, LiveCoverage.limit, "the oldest stretches are forgotten, which only keeps duplicates")
    }
}
