import XCTest
import SwiftUI
import UIKit
@testable import Recap

/// Native renders are review evidence, not a replacement for the device/VoiceOver acceptance pass.
final class ImportUIReviewTests: XCTestCase {
    @MainActor private func capture<V: View>(_ view: V, name: String, size: CGSize, type: DynamicTypeSize = .large) async throws {
        let root = view.environment(\.dynamicTypeSize, type).environment(\.locale, Locale(identifier: "en_US"))
            .environment(\.colorScheme, .dark).preferredColorScheme(.dark).frame(width: size.width, height: size.height)
        let host = UIHostingController(rootView: root)
        host.safeAreaRegions = []
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene); window.frame = CGRect(origin: .zero, size: size)
        let container = UIViewController()
        window.overrideUserInterfaceStyle = .dark
        window.rootViewController = container
        container.addChild(host); container.view.addSubview(host.view); host.didMove(toParent: container)
        host.view.autoresizingMask = []
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        host.view.frame = window.bounds; host.view.setNeedsLayout(); host.view.layoutIfNeeded()
        try await Task.sleep(nanoseconds: 300_000_000)
        host.view.frame = CGRect(origin: .zero, size: size); host.view.layoutIfNeeded()
        let renderer = UIGraphicsImageRenderer(size: size)
        var drawn = false
        let image = renderer.image { _ in drawn = host.view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true) }
        XCTAssertTrue(drawn, "The native view must render before its image is review evidence")
        let rootURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let folder = rootURL.appendingPathComponent("build/fix1-ui")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
    }
    @MainActor func testRenderImportStatesAndAccessibilitySampleSheet() async throws {
        for state in ["check-found", "check-no-date", "check-picker", "check-limits"] {
            try await capture(ImportCheckView(model: .fixture(state)), name: state, size: CGSize(width: 440, height: 900))
        }
        try await capture(ImportProgressView(model: .fixture("added")).padding(24), name: "added", size: CGSize(width: 466, height: 400))
        try await capture(ImportSampleRoot(state: "progress").environment(\.horizontalSizeClass, .regular), name: "progress-unfolded", size: CGSize(width: 951, height: 669))
        try await capture(ImportSampleRoot(state: "no-speech").environment(\.horizontalSizeClass, .compact), name: "no-speech", size: CGSize(width: 466, height: 678))
        try await capture(PendantSheet(sample: true), name: "pendant-AX5", size: CGSize(width: 466, height: 678), type: .accessibility5)
    }
    @MainActor func testFix2RenderFrame01And07RecordingRows() async throws {
        for state in ["imports", "progress", "finishing"] {
            let model = ImportsModel.fixture(state)
            model.screen = nil // Expose the rows behind the progress/finishing overlay for review.
            try await capture(NavigationStack { ImportsView(model: model) }, name: "fix2-rows-" + state, size: CGSize(width: 440, height: 900))
        }
    }
}
