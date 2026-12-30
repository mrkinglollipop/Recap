import XCTest
@testable import Recap

/// NX5 regressions for a finished recording of an in-person event using Cloud processing.
final class NX5Tests: XCTestCase {
    func testInPersonEventsAreCoveredByTheGeneralConversationDefinition() {
        XCTAssertTrue(ExtractionContract.prompt.contains("attending something in person (a church service, class, talk, ceremony, appointment or meeting)"))
        XCTAssertTrue(ExtractionContract.prompt.contains("even if the owner never speaks and even if it includes music"))
        XCTAssertTrue(ExtractionContract.prompt.contains("An event attended in person is one recording"))
        XCTAssertFalse(ExtractionContract.prompt.contains("one church or worship service"))
        XCTAssertFalse(ExtractionContract.prompt.contains("Grok"))
        XCTAssertEqual(ExtractionContract.promptVersion, 48)
    }

    func testFinishedCloudConversationAppliesAndQueuesDailyRecap() throws {
        let fixture = try QueueFixture()
        let conversation = try fixture.conversation([
            ("Today we will learn to center the clay on the wheel.", t0, t0 + 60_000),
            ("Keep the clay damp and steady your elbows on your knees.", t0 + 61_000, t0 + 120_000)
        ])

        let extractionJob = try XCTUnwrap(fixture.jobs(conversation).first)
        XCTAssertEqual(extractionJob.kind, "extract")
        XCTAssertEqual(extractionJob.state, "queued")
        let prepared = try fixture.prepare(extractionJob)
        XCTAssertEqual(try fixture.respond(prepared, extraction(
            title: "Pottery class",
            gist: "An instructor demonstrated how to center clay on the wheel.",
            items: [XItem(text: "Keep the clay damp while centering it")]
        )), .received)
        XCTAssertEqual(try fixture.queue.applyReady(), 1)

        XCTAssertEqual(try fixture.jobs(conversation).map(\.state), ["done"])
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM conversation WHERE id=? AND ambient=0", [conversation]), 1,
                       "a workshop classified as conversation must remain visible")
        let day = try XCTUnwrap(fixture.scalar("SELECT day FROM conversation WHERE id=?", [conversation]) as String?)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM rollup_input WHERE scope_key=?", [day]), 1,
                       "applying the cloud extraction must make the day stale")

        let scheduler = RollupScheduler(queue: fixture.queue, settings: { fixture.settings }, now: { fixture.now })
        // A scheduler pass counts every rollup it queues. This extraction makes both Today and
        // its week stale, so the return value is two paid jobs—not two Today jobs. Assert the
        // product invariant on the target/kind below instead of mistaking the week for a duplicate.
        XCTAssertEqual(try scheduler.pass(), 2)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM job WHERE kind='day' AND target=? AND desired=1 AND state='queued'", [day]), 1,
                       "Today must receive exactly one cloud daily-recap job")
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM job WHERE kind='week' AND desired=1 AND state='queued'"), 1,
                       "the second rollup is the expected weekly recap, not a duplicate paid Today call")
        XCTAssertEqual(try scheduler.pass(), 0, "an unchanged scope must not queue another paid recap")
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM job WHERE kind='day' AND target=? AND desired=1 AND state='queued'", [day]), 1,
                       "repeated scheduler passes must keep exactly one Today job")
    }
}
