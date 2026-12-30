import XCTest
import SwiftUI
@testable import Recap

@MainActor final class TS1RenderTests: XCTestCase {
    private func line(in view: UIView, text: String) throws -> LiveAccessibility.Node {
        try XCTUnwrap(LiveAccessibility.revealed(in: view) { $0.label.hasSuffix(text) && $0.isButton }, "Missing \(text)")
    }
    func testClockAndPauseRemainReachableWhenScrolledInAllFourLayouts() async throws {
        let start = Date(timeIntervalSince1970: 1_794_000_000)
        var lines: [TranscriptChunk] = []
        for i in 0..<24 {
            let at = start.timeIntervalSince1970 + Double(i) * 60
            let text = "Transcript sentence number \(i + 1)."
            lines.append(TranscriptChunk(id: Int64(i + 1), segmentID: 1, start: at, end: at + 59, text: text, audioPath: ""))
        }
        let c = RecapConversation(id: "ts1", startMilliseconds: 1_794_000_000_000, endMilliseconds: 1_794_001_440_000, lines: lines, aiTitle: "Clock and playback")
        for (pose, size, sizeClass) in [("folded", CGSize(width: 466, height: 678), UserInterfaceSizeClass.compact),
                                       ("unfolded", CGSize(width: 951, height: 669), .regular)] {
            for (font, type) in [("default", DynamicTypeSize.large), ("AX5", .accessibility5)] {
                let root = NavigationStack { RecapView(conversation: c, playback: nil, focus: .init(segmentID: 1, startMilliseconds: 1_794_000_000_000)) }
                    .environment(\.dynamicTypeSize, type).environment(\.horizontalSizeClass, sizeClass)
                    .preferredColorScheme(.dark)
                try await LiveAccessibility.host(root, size: size, sizeClass: sizeClass == .regular ? .regular : .compact) { view in
                    try await Task.sleep(for: .milliseconds(500))
                    let first = try line(in: view, text: lines[0].text)
                    XCTAssertEqual(first.label, TranscriptTimestamp.label(for: lines[0], in: c)! + ", " + lines[0].text)
                    XCTAssertTrue(first.object.accessibilityActivate())
                    try await Task.sleep(for: .milliseconds(350))
                    XCTAssertEqual(try line(in: view, text: lines[0].text).object.accessibilityHint, "Pauses audio")
                    XCTAssertTrue(try line(in: view, text: lines[0].text).object.accessibilityActivate())
                    try await Task.sleep(for: .milliseconds(200))
                    XCTAssertEqual(try line(in: view, text: lines[0].text).object.accessibilityHint, "Resumes audio")
                    XCTAssertTrue(try line(in: view, text: lines[0].text).object.accessibilityActivate())
                    try await Task.sleep(for: .milliseconds(800))
                    // Use the app's transcript tap and ScrollViewReader path, including switching lines.
                    XCTAssertTrue(try line(in: view, text: lines.last!.text).object.accessibilityActivate())
                    try await Task.sleep(for: .milliseconds(800))
                    XCTAssertEqual(try line(in: view, text: lines.last!.text).object.accessibilityHint, "Pauses audio")
                    let lastFrame = try line(in: view, text: lines.last!.text).object.accessibilityFrame
                    XCTAssertTrue(view.window!.bounds.intersects(lastFrame), "the transcript reached its last line after scrolling")
                    let pause = try XCTUnwrap(LiveAccessibility.elements(in: view).first { $0.label == "Pause audio" })
                    let frame = pause.object.accessibilityFrame
                    XCTAssertGreaterThanOrEqual(frame.width, 43.5)
                    XCTAssertGreaterThanOrEqual(frame.height, 43.5)
                    XCTAssertTrue(view.window!.bounds.contains(frame), "pause is on screen after scrolling: \(frame)")
                    let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("TS1-shots")
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    let name = "\(pose)-\(font)"
                    let image = UIGraphicsImageRenderer(size: view.bounds.size).image { _ in
                        XCTAssertTrue(view.drawHierarchy(in: view.bounds, afterScreenUpdates: true))
                    }
                    try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
                    try LiveAccessibility.elements(in: view).map { "\($0.label) | \($0.object.accessibilityHint ?? "") | \($0.object.accessibilityFrame)" }.joined(separator: "\n").write(to: folder.appendingPathComponent(name + ".txt"), atomically: true, encoding: .utf8)
                    if let button = pause.object as? UIControl {
                        let event: UIControl.Event = button.allControlEvents.contains(.primaryActionTriggered) ? .primaryActionTriggered : .touchUpInside
                        button.sendActions(for: event)
                    } else { XCTAssertTrue(pause.object.accessibilityActivate()) }
                    try await Task.sleep(for: .milliseconds(200))
                    XCTAssertTrue(LiveAccessibility.elements(in: view).contains { $0.label == "Play audio" })
                }
            }
        }
    }
}
