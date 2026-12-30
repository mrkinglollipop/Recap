import XCTest
import GRDB
@testable import Recap

/// CPU per step: `HeatActivity.measure` totals and the window entries they become.
final class HeatActivityCostTests: XCTestCase {
    func testBackgroundErrorUsesOnlySafeCodesAndReportsEachOnce() {
        let seen = BackgroundRetryDiagnostics.FirstOccurrences()
        let error = DatabaseError(resultCode: .SQLITE_ERROR, message: "private value", sql: "private SQL")
        let code = BackgroundRetryDiagnostics.code(for: error, dataErrorsOnly: true)
        XCTAssertEqual(code, "sqlite_1")
        XCTAssertTrue(seen.insert(operation: "rollup_due", code: "sqlite_1"))
        XCTAssertFalse(seen.insert(operation: "rollup_due", code: "sqlite_1"))
        XCTAssertTrue(seen.insert(operation: "batch_deadline", code: "sqlite_1"))
        XCTAssertTrue(seen.insert(operation: "rollup_due", code: "sqlite_5"))
        let decode = DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "private value"))
        XCTAssertEqual(BackgroundRetryDiagnostics.code(for: decode, dataErrorsOnly: true), "decode_corrupt")
    }

    func testCantOpenReportSaysWhyWithAFixedWord() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".sqlite")
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertEqual(BackgroundRetryDiagnostics.openProbe(file.path), "open_ok")
        XCTAssertEqual(BackgroundRetryDiagnostics.openProbe(file.path + "-gone"), "missing")
        XCTAssertEqual(BackgroundRetryDiagnostics.openProbe(nil), "nopath")
        let previous = BackgroundRetryDiagnostics.databasePath
        BackgroundRetryDiagnostics.databasePath = file.path
        defer { BackgroundRetryDiagnostics.databasePath = previous }
        let cantOpen = DatabaseError(resultCode: .SQLITE_CANTOPEN, message: "private path", sql: nil)
        XCTAssertEqual(BackgroundRetryDiagnostics.code(for: cantOpen, dataErrorsOnly: true), "sqlite_14_open_ok")
    }

    func testMeasuredStepIsTotalledAndEmptiedOnTake() throws {
        let previous = HeatActivity.recorder
        HeatActivity.recorder = { _, _ in }
        defer { HeatActivity.recorder = previous }
        let step = "test.cost." + UUID().uuidString
        var sum = 0
        for _ in 0..<3 { HeatActivity.measure(step) { for value in 0..<20_000 { sum &+= value } } }
        let cost = HeatActivity.begin()
        HeatActivity.end(step, cost)
        XCTAssertNotEqual(sum, 0)
        let taken = try XCTUnwrap(HeatActivity.takeCosts()[step])
        XCTAssertEqual(taken.count, 4)
        XCTAssertNil(HeatActivity.takeCosts()[step])
    }

    func testNothingIsTotalledWithoutARecorder() {
        let previous = HeatActivity.recorder
        HeatActivity.recorder = nil
        defer { HeatActivity.recorder = previous }
        let step = "test.cost." + UUID().uuidString
        XCTAssertEqual(HeatActivity.measure(step) { 7 }, 7)
        HeatActivity.end(step, HeatActivity.begin())
        XCTAssertNil(HeatActivity.takeCosts()[step])
    }

    func testCostMarksCarryCPUAndCount() throws {
        let marks = HeatTelemetry.costMarks(["b": (nanoseconds: 1_234_567, count: 3), "a": (nanoseconds: 5_000, count: 1)],
                                            at: Date(timeIntervalSince1970: 2_000_000_000))
        XCTAssertEqual(marks.map { $0["subsystem"] as? String }, ["cost.a", "cost.b"])
        XCTAssertEqual(marks[1]["state"] as? String, "total")
        XCTAssertEqual(try XCTUnwrap(marks[1]["cpu_ms"] as? Double), 1.23, accuracy: 0.0001)
        XCTAssertEqual(marks[1]["count"] as? Int, 3)
        XCTAssertEqual(try XCTUnwrap(marks[0]["cpu_ms"] as? Double), 0.01, accuracy: 0.0001)
    }

    func testTelemetryCostsWaitForAnOrdinaryFlush() {
        let totals = HeatActivity.CostTotals()
        XCTAssertFalse(totals.add("telemetry", nanoseconds: 100, scheduleFlush: false))
        XCTAssertTrue(totals.add("ordinary", nanoseconds: 200, scheduleFlush: true))
        XCTAssertFalse(totals.add("ordinary", nanoseconds: 300, scheduleFlush: true))
        let costs = totals.take()
        XCTAssertEqual(costs["telemetry"]?.count, 1)
        XCTAssertEqual(costs["ordinary"]?.count, 2)
        XCTAssertTrue(totals.add("ordinary", nanoseconds: 400, scheduleFlush: true))
    }
}
