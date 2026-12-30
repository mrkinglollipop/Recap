import XCTest
import SwiftUI
@testable import Recap

/// RUL-D: the History screen and the rules list's History row, hosted in a live UIKit window at the Duo's folded
/// (466 × 678) and unfolded (951 × 669) sizes, at default and the largest Dynamic Type, in light and dark. Each
/// capture writes a PNG and the accessibility tree to RULD-shots/, and the test reads the tree back.
@MainActor final class RecordingRuleHistoryRenderTests: XCTestCase {
    private func waitForLayout() async throws { try await Task.sleep(for: .milliseconds(450)) }
    private func scrolls(_ view: UIView) -> [UIScrollView] {
        (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap { scrolls($0) }
    }
    private func capture(_ view: UIView, name: String) throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("RULD-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let image = UIGraphicsImageRenderer(size: view.bounds.size).image { _ in
            XCTAssertTrue(view.drawHierarchy(in: view.bounds, afterScreenUpdates: true))
        }
        try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
        try LiveAccessibility.elements(in: view)
            .map { "\($0.description) value=\($0.object.accessibilityValue ?? "") frame=\($0.object.accessibilityFrame)" }
            .joined(separator: "\n").write(to: folder.appendingPathComponent(name + "-tree.txt"), atomically: true, encoding: .utf8)
    }
    private func reveal(_ label: String, in view: UIView) async throws {
        for _ in 0..<20 {
            if LiveAccessibility.elements(in: view).contains(where: { plain($0.label) == label }) { return }
            for scroll in scrolls(view) where scroll.contentSize.height > scroll.bounds.height {
                let bottom = max(0, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
                scroll.setContentOffset(CGPoint(x: 0, y: min(bottom, scroll.contentOffset.y + scroll.bounds.height * 0.6)), animated: false)
            }
            try await waitForLayout()
        }
    }
    private func node(_ label: String, in view: UIView, file: StaticString = #filePath, line: UInt = #line) throws -> LiveAccessibility.Node {
        try XCTUnwrap(LiveAccessibility.elements(in: view).first { plain($0.label) == label }, "\(label) missing", file: file, line: line)
    }
    private func plain(_ text: String) -> String { text.replacingOccurrences(of: "\u{202F}", with: " ") }
    private func plain(_ node: LiveAccessibility.Node) -> String { plain(node.label) }

    private static let poses: [(String, CGSize, UserInterfaceSizeClass)] = [
        ("folded", CGSize(width: 466, height: 678), .compact), ("unfolded", CGSize(width: 951, height: 669), .regular)]
    private static let types: [(String, DynamicTypeSize)] = [("default", .large), ("largest", .accessibility5)]
    private static let schemes: [(String, ColorScheme)] = [("light", .light), ("dark", .dark)]

    private static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(identifier: "America/New_York")!
        calendar.locale = Locale(identifier: "en_US"); return calendar
    }
    private static func at(_ day: Int, _ hour: Int, _ minute: Int) -> UInt64 {
        RecordingRuleController.millis(calendar.date(from: DateComponents(year: 2026, month: 11, day: day, hour: hour, minute: minute))!)
    }
    /// The mock's rows (docs/design/rul-mocks/7-history-*.png), oldest first so the log reads newest first.
    private func sampleLog() -> RuleFiringLog {
        let log = RuleFiringLog(defaults: UserDefaults(suiteName: "RULDRender.\(UUID().uuidString)")!)
        log.record(RuleFiring(time: Self.at(12, 17, 0), kind: .paused, what: "Paused", why: "9 AM–5 PM ended"))
        log.record(RuleFiring.skipped(.youResumed, why: "Arrived at Home", at: Self.at(12, 18, 20)))
        log.record(RuleFiring(time: Self.at(13, 7, 55), kind: .resumed, what: "Resumed", why: "Left Home"))
        log.record(RuleFiring(time: Self.at(13, 8, 41), kind: .keptPrivate, what: "Private", why: "Arrived at Office"))
        log.record(RuleFiring(time: Self.at(13, 8, 41), kind: .recording, what: "Recording, bookmarked", why: "Arrived at Office"))
        log.record(RuleFiring(time: Self.at(13, 8, 58), kind: .paused, what: "Paused", why: "Doctor event started"))
        return log
    }

    private func host<V: View>(_ view: V, _ size: CGSize, _ sizeClass: UserInterfaceSizeClass, _ type: DynamicTypeSize, _ scheme: ColorScheme,
                               body: (UIView) async throws -> Void) async throws {
        let root = view.environment(\.dynamicTypeSize, type).environment(\.horizontalSizeClass, sizeClass).preferredColorScheme(scheme)
        try await LiveAccessibility.host(root, size: size, sizeClass: sizeClass == .regular ? .regular : .compact) { view in
            try await waitForLayout(); try await body(view)
        }
    }

    func testHistoryScreenInBothPosesAtDefaultAndLargestTypeInLightAndDark() async throws {
        let log = sampleLog()
        let now = Self.calendar.date(from: DateComponents(year: 2026, month: 11, day: 13, hour: 12))!
        for (pose, size, sizeClass) in Self.poses {
            for (font, type) in Self.types {
                for (scheme, colors) in Self.schemes {
                    let base = "\(pose)-\(font)-\(scheme)"
                    try await host(NavigationStack { RecordingRulesHistoryView(log: log, now: now, calendar: Self.calendar) }, size, sizeClass, type, colors) { view in
                        try capture(view, name: "history-" + base)
                        XCTAssertNotNil(try node("Today", in: view))
                        let doctor = try node("Paused, Doctor event started, 8:58 AM", in: view)
                        XCTAssertGreaterThanOrEqual(doctor.object.accessibilityFrame.height, 44)
                        // Each row reads as one element: what happened, why, when.
                        try await reveal("Yesterday", in: view)
                        XCTAssertNotNil(try node("Yesterday", in: view))
                        try await reveal("Skipped: you resumed, Arrived at Home, 6:20 PM", in: view)
                        try await reveal("Delete All", in: view)
                        try capture(view, name: "history-end-" + base)
                        let delete = try node("Delete All", in: view)
                        XCTAssertTrue(delete.isButton)
                        XCTAssertGreaterThanOrEqual(delete.object.accessibilityFrame.height, 44)
                    }
                }
            }
        }
    }

    func testRoutinesShowHistoryOnlyOnceARuleHasFired() async throws {
        let store = RecordingRuleStore(defaults: UserDefaults(suiteName: "RULDList.\(UUID().uuidString)")!)
        store.save(RecordingRule(effect: .dontRecord, condition: .place(PlaceRule(name: "Home", latitude: 40.75, longitude: -73.98, radius: 200))))
        let log = sampleLog()
        for (pose, size, sizeClass) in Self.poses {
            for (font, type) in Self.types {
                for (scheme, colors) in Self.schemes {
                    let base = "\(pose)-\(font)-\(scheme)"
                    let list = ScrollView { VStack {
                        Text("Home")
                        RoutinesHistoryLink(log: log, calendar: Self.calendar)
                    } }
                    try await host(NavigationStack { list.navigationTitle("Recording rules").navigationBarTitleDisplayMode(.inline) }, size, sizeClass, type, colors) { view in
                        try capture(view, name: "row-" + base)
                        let row = try XCTUnwrap(LiveAccessibility.elements(in: view).first { $0.label.hasPrefix("History") }, "History row missing")
                        XCTAssertTrue(row.isButton)
                        XCTAssertGreaterThanOrEqual(row.object.accessibilityFrame.height, 44)
                        XCTAssertTrue(plain(row).contains("Paused 8:58 AM"), plain(row))
                    }
                }
            }
        }
        // Nothing has fired yet: no row, so an owner with no history sees the list as it was.
        let empty = RuleFiringLog(defaults: UserDefaults(suiteName: "RULDEmpty.\(UUID().uuidString)")!)
        try await host(NavigationStack { ScrollView { VStack { Text("Home"); RoutinesHistoryLink(log: empty, calendar: Self.calendar) } } },
                       Self.poses[0].1, .compact, .large, .light) { view in
            XCTAssertNotNil(try node("Home", in: view))
            XCTAssertFalse(LiveAccessibility.elements(in: view).contains { $0.label.hasPrefix("History") })
        }
    }
}
