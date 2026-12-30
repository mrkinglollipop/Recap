import XCTest
@testable import Recap

/// Core ML crashed the app while loading Parakeet, on every launch. A guard built on
/// the same file stands in for the next launch, since a test can't crash its own process.
final class ModelLoadGuardTests: XCTestCase {
    private struct Failed: Error {}

    private func file() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mlg-" + UUID().uuidString + ".json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    /// Catches: a load that crashes the app is retried the same way on every launch (a crash loop).
    func testCrashedLoadStepsDownThenTurnsOff() async throws {
        let url = file()
        // Launch 1 dies inside the load: the marker is still on disk when launch 2 reads it.
        let first = try await ModelLoadGuard(file: url, system: "iOS A").load("m", steps: 2) { step -> Int in
            XCTAssertEqual(step, 0)
            return ModelLoadGuard(file: url, system: "iOS A").step("m")
        }
        XCTAssertEqual(first, 1, "launch 2 must load at the safer step")
        let second = try await ModelLoadGuard(file: url, system: "iOS A").load("m", steps: 2) { step -> Int in
            XCTAssertEqual(step, 1)
            return ModelLoadGuard(file: url, system: "iOS A").step("m")
        }
        XCTAssertEqual(second, 2)
        do {
            _ = try await ModelLoadGuard(file: url, system: "iOS A").load("m", steps: 2) { _ in XCTFail("must not load") }
            XCTFail("expected Disabled")
        } catch is ModelLoadGuard.Disabled {}
        // An iOS update may fix Core ML, so the model gets a fresh try.
        XCTAssertEqual(ModelLoadGuard(file: url, system: "iOS B").step("m"), 0)
    }

    /// Catches: a load that finished or threw normally being counted as a crash.
    func testFinishedOrFailedLoadsAreNotCrashes() async throws {
        let url = file()
        let loadGuard = ModelLoadGuard(file: url, system: "iOS A")
        _ = try await loadGuard.load("m", steps: 2) { _ in 1 }
        do { _ = try await loadGuard.load("m", steps: 2) { _ -> Int in throw Failed() } } catch is Failed {}
        XCTAssertEqual(ModelLoadGuard(file: url, system: "iOS A").step("m"), 0)
    }

    /// Catches: a load still running in this process read as a crash by a second load.
    func testConcurrentLoadInSameProcessIsNotACrash() async throws {
        let url = file()
        let loadGuard = ModelLoadGuard(file: url, system: "iOS A")
        let inner = try await loadGuard.load("a", steps: 1) { _ in
            try await loadGuard.load("b", steps: 1) { _ in loadGuard.step("a") }
        }
        XCTAssertEqual(inner, 0)
    }

    /// Catches: an out-of-memory or background kill (not a crash) slowing a working phone.
    func testKillWithoutCrashIsNotCounted() async throws {
        let url = file()
        let step = try await ModelLoadGuard(file: url, system: "iOS A").load("m", steps: 2) { _ -> Int in
            let next = ModelLoadGuard(file: url, system: "iOS A")
            next.lastRunCrashed = { false }
            return next.step("m")
        }
        XCTAssertEqual(step, 0)
    }

    /// Catches: removing and downloading the model again never retrying the normal load.
    func testResetGivesAFreshTry() async throws {
        let url = file()
        _ = try await ModelLoadGuard(file: url, system: "iOS A").load("m", steps: 1) { _ in
            ModelLoadGuard(file: url, system: "iOS A").step("m")
        }
        let later = ModelLoadGuard(file: url, system: "iOS A")
        XCTAssertEqual(later.step("m"), 1)
        later.reset("m")
        XCTAssertEqual(later.step("m"), 0)
    }
}
