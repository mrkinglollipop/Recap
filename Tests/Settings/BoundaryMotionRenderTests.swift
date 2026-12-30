import XCTest
import SwiftUI
import UIKit
@testable import Recap

final class BoundaryMotionRenderTests: XCTestCase {
    @MainActor func testSwitchInBothPosesAndLargestTypeOffByDefault() async throws {
        LiveAccessibility.enable()
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("build/BNDS3-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (pose, size) in [("folded", CGSize(width: 466, height: 678)), ("unfolded", CGSize(width: 951, height: 669))] {
            for (typeName, type) in [("default", DynamicTypeSize.large), ("AX5", .accessibility5)] {
                let manager = FakeBoundaryMotionManager(); manager.authorization = .notDetermined
                let source = BoundaryMotionSource(manager: manager, evidence: BoundaryMotionEvidence())
                let view = NavigationStack { Form { BoundaryMotionSettingsSection(motion: source) }
                    .environment(\.defaultMinListRowHeight, 52).navigationTitle("Privacy") }
                    .environment(\.dynamicTypeSize, type).environment(\.horizontalSizeClass, size.width > 500 ? .regular : .compact)
                let host = UIHostingController(rootView: view.frame(width: size.width, height: size.height)); host.safeAreaRegions = []
                let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
                let previous = scene.windows.first { $0.isKeyWindow }
                let window = UIWindow(windowScene: scene); window.frame = CGRect(origin: .zero, size: size)
                let container = UIViewController(); window.rootViewController = container
                container.addChild(host); container.view.addSubview(host.view); host.didMove(toParent: container)
                host.view.autoresizingMask = []; host.view.frame = CGRect(origin: .zero, size: size); window.makeKeyAndVisible()
                defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
                try await Task.sleep(for: .milliseconds(500))
                host.view.frame = CGRect(origin: .zero, size: size); host.view.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(150)); host.view.layoutIfNeeded()
                XCTAssertEqual(host.view.bounds.size, size)
                let nodes = LiveAccessibility.elements(in: host.view)
                let toggle = try XCTUnwrap(nodes.first { $0.label == "Find Conversation Ends" })
                XCTAssertEqual(toggle.object.accessibilityValue, "0")
                let frame = host.view.convert(toggle.object.accessibilityFrame, from: nil)
                XCTAssertGreaterThanOrEqual(frame.minX, 0); XCTAssertLessThanOrEqual(frame.maxX, size.width)
                XCTAssertGreaterThanOrEqual(frame.minY, 0); XCTAssertLessThanOrEqual(frame.maxY, size.height)
                XCTAssertGreaterThanOrEqual(frame.height, 44)
                XCTAssertFalse(source.enabled); XCTAssertTrue(manager.queries.isEmpty); XCTAssertEqual(manager.starts, 0)
                let image = UIGraphicsImageRenderer(size: size).image { _ in
                    XCTAssertTrue(host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true))
                }
                let name = "\(pose)-\(typeName)"
                try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
                let tree = nodes.map { node -> [String: Any] in
                    let rect = host.view.convert(node.object.accessibilityFrame, from: nil)
                    return ["label": node.label, "value": node.object.accessibilityValue ?? "", "x": rect.minX, "y": rect.minY, "width": rect.width, "height": rect.height]
                }
                try JSONSerialization.data(withJSONObject: LiveAccessibility.jsonSafe(tree), options: [.prettyPrinted, .sortedKeys]).write(to: folder.appendingPathComponent(name + ".json"))
            }
        }
    }
}
