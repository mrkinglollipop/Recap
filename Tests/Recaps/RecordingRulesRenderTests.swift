import XCTest
import SwiftUI
@testable import Recap

/// SCH: the Recording rules screens hosted in a live UIKit window at the Duo's folded (466 × 678) and unfolded
/// (951 × 669) sizes, at default and the largest Dynamic Type. Each capture writes a PNG and the live
/// accessibility tree to SCH-shots/, and the test reads the tree back for the controls the owner needs.
/// RUL-B: the list and editor checks moved to RULBRenderTests with the new screens.
@MainActor final class RecordingRulesRenderTests: XCTestCase {
    private func waitForLayout() async throws { try await Task.sleep(for: .milliseconds(450)) }
    private func scrolls(_ view: UIView) -> [UIScrollView] {
        (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap { scrolls($0) }
    }
    private func capture(_ view: UIView, name: String) throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("SCH-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let image = UIGraphicsImageRenderer(size: view.bounds.size).image { _ in
            XCTAssertTrue(view.drawHierarchy(in: view.bounds, afterScreenUpdates: true))
        }
        try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
        try LiveAccessibility.elements(in: view)
            .map { "\($0.description) value=\($0.object.accessibilityValue ?? "") frame=\($0.object.accessibilityFrame)" }
            .joined(separator: "\n").write(to: folder.appendingPathComponent(name + "-tree.txt"), atomically: true, encoding: .utf8)
    }
    /// Scrolls the first long list down until `label` is in the live tree.
    private func reveal(_ label: String, in view: UIView) async throws {
        for _ in 0..<20 {
            if LiveAccessibility.elements(in: view).contains(where: { $0.label == label }) { return }
            for scroll in scrolls(view) where scroll.contentSize.height > scroll.bounds.height {
                let bottom = max(0, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
                scroll.setContentOffset(CGPoint(x: 0, y: min(bottom, scroll.contentOffset.y + scroll.bounds.height * 0.6)), animated: false)
            }
            try await waitForLayout()
        }
    }
    private func node(_ label: String, in view: UIView, file: StaticString = #filePath, line: UInt = #line) throws -> LiveAccessibility.Node {
        try XCTUnwrap(LiveAccessibility.elements(in: view).first { $0.label == label }, "\(label) missing", file: file, line: line)
    }

    private static let poses: [(String, CGSize, UserInterfaceSizeClass)] = [
        ("folded", CGSize(width: 466, height: 678), .compact), ("unfolded", CGSize(width: 951, height: 669), .regular)]
    private static let types: [(String, DynamicTypeSize)] = [("default", .large), ("largest", .accessibility5)]

    private func sampleStore() -> RecordingRuleStore {
        let store = RecordingRuleStore(defaults: UserDefaults(suiteName: "SCHRender.\(UUID().uuidString)")!)
        store.save(RecordingRule(effect: .recordOnly, condition: .time(TimeWindowRule(weekdays: Set(2...6), start: 540, end: 1020))))
        store.save(RecordingRule(effect: .dontRecord, condition: .place(PlaceRule(name: "Home", latitude: 40.75, longitude: -73.98, radius: 200))))
        store.save(RecordingRule(effect: .dontRecord, condition: .calendar(CalendarRule(calendarIDs: ["doc"], calendarTitles: ["Doctor"], titleWord: "", leadMinutes: 5, tailMinutes: 5))))
        store.save(RecordingRule(enabled: false, effect: .recordOnly, condition: .calendar(CalendarRule(calendarIDs: [], calendarTitles: [], titleWord: "Meeting", leadMinutes: 5, tailMinutes: 5))))
        return store
    }

    private func host<V: View>(_ view: V, _ size: CGSize, _ sizeClass: UserInterfaceSizeClass, _ type: DynamicTypeSize,
                               body: (UIView) async throws -> Void) async throws {
        let root = view.environment(\.dynamicTypeSize, type).environment(\.horizontalSizeClass, sizeClass).preferredColorScheme(.dark)
        try await LiveAccessibility.host(root, size: size, sizeClass: sizeClass == .regular ? .regular : .compact) { view in
            try await waitForLayout(); try await body(view)
        }
    }

    // The rules list and editors moved to RUL-B's Shortcuts-style screens; RULBRenderTests covers them.

    func testSettingsRowAndPausedByRuleSheet() async throws {
        let saved = UserDefaults.standard.data(forKey: RecordingRuleStore.key)
        defer { if let saved { UserDefaults.standard.set(saved, forKey: RecordingRuleStore.key) } else { UserDefaults.standard.removeObject(forKey: RecordingRuleStore.key) } }
        for (pose, size, sizeClass) in Self.poses {
            for (font, type) in Self.types {
                let base = "\(pose)-\(font)"
                try await host(NavigationStack { List { RecordingRulesSettingsSection(store: sampleStore()) } }, size, sizeClass, type) { view in
                    try capture(view, name: "settings-row-" + base)
                    XCTAssertTrue(try node("Routines, 3 on", in: view).isButton)
                }
                let now = RecordingRuleController.millis(Date(timeIntervalSince1970: 1_800_000_000))
                for (reason, name) in [(RulePauseReason.at("Home"), "home"), (.until(Date(timeIntervalSince1970: 1_800_000_000 + 3 * 3600)), "until")] {
                    let model = PendantStatusModel(state: "Capturing", connected: true, battery: 82, lastPacket: now - 60_000, storageStatus: "Nothing waiting",
                                                   warning: nil, pause: .pausedUntilResumed, pauseLength: .oneHour, pauseOutcome: nil, now: now, ruleReason: reason)
                    try await host(NavigationStack { PendantStatus(model: model) }, size, sizeClass, type) { view in
                        try capture(view, name: "paused-\(name)-" + base)
                        let header = LiveAccessibility.elements(in: view).map(\.label).joined(separator: " | ")
                        XCTAssertTrue(header.contains(name == "home" ? "Home" : "Until"), header)
                        XCTAssertFalse(header.contains("Until you resume"), header)
                        try await reveal("Resume Now", in: view)
                        XCTAssertNotNil(try node("Resume Now", in: view))
                    }
                }
            }
        }
    }
}
