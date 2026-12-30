import XCTest
import Sentry
@testable import Recap

/// Sentry's App Hangs V2 reports an idle main run loop as a hang of minutes to hours when the app runs in the
/// background. Those are dropped; a hang with work on the main thread is still sent.
final class IdleHangFilterTests: XCTestCase {
    private func hang(_ functions: [String], type: String = "App Hang Fully Blocked", mechanism: String = "AppHang") -> Event {
        let event = Event(level: .error)
        let exception = Exception(value: "App hanging between 30.0 and 30.4 seconds.", type: type)
        exception.mechanism = Mechanism(type: mechanism)
        exception.stacktrace = SentryStacktrace(frames: functions.map { name in
            let frame = Frame(); frame.function = name; return frame
        }, registers: [:])
        event.exceptions = [exception]
        return event
    }
    private let runLoop = ["start", "UIApplicationMain", "GSEventRunModal", "_CFRunLoopRunSpecificWithOptions", "__CFRunLoopRun"]

    func testIdleRunLoopHangIsDropped() {
        let idle = hang(runLoop + ["__CFRunLoopServiceMachPort", "mach_msg", "mach_msg_overwrite", "mach_msg2_internal", "mach_msg2_trap"])
        XCTAssertTrue(CrashReporting.isIdleMainThreadHang(idle))
        XCTAssertNil(CrashReporting.scrub(idle))
        let fatal = hang(runLoop + ["__CFRunLoopServiceMachPort", "mach_msg", "mach_msg2_trap"],
                         type: "Fatal App Hang Fully Blocked", mechanism: "AppHang")
        XCTAssertTrue(CrashReporting.isIdleMainThreadHang(fatal))
    }

    func testHangWithMainThreadWorkIsKept() {
        // A main-queue block waiting on an XPC reply also ends in mach_msg, but not inside the run loop's wait.
        let keychain = hang(runLoop + ["__CFRUNLOOP_IS_SERVICING_THE_MAIN_DISPATCH_QUEUE__", "_dispatch_main_queue_drain",
                                       "SecItemCopyMatching", "xpc_connection_send_message_with_reply_sync", "mach_msg", "mach_msg2_trap"])
        XCTAssertFalse(CrashReporting.isIdleMainThreadHang(keychain))
        XCTAssertNotNil(CrashReporting.scrub(keychain))
        let encoding = hang(runLoop + ["_dispatch_main_queue_drain", "JSONEncoder.encode<T>"])
        XCTAssertFalse(CrashReporting.isIdleMainThreadHang(encoding))
    }

    func testOtherEventsAreNotTouched() {
        let crash = hang(runLoop + ["__CFRunLoopServiceMachPort", "mach_msg2_trap"], type: "EXC_BAD_ACCESS", mechanism: "mach")
        XCTAssertFalse(CrashReporting.isIdleMainThreadHang(crash))
        XCTAssertFalse(CrashReporting.isIdleMainThreadHang(Event(level: .error)))
    }
}
