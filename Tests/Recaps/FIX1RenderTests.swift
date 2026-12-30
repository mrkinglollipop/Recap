import XCTest
import SwiftUI
@testable import Recap

@MainActor final class FIX1RenderTests: XCTestCase {
    func testHomePendingAudioHasProgressAndNoEmptyCards() async throws {
        let start: Int64 = 1794578640000
        let pending = SegmentTranscriptionProgress(segmentID: 1, importID: nil, start: start, end: start + 600_000,
            progress: .init(completed: 300, total: 600, remainingSeconds: 120), pending: true)
        for (pose, size, sizeClass) in [("folded", CGSize(width: 466, height: 678), UserInterfaceSizeClass.compact),
                                       ("unfolded", CGSize(width: 951, height: 669), .regular)] {
            for (typeName, type) in [("default", DynamicTypeSize.large), ("largest", .accessibility5)] {
                let home = RecapsList(conversations: [], updatedAt: nil, playback: nil, sample: true,
                    transcriptionProgress: [pending], overallTranscription: pending.progress,
                    transcriptionAudioTime: "Audio from 9:04 AM", needsPairing: false)
                try await capture(home, name: "pending-\(pose)-\(typeName)", size: size, sizeClass: sizeClass, type: type) { nodes in
                    // BAT1's pending-audio timeline intentionally replaces the empty card with
                    // the queued progress row: recorded audio is not an empty day.
                    XCTAssertFalse(nodes.contains { $0.label == "Nothing recorded yet today" })
                    XCTAssertFalse(nodes.contains { $0.label.contains("New conversation") })
                    let progress = try XCTUnwrap(nodes.first { $0.label == "Transcribing audio" })
                    XCTAssertTrue(progress.object.accessibilityValue?.contains("50%") == true)
                    XCTAssertTrue(progress.object.accessibilityValue?.contains("9:04 AM") == true)
                    XCTAssertTrue(progress.object.accessibilityValue?.contains("50%, about 2 min left") == true)
                }
            }
        }
    }
    func testHomeAndDetailWaitingReasonKeepProgressWithoutAnETA() async throws {
        let start: Int64 = 1794578640000
        let line = TranscriptChunk(id: 1, segmentID: 1, start: Double(start) / 1000, end: Double(start + 600_000) / 1000, text: "A real conversation with words.", audioPath: "fixture")
        let card = RecapConversation(id: "text-1", startMilliseconds: start, endMilliseconds: start + 600_000, lines: [line])
        let value = TranscriptionProgress(completed: 300, total: 600, remainingSeconds: 120)
        let reason = "Transcription will retry in about 15 min. Your draft is saved."
        let pending = SegmentTranscriptionProgress(segmentID: 1, importID: nil, start: start, end: start + 600_000, progress: value, pending: true)
        for (pose, size, sizeClass) in [("folded", CGSize(width: 466, height: 678), UserInterfaceSizeClass.compact),
                                       ("unfolded", CGSize(width: 951, height: 669), .regular)] {
            let home = RecapsList(conversations: [card], updatedAt: nil, playback: nil, sample: true,
                transcriptionProgress: [pending], overallTranscription: value, transcriptionBusy: false,
                transcriptionWaitReason: reason, transcriptionAudioTime: "Audio from 9:04 AM", needsPairing: false)
            try await capture(home, name: "waiting-\(pose)", size: size, sizeClass: sizeClass, type: .large) { nodes in
                // HOM3: progress shows once, in the conversation's own row; no queued row when every pending part is listed.
                let progress = try XCTUnwrap(nodes.first { $0.isButton && $0.label.hasPrefix(card.accessibilityLabel) }, nodes.map(\.description).joined(separator: "\n"))
                XCTAssertTrue(progress.object.accessibilityValue?.contains(reason) == true)
                XCTAssertFalse(nodes.contains { $0.label == "Transcription waiting" })
                XCTAssertFalse(progress.object.accessibilityValue?.contains("2 min left") == true)
                XCTAssertFalse(nodes.contains { $0.label == "Transcription paused" })
            }
            let detail = NavigationStack {
                RecapView(conversation: card, playback: nil, transcriptionProgress: value, transcriptionPaused: true, transcriptionWaitReason: reason)
            }
            try await capture(detail, name: "detail-waiting-\(pose)", size: size, sizeClass: sizeClass, type: .large) { nodes in
                XCTAssertTrue(nodes.contains { $0.label == "Transcription waiting" && $0.object.accessibilityValue?.contains(reason) == true })
            }
        }
    }
    private func capture<V: View>(_ content: V, name: String, size: CGSize, sizeClass: UserInterfaceSizeClass,
                                  type: DynamicTypeSize, check: ([LiveAccessibility.Node]) throws -> Void) async throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("build/fix1-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let view = content.environment(\.horizontalSizeClass, sizeClass).environment(\.dynamicTypeSize, type).preferredColorScheme(.dark)
        try await LiveAccessibility.host(view, size: size, sizeClass: sizeClass == .regular ? .regular : .compact) { host in
            try await Task.sleep(for: .milliseconds(500))
            let nodes = LiveAccessibility.elements(in: host)
            try check(nodes)
            let image = UIGraphicsImageRenderer(size: host.bounds.size).image { _ in
                XCTAssertTrue(host.drawHierarchy(in: host.bounds, afterScreenUpdates: true))
            }
            try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
            let geometry: [[String: Any]] = nodes.map { node in
                let f = host.convert(node.object.accessibilityFrame, from: nil)
                return ["label": node.label, "value": node.object.accessibilityValue ?? "", "frame": ["x": f.minX, "y": f.minY, "width": f.width, "height": f.height], "AXLabel": node.label, "AXValue": node.object.accessibilityValue ?? "", "role": node.isButton ? "AXButton" : "AXStaticText"]
            }
            try JSONSerialization.data(withJSONObject: LiveAccessibility.jsonSafe(geometry), options: [.prettyPrinted, .sortedKeys]).write(to: folder.appendingPathComponent(name + ".json"))
        }
    }
}

extension FIX1RenderTests {
    func testImportProgressAndListShowAudioTimeOrUnknownTime() async throws {
        let transcription = TranscriptsModel.shared
        let oldProgress = transcription.transcriptionProgress, oldBusy = transcription.busy
        defer { transcription.transcriptionProgress = oldProgress; transcription.busy = oldBusy }
        transcription.busy = true
        for unknown in [false, true] {
            let model = ImportsModel.fixture("added")
            let original = try XCTUnwrap(model.selected)
            let row = OutsideImport(id: original.id, uid: original.uid, start: original.start, duration: original.duration,
                                    timeKnown: !unknown, state: original.state, createdAt: original.createdAt, hasForgotten: false)
            model.selected = row; model.rows = [row]
            let value = TranscriptionProgress(completed: Double(row.duration) / 1000, total: Double(row.duration) / 500, remainingSeconds: 120)
            transcription.transcriptionProgress = [.init(segmentID: 700, importID: row.id, start: row.start, end: row.start + row.duration, progress: value, pending: true)]
            for (pose, size, sizeClass) in [("folded", CGSize(width: 466, height: 678), UserInterfaceSizeClass.compact),
                                           ("unfolded", CGSize(width: 951, height: 669), .regular)] {
                let timeName = unknown ? "unknown" : "known"
                model.screen = .added
                try await capture(ImportFlowView(model: model), name: "import-added-\(timeName)-\(pose)", size: size, sizeClass: sizeClass, type: .large) { nodes in
                    try checkImport(nodes, row: row, unknown: unknown)
                }
                model.screen = nil
                try await capture(NavigationStack { ImportsView(model: model, presentsFlow: false) }, name: "import-list-\(timeName)-\(pose)", size: size, sizeClass: sizeClass, type: .large) { nodes in
                    try checkImport(nodes, row: row, unknown: unknown)
                }
            }
        }
    }
    private func checkImport(_ nodes: [LiveAccessibility.Node], row: OutsideImport, unknown: Bool) throws {
        let progress = try XCTUnwrap(nodes.first { $0.label == "Transcribing" })
        let value = progress.object.accessibilityValue ?? ""
        XCTAssertTrue(value.contains("50%"))
        XCTAssertTrue(value.contains(unknown ? "Recording time unknown" : "Audio from \(row.heading)"))
        XCTAssertTrue(value.contains("About 2 min left"))
    }
}
