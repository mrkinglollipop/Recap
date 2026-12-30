import XCTest
import SwiftUI
import GRDB
@testable import Recap

final class RecapDeletionTests: ForgetTestCase {
    private func line(_ id: Int64, segment: Int64 = 1, start: Double, end: Double) -> TranscriptChunk {
        .init(id: id, segmentID: segment, start: start, end: end, text: "Line \(id)", audioPath: "")
    }

    func testRangeSelectionIncludesIntermediateLinesInEitherDirectionAndKeepsSegmentsSeparate() {
        let lines = [line(1, start: 1.001, end: 2.001), line(2, start: 3, end: 4),
                     line(3, segment: 2, start: 5, end: 6), line(4, segment: 2, start: 7, end: 8)]
        let selection = RecapLineSelection(anchor: 3, end: 1)
        XCTAssertEqual(selection.lines(in: lines).map(\.id), [1, 2, 3])
        XCTAssertEqual(selection.ranges(in: lines), [.init(segmentID: 1, start: 1001, end: 4000), .init(segmentID: 2, start: 5000, end: 6000)])
        XCTAssertEqual(selection.ranges(in: lines), RecapLineSelection(anchor: 1, end: 3).ranges(in: lines))
        XCTAssertTrue(RecapLineSelection(anchor: 99, end: 1).ranges(in: lines).isEmpty)
        XCTAssertEqual(RecapLineSelection(anchor: 5, end: 5).ranges(in: [line(5, start: 10, end: 10)]),
                       [.init(segmentID: 1, start: 10_000, end: 10_001)])
    }

    func testDeletingSelectedLinesRetainsOtherWordsAndQueuesTheNormalRebuild() async throws {
        let f = try ForgetFixture()
        let id = try f.conversation([("Keep the beginning", 1000, 2000), ("Delete the middle", 3000, 4000), ("Keep the end", 5000, 6000)])
        let before = try XCTUnwrap(f.repository.recapConversations().first)
        let middle = before.lines[1].id
        let ranges = RecapLineSelection(anchor: middle, end: middle).ranges(in: before.lines)
        _ = try await f.forgetter().forget(ranges: ranges)
        let after = try XCTUnwrap(f.repository.recapConversations().first)
        XCTAssertEqual(after.lines.map(\.text), ["Keep the beginning", "Keep the end"])
        XCTAssertFalse(try f.desired(id).isEmpty, "The normal processing path rebuilds the remaining recap")
    }

    func testDeletingTheWholeRecordingDoesNotReturnAsAnEmptyAudioCard() async throws {
        let f = try ForgetFixture()
        try f.conversation([("Delete this recording", 1000, 6000)])
        try f.write { try $0.execute(sql: "UPDATE segment SET start_time=1,end_time=6,audio_path='removed-audio' WHERE id=1") }
        let card = try XCTUnwrap(f.repository.recapConversations().first)
        let engine = f.forgetter()
        _ = try await engine.forget(ranges: try engine.ranges(start: card.startMilliseconds, end: card.endMilliseconds))
        XCTAssertTrue(try f.repository.recapConversations().isEmpty)
    }

    func testAudioOutsideADeletedRangeSurvivesWithDistinctCards() async throws {
        let f = try ForgetFixture()
        try f.write { db in
            try db.execute(sql: "INSERT INTO segment(id,uid,start_time,end_time,audio_path) VALUES(1,'dl1-audio',0,600,'remaining-audio')")
            try db.execute(sql: "INSERT INTO forgotten_range(segment_id,start_time,end_time,chosen_start,chosen_end,local_audio) VALUES(1,10000,590000,10000,590000,'none')")
        }
        try f.write { db in
            // FIX1: retained audio becomes a card only when it has words.
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(1,0,10,'Beginning','test'),(1,590,600,'End','test')")
        }
        let cards = try f.repository.recapConversations()
        XCTAssertEqual(cards.map(\.startMilliseconds), [0, 590_000])
        XCTAssertEqual(cards.map(\.endMilliseconds), [10_000, 600_000])
        XCTAssertEqual(Set(cards.map(\.id)).count, 2)
    }

    @MainActor private final class NoTimer: TranscriptCatchUpScheduling {
        func after(_ seconds: TimeInterval, _ action: @escaping @MainActor () -> Void) -> () -> Void { {} }
    }
    @MainActor func testProductionDeleteActionRefreshesHomeAfterRemovingARecording() async throws {
        let f = try ForgetFixture()
        try f.conversation([("Delete from Home", 1000, 6000)])
        let coordinator = TranscriptionCoordinator(repository: f.repository, storage: f.storage) { throw TranscriptionError.unavailable }
        let model = TranscriptsModel(storage: f.storage, repository: f.repository, coordinator: coordinator,
                                     isActive: { false }, scheduler: NoTimer())
        let card = try XCTUnwrap(f.repository.recapConversations().first)
        try await model.deleteRecap(card)
        for _ in 0..<100 {
            if !model.isDraining && model.updatedAt != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertFalse(model.isDraining)
        XCTAssertNotNil(model.updatedAt)
        XCTAssertTrue(model.conversations.isEmpty)
        XCTAssertTrue(try f.repository.recapConversations().isEmpty)
    }

    @MainActor private final class Deletions {
        var ranges: [[ForgetRange]] = []
    }
    @MainActor private func choose(_ label: String, in view: UIView) async throws {
        let node = try XCTUnwrap(LiveAccessibility.elements(in: view.window ?? view).first { $0.label == label && $0.isButton }, label)
        if let button = node.object as? UIControl {
            let event: UIControl.Event = button.allControlEvents.contains(.primaryActionTriggered) ? .primaryActionTriggered : .touchUpInside
            button.sendActions(for: event)
        } else {
            XCTAssertTrue(node.object.accessibilityActivate(), "\(label): \(type(of: node.object))")
        }
        try await Task.sleep(for: .milliseconds(400))
    }
    /// Waits for the confirmation to finish presenting. On Xcode Cloud the host scene stays foregroundInactive, and
    /// #702 found the alert still in transition 400 ms after the tap. The test disables UIView animations so the
    /// transition does not wait for an animation the inactive scene may not run.
    @MainActor private func awaitConfirmation(_ title: String, in view: UIView) async throws {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            let presenting = view.window?.rootViewController?.presentedViewController
            if presenting?.isBeingPresented != true && confirmationLabels(view).contains(title) { return }
            try await Task.sleep(for: .milliseconds(100))
        }
    }
    /// What VoiceOver can reach once a confirmation is up: the host window, the presented alert's own view, and any
    /// visible window above the normal level. iOS 27.3 no longer puts a SwiftUI alert inside the presenting window's
    /// tree (20261189: Cancel and Delete were missing from it in every pose), so reading only that window misses it.
    /// The app's own window (normal level) is left out, so its controls cannot stand in for the alert's.
    @MainActor private func confirmationLabels(_ view: UIView) -> [String] {
        func alert(in controller: UIViewController?) -> UIAlertController? {
            guard let controller else { return nil }
            if let found = controller as? UIAlertController { return found }
            if let found = alert(in: controller.presentedViewController) { return found }
            for child in controller.children { if let found = alert(in: child) { return found } }
            return nil
        }
        var roots: [NSObject] = [view.window ?? view]
        if let presented = alert(in: view.window?.rootViewController), let alertView = presented.viewIfLoaded { roots.append(alertView) }
        roots += (view.window?.windowScene?.windows ?? []).filter { !$0.isHidden && $0 !== view.window && $0.windowLevel > .normal }
        // On Xcode Cloud the host scene stays foregroundInactive, so UIKit may not build accessibility nodes for a
        // presented alert. In #710 the alert was already fully presented without them; its title and buttons also serve
        // as proof of confirmation. On a Mac where the nodes are present, the accessibility read finds them.
        var alertLabels: [String] = []
        if let shown = alert(in: view.window?.rootViewController), !shown.isBeingPresented {
            if let title = shown.title { alertLabels.append(title) }
            alertLabels += shown.actions.compactMap(\.title)
        }
        return roots.flatMap { LiveAccessibility.elements(in: $0).map(\.label) } + alertLabels
    }
    /// For a failure message: each controller presented from the host window and how far its presentation got (view
    /// loaded, in a window, being presented), with an alert's title and actions. On Xcode Cloud (pass 20261204, host
    /// scene foregroundInactive) the alert controller was presented but no node of its view was in the read; this says
    /// whether its view never reached the window or was there without accessibility nodes. Information only.
    @MainActor private func alertDiagnostics(_ view: UIView) -> String {
        var next = view.window?.rootViewController?.presentedViewController
        var parts: [String] = []
        while let controller = next {
            let alert = controller as? UIAlertController
            parts.append("\(type(of: controller)) loaded=\(controller.isViewLoaded) inWindow=\(controller.viewIfLoaded?.window != nil) "
                + "beingPresented=\(controller.isBeingPresented) title=\(alert?.title ?? "-") actions=\(alert?.actions.compactMap(\.title) ?? [])")
            next = controller.presentedViewController
        }
        return parts.isEmpty ? "no presented controller" : parts.joined(separator: " > ")
    }
    @MainActor private func capture(_ view: UIView, name: String) throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("DL1-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let surface = view.window ?? view
        let image = UIGraphicsImageRenderer(size: surface.bounds.size).image { _ in
            XCTAssertTrue(surface.drawHierarchy(in: surface.bounds, afterScreenUpdates: true))
        }
        try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
        try LiveAccessibility.elements(in: surface).map { "\($0.description) frame=\($0.object.accessibilityFrame)" }
            .joined(separator: "\n").write(to: folder.appendingPathComponent(name + "-tree.txt"), atomically: true, encoding: .utf8)
    }

    // Alert taps belong to RecapDeletionUITests; UIKit does not implement hosted AX activation for them.
    @MainActor func testHomeConfirmationRendersCancelAndDeleteInBothPosesAndTextSizes() async throws {
        let animated = UIView.areAnimationsEnabled
        UIView.setAnimationsEnabled(false)
        defer { UIView.setAnimationsEnabled(animated) }
        let previous = UserDefaults.standard.object(forKey: "RecapSampleOpen")
        UserDefaults.standard.removeObject(forKey: "RecapSampleOpen")
        defer { if let previous { UserDefaults.standard.set(previous, forKey: "RecapSampleOpen") } }
        // HOM3: today, so the row sits in the first day section at the largest text size too.
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let card = RecapConversation(id: "dl1-home", startMilliseconds: now - 5000, endMilliseconds: now,
                                     lines: [line(1, start: 1, end: 6)], aiTitle: "Deck plans")
        for (pose, size, width) in [("folded", CGSize(width: 466, height: 678), UIUserInterfaceSizeClass.compact),
                                    ("unfolded", CGSize(width: 951, height: 669), .regular)] {
            for (font, type) in [("default", DynamicTypeSize.large), ("largest", .accessibility5)] {
                var deleted: [String] = []
                let root = RecapsList(conversations: [card], updatedAt: nil, playback: nil, sample: true,
                                      onDelete: { target, ranges in XCTAssertNil(ranges); deleted.append(target.id) })
                    .environment(\.dynamicTypeSize, type).preferredColorScheme(.dark)
                try await LiveAccessibility.host(root, size: size, sizeClass: width) { view in
                    try await Task.sleep(for: .milliseconds(500))
                    @MainActor func requestDelete() throws {
                        let node = try XCTUnwrap(LiveAccessibility.elements(in: view).first { $0.label == card.accessibilityLabel })
                        let action = try XCTUnwrap(node.object.accessibilityCustomActions?.first { $0.name == "Delete" })
                        XCTAssertTrue(try XCTUnwrap(action.actionHandler)(action))
                    }
                    try requestDelete()
                    try await awaitConfirmation("Delete recording?", in: view)
                    try capture(view, name: "recording-confirm-\(pose)-\(font)")
                    let labels = confirmationLabels(view), scene = LiveAccessibility.sceneDiagnostics(view), alert = alertDiagnostics(view)
                    XCTAssertTrue(labels.contains("Delete recording?"), "the confirmation is up: \(labels) || \(scene) || \(alert)")
                    XCTAssertTrue(labels.contains("Cancel"), "\(pose)-\(font): \(labels)")
                    XCTAssertTrue(labels.contains("Delete"), "\(pose)-\(font): \(labels)")
                    XCTAssertTrue(deleted.isEmpty)
                }
            }
        }
    }

    @MainActor func testSelectionAndConfirmationRenderInBothPosesAndTextSizes() async throws {
        let animated = UIView.areAnimationsEnabled
        UIView.setAnimationsEnabled(false)
        defer { UIView.setAnimationsEnabled(animated) }
        let lines = [line(1, start: 1, end: 2), line(2, start: 3, end: 4), line(3, start: 5, end: 6)]
        let card = RecapConversation(id: "dl1", startMilliseconds: 1000, endMilliseconds: 6000, lines: lines, aiTitle: "Deck plans")
        for (pose, size, width) in [("folded", CGSize(width: 466, height: 678), UIUserInterfaceSizeClass.compact),
                                    ("unfolded", CGSize(width: 951, height: 669), .regular)] {
            for (font, type) in [("default", DynamicTypeSize.large), ("largest", .accessibility5)] {
                let deleted = Deletions()
                let root = NavigationStack {
                    RecapView(conversation: card, playback: nil, focus: .init(segmentID: 1, startMilliseconds: 1000),
                              onDelete: { deleted.ranges.append($0) })
                }.environment(\.dynamicTypeSize, type).preferredColorScheme(.dark)
                try await LiveAccessibility.host(root, size: size, sizeClass: width) { view in
                    try await Task.sleep(for: .milliseconds(500))
                    // Native More-menu taps are covered by RecapDeletionUITests. In a hosted
                    // window UIKit does not present UIMenu from accessibilityActivate.
                    let first = try XCTUnwrap(LiveAccessibility.elements(in: view).first {
                        $0.isButton && $0.label == TranscriptTimestamp.label(for: lines[0], in: card)! + ", Line 1"
                    })
                    let select = try XCTUnwrap(first.object.accessibilityCustomActions?.first { $0.name == "Select Lines" })
                    XCTAssertTrue(try XCTUnwrap(select.actionHandler)(select))
                    try await Task.sleep(for: .milliseconds(400))
                    try await choose(TranscriptTimestamp.label(for: lines[2], in: card)! + ", Line 3", in: view)
                    let selected = LiveAccessibility.elements(in: view).filter { $0.isSelected && $0.label.contains("Line") }
                    XCTAssertEqual(selected.count, 3)
                    try capture(view, name: "selection-\(pose)-\(font)")
                    try await choose("Delete selected lines", in: view)
                    try await awaitConfirmation("Delete 3 lines?", in: view)
                    try capture(view, name: "confirm-\(pose)-\(font)")
                    let labels = confirmationLabels(view), scene = LiveAccessibility.sceneDiagnostics(view), alert = alertDiagnostics(view)
                    XCTAssertTrue(labels.contains("Delete 3 lines?"), "the confirmation is up: \(labels) || \(scene) || \(alert)")
                    XCTAssertTrue(labels.contains("Cancel"), "\(pose)-\(font): \(labels)")
                    XCTAssertTrue(labels.contains("Delete"), "\(pose)-\(font): \(labels)")
                    XCTAssertTrue(deleted.ranges.isEmpty)
                }
            }
        }
    }
}
