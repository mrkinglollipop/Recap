import XCTest
import SwiftUI
import UIKit
@testable import Recap

final class TextImportRenderTests: XCTestCase {
    @MainActor func testTextImportFoldedAndUnfoldedRenders() async throws {
        let f = try ImportFixture()
        let model = ImportsModel(placement: f.placement); model.ready = true
        model.paste("Mark: IMT native clipboard passage.\n\nAlex: We will bring the garden forms on Saturday.")
        for _ in 0..<200 {
            if model.screen == .check { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(model.screen, .check)
        model.ownerSpeaker = "Mark"
        for (name, size, horizontal) in [("folded", CGSize(width: 466, height: 678), UserInterfaceSizeClass.compact),
                                         ("unfolded", CGSize(width: 951, height: 669), UserInterfaceSizeClass.regular)] {
            model.screen = nil
            try await capture(NavigationStack { ImportsView(model: model, presentsFlow: false) }, name: "imports-" + name, size: size, horizontal: horizontal)
            model.screen = .check
            try await capture(ImportFlowView(model: model), name: "check-" + name, size: size, horizontal: horizontal)
            model.screen = .progress
            try await capture(ImportFlowView(model: model), name: "progress-" + name, size: size, horizontal: horizontal)
            model.screen = .added
            model.selected = OutsideImport(id: 1, uid: "render", start: Int64(Date().timeIntervalSince1970 * 1000), duration: 0,
                                           timeKnown: false, state: "ready", createdAt: 0, hasForgotten: false, kind: "text", timing: "estimated")
            try await capture(ImportFlowView(model: model), name: "added-" + name, size: size, horizontal: horizontal)
            model.screen = .failed; model.failure = ImportTextError.nothingToImport.message
            try await capture(ImportFlowView(model: model), name: "failed-" + name, size: size, horizontal: horizontal)
        }
    }
    @MainActor private func capture<V: View>(_ view: V, name: String, size: CGSize, horizontal: UserInterfaceSizeClass) async throws {
        let host = UIHostingController(rootView: view.environment(\.horizontalSizeClass, horizontal).environment(\.colorScheme, .dark).preferredColorScheme(.dark))
        host.safeAreaRegions = []
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene); window.frame = CGRect(origin: .zero, size: size)
        window.overrideUserInterfaceStyle = .dark
        let container = UIViewController(); window.rootViewController = container
        container.addChild(host); container.view.addSubview(host.view); host.didMove(toParent: container)
        host.view.autoresizingMask = []; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        host.view.frame = CGRect(origin: .zero, size: size); host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(350))
        host.view.frame = CGRect(origin: .zero, size: size); host.view.layoutIfNeeded()
        var drawn = false
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            drawn = host.view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true)
        }
        XCTAssertTrue(drawn)
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let folder = root.appendingPathComponent("build/imt-ui")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
    }
}
