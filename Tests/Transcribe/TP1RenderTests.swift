import XCTest
import SwiftUI
@testable import Recap

@MainActor final class TP1RenderTests: XCTestCase {
    func testProgressHomeAndDetailFoldedUnfoldedAndLargestType() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("TP1-shots")
        try FileManager.default.createDirectory(at: root,withIntermediateDirectories: true)
        let start: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
        let conversation = RecapConversation(id: "audio-1",startMilliseconds: start,endMilliseconds: start + 600_000,lines: [], aiTitle: "A recording being transcribed")
        let imported = RecapConversation(id: "import-2",startMilliseconds: start + 700_000,endMilliseconds: start + 1_000_000,lines: [],importID: 2, aiTitle: "Added recording")
        let value = TranscriptionProgress(completed: 240,total: 600,remainingSeconds: 120)
        let values: [SegmentTranscriptionProgress] = [
            .init(segmentID: 1,importID: nil,start: start,end: start + 600_000,progress: value,pending: true),
            .init(segmentID: 2,importID: 2,start: start + 700_000,end: start + 1_000_000,progress: .init(completed: 0,total: 300),pending: true)]
        for (pose,size,sizeClass) in [("folded",CGSize(width:466,height:678),UserInterfaceSizeClass.compact),("unfolded",CGSize(width:951,height:669),.regular)] {
            for (typeName,type) in [("default",DynamicTypeSize.large),("largest",.accessibility5)] {
                let home = RecapsList(conversations: [conversation,imported],updatedAt: nil,playback: nil,sample: true,
                                      transcriptionProgress: values,overallTranscription: .combined(values.map(\.progress)),needsPairing: false)
                try await capture(home,root: root,name: "home-\(pose)-\(typeName)",size: size,sizeClass: sizeClass,type: type,expected: imported.accessibilityLabel)
                let detail = NavigationStack { RecapView(conversation: conversation,playback: nil,transcriptionProgress: value) }
                try await capture(detail,root: root,name: "detail-\(pose)-\(typeName)",size: size,sizeClass: sizeClass,type: type,expected: "Transcribing")
            }
        }
    }
    func testPausedProgressKeepsCheckpointAndHidesETA() async throws {
        let value = TranscriptionProgress(completed: 240,total: 600,remainingSeconds: 120)
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("TP1-shots")
        try FileManager.default.createDirectory(at: root,withIntermediateDirectories: true)
        for (pose,size,sizeClass) in [("folded",CGSize(width:466,height:678),UserInterfaceSizeClass.compact),("unfolded",CGSize(width:951,height:669),.regular)] {
            let name = "paused-" + pose
            try await capture(TranscriptionProgressView(progress: value,isPaused: true).padding(24),root: root,name: name,size: size,sizeClass: sizeClass,type: .large,expected: "Transcription paused")
            let tree = try String(contentsOf: root.appendingPathComponent(name + ".json"),encoding: .utf8)
            XCTAssertTrue(tree.contains("40%"))
            XCTAssertFalse(tree.contains("min left"),"Paused audio retains its checkpoint but cannot promise a remaining time")
        }
    }
    private func capture<V: View>(_ view: V,root: URL,name: String,size: CGSize,sizeClass: UserInterfaceSizeClass,type: DynamicTypeSize,expected: String) async throws {
        let content = view.environment(\.horizontalSizeClass,sizeClass).environment(\.dynamicTypeSize,type).preferredColorScheme(.dark)
        try await LiveAccessibility.host(content,size: size,sizeClass: sizeClass == .regular ? .regular : .compact) { view in
            try await Task.sleep(for: .milliseconds(500))
            var nodes = LiveAccessibility.elements(in: view)
            if let target = nodes.first(where: { $0.label == expected }) {
                let rect = view.convert(target.object.accessibilityFrame,from: nil)
                if rect.maxY > view.bounds.maxY || rect.minY < 0 {
                    func scrolls(_ view: UIView) -> [UIScrollView] {
                        (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap(scrolls)
                    }
                    if let scroll = scrolls(view).max(by: { $0.contentSize.height < $1.contentSize.height }) {
                        scroll.scrollRectToVisible(scroll.convert(target.object.accessibilityFrame,from: nil).insetBy(dx: 0,dy: -12),animated: false)
                        try await Task.sleep(for: .milliseconds(300))
                        nodes = LiveAccessibility.elements(in: view)
                    }
                }
            }
            let progress = nodes.filter { $0.label == expected }
            XCTAssertFalse(progress.isEmpty,"\(name) must expose its progress to VoiceOver")
            XCTAssertTrue(progress.contains { $0.object.accessibilityValue?.contains("%") == true })
            for node in progress {
                let frame = view.convert(node.object.accessibilityFrame,from: nil)
                XCTAssertGreaterThan(frame.width,0)
                XCTAssertGreaterThan(frame.height,0)
                XCTAssertGreaterThanOrEqual(frame.minX,-1)
                XCTAssertLessThanOrEqual(frame.maxX,view.bounds.width + 1)
            }
            let image = UIGraphicsImageRenderer(size: view.bounds.size).image { _ in
                XCTAssertTrue(view.drawHierarchy(in: view.bounds,afterScreenUpdates: true))
            }
            try XCTUnwrap(image.pngData()).write(to: root.appendingPathComponent(name + ".png"))
            let geometry: [[String: Any]] = nodes.map { node in
                let f = node.object.accessibilityFrame
                return ["label":node.label,"value":node.object.accessibilityValue ?? "","frame":[f.minX,f.minY,f.width,f.height]]
            }
            try JSONSerialization.data(withJSONObject: LiveAccessibility.jsonSafe(geometry), options: [.prettyPrinted,.sortedKeys]).write(to: root.appendingPathComponent(name + ".json"))
        }
    }
}
