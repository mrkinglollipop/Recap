import XCTest
import SwiftUI
import UIKit
@testable import Recap

@MainActor final class SB9SettingsInteractionTests: XCTestCase {
    private func exercise(page: SettingsPage, button: String, destination: String) async throws {
        let previous = UserDefaults.standard.object(forKey: "recaps.sidebarShown")
        UserDefaults.standard.set(true, forKey: "recaps.sidebarShown")
        defer {
            if let previous { UserDefaults.standard.set(previous, forKey: "recaps.sidebarShown") }
            else { UserDefaults.standard.removeObject(forKey: "recaps.sidebarShown") }
        }
        let store = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        let provider = ProviderSettings(defaults: store, keys: FakeProviderKeys())
        for size in [CGSize(width: 669, height: 951), CGSize(width: 951, height: 669)] {
            try await LiveAccessibility.host(ProviderSettingsView(settings: provider, importModel: ImportsModel(sample: true),
                                                                 initialPage: page, account: nil), size: size, sizeClass: .regular) { view in
                try await Task.sleep(for: .milliseconds(700))
                let node = try XCTUnwrap(LiveAccessibility.elements(in: view).first { $0.isButton && $0.label == button }, button)
                let frame = node.object.accessibilityFrame
                let hit = view.window?.hitTest(CGPoint(x: frame.midX, y: frame.midY), with: nil)
                if let hit {
                    print("SB9 Settings \(size) \(button): frame=\(frame), hit=\(type(of: hit))")
                }
                if let control = hit as? UIControl {
                    XCTAssertTrue(control.isEnabled, button)
                    control.sendActions(for: control.allControlEvents.contains(.primaryActionTriggered) ? .primaryActionTriggered : .touchUpInside)
                } else {
                    XCTAssertTrue(node.object.accessibilityActivate(), button)
                }
                try await Task.sleep(for: .milliseconds(700))
                let labels = LiveAccessibility.elements(in: view.window ?? view).map(\.label)
                XCTAssertTrue(labels.contains(destination), "\(button) must open \(destination): \(labels)")
                XCTAssertEqual(UserDefaults.standard.bool(forKey: "recaps.sidebarShown"), true)
                let window = try XCTUnwrap(view.window)
                let split = try XCTUnwrap(split(in: window.rootViewController))
                XCTAssertFalse(split.isCollapsed)
                XCTAssertNotEqual(split.displayMode, .secondaryOnly)
                let primary = try XCTUnwrap(split.viewController(for: .primary)?.view)
                XCTAssertGreaterThanOrEqual(primary.convert(primary.bounds, to: window).intersection(window.bounds).width, 300,
                                            "The sidebar remains on screen after \(button)")
                let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                    .deletingLastPathComponent().appendingPathComponent("build/aud-sb9/interaction-shots")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                    XCTAssertTrue(window.drawHierarchy(in: window.bounds, afterScreenUpdates: true))
                }
                try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent("\(button.replacingOccurrences(of: " ", with: "-"))-\(Int(size.width)).png"))
            }
        }
    }

    private func split(in controller: UIViewController?) -> UISplitViewController? {
        guard let controller else { return nil }
        if let split = controller as? UISplitViewController { return split }
        for child in controller.children {
            if let split = split(in: child) { return split }
        }
        return nil
    }

    func testDiagnosticsNavigationWithSidebarOpen() async throws {
        try await exercise(page: .about, button: "Diagnostics", destination: "Microphone")
    }
    func testNewRulePresentationWithSidebarOpen() async throws {
        try await exercise(page: .recordingRules, button: "New Routine", destination: "Add Step")
    }
}
