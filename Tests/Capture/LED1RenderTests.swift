import XCTest
import SwiftUI
@testable import Recap

final class LED1RenderTests: XCTestCase {
    @MainActor func testLightSettingFoldedUnfoldedDefaultLargestAndMissingCharacteristic() async throws {
        for (pose, size, widthClass) in [("folded", CGSize(width: 466, height: 678), UserInterfaceSizeClass.compact),
                                        ("unfolded", CGSize(width: 951, height: 669), .regular)] {
            for (text, type) in [("default", DynamicTypeSize.large), ("AX5", .accessibility5)] {
                for (available, selection) in [(true, PendantLight.normal), (true, .dimWhileRecording), (true, .off), (false, .normal)] {
                    let transport = ScriptedTransport()
                    let session = CaptureSession(transport: transport, persistence: MemoryPersistence(), scheduler: ManualScheduler(),
                                                 preferences: UserDefaults(suiteName: "LED1.Render.\(UUID().uuidString)")!)
                    session.selectPendantLight(selection)
                    let device = UUID()
                    session.start(); transport.emit(.power(true)); session.select(device); transport.emit(.connected(device))
                    transport.emit(.characteristics([OmiGATT.audioData], primary: true))
                    transport.emit(.characteristics(available ? [OmiGATT.ledDimRatio] : [], primary: false))
                    if available {
                        transport.emit(.written(OmiGATT.ledDimRatio)); transport.emit(.value(OmiGATT.ledDimRatio, Data([selection == .off ? 0 : 50])))
                    }
                    let view = Form { MicGainSettingsSection(session: session) }
                    try await capture(view, name: "light-\(pose)-\(text)-\(available ? selection.rawValue : "missing")",
                                      size: size, widthClass: widthClass, type: type,
                                      required: ["Mic gain", "Pendant light", selection.label,
                                                 available ? (selection == .off ? "Off saved · applies on next light change" : "Normal brightness saved · applies on next light change") : PendantLightSettingsRows.reason(available: false)]
                                        + (type.isAccessibilitySize ? PendantLight.allCases.map(\.label) : []))
                }
            }
        }
        try await capture(Form { MicGainSettingsSection() }, name: "production-section-disconnected",
                          size: CGSize(width: 466, height: 678), widthClass: .compact, type: .large,
                          required: ["Mic gain", "Pendant light", "Connect your pendant"])
    }

    @MainActor private func capture<V: View>(_ view: V, name: String, size: CGSize, widthClass: UserInterfaceSizeClass,
                                             type: DynamicTypeSize, required: [String]) async throws {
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
        var exposedLabels = nodes.map(\.label)
        let footerParagraphs = ["Lower gain if loud speech clips. Off hides charging and warning lights too."]
        func visibleFooterParagraphs(_ elements: [LiveAccessibility.Node]) -> Set<String> {
            Set(footerParagraphs.filter { paragraph in
                elements.contains {
                    let rect = $0.object.accessibilityFrame
                    return $0.label.contains(paragraph) && rect.minY >= 0 && rect.maxY <= size.height
                }
            })
        }
        var visibleParagraphs = visibleFooterParagraphs(nodes)
        let rootURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let folder = rootURL.appendingPathComponent("LED2-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let tree: [[String: Any]] = nodes.map {
            let rect = $0.object.accessibilityFrame
            return ["label": $0.label, "header": $0.isHeader, "button": $0.isButton,
                    "disabled": $0.object.accessibilityTraits.contains(.notEnabled), "x": rect.minX, "y": rect.minY, "width": rect.width, "height": rect.height]
        }
        try JSONSerialization.data(withJSONObject: LiveAccessibility.jsonSafe(["viewport": ["width": size.width, "height": size.height], "elements": tree]),
                                   options: [.prettyPrinted, .sortedKeys]).write(to: folder.appendingPathComponent(name + ".json"))
        try snapshot(host.view, size: size, url: folder.appendingPathComponent(name + ".png"))
        if let scroll = scrollViews(host.view).first, scroll.contentSize.height > scroll.bounds.height {
            var bottom = max(0, scroll.contentSize.height - scroll.bounds.height)
            var offset = min(bottom, scroll.bounds.height * 0.25), page = 1
            while offset > 0 {
                scroll.setContentOffset(CGPoint(x: 0, y: offset), animated: false)
                try await Task.sleep(for: .milliseconds(150)); host.view.layoutIfNeeded()
                let scrollNodes = LiveAccessibility.elements(in: host.view)
                exposedLabels.append(contentsOf: scrollNodes.map(\.label))
                visibleParagraphs.formUnion(visibleFooterParagraphs(scrollNodes))
                let scrollTree: [[String: Any]] = scrollNodes.map {
                    let rect = $0.object.accessibilityFrame
                    return ["label": $0.label, "header": $0.isHeader, "button": $0.isButton,
                            "disabled": $0.object.accessibilityTraits.contains(.notEnabled),
                            "x": rect.minX, "y": rect.minY, "width": rect.width, "height": rect.height]
                }
                try JSONSerialization.data(withJSONObject: LiveAccessibility.jsonSafe(["viewport": ["width": size.width, "height": size.height], "elements": scrollTree]),
                                           options: [.prettyPrinted, .sortedKeys]).write(to: folder.appendingPathComponent(name + "-scroll\(page).json"))
                try snapshot(host.view, size: size, url: folder.appendingPathComponent(name + "-scroll\(page).png"))
                // Form lazily lays out its footer; scrolling can grow contentSize.
                bottom = max(0, scroll.contentSize.height - scroll.bounds.height)
                if offset >= bottom { break }
                XCTAssertLessThan(page, 10, "small settings form must reach its footer")
                if page >= 10 { break }
                offset = min(bottom, offset + scroll.bounds.height * 0.25); page += 1
            }
        }
        XCTAssertEqual(visibleParagraphs, Set(footerParagraphs), "\(name) must render each whole footer paragraph inside a captured viewport")
        for word in required {
            XCTAssertTrue(exposedLabels.contains { $0.contains(word) }, "\(name) must expose \(word) while scrolling: \(exposedLabels)")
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
