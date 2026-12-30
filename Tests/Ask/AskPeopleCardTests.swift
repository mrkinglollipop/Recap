import XCTest
import SwiftUI
@testable import Recap

@MainActor final class AskPeopleCardTests: XCTestCase {
    func testEverySharedConfirmationCardAndUndoRender() async throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("build/aska4-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var geometry: [[String: Any]] = []
        for name in AskPeopleActionsTests.Fixture.actions {
            let f = try AskPeopleActionsTests.Fixture(named: name != .nameSpeaker)
            let action = try f.action(name, f.args(name))
            let model = AskCoordinator(database: f.db, service: nil, choices: AskModelSettings(defaults: f.base.defaults, keys: AskToolFixture.Keys()), recapActions: f.registry)
            for (pose, size, sizeClass) in [("folded", CGSize(width: 466, height: 678), UIUserInterfaceSizeClass.compact), ("unfolded", CGSize(width: 951, height: 669), .regular)] {
                for (mode, scheme) in [("light", ColorScheme.light), ("dark", ColorScheme.dark)] {
                    let root = NavigationStack {
                        ScrollView { AskActionCard(action: action, model: model).padding(20) }.navigationTitle("Ask")
                    }.preferredColorScheme(scheme)
                    let key = name.rawValue + "-" + pose + "-" + mode
                    try await LiveAccessibility.host(root, size: size, sizeClass: sizeClass) { view in
                        let nodes = LiveAccessibility.elements(in: view)
                        let labels = nodes.map(\.label).joined(separator: "\n")
                        XCTAssertTrue(labels.contains(name.button), labels)
                        XCTAssertTrue(labels.contains("Before:"), labels)
                        XCTAssertTrue(labels.contains("After:"), labels)
                        XCTAssertTrue(labels.contains("Cancel"), labels)
                        for button in nodes where button.isButton && [name.button, "Cancel"].contains(button.label) {
                            XCTAssertGreaterThanOrEqual(button.object.accessibilityFrame.height, 44)
                        }
                        let image = UIGraphicsImageRenderer(size: size).image { _ in
                            XCTAssertTrue(view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true))
                        }
                        try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(key + ".png"))
                        geometry.append(["name": key, "viewport": ["width": size.width, "height": size.height], "elements": nodes.enumerated().map { index, node -> [String: Any] in
                            let rect = node.object.accessibilityFrame
                            return ["id": String(index), "label": node.label, "interactive": node.isButton, "role": node.isButton ? "button" : "text", "rect": ["x": rect.minX, "y": rect.minY, "width": rect.width, "height": rect.height]]
                        }])
                    }
                }
            }
            try f.registry.apply(uid: action.uid)
            let applied = try f.base.saved(action)
            let labels = try await LiveAccessibility.host(ScrollView { AskActionCard(action: applied, model: model).padding(20) }, size: CGSize(width: 466, height: 678)) { view in
                LiveAccessibility.elements(in: view).map(\.label).joined(separator: "\n")
            }
            XCTAssertTrue(labels.contains("Undo"), labels)
        }
        try JSONSerialization.data(withJSONObject: LiveAccessibility.jsonSafe(geometry), options: [.prettyPrinted, .sortedKeys]).write(to: folder.appendingPathComponent("geometry.json"))
    }
}
