import XCTest
import SwiftUI
@testable import Recap

@MainActor final class PlaceRuleAutomaticRenderTests: XCTestCase {
    private let poses: [(String, CGSize, UserInterfaceSizeClass)] = [
        ("folded", CGSize(width: 466, height: 678), .compact), ("unfolded", CGSize(width: 951, height: 669), .regular)]
    private let types: [(String, DynamicTypeSize)] = [("default", .large), ("largest", .accessibility5)]
    private func capture(_ view: UIView, _ name: String) throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("SCH2-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let image = UIGraphicsImageRenderer(size: view.bounds.size).image { _ in XCTAssertTrue(view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)) }
        try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
        try LiveAccessibility.elements(in: view).map { "\($0.description) value=\($0.object.accessibilityValue ?? "") frame=\($0.object.accessibilityFrame) disabled=\($0.traits.contains(.notEnabled))" }.joined(separator: "\n")
            .write(to: folder.appendingPathComponent(name + "-tree.txt"), atomically: true, encoding: .utf8)
    }
    private func nodes(_ view: UIView) -> [LiveAccessibility.Node] { LiveAccessibility.elements(in: view) }
    private func node(_ label: String, _ view: UIView) throws -> LiveAccessibility.Node {
        try XCTUnwrap(nodes(view).first { $0.label == label }, "Missing \(label)")
    }
    private func scrolls(_ view: UIView) -> [UIScrollView] { (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap { scrolls($0) } }
    private func reveal(_ label: String, _ view: UIView) async throws {
        for _ in 0..<16 {
            if nodes(view).contains(where: { $0.label == label }) { return }
            for scroll in scrolls(view) where scroll.contentSize.height > scroll.bounds.height {
                let bottom = max(0, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
                scroll.setContentOffset(CGPoint(x: 0, y: min(bottom, scroll.contentOffset.y + scroll.bounds.height * 0.5)), animated: false)
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        XCTFail("Could not reveal \(label)")
    }
    func testNewSheetSearchAndCurrentLocationEnableSaveWithNamedPinAtBothSizesAndTypeExtremes() async throws {
        for (pose, size, sizeClass) in poses {
            for (font, type) in types {
                for path in ["search", "current", "map"] {
                    let fake = FakePlaceLookup()
                    let model = PlaceRuleSelection(place: PlaceRule(name: "", latitude: .nan, longitude: .nan, radius: 200), lookup: fake)
                    let editor = RecordingRuleEditor(draft: RuleDraft(kind: .place), calendarSource: nil, onSave: { _ in }, placeSelection: model)
                        .environment(\.dynamicTypeSize, type).environment(\.horizontalSizeClass, sizeClass).preferredColorScheme(.dark)
                    try await LiveAccessibility.host(editor, size: size, sizeClass: sizeClass == .regular ? .regular : .compact) { view in
                        try await Task.sleep(for: .milliseconds(250))
                        XCTAssertTrue(try node("Next", view).traits.contains(.notEnabled), "Unselected map cannot go on")
                        switch path {
                        case "search": model.query = "Library"; await model.search()
                        case "current": await model.useCurrent()
                        default: await model.pick(fake.current)
                        }
                        try await Task.sleep(for: .milliseconds(400))
                        XCTAssertFalse(try node("Next", view).traits.contains(.notEnabled), "\(path) must enable actual sheet Next")
                        let mapLabel = "Map. \(model.place.name) picked. Use Search or Use current location to choose a different place."
                        XCTAssertTrue(nodes(view).contains { $0.label == mapLabel }, "Picked place is exposed through the map's stable accessibility summary")
                        try capture(view, "sheet-\(path)-\(pose)-\(font)")
                        if path == "search" {
                            try await reveal("Library Annex", view)
                            XCTAssertTrue(try node("Library Annex", view).isButton)
                        }
                        try await reveal("Name", view)
                        XCTAssertEqual(try node("Name", view).object.accessibilityValue, model.place.name)
                        try capture(view, "sheet-\(path)-name-\(pose)-\(font)")
                    }
                }
            }
        }
    }
    func testAuthorizationLineAndSettingsButtonAtBothSizesAndTypeExtremes() async throws {
        for (pose, size, sizeClass) in poses {
            for (font, type) in types {
                for (label, state) in [("when-in-use", PlaceAuthorizationState(status: .authorizedWhenInUse, precise: true)), ("approximate", .init(status: .authorizedAlways, precise: false)), ("denied", .init(status: .denied, precise: false))] {
                    let message = try XCTUnwrap(state.message)
                    let screen = NavigationStack {
                        List { Section { PlaceRuleAuthorizationNotice(message: message, openSettings: {}) } }
                            .navigationTitle("Recording rules").navigationBarTitleDisplayMode(.inline)
                    }.environment(\.dynamicTypeSize, type).environment(\.horizontalSizeClass, sizeClass).preferredColorScheme(.dark)
                    try await LiveAccessibility.host(screen, size: size, sizeClass: sizeClass == .regular ? .regular : .compact) { view in
                        try await Task.sleep(for: .milliseconds(250))
                        let line = try node(message, view)
                        XCTAssertGreaterThan(line.object.accessibilityFrame.height, 0)
                        try await reveal("Open Settings", view)
                        let button = try node("Open Settings", view)
                        XCTAssertTrue(button.isButton)
                        XCTAssertGreaterThanOrEqual(button.object.accessibilityFrame.height, 44)
                        try capture(view, "authorization-\(label)-\(pose)-\(font)")
                    }
                }
            }
        }
    }
}
