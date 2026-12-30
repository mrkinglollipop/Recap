import XCTest
import SwiftUI
@testable import Recap

/// Home's Today with audio queued and two talks still in progress. Renders the Duo folded and unfolded in light mode
/// to build/processing-shots for before-and-after comparison.
@MainActor final class ProcessingFoldRenderTests: XCTestCase {
    private struct Fixture {
        let cards: [RecapConversation]
        let progress: [SegmentTranscriptionProgress]
    }
    private func fixture(now: Date = .now) -> Fixture {
        let calendar = Calendar.current
        func at(_ hour: Int, _ minute: Int) -> Int64 {
            Int64(calendar.date(bySettingHour: hour, minute: minute, second: 0, of: now)!.timeIntervalSince1970 * 1000)
        }
        func lines(_ id: Int64, _ start: Int64, _ text: String) -> [TranscriptChunk] {
            [TranscriptChunk(id: id, segmentID: id, start: Double(start) / 1000, end: Double(start) / 1000 + 30, text: text, audioPath: "fixture")]
        }
        var finished = RecapConversation(id: "done-1", startMilliseconds: at(9, 5), endMilliseconds: at(9, 31),
                                         lines: lines(1, at(9, 5), "Countertop quotes."), conversationID: 1,
                                         aiTitle: "Countertop quotes with Dana",
                                         aiGist: "Dana compares quartz and butcher block. Quotes arrive on Friday.")
        finished.placeName = nil
        var first = RecapConversation(id: "open-2", startMilliseconds: at(10, 12), endMilliseconds: at(10, 58),
                                      lines: lines(2, at(10, 12), "Talking through the week."), conversationID: 2)
        first.isOpen = true
        var second = RecapConversation(id: "open-3", startMilliseconds: at(11, 20), endMilliseconds: at(12, 26),
                                       lines: lines(3, at(11, 20), "Still talking."), conversationID: 3)
        second.isOpen = true
        var progress: [SegmentTranscriptionProgress] = [
            .init(segmentID: 2, importID: nil, start: first.startMilliseconds, end: first.endMilliseconds,
                  progress: .init(completed: 40, total: 100), pending: true),
            .init(segmentID: 3, importID: nil, start: second.startMilliseconds, end: second.endMilliseconds,
                  progress: .init(completed: 12, total: 100), pending: true)
        ]
        // Fourteen queued recordings that no row holds yet, earlier in the morning.
        for index in 0..<14 {
            let start = at(7, 0) + Int64(index) * 240_000
            progress.append(.init(segmentID: 100 + Int64(index), importID: nil, start: start, end: start + 180_000,
                                  progress: .init(completed: 0, total: 100), pending: true))
        }
        return Fixture(cards: [second, first, finished], progress: progress)
    }

    func testTodayWhileProcessingFoldedAndUnfolded() async throws {
        let restoreLaunch = LiveAccessibility.suspendSampleLaunchRequests()
        defer { restoreLaunch() }
        let restoreSidebar = LiveAccessibility.showSidebar()
        defer { restoreSidebar() }
        let data = fixture()
        for (pose, size, widthClass) in [("folded", CGSize(width: 466, height: 678), UserInterfaceSizeClass.compact),
                                         ("unfolded", CGSize(width: 951, height: 669), .regular)] {
            // before: the rows as they are today (no fold); folded: the one Processing row; open: after a tap on it.
            for (state, folds, open) in [("before", false, false), ("folded", true, false), ("open", true, true)] {
                let home = RecapsList(conversations: data.cards, updatedAt: .now, playback: nil, sample: true,
                                      transcriptionProgress: data.progress,
                                      overallTranscription: .combined(data.progress.map(\.progress)), transcriptionBusy: false,
                                      transcriptionWaitReason: "On Recap server.",
                                      transcriptionAudioTime: "Audio from Nov 27, 2026 at 12:26 PM", needsPairing: false,
                                      dayPage: DaySample.source(data.cards), foldsProcessing: folds, initialProcessingOpen: open)
                try await capture(home, name: "\(state)-\(pose)", size: size, widthClass: widthClass) { nodes in
                    let tree = nodes.map(\.description).joined(separator: "\n")
                    XCTAssertTrue(nodes.contains { $0.label.hasPrefix("Countertop quotes with Dana") }, "the finished conversation shows: \(tree)")
                    let row = nodes.first { $0.label == "Processing" && $0.isButton }
                    let inProgress = nodes.filter { $0.label.hasPrefix("In progress") }
                    if folds {
                        let value = try XCTUnwrap(row, tree).object.accessibilityValue ?? ""
                        XCTAssertTrue(value.hasPrefix("3 items"), value)
                        XCTAssertEqual(inProgress.count, open ? 2 : 0, tree)
                        XCTAssertEqual(nodes.contains { $0.label == "Transcription waiting" }, open, tree)
                    } else {
                        XCTAssertNil(row, tree)
                        XCTAssertEqual(inProgress.count, 2, tree)
                    }
                }
            }
        }
    }

    private func capture<V: View>(_ view: V, name: String, size: CGSize, widthClass: UserInterfaceSizeClass,
                                  check: ([LiveAccessibility.Node]) throws -> Void) async throws {
        LiveAccessibility.enable()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.traitOverrides.horizontalSizeClass = widthClass == .regular ? .regular : .compact
        window.overrideUserInterfaceStyle = .light
        let root = view.environment(\.horizontalSizeClass, widthClass).environment(\.colorScheme, .light)
            .environment(\.locale, Locale(identifier: "en_US")).preferredColorScheme(.light)
            .frame(width: size.width, height: size.height)
        let host = UIHostingController(rootView: root); host.safeAreaRegions = []
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        host.view.frame = window.bounds; host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(600))
        host.view.layoutIfNeeded()
        let nodes = LiveAccessibility.elements(in: host.view)
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("build/processing-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            XCTAssertTrue(host.view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true))
        }
        try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
        try check(nodes)
    }
}
