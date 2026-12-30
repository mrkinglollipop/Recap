import XCTest
@testable import Recap

/// P25-1: storage that failed to open once (a background launch before the first unlock) must open later in the same
/// run, without opening twice once it works.
final class SuccessCacheTests: XCTestCase {
    private struct Locked: Error {}

    func testFailureIsRetriedAfterTheIntervalAndSuccessIsKept() throws {
        var clock: TimeInterval = 1_000
        var opens = 0
        var available = false
        let cache = SuccessCache<NSObject>(retryInterval: 10, now: { clock }) {
            opens += 1
            guard available else { throw Locked() }
            return NSObject()
        }

        XCTAssertThrowsError(try cache.result.get())
        XCTAssertEqual(opens, 1)
        // Within the interval the remembered failure is returned without another open.
        available = true
        clock += 5
        XCTAssertThrowsError(try cache.result.get())
        XCTAssertEqual(opens, 1)
        // After it, the next use opens again and now succeeds.
        clock += 6
        let first = try cache.result.get()
        XCTAssertEqual(opens, 2)
        // A success is kept: no second value, no further opens.
        clock += 100
        XCTAssertTrue(try cache.result.get() === first)
        XCTAssertEqual(opens, 2)
    }

    func testAllowRetryOpensAtOnceButNeverReplacesAKeptValue() throws {
        var opens = 0
        var available = false
        let cache = SuccessCache<NSObject>(retryInterval: 3_600) {
            opens += 1
            guard available else { throw Locked() }
            return NSObject()
        }
        XCTAssertThrowsError(try cache.result.get())
        available = true
        XCTAssertThrowsError(try cache.result.get(), "still within the retry interval")
        // Protected data became available.
        cache.allowRetry()
        let kept = try cache.result.get()
        XCTAssertEqual(opens, 2)
        cache.allowRetry()
        XCTAssertTrue(try cache.result.get() === kept)
        XCTAssertEqual(opens, 2)
    }

    func testConcurrentFirstUsesOpenOnce() {
        let opens = OpenCounter()
        let cache = SuccessCache<NSObject> {
            opens.increment()
            return NSObject()
        }
        var values = [NSObject?](repeating: nil, count: 8)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: values.count) { index in
            let value = try? cache.result.get()
            lock.lock(); values[index] = value; lock.unlock()
        }
        XCTAssertEqual(opens.value, 1)
        XCTAssertTrue(values.allSatisfy { $0 != nil && $0 === values[0] })
    }
}

private final class OpenCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    func increment() { lock.lock(); count += 1; lock.unlock() }
}
