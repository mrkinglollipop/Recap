import XCTest
import SwiftUI
@testable import Recap

/// Native SwiftUI renders on the pinned simulator. Folded/unfolded viewports use the project's Duo dimensions.
final class Mic1RenderTests: XCTestCase {
    @MainActor func testMicDayAndDiagnosticsFoldedUnfoldedDefaultAndLargestText() async throws {
        let clock = ManualScheduler(), transport = ScriptedTransport(), persistence = MemoryPersistence()
        clock.now = UInt64(Date().timeIntervalSince1970 * 1000) - 3_000
        let session = CaptureSession(transport: transport, persistence: persistence, scheduler: clock,
                                     preferences: UserDefaults(suiteName: "MIC1.Render.\(UUID().uuidString)")!)
        let device = UUID()
        session.start(); transport.emit(.power(true)); session.select(device); transport.emit(.connected(device))
        transport.emit(.characteristics([OmiGATT.audioData], primary: true)); transport.emit(.subscribed(OmiGATT.audioData))
        transport.emit(.characteristics([OmiGATT.micGain], primary: false))
        transport.emit(.written(OmiGATT.micGain)); transport.emit(.value(OmiGATT.micGain, Data([7])))
        let mic = session.mic
        clock.advance(3_000)
        try mic.decoded(Array(repeating: .max, count: 200), at: clock.now)
        _ = try XCTUnwrap(persistence.micSpans.values.first)
        let content = DayPageContent(title: "Today", meta: "Thursday, Nov 12", paragraph: "A quiet morning at home.", sections: [])
        for (pose, size, widthClass) in [("folded", CGSize(width: 466, height: 678), UserInterfaceSizeClass.compact),
                                          ("unfolded", CGSize(width: 951, height: 669), .regular)] {
            for (text, type) in [("default", DynamicTypeSize.large), ("AX5", .accessibility5)] {
                let day = DayPage(content: content, playback: nil)
                try await capture(day, name: "day-\(pose)-\(text)", size: size, widthClass: widthClass, type: type,
                                  required: ["Today", "A quiet morning"], forbidden: ["Capture gaps", "Mic asleep"])
                let dashboard = NavigationStack {
                    CaptureDashboard(session: session, pair: {}, forget: {}).navigationTitle("Capture")
                }
                try await capture(dashboard, name: "capture-screen-\(pose)-\(text)", size: size, widthClass: widthClass, type: type,
                                  required: ["Asleep Today", "Microphone asleep now", "Gain", "Clipping"])
                let diagnostics = ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Text("Capture diagnostics").font(.title.bold()).accessibilityAddTraits(.isHeader)
                        MicDiagnosticsRows(mic: mic, now: clock.now)
                    }.padding(18).frame(maxWidth: .infinity, alignment: .leading)
                }.background(Color(uiColor: .systemBackground))
                try await capture(diagnostics, name: "diagnostics-\(pose)-\(text)", size: size, widthClass: widthClass, type: type,
                                  required: ["Capture diagnostics", "Asleep Today", "Microphone asleep now", "Gain", "+15 dB", "Clipping"])
            }
        }
    }

    @MainActor func testMicGainPickerExposesDecibelsInNativeTree() async throws {
        try await capture(Form { MicGainSettingsSection() }, name: "gain-setting", size: CGSize(width: 466, height: 678),
                          widthClass: .compact, type: .large, required: ["Mic gain"])
    }

    @MainActor private func capture<V: View>(_ view: V, name: String, size: CGSize, widthClass: UserInterfaceSizeClass,
                                             type: DynamicTypeSize, required: [String], forbidden: [String] = []) async throws {
        LiveAccessibility.enable()
        let root = view.environment(\.dynamicTypeSize, type).environment(\.horizontalSizeClass, widthClass)
            .environment(\.locale, Locale(identifier: "en_US")).environment(\.colorScheme, .dark)
            .preferredColorScheme(.dark).frame(width: size.width, height: size.height)
        let host = UIHostingController(rootView: root); host.safeAreaRegions = []
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene); window.frame = CGRect(origin: .zero, size: size)
        window.overrideUserInterfaceStyle = .dark
        window.traitOverrides.horizontalSizeClass = widthClass == .regular ? .regular : .compact
        let container = UIViewController(); window.rootViewController = container
        container.addChild(host); container.view.addSubview(host.view); host.didMove(toParent: container)
        host.view.autoresizingMask = []; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        host.view.frame = window.bounds; host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(500))
        host.view.frame = CGRect(origin: .zero, size: size); host.view.layoutIfNeeded()
        let nodes = LiveAccessibility.elements(in: host.view)
        var visited = nodes.map(\.label)
        let rootURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let folder = rootURL.appendingPathComponent("MIC1-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let tree: [[String: Any]] = nodes.map {
            let rect = $0.object.accessibilityFrame
            return ["label": $0.label, "header": $0.isHeader, "button": $0.isButton,
                    "x": rect.minX, "y": rect.minY, "width": rect.width, "height": rect.height]
        }
        try JSONSerialization.data(withJSONObject: LiveAccessibility.jsonSafe(["viewport": ["width": size.width, "height": size.height], "elements": tree]),
                                   options: [.prettyPrinted, .sortedKeys]).write(to: folder.appendingPathComponent(name + ".json"))
        try snapshot(host.view, size: size, url: folder.appendingPathComponent(name + ".png"))
        if let scroll = scrollViews(host.view).first, scroll.contentSize.height > scroll.bounds.height {
            let bottom = max(0, scroll.contentSize.height - scroll.bounds.height)
            var offset = min(bottom, scroll.bounds.height * 0.8), page = 1
            while offset > 0 {
                scroll.setContentOffset(CGPoint(x: 0, y: offset), animated: false)
                try await Task.sleep(for: .milliseconds(150)); host.view.layoutIfNeeded()
                visited += LiveAccessibility.elements(in: host.view).map(\.label)
                try snapshot(host.view, size: size, url: folder.appendingPathComponent(name + "-scroll\(page).png"))
                if offset >= bottom { break }
                offset = min(bottom, offset + scroll.bounds.height * 0.8); page += 1
            }
        }
        for word in required {
            XCTAssertTrue(visited.contains { $0.contains(word) }, "\(name) must expose \(word): \(visited)")
        }
        for word in forbidden {
            XCTAssertFalse(visited.contains { $0.localizedCaseInsensitiveContains(word) }, "\(name) must not show \(word)")
        }
    }
    @MainActor private func scrollViews(_ view: UIView) -> [UIScrollView] {
        (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap { scrollViews($0) }
    }
    @MainActor private func snapshot(_ view: UIView, size: CGSize, url: URL) throws {
        var drawn = false
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            drawn = view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true)
        }
        XCTAssertTrue(drawn)
        try XCTUnwrap(image.pngData()).write(to: url)
    }
}
