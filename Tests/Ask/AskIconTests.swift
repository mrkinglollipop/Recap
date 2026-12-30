import XCTest
import SwiftUI
@testable import Recap

/// Ask's one glyph, Recap's AI mark: which form each phase shows and how the working sweep lights it.
final class AskIconTests: XCTestCase {
    func testOnlyQuestionsInProgressAnimateAndFailedRestsOnTheUnlitMark() {
        for phase in [AskIconPhase.typing, .thinking, .streaming] { XCTAssertTrue(AskMark.working(phase), "\(phase)") }
        for phase in [AskIconPhase.idle, .done, .failed] { XCTAssertFalse(AskMark.working(phase), "\(phase)") }
        XCTAssertEqual(AskMark.symbol(.failed), "recap.mark.unlit")
        for phase in [AskIconPhase.idle, .typing, .thinking, .streaming, .done] { XCTAssertEqual(AskMark.symbol(phase), "recap.mark") }
    }

    func testWorkingSweepIsOpacityBetweenDimAndFullAndRipplesAcrossTheLayersInOrder() {
        var peaks: [Double] = []
        for layer in 0..<6 {
            var best = (time: 0.0, value: -1.0)
            for sample in 0..<1200 {
                let t = Double(sample) / 1000
                let value = AskMark.sweep(layer: layer, time: t)
                XCTAssertGreaterThanOrEqual(value, 0.35 - 1e-12); XCTAssertLessThanOrEqual(value, 1 + 1e-12)
                if value > best.value { best = (t, value) }
            }
            XCTAssertEqual(best.value, 1, accuracy: 1e-3, "Each stroke reaches full strength once a sweep")
            peaks.append(best.time)
        }
        XCTAssertEqual(peaks, peaks.sorted(), "Bars light left to right, then the lines top to bottom")
        XCTAssertEqual(Set(peaks).count, 6)
    }

    @MainActor func testActivityLineShowsThinkingOrStreaming() {
        XCTAssertEqual(AskActivityLine(steps: [], running: true, phrase: "Thinking", cost: nil).iconPhase, .thinking)
        XCTAssertEqual(AskActivityLine(steps: [], running: true, phrase: "Writing", cost: nil, isStreaming: true).iconPhase, .streaming)
    }
}
