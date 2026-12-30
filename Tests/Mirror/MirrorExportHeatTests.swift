import XCTest
import GRDB
import UIKit
@testable import Recap

/// The mirror's audio export under heat and battery (`MirrorExportPolicy`): text keeps uploading while
/// audio waits, a wait resumes on its own when the iPhone cools or goes on the charger, and every
/// deferred chunk is still sent, in order, under the same upload.
final class MirrorExportHeatTests: XCTestCase {
    private typealias Fixture = MirrorAudioTests.Fixture

    @MainActor private func eventually(_ condition: @escaping () -> Bool) async throws {
        for _ in 0..<1000 { if condition() { return }; try await Task.sleep(for: .milliseconds(10)) }
        XCTFail("Audio worker did not reach expected state")
        throw NSError(domain: "MirrorExportHeatTests", code: 1)
    }
    @MainActor private func chunks(_ f: Fixture) -> [String] {
        f.http.attempts.filter { $0.url!.path.contains("/chunks/") }.map { $0.url!.lastPathComponent }
    }
    @MainActor private func complete(_ f: Fixture) -> Bool { f.http.progress?["complete"] as? Bool == true && !f.uploader.busy }
    @MainActor private func waitLines(_ f: Fixture) -> [String] {
        (try? f.local.database.queue.read { db in
            try String.fetchAll(db, sql: "SELECT detail FROM connection_event WHERE kind=? ORDER BY id", arguments: [MirrorUploader.exportWaitKind])
        }) ?? []
    }
    /// Replaces the fixture's uploader with one whose sleeps move a fake clock, so timed waits pass at once.
    @MainActor private func useFakeClock(_ f: Fixture, conditions: @escaping @MainActor () -> MirrorExportPolicy.Conditions,
                                         waits: Box<[TimeInterval]>) {
        let clock = Box(Date(timeIntervalSince1970: 1_800_000_000))
        f.uploader.stop()
        f.uploader = MirrorUploader(database: f.local.database, http: f.http, readPriority: .userInitiated, baseURL: URL(string: "https://fixture.invalid")!,
            defaults: f.defaults, audioRoot: f.root,
            sleep: { delay in
                waits.value.append(delay); clock.value = clock.value.addingTimeInterval(delay)
                try await Task.sleep(for: .milliseconds(20))
            },
            exportConditions: conditions, clock: { clock.value }, notifications: f.notifications,
            exportPriority: .userInitiated, changeDelay: 0.05)
    }

    @MainActor func testAHotPhoneDefersEveryChunkAndCoolingResumesThemAll() async throws {
        let heat = Box(ProcessInfo.ThermalState.serious)
        let f = try Fixture(duration: 121_000, conditions: {
            var hot = MirrorExportPolicy.Conditions.idle
            hot.thermal = heat.value
            return hot
        }); defer { f.close() }
        await f.start()
        try await eventually { f.uploader.exportWait == .hot && !f.uploader.busy }
        XCTAssertEqual(f.http.wire.requests.recaps.map(\.httpMethod), ["PUT"], "the recap's text still goes up")
        XCTAssertFalse(f.http.attempts.contains { $0.url?.path.contains("/audio") == true })
        try await eventually { !self.waitLines(f).isEmpty }
        XCTAssertEqual(waitLines(f), ["reason=hot thermal=serious power=charger low_power=0"])

        // Cooling resumes it at once: no timer fires in this fixture, so only the notification can.
        heat.value = .nominal
        f.notifications.post(name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
        try await eventually { self.complete(f) }
        XCTAssertEqual(chunks(f), ["0", "1"])
        XCTAssertEqual(Set(f.http.attempts.filter { $0.url!.path.contains("/chunks/") }.compactMap { $0.value(forHTTPHeaderField: "X-Upload-ID") }).count, 1)
        XCTAssertEqual(f.uploader.completed, 1)
        XCTAssertNil(f.uploader.exportWait)
        XCTAssertNil(f.uploader.message)
    }

    @MainActor func testAWarmPhoneSpacesTheChunksAndStillSendsEveryOne() async throws {
        let f = try Fixture(duration: 241_000); defer { f.close() }
        let waits = Box<[TimeInterval]>([])
        useFakeClock(f, conditions: {
            var warm = MirrorExportPolicy.Conditions.idle
            warm.thermal = .fair
            return warm
        }, waits: waits)
        await f.start()
        try await eventually { self.complete(f) }
        XCTAssertEqual(chunks(f), ["0", "1", "2"])
        XCTAssertEqual(waits.value, [MirrorExportPolicy.warmSpacing, MirrorExportPolicy.warmSpacing], "one wait between each pair of chunks")
        try await eventually { !self.waitLines(f).isEmpty }
        XCTAssertEqual(waitLines(f), ["reason=warm thermal=fair power=charger low_power=0"], "rate-limited to one line")
    }

    @MainActor func testOffScreenOnBatteryBatchesAndThenSendsTheWholeBacklog() async throws {
        let f = try Fixture(duration: 121_000); defer { f.close() }
        let waits = Box<[TimeInterval]>([])
        useFakeClock(f, conditions: {
            var battery = MirrorExportPolicy.Conditions.idle
            battery.onScreen = false; battery.power.charging = false
            return battery
        }, waits: waits)
        await f.start()
        try await eventually { self.complete(f) }
        XCTAssertEqual(waits.value, [BackgroundPowerPolicy.batchInterval])
        XCTAssertEqual(chunks(f), ["0", "1"])
        XCTAssertNil(f.uploader.exportWaitingSince, "the batch clock is cleared once nothing waits")
    }

    @MainActor func testTheChargerOrAClosedRecordingResumesWaitingAudio() async throws {
        var lowPower = MirrorExportPolicy.Conditions.idle
        lowPower.onScreen = false; lowPower.power.charging = false; lowPower.power.lowPower = true
        var recording = MirrorExportPolicy.Conditions.idle
        recording.power.charging = false; recording.recording = true
        let cases: [(waiting: MirrorExportPolicy.Conditions, resume: Notification.Name)] = [
            (lowPower, UIDevice.batteryStateDidChangeNotification), (recording, CaptureStore.didCloseFile)
        ]
        for (waiting, resume) in cases {
            let current = Box(waiting)
            let f = try Fixture(conditions: { current.value }); defer { f.close() }
            await f.start()
            try await eventually { f.uploader.exportWait != nil && !f.uploader.busy }
            XCTAssertFalse(f.http.attempts.contains { $0.url?.path.contains("/audio") == true }, "\(resume.rawValue)")
            current.value = .idle
            f.notifications.post(name: resume, object: nil)
            try await eventually { self.complete(f) }
            XCTAssertEqual(chunks(f), ["0"], "\(resume.rawValue)")
        }
    }
}
