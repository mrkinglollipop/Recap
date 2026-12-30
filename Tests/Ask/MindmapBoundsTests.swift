import XCTest
import Vision
@testable import Recap

@MainActor final class MindmapBoundsTests: XCTestCase {
    func testMindmapPNGKeepsItsBottomBranchesInBothThemes() async throws {
        for dark in [false, true] {
            let png = try await MermaidRenderer().render(AskQualityRecording.mindmap, format: .png, dark: dark)
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.recognitionLanguages = ["en-US"]
            try VNImageRequestHandler(data: png, options: [:]).perform([request])
            let labels = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
            for label in ["Inspect footings", "Cedar boards", "Permit fee", "Seal in spring"] {
                XCTAssertTrue(labels.contains(label), "PNG clipped \(label) (dark: \(dark)): \(labels)")
            }
        }
    }
}
