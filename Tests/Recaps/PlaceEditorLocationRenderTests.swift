import XCTest
import SwiftUI
import MapKit
@testable import Recap

@MainActor final class PlaceEditorLocationRenderTests: XCTestCase {
    private func maps(in view: UIView) -> [MKMapView] {
        (view as? MKMapView).map { [$0] } ?? view.subviews.flatMap { maps(in: $0) }
    }
    func testEditorShowsNativeUserDotFoldedAndUnfolded() async throws {
        PlaceRuleAuthorization.shared.refresh()
        // Needs a simulator-level location grant and coordinate (simctl privacy/location), which a fresh
        // test install does not have. The editor's authorization and camera logic is covered by
        // PlaceEditorLocationTests; this render check runs only where the grant exists.
        try XCTSkipUnless(PlaceRuleAuthorization.shared.state.canLocate, "Simulator has no location grant for Recap: \(PlaceRuleAuthorization.shared.state)")
        for (pose, size, sizeClass) in [("folded", CGSize(width: 466, height: 678), UserInterfaceSizeClass.compact),
                                       ("unfolded", CGSize(width: 951, height: 669), .regular)] {
            let lookup = FakePlaceLookup()
            lookup.current = .init(latitude: 40.33, longitude: -78.92)
            let selection = PlaceRuleSelection(place: .init(name: "", latitude: .nan, longitude: .nan, radius: 200), lookup: lookup)
            let editor = RecordingRuleEditor(draft: RuleDraft(kind: .place), calendarSource: nil,
                                             onSave: { _ in }, placeSelection: selection)
                .environment(\.horizontalSizeClass, sizeClass).preferredColorScheme(.dark)
            try await LiveAccessibility.host(editor, size: size, sizeClass: sizeClass == .regular ? .regular : .compact) { view in
                var map: MKMapView?
                for _ in 0..<60 {
                    map = maps(in: view).first
                    if let map, map.userLocation.location != nil, map.isUserLocationVisible { break }
                    try await Task.sleep(for: .milliseconds(200))
                }
                let nativeMap = try XCTUnwrap(map)
                XCTAssertTrue(nativeMap.showsUserLocation)
                XCTAssertTrue(nativeMap.isUserLocationVisible, "Native location dot must be inside the visible map")
                let location = try XCTUnwrap(nativeMap.userLocation.location)
                XCTAssertEqual(location.coordinate.latitude, 40.33, accuracy: 0.001)
                XCTAssertEqual(location.coordinate.longitude, -78.92, accuracy: 0.001)
                let annotation = try XCTUnwrap(nativeMap.view(for: nativeMap.userLocation))
                XCTAssertFalse(annotation.isHidden)
                XCTAssertGreaterThan(annotation.bounds.width, 0)
                let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("LOC2-shots")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let image = UIGraphicsImageRenderer(size: view.bounds.size).image { _ in
                    XCTAssertTrue(view.drawHierarchy(in: view.bounds, afterScreenUpdates: true))
                }
                try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent("editor-\(pose).png"))
            }
        }
    }
    func testReducedAccuracyNoticeAndSettingsBelowMapAtBothSizes() async throws {
        for (pose, size) in [("folded", CGSize(width: 466, height: 678)), ("unfolded", CGSize(width: 951, height: 669))] {
            let manager = EditorLocationManager()
            let authorization = PlaceRuleAuthorization(manager: manager)
            let lookup = FakePlaceLookup(); lookup.current = .init(latitude: 40.33, longitude: -78.92)
            let selection = PlaceRuleSelection(place: .init(name: "", latitude: .nan, longitude: .nan, radius: 200), lookup: lookup)
            let fields = Form { PlaceRuleFields(selection: selection, authorization: authorization) }.preferredColorScheme(.dark)
            try await LiveAccessibility.host(fields, size: size, sizeClass: pose == "folded" ? .compact : .regular) { view in
                try await Task.sleep(for: .milliseconds(400))
                let elements = LiveAccessibility.elements(in: view)
                let message = try XCTUnwrap(authorization.state.editorAccuracyNotice)
                let line = try XCTUnwrap(elements.first { $0.label == message })
                let button = try XCTUnwrap(elements.first { $0.label == "Open Settings" })
                XCTAssertTrue(button.isButton)
                let map = try XCTUnwrap(maps(in: view).first)
                XCTAssertGreaterThanOrEqual(line.object.accessibilityFrame.minY, map.convert(map.bounds, to: nil).maxY)
                let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("LOC2-shots")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let image = UIGraphicsImageRenderer(size: view.bounds.size).image { _ in
                    XCTAssertTrue(view.drawHierarchy(in: view.bounds, afterScreenUpdates: true))
                }
                try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent("accuracy-notice-\(pose).png"))
            }
        }
    }

    func testUnpickedMapDirectsVoiceOverToSearch() async throws {
        let authorization = PlaceRuleAuthorization(manager: EditorLocationManager())
        let selection = PlaceRuleSelection(place: .init(name: "", latitude: .nan, longitude: .nan, radius: 200), lookup: FakePlaceLookup())
        let fields = Form { PlaceRuleFields(selection: selection, authorization: authorization) }
        try await LiveAccessibility.host(fields, size: CGSize(width: 466, height: 678)) { view in
            try await Task.sleep(for: .milliseconds(400))
            let elements = LiveAccessibility.elements(in: view)
            XCTAssertTrue(elements.contains { $0.label == "Map. Use Search or Use current location to pick a place." },
                          "Exposed: \(elements.map { "\($0) <\(type(of: $0.object))>" })")
        }
    }

    /// Place search shows one field, not a second row that looks like another search bar. The keyboard's Search key
    /// runs the search. Screenshots go to LOC2-shots/.
    func testPlaceSearchIsOneFieldFoldedAndUnfolded() async throws {
        for (pose, size) in [("folded", CGSize(width: 466, height: 678)), ("unfolded", CGSize(width: 951, height: 669))] {
            let authorization = PlaceRuleAuthorization(manager: EditorLocationManager())
            let selection = PlaceRuleSelection(place: .init(name: "", latitude: .nan, longitude: .nan, radius: 200), lookup: FakePlaceLookup())
            selection.query = "Library"
            await selection.search()
            let fields = Form { PlaceRuleFields(selection: selection, authorization: authorization) }
            try await LiveAccessibility.host(fields, size: size, sizeClass: pose == "folded" ? .compact : .regular) { view in
                try await Task.sleep(for: .milliseconds(400))
                let elements = LiveAccessibility.elements(in: view)
                let search = elements.filter { $0.label.localizedCaseInsensitiveContains("search") && !$0.label.hasPrefix("Map.") }
                XCTAssertEqual(search.count, 1, "One search control: \(search.map { "\($0) <\(type(of: $0.object))>" })")
                XCTAssertTrue(elements.contains { $0.label == "Library" && $0.isButton }, "Results still list under the field")
                let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("LOC2-shots")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let image = UIGraphicsImageRenderer(size: view.bounds.size).image { _ in
                    XCTAssertTrue(view.drawHierarchy(in: view.bounds, afterScreenUpdates: true))
                }
                try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent("search-\(pose).png"))
            }
        }
    }

}
