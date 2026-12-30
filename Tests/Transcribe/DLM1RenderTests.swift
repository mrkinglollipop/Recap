import XCTest
import SwiftUI
import UIKit
@testable import Recap

final class DLM1RenderTests: XCTestCase {
    @MainActor func testDownloadRowsFoldedUnfoldedLightDarkAndLargestType() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("DLM1-shots")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for (pose, size, sizeClass) in [("folded", CGSize(width: 466, height: 678), UserInterfaceSizeClass.compact),
                                      ("unfolded", CGSize(width: 951, height: 669), .regular)] {
            for (mode, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
            for (typeName, type) in [("default", DynamicTypeSize.large), ("AX5", .accessibility5)] {
                let settings = TranscriberSettings(defaults: try AccountSettings(database: RecapDatabase(path: ":memory:")))
        settings.choice = .parakeet
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent("dlm1-render-" + UUID().uuidString)
                let session = FakeModelDownloadSession()
                settings.configureModels(root: directory, session: session)
                let task = Task { try? await settings.downloadModel(.ultra) }
                for _ in 0..<100 where session.started.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
                let listing = try XCTUnwrap(session.started.first)
                let file = directory.appendingPathComponent("listing.json")
                var page = try XCTUnwrap(JSONSerialization.jsonObject(with: ModelDownloadTests.listing(model: .ultra)) as? [[String: Any]])
                for index in page.indices { page[index]["size"] = 100_000_000 }
                try JSONSerialization.data(withJSONObject: page).write(to: file)
                session.event?(.finished(listing.key, file, HTTPURLResponse(url: listing.url, statusCode: 200, httpVersion: nil, headerFields: nil)))
                for payload in session.started.dropFirst() { session.event?(.progress(payload.key, 45_000_000, 100_000_000)) }
                // A cached, unselected row exposes Delete beside a separate not-downloaded row.
                for path in ["Preprocessor.mlmodelc/coremldata.bin", "Encoder.mlmodelc/coremldata.bin", "Decoder.mlmodelc/coremldata.bin", "JointDecisionv3.mlmodelc/coremldata.bin", "parakeet_vocab.json"] {
                    let target = ParakeetModel.bark3Clean.directory(in: directory).appendingPathComponent(path)
                    try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try Data([1]).write(to: target)
                }
                settings.refreshDownloads()
                defer { settings.cancelDownload(); task.cancel(); try? FileManager.default.removeItem(at: directory) }
                let view = NavigationStack {
                    Form { TranscriberSettingsSection(transcriber: settings) }.navigationTitle("Settings")
                }.environment(\.horizontalSizeClass, sizeClass).environment(\.dynamicTypeSize, type)
                    .environment(\.colorScheme, scheme).preferredColorScheme(scheme)
                try await capture(view, root: root, name: "\(pose)-\(mode)-\(typeName)", size: size, sizeClass: sizeClass)
            }
            }
        }
    }
    @MainActor private func capture<V: View>(_ view: V, root: URL, name: String, size: CGSize, sizeClass: UserInterfaceSizeClass) async throws {
        LiveAccessibility.enable()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene); window.frame = CGRect(origin: .zero, size: size)
        window.traitOverrides.horizontalSizeClass = sizeClass == .regular ? .regular : .compact
        let host = UIHostingController(rootView: view.frame(width: size.width, height: size.height))
        host.safeAreaRegions = []
        let container = UIViewController(); window.rootViewController = container
        container.addChild(host); container.view.addSubview(host.view); host.didMove(toParent: container)
        host.view.autoresizingMask = []
        host.view.frame = CGRect(origin: .zero, size: size)
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        try await Task.sleep(for: .milliseconds(500))
        host.view.frame = CGRect(origin: .zero, size: size)
        host.view.layoutIfNeeded()
        XCTAssertEqual(host.view.bounds.size, size)
        func scrolls(_ view: UIView) -> [UIScrollView] { (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap(scrolls) }
        var visited: [LiveAccessibility.Node] = []
        for page in 0..<16 {
            host.view.layoutIfNeeded()
            let nodes = LiveAccessibility.elements(in: host.view)
            visited += nodes
            let prefix = "\(name)-\(page)"
            let image = UIGraphicsImageRenderer(size: size).image { _ in
                XCTAssertTrue(host.view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true))
            }
            try XCTUnwrap(image.pngData()).write(to: root.appendingPathComponent(prefix + ".png"))
            let tree: [[String: Any]] = nodes.map { node in
                let frame = node.object.accessibilityFrame
                return ["label": node.label, "value": node.object.accessibilityValue ?? "", "button": node.isButton,
                        "selected": node.isSelected, "frame": [frame.minX, frame.minY, frame.width, frame.height]]
            }
            try JSONSerialization.data(withJSONObject: LiveAccessibility.jsonSafe(tree), options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent(prefix + ".json"))
            guard let scroll = scrolls(host.view).max(by: { $0.contentSize.height < $1.contentSize.height }) else { break }
            let bottom = max(-scroll.adjustedContentInset.top, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
            if scroll.contentOffset.y >= bottom - 1 { break }
            scroll.setContentOffset(CGPoint(x: 0, y: min(bottom, scroll.contentOffset.y + size.height * 0.55)), animated: false)
            try await Task.sleep(for: .milliseconds(250))
        }
        for model in ParakeetModel.allCases {
            XCTAssertTrue(visited.contains { $0.label.contains(model.title) && $0.isButton }, "\(name): missing \(model.title)")
        }
        XCTAssertTrue(visited.contains { $0.label.contains("Downloaded") }, "downloaded state missing")
        XCTAssertTrue(visited.contains { $0.label.contains("Downloading") }, "downloading state missing")
        XCTAssertTrue(visited.contains { $0.label.contains("Delete") && $0.isButton }, "removal missing")
        XCTAssertTrue(visited.contains { $0.label.contains("45%") }, "percent missing")
        XCTAssertTrue(visited.contains { $0.label.contains("Cancel") && $0.isButton }, "cancel missing")
        XCTAssertTrue(visited.contains { $0.label == "Download Parakeet" && $0.isButton }, "independent download missing")
        XCTAssertTrue(visited.contains { $0.label.contains("Parakeet") && $0.isSelected }, "selection missing")
    }
}
