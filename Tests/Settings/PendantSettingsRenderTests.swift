import XCTest
import SwiftUI
import UIKit
@testable import Recap

final class PendantSettingsRenderTests: XCTestCase {
    @MainActor func testPendantScreensFoldedUnfoldedDefaultAndAX5() async throws {
        let settings = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("SOD-shots")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for (pose, size, sizeClass) in [("folded", CGSize(width:466,height:678), UserInterfaceSizeClass.compact),
                                      ("unfolded", CGSize(width:951,height:669), .regular)] {
            for (typeName, type) in [("default", DynamicTypeSize.large), ("AX5", .accessibility5)] {
                for state in ["connected", "unpaired", "unsupported", "disconnected", "sheet", "sheet-update"] {
                    let model = PendantSettingsModel(paired: state != "unpaired", connected: state != "disconnected" && state != "unpaired",
                        battery: 82, firmware: "3.0.21", lightAvailable: state != "unsupported")
                    let required: [String]
                    let content: AnyView
                    if state.hasPrefix("sheet") {
                        var status = PendantPauseUIReviewTests.fixture("recording")
                        status.firmwareState = state == "sheet-update" ? .available("3.0.22") : .upToDate("3.0.21")
                        content = AnyView(PendantStatus(model: status))
                        required = ["Pendant Settings", "Sync Now", "Battery", "Capture Diagnostics"]
                    } else {
                        content = AnyView(PendantSettingsContent(model: model, settings: settings, light: .constant(state == "connected" ? .dimWhileRecording : .normal)))
                        // The hero, Recording (Battery Saver), Button, Light & Sound, then Firmware with Pair Again and Forget.
                        // There is no Advanced page.
                        required = ["Omi Pendant", state == "unpaired" ? "Pair Pendant" : "Battery", "Battery Saver", "Tap", "Double Tap",
                                    "Pendant Light", "Microphone Gain", "Firmware", "Pair Again", "Forget This Pendant"] + (model.lightReason.map { [$0] } ?? [])
                    }
                    let view = NavigationStack { content.navigationTitle("Pendant").navigationBarTitleDisplayMode(.inline) }
                        .environment(\.horizontalSizeClass, sizeClass).environment(\.dynamicTypeSize, type)
                        .environment(\.colorScheme, .dark).preferredColorScheme(.dark)
                    try await capture(view, root: root, name: "\(state)-\(pose)-\(typeName)", size: size, sizeClass: sizeClass, required: required, forbidden: state.hasPrefix("sheet") ? ["Pair Again", "Firmware Update"] : [])
                }
            }
        }
    }
    @MainActor private func capture<V: View>(_ view: V, root: URL, name: String, size: CGSize,
        sizeClass: UserInterfaceSizeClass, required: [String], forbidden: [String]) async throws {
        LiveAccessibility.enable()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene); window.frame = CGRect(origin:.zero,size:size)
        window.traitOverrides.horizontalSizeClass = sizeClass == .regular ? .regular : .compact
        window.overrideUserInterfaceStyle = .dark
        let host = UIHostingController(rootView: view.frame(width:size.width,height:size.height))
        host.safeAreaRegions = []
        let container = UIViewController(); window.rootViewController = container
        container.addChild(host); container.view.addSubview(host.view); host.didMove(toParent: container)
        host.view.autoresizingMask = []; host.view.frame = CGRect(origin:.zero,size:size)
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        host.view.setNeedsLayout(); host.view.layoutIfNeeded()
        try await Task.sleep(nanoseconds:500_000_000)
        var visited: [String] = []
        func save(_ suffix: String) throws {
            host.view.frame = CGRect(origin:.zero,size:size); host.view.layoutIfNeeded()
            let nodes = LiveAccessibility.elements(in: host.view)
            visited += nodes.map(\.label)
            var drawn = false
            let image = UIGraphicsImageRenderer(size:size).image { _ in
                drawn = host.view.drawHierarchy(in:CGRect(origin:.zero,size:size),afterScreenUpdates:true)
            }
            XCTAssertTrue(drawn)
            try XCTUnwrap(image.pngData()).write(to:root.appendingPathComponent(name+suffix+".png"))
            let tree: [[String:Any]] = nodes.map { node in
                let frame = node.object.accessibilityFrame
                return ["AXLabel":node.label, "type":node.isButton ? "Button" : node.isHeader ? "Header" : "StaticText",
                        "frame":["x":frame.minX,"y":frame.minY,"width":frame.width,"height":frame.height]]
            }
            try JSONSerialization.data(withJSONObject: LiveAccessibility.jsonSafe(tree), options:[.prettyPrinted,.sortedKeys]).write(to:root.appendingPathComponent(name+suffix+".json"))
        }
        try save("")
        func scrollViews(_ view: UIView) -> [UIScrollView] {
            (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap { scrollViews($0) }
        }
        // Capture each viewport so the lower rows remain reviewable at AX5.
        for step in 1...8 {
            var moved = false
            for scroll in scrollViews(host.view) where scroll.contentSize.height > scroll.bounds.height {
                let bottom = max(-scroll.adjustedContentInset.top, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
                let next = min(bottom, scroll.contentOffset.y + scroll.bounds.height * 0.7)
                if next > scroll.contentOffset.y + 1 { moved = true }
                scroll.setContentOffset(CGPoint(x:0,y:next),animated:false)
            }
            if !moved { break }
            host.view.layoutIfNeeded()
            try await Task.sleep(nanoseconds:150_000_000)
            try save("-scroll\(step)")
        }
        for label in forbidden {
            XCTAssertFalse(visited.contains { $0 == label }, "Unexpected \(label): \(name)")
        }
        for label in required {
            XCTAssertTrue(visited.contains { $0.contains(label) }, "Missing \(label): \(name): \(visited)")
        }
    }
}
