import XCTest
import SwiftUI
import UIKit
@testable import Recap

/// T2: native renders of the actual Home and Settings/Imports views in both Duo poses.
final class T2UIReviewTests: XCTestCase {
    @MainActor private func capture<V: View>(_ view: V, name: String, size: CGSize,
        sizeClass: UserInterfaceSizeClass, scrollToBottom: Bool = false,
        inspect: ((UIView) throws -> Void)? = nil) async throws {
        LiveAccessibility.enable()
        let root = view.environment(\.dynamicTypeSize, .large).environment(\.locale, Locale(identifier: "en_US"))
            .environment(\.horizontalSizeClass, sizeClass).environment(\.colorScheme, .dark)
            .preferredColorScheme(.dark).frame(width: size.width, height: size.height)
        let host = UIHostingController(rootView: root)
        host.safeAreaRegions = []
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene); window.frame = CGRect(origin: .zero, size: size)
        window.traitOverrides.horizontalSizeClass = sizeClass == .regular ? .regular : .compact
        let container = UIViewController(); window.rootViewController = container
        window.overrideUserInterfaceStyle = .dark
        container.addChild(host); container.view.addSubview(host.view); host.didMove(toParent: container)
        host.view.autoresizingMask = []; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        host.view.frame = window.bounds; host.view.layoutIfNeeded()
        try await Task.sleep(nanoseconds: 500_000_000)
        if scrollToBottom {
            for _ in 0..<4 {
                // Scroll whenever the content and its bar insets are taller than the view: a list that fits without
                // the sidebar's bottom search bar still scrolls its last card clear of that bar.
                for scroll in scrollViews(host.view) where scroll.contentSize.height + scroll.adjustedContentInset.top
                    + scroll.adjustedContentInset.bottom > scroll.bounds.height {
                    scroll.setContentOffset(CGPoint(x: 0, y: max(-scroll.adjustedContentInset.top,
                        scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)), animated: false)
                }
                host.view.layoutIfNeeded()
                try await Task.sleep(nanoseconds: 150_000_000)
            }
        }
        host.view.frame = CGRect(origin: .zero, size: size); host.view.layoutIfNeeded()
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("T2-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var drawn = false
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            drawn = host.view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true)
        }
        XCTAssertTrue(drawn)
        try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
        let nodes = LiveAccessibility.elements(in: host.view)
        try nodes.map(\.description).joined(separator: "\n").write(to: folder.appendingPathComponent(name + "-tree.txt"), atomically: true, encoding: .utf8)
        try inspect?(host.view)
    }

    @MainActor private func scrollViews(_ view: UIView) -> [UIScrollView] {
        (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap { scrollViews($0) }
    }

    @MainActor func testHomeLastCardClearsSystemSearchInBothDuoPoses() async throws {
        let restoreSidebar = LiveAccessibility.showSidebar()
        defer { restoreSidebar() }
        let sample = RecapSampleDay.conversations()
        let last = try XCTUnwrap(sample.min { $0.start < $1.start })
        for (name, size, pose) in poses {
            let home = RecapsList(conversations: sample, updatedAt: nil, playback: nil, sample: true)
            try await capture(home, name: "home-bottom-" + name, size: size, sizeClass: pose, scrollToBottom: true) { view in
                let nodes = LiveAccessibility.elements(in: view)
                let card = try XCTUnwrap(nodes.first { $0.label == last.accessibilityLabel })
                let search = try XCTUnwrap(nodes.first { $0.label == "Search" || $0.label == "Search recaps" })
                XCTAssertFalse(card.object.accessibilityFrame.isEmpty)
                XCTAssertFalse(search.object.accessibilityFrame.isEmpty)
                if pose == .regular {
                    XCTAssertLessThan(search.object.accessibilityFrame.midX, card.object.accessibilityFrame.maxX,
                        "Unfolded search belongs to the sidebar")
                }
                let scrolls = self.scrollViews(view).map { "\(type(of: $0)) bounds=\($0.bounds) content=\($0.contentSize) inset=\($0.adjustedContentInset) offset=\($0.contentOffset)" }
                XCTAssertFalse(card.object.accessibilityFrame.intersects(search.object.accessibilityFrame),
                    "The entire final card must clear system search in \(name): card \(card.object.accessibilityFrame) search \(search.object.accessibilityFrame) scrolls \(scrolls.joined(separator: " ; "))")
            }
        }
    }

    @MainActor func testImportsEmptyStateAndSystemBackInBothDuoPoses() async throws {
        let suite = "T2.UI." + UUID().uuidString
        let defaults = try XCTUnwrap(AccountSettings(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ProviderSettings(defaults: defaults, keys: FakeKeys())
        for (name, size, pose) in poses {
            let model = ImportsModel(sample: true); model.ready = true
            try await capture(ProviderSettingsView(settings: settings, importModel: model, showImports: true),
                name: "imports-empty-" + name, size: size, sizeClass: pose) { view in
                let labels = LiveAccessibility.elements(in: view).map(\.label)
                XCTAssertTrue(labels.contains("Nothing Imported Yet"))
                XCTAssertFalse(labels.contains("Back to Settings"))
                if pose == .compact {
                    let root = try XCTUnwrap(view.window?.rootViewController)
                    @MainActor func nativeBacks() -> [UINavigationController] {
                        self.controllers(root).compactMap { $0 as? UINavigationController }.filter {
                            $0.navigationBar.backItem != nil && $0.navigationBar.topItem?.hidesBackButton == false
                        }
                    }
                    // Navigation bar settles asynchronously; under full-suite load a fixed sleep is not enough.
                    var tries = 0
                    while nativeBacks().count != 1 && tries < 40 {
                        RunLoop.current.run(until: Date().addingTimeInterval(0.25)); tries += 1
                    }
                    let backs = nativeBacks()
                    XCTAssertEqual(backs.count, 1, "Exactly one native system Back returns to Settings")
                }
            }
        }
    }

    @MainActor private func controllers(_ root: UIViewController) -> [UIViewController] {
        [root] + root.children.flatMap { controllers($0) }
    }

    private var poses: [(String, CGSize, UserInterfaceSizeClass)] {
        [("folded", CGSize(width: 466, height: 678), .compact),
         ("unfolded", CGSize(width: 951, height: 669), .regular)]
    }
}
