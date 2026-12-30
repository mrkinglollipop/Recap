import XCTest
import Sentry
@testable import Recap

final class SystemKillReportTests: XCTestCase {
    private func diagnostic(signal: Int, reason: String = "watchdog code:0x8BADF00D") throws -> Data {
        // Innermost frame first, each sub-frame its caller, as MetricKit writes a crash stack.
        let caller: [String: Any] = ["binaryUUID": "2178C7A0-97C3-3285-BF1C-1224075778BC", "binaryName": "Recap",
                                     "address": 0x1_0000_2000, "offsetIntoBinaryTextSegment": 0x2000]
        let inner: [String: Any] = ["binaryUUID": "5A7DC6BE-551B-3B29-A928-A4079A90D4D2", "binaryName": "libsystem_kernel.dylib",
                                    "address": 0x2_0000_0A54, "offsetIntoBinaryTextSegment": 0xA54, "subFrames": [caller]]
        let root: [String: Any] = [
            "callStackTree": ["callStacks": [["threadAttributed": true, "callStackRootFrames": [inner]],
                                             ["threadAttributed": false, "callStackRootFrames": []]]],
            "diagnosticMetaData": ["signal": signal, "exceptionType": 10, "exceptionCode": 0, "terminationReason": reason,
                                   "appVersion": "0.1.0", "appBuildVersion": "20261221", "regionFormat": "US"],
        ]
        return try JSONSerialization.data(withJSONObject: root)
    }

    func testOnlySystemKillsAreReported() throws {
        XCTAssertNotNil(SystemKillReport(json: try diagnostic(signal: 9)))
        XCTAssertNil(SystemKillReport(json: try diagnostic(signal: 11)), "Sentry's crash handler already reports other signals")
        XCTAssertNil(SystemKillReport(json: Data("not json".utf8)))
    }

    func testStackIsOutermostFirstWithImageAddresses() throws {
        let report = try XCTUnwrap(SystemKillReport(json: try diagnostic(signal: 9)))
        XCTAssertEqual(report.threads.count, 2)
        let crashed = try XCTUnwrap(report.threads.first { $0.crashed })
        XCTAssertEqual(crashed.frames.map(\.binaryName), ["Recap", "libsystem_kernel.dylib"])
        XCTAssertEqual(crashed.frames.map(\.imageAddress), [0x1_0000_0000, 0x2_0000_0000])
        XCTAssertEqual(report.appBuild, "20261221")
    }

    func testKindFollowsTheTerminationCode() throws {
        XCTAssertEqual(SystemKillReport(json: try diagnostic(signal: 9))?.kind, "WatchdogTermination")
        XCTAssertEqual(SystemKillReport(json: try diagnostic(signal: 9, reason: "code 0xdead10cc"))?.kind, "LockHeldInBackground")
        XCTAssertEqual(SystemKillReport(json: try diagnostic(signal: 9, reason: "other"))?.kind, "SystemKill")
    }

    func testEventCarriesCrashedStackAndImages() throws {
        let event = try XCTUnwrap(SystemKillReport(json: try diagnostic(signal: 9))).event(at: Date(timeIntervalSince1970: 0))
        XCTAssertEqual(event.level, .fatal)
        XCTAssertEqual(event.exceptions?.first?.mechanism?.handled, false)
        XCTAssertEqual(event.exceptions?.first?.stacktrace?.frames.count, 2)
        XCTAssertEqual(event.debugMeta?.count, 2)
        XCTAssertEqual(event.dist, "20261221")
    }

    func testForegroundKillsAreLeftToSentryAndPathsAreRemoved() throws {
        let foreground = "Namespace RUNNINGBOARD, Code 0x8badf00d; ProcessVisibility: Foreground"
        XCTAssertNil(SystemKillReport(json: try diagnostic(signal: 9, reason: foreground)), "Sentry's watchdog heuristic reports foreground kills")
        let background = "suspended with locked system files: /var/mobile/Containers/Data/Application/ABC-123/Library/recap.sqlite; ProcessVisibility: Background"
        let reason = try XCTUnwrap(SystemKillReport(json: try diagnostic(signal: 9, reason: background))?.terminationReason)
        XCTAssertTrue(reason.contains("<path>/recap.sqlite"))
        XCTAssertFalse(reason.contains("Containers"))
    }
}
