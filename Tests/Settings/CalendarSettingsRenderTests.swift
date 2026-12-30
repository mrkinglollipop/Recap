import XCTest
import SwiftUI
import UIKit
@testable import Recap

/// CALB1: the "Use Calendar" switch, rendered folded and unfolded, light and dark, default and
/// AX5, in each access state, with its accessibility labels; and its ask-once behaviour.
final class CalendarSettingsRenderTests: XCTestCase {
    final class FakeAccess: CalendarAccess {
        var state: CalendarAccessState
        var grant: Bool
        private(set) var requests = 0
        init(_ state: CalendarAccessState, grant: Bool = true) { self.state = state; self.grant = grant }
        func request() async -> Bool {
            requests += 1
            state = grant ? .granted : .denied
            return grant
        }
    }

    private func defaults(_ name: String, enabled: Bool) throws -> AccountSettings {
        let settings = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        settings.set(enabled, forKey: CalendarSync.enabledKey)
        return settings
    }

    @MainActor func testUseMyCalendarFoldedUnfoldedLightDarkDefaultAX5() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("CALB1-shots")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let states: [(String, CalendarAccessState, Bool, String)] = [
            ("off", .notDetermined, false, "Recap reads only what you turn on."),
            ("on", .granted, true, "Recap reads only what you turn on."),
            ("denied", .denied, true, "Allow Full Access in Settings")]
        for (stateName, state, enabled, footer) in states {
            for (pose, size, sizeClass) in [("folded", CGSize(width: 466, height: 678), UserInterfaceSizeClass.compact), ("unfolded", CGSize(width: 951, height: 669), .regular)] {
                for (theme, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
                    for (typeName, type) in [("default", DynamicTypeSize.large), ("AX5", .accessibility5)] {
                        let settings = try defaults(stateName, enabled: enabled)
                        // Settings redo, part 2: the switch lives in Settings › Sources.
                        let screen = NavigationStack {
                            SourcesSettingsScreen(settings: settings, calendarAccess: FakeAccess(state))
                        }
                        .environment(\.horizontalSizeClass, sizeClass).environment(\.dynamicTypeSize, type).environment(\.colorScheme, scheme).preferredColorScheme(scheme)
                        let name = "calendar-\(stateName)-\(pose)-\(theme)-\(typeName)"
                        let (labels, values) = try await capture(screen, root: root, name: name, size: size, sizeClass: sizeClass, scheme: scheme)
                        XCTAssertTrue(labels.contains("Sources"), name)
                        XCTAssertTrue(labels.contains("Use Calendar"), name)
                        // One list of six switches; at AX5 the closing footer is below the fold.
                        if stateName == "denied" || typeName == "default" {
                            XCTAssertTrue(labels.contains { $0.contains(footer) }, "\(name): \(labels)")
                        }
                        XCTAssertEqual(values["Use Calendar"], stateName == "on" ? "1" : "0", name)
                    }
                }
            }
        }
    }

    @MainActor private func capture<V: View>(_ view: V, root: URL, name: String, size: CGSize, sizeClass: UserInterfaceSizeClass, scheme: ColorScheme) async throws -> ([String], [String: String]) {
        LiveAccessibility.enable()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene); window.frame = CGRect(origin: .zero, size: size)
        window.traitOverrides.horizontalSizeClass = sizeClass == .regular ? .regular : .compact
        window.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
        let host = UIHostingController(rootView: view.frame(width: size.width, height: size.height)); host.safeAreaRegions = []
        window.rootViewController = host
        host.view.frame = CGRect(origin: .zero, size: size); window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        host.view.layoutIfNeeded(); try await Task.sleep(nanoseconds: 300_000_000); host.view.layoutIfNeeded()
        let nodes = LiveAccessibility.elements(in: host.view)
        var values: [String: String] = [:]
        for node in nodes { if let value = node.object.accessibilityValue { values[node.label] = value } }
        let tree: [[String: Any]] = nodes.map { node in
            let frame = node.object.accessibilityFrame
            return ["AXLabel": node.label, "AXValue": node.object.accessibilityValue ?? "", "type": node.isButton ? "Button" : node.isHeader ? "Header" : "StaticText",
                    "frame": ["x": frame.minX, "y": frame.minY, "width": frame.width, "height": frame.height]]
        }
        try JSONSerialization.data(withJSONObject: LiveAccessibility.jsonSafe(tree), options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent("\(name)-tree.json"))
        var drawn = false
        let image = UIGraphicsImageRenderer(size: size).image { _ in drawn = host.view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true) }
        XCTAssertTrue(drawn, name)
        try XCTUnwrap(image.pngData()).write(to: root.appendingPathComponent("\(name).png"))
        return (nodes.map(\.label), values)
    }

    @MainActor func testPermissionChangesInIOSSettingsRefreshTheVisibleSwitch() async throws {
        let access = FakeAccess(.denied)
        let store = try defaults("foreground", enabled: false)
        let host = UIHostingController(rootView: List {
            CalendarSettingsSection(access: access, settings: store, onChange: {})
        })
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 466, height: 678)
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        LiveAccessibility.enable()
        host.view.layoutIfNeeded(); try await Task.sleep(nanoseconds: 200_000_000)
        access.state = .granted
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        try await Task.sleep(nanoseconds: 200_000_000); host.view.layoutIfNeeded()
        XCTAssertFalse(LiveAccessibility.elements(in: host.view).contains { $0.label.contains("needs Full Access to your calendar") })
        let toggle = try XCTUnwrap(LiveAccessibility.elements(in: host.view).first { $0.label == "Use Calendar" })
        _ = toggle.object.accessibilityActivate()
        try await Task.sleep(nanoseconds: 200_000_000); host.view.layoutIfNeeded()
        XCTAssertTrue(store.bool(forKey: CalendarSync.enabledKey))
        XCTAssertEqual(access.requests, 0, "Granted in iOS Settings: no second prompt")
        access.state = .denied
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        try await Task.sleep(nanoseconds: 200_000_000); host.view.layoutIfNeeded()
        let revoked = try XCTUnwrap(LiveAccessibility.elements(in: host.view).first { $0.label == "Use Calendar" })
        XCTAssertEqual(revoked.object.accessibilityValue, "0")
        XCTAssertTrue(LiveAccessibility.elements(in: host.view).contains { $0.label.contains("needs Full Access to your calendar") })
    }

    /// Turning it on asks once; granted, it stays on. Denied, it stays off, never asks again and sends the owner to iOS Settings.
    @MainActor func testTurningOnAsksForAccessOnce() async throws {
        for grant in [true, false] {
            let access = FakeAccess(.notDetermined, grant: grant)
            let store = try defaults("ask", enabled: false)
            var changes = 0, opened = 0
            let section = CalendarSettingsSection(access: access, settings: store, onChange: { changes += 1 }, openSettings: { opened += 1 })
            let host = UIHostingController(rootView: List { section })
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let window = UIWindow(windowScene: scene); window.frame = CGRect(x: 0, y: 0, width: 466, height: 678)
            window.rootViewController = host; window.makeKeyAndVisible()
            defer { window.isHidden = true }
            host.view.layoutIfNeeded()
            LiveAccessibility.enable()
            try await Task.sleep(nanoseconds: 200_000_000)
            let toggle = try XCTUnwrap(LiveAccessibility.elements(in: host.view).first { $0.label == "Use Calendar" })
            XCTAssertTrue(toggle.object.accessibilityActivate())
            for _ in 0..<20 where access.requests == 0 || changes == 0 { try await Task.sleep(nanoseconds: 100_000_000) }
            XCTAssertEqual(access.requests, 1)
            XCTAssertEqual(store.bool(forKey: CalendarSync.enabledKey), grant)
            host.view.layoutIfNeeded(); try await Task.sleep(nanoseconds: 200_000_000)
            let again = try XCTUnwrap(LiveAccessibility.elements(in: host.view).first { $0.label == "Use Calendar" })
            XCTAssertEqual(again.object.accessibilityValue, grant ? "1" : "0")
            if !grant {
                _ = again.object.accessibilityActivate()
                try await Task.sleep(nanoseconds: 300_000_000)
                XCTAssertEqual(access.requests, 1, "Denied: never asks again")
                XCTAssertEqual(opened, 1, "Denied: turning it on opens Recap's page in iOS Settings instead of snapping back silently")
                XCTAssertTrue(LiveAccessibility.elements(in: host.view).contains { $0.label.contains("Allow Full Access in Settings") })
            }
        }
    }
}
