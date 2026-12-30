import XCTest
import BackgroundTasks
@testable import Recap

@MainActor final class ImportBackgroundTests: XCTestCase {
    private final class FakeTask {
        let progress = Progress(totalUnitCount: 0)
        var expire: (@Sendable () -> Void)?
        var subtitles: [String] = []
        var completions: [Bool] = []
        var handle: ImportBackgroundAssertion.Handle {
            .init(progress: progress, expiration: { self.expire = $0 }, subtitle: { self.subtitles.append($0) }, complete: { self.completions.append($0) })
        }
    }
    func testBuiltAppPermitsImportTaskAndProcessing() {
        let identifiers = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String]
        let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String]
        XCTAssertTrue(identifiers?.contains(ImportBackgroundAssertion.permittedIdentifier) == true)
        XCTAssertTrue(modes?.contains("processing") == true)
    }
    func testRequestProgressCommitAndExactlyOneCompletion() async throws {
        var launch: ImportBackgroundAssertion.Launch?, identifiers: [String] = [], cancelled: [String] = []
        let task = FakeTask()
        let assertion = ImportBackgroundAssertion(register: { id, handler in identifiers.append(id); launch = handler; return true }, submit: { request in
            XCTAssertEqual(request.identifier, identifiers.last)
            XCTAssertEqual(request.title, "Adding a recording")
            XCTAssertEqual(request.strategy, .fail)
            launch?(task.handle)
        }, cancel: { cancelled.append($0) })
        let started = await assertion.start(control: ImportControl(), totalMilliseconds: 1000)
        XCTAssertTrue(started)
        assertion.update(milliseconds: 420)
        XCTAssertEqual(task.progress.totalUnitCount, 1000)
        XCTAssertEqual(task.progress.completedUnitCount, 420)
        XCTAssertEqual(task.subtitles.last, "0 of 0 min")
        assertion.update(milliseconds: 200)
        XCTAssertEqual(task.progress.completedUnitCount, 420)
        assertion.update(milliseconds: 1200)
        XCTAssertEqual(task.progress.completedUnitCount, 999)
        assertion.update(milliseconds: -1)
        XCTAssertEqual(task.subtitles.last, "Finishing")
        assertion.end(.finished); assertion.end(.finished)
        XCTAssertEqual(task.progress.completedUnitCount, 1000)
        XCTAssertEqual(task.completions, [true])
        XCTAssertEqual(cancelled, identifiers)
        XCTAssertTrue(identifiers[0].hasPrefix(String(ImportBackgroundAssertion.permittedIdentifier.dropLast())))
    }
    func testBackgroundSubtitleUsesTheSameMinutesAsImportProgress() async {
        let task = FakeTask()
        let assertion = ImportBackgroundAssertion(register: { _, launch in launch(task.handle); return true }, submit: { request in
            XCTAssertEqual(request.subtitle, "0 of 54 min")
        }, cancel: { _ in })
        let started = await assertion.start(control: ImportControl(), totalMilliseconds: 54 * 60_000)
        XCTAssertTrue(started)
        assertion.update(milliseconds: 23 * 60_000)
        XCTAssertEqual(task.subtitles.last, "23 of 54 min")
        assertion.end(.finished)
    }
    func testSystemCancelStopsWorkerAndCompletesOnlyAfterSaving() async throws {
        let task = FakeTask(), control = ImportControl()
        let assertion = ImportBackgroundAssertion(register: { _, launch in launch(task.handle); return true }, submit: { _ in }, cancel: { _ in })
        let started = await assertion.start(control: control, totalMilliseconds: 1000)
        XCTAssertTrue(started)
        assertion.update(milliseconds: 800)
        task.expire?()
        XCTAssertThrowsError(try control.check())
        XCTAssertEqual(task.completions, [], "Do not relinquish execution before the worker saves its prefix")
        control.keepProgress()
        try control.check()
        assertion.end(.finished)
        XCTAssertEqual(task.completions, [false], "A saved prefix is not a completed whole import")
        XCTAssertEqual(task.progress.completedUnitCount, 800)
    }
    func testRegistrationAndSubmissionFailuresKeepForegroundControlUsable() async throws {
        enum Refused: Error { case unavailable }
        for refusedRegistration in [true, false] {
            var submitted = false
            let control = ImportControl()
            let assertion = ImportBackgroundAssertion(register: { _, _ in !refusedRegistration }, submit: { _ in submitted = true; throw Refused.unavailable }, cancel: { _ in })
            let started = await assertion.start(control: control, totalMilliseconds: 0)
            XCTAssertFalse(started)
            XCTAssertEqual(submitted, !refusedRegistration)
            XCTAssertNoThrow(try control.check())
        }
    }
    func testLateLaunchCannotAttachToNewImportAndIdentifiersAreUnique() async throws {
        var launches: [ImportBackgroundAssertion.Launch] = [], ids: [String] = []
        let assertion = ImportBackgroundAssertion(register: { id, launch in ids.append(id); launches.append(launch); return true }, submit: { _ in }, cancel: { _ in })
        _ = await assertion.start(control: ImportControl(), totalMilliseconds: 1000)
        assertion.end(.finished)
        _ = await assertion.start(control: ImportControl(), totalMilliseconds: 2000)
        let old = FakeTask(), current = FakeTask()
        launches[0](old.handle); launches[1](current.handle)
        assertion.update(milliseconds: 500)
        XCTAssertEqual(old.completions, [true])
        XCTAssertEqual(current.progress.totalUnitCount, 2000)
        XCTAssertEqual(current.progress.completedUnitCount, 500)
        XCTAssertEqual(Set(ids).count, 2)
        assertion.end(.handedOff)
        XCTAssertEqual(current.completions, [true])
    }
    func testCancelledConversionKeepsEncodedPrefixAndRegistersIt() throws {
        let f = try ImportFixture(), control = ImportControl()
        let session = f.session(try f.source(seconds: 30))
        let probe = try OutsideAudioReader.probe(session, now: f.now)
        let row = try f.placement.add(session: session, probe: probe, hash: session.hash(), evidence: nil, control: control, capacity: { 100_000_000_000 }) { ms in
            if ms >= 10_000 { control.cancel() }
        }
        XCTAssertTrue(control.wasCancelled)
        XCTAssertEqual(row.state, "ready")
        XCTAssertEqual(row.duration, 10_000)
        XCTAssertGreaterThan(try f.scalar("SELECT count(*) FROM segment WHERE import_id=\(row.id)"), 0)
        let files = try FileManager.default.contentsOfDirectory(at: f.placement.externalRoot.appendingPathComponent(row.uid), includingPropertiesForKeys: nil)
        let frames = try f.packets(files)
        XCTAssertEqual(frames.count, 500)
        XCTAssertEqual(try f.placement.recover(), 0)
        XCTAssertEqual(try f.placement.imports().first?.duration, 10_000)
    }
    func testCancelBeforeAnyFramesStillAddsNothing() throws {
        let f = try ImportFixture(), control = ImportControl()
        control.cancel()
        XCTAssertThrowsError(try f.add(control: control))
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM outside_import"), 0)
    }
    func testSystemExpirationAtPlacementBoundaryKeepsProgress() async throws {
        for stage in [OutsideAudioPlacement.Stage.converted, .renamed] {
            let task = FakeTask(), control = ImportControl(), f = try ImportFixture()
            let assertion = ImportBackgroundAssertion(register: { _, launch in launch(task.handle); return true }, submit: { _ in }, cancel: { _ in })
            _ = await assertion.start(control: control, totalMilliseconds: 1000)
            let placement = f.makePlacement { if $0 == stage { MainActor.assumeIsolated { task.expire?() } } }
            XCTAssertEqual(try f.add(control: control, placement: placement).state, "ready")
            assertion.end(.finished)
            XCTAssertEqual(task.completions.count, 1)
            XCTAssertGreaterThan(try f.scalar("SELECT count(*) FROM segment"), 0)
        }
    }
}
