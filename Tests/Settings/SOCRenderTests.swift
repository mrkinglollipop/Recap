import XCTest
import SwiftUI
import UIKit
@testable import Recap

final class SOCRenderTests: XCTestCase {
    @MainActor func testTranscriptionAndCloudPickerInBothPosesAndTypeSizes() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("SOC-shots")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let keys = FakeProviderKeys()
        try keys.save(TestProviderSecrets.value, for: .openrouter)
        let token = UUID().uuidString
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ProviderStub.self]
        configuration.httpAdditionalHeaders = ["X-Recap-Test": token]
        ProviderStub.install(token: token, data: Data(#"{"data":[{"id":"x-ai/grok-stt-2.0","name":"Grok Speech to Text","architecture":{"input_modalities":["audio"],"output_modalities":["transcription"]},"pricing":{"prompt":"0.0000277777777778"}},{"id":"chat","name":"Chat must not appear","architecture":{"input_modalities":["text"],"output_modalities":["text"]}}]}"#.utf8), status: 200, headers: [:])
        defer { ProviderStub.remove(token: token) }
        let client = OpenRouterTranscriber(configuration: configuration)
        for (pose, size, sizeClass) in [("folded", CGSize(width: 466, height: 678), UserInterfaceSizeClass.compact),
                                      ("unfolded", CGSize(width: 951, height: 669), .regular)] {
            for (typeName, type) in [("default", DynamicTypeSize.large), ("AX5", .accessibility5)] {
                let settings = TranscriberSettings(defaults: try AccountSettings(database: RecapDatabase(path: ":memory:")), keys: keys)
                let provider = ProviderSettings(defaults: try AccountSettings(database: RecapDatabase(path: ":memory:")), keys: keys)
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent("soc-render-" + UUID().uuidString)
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
                for payload in session.started.dropFirst() { session.event?(.progress(payload.key, 42_000_000, 100_000_000)) }
                defer { settings.cancelDownload(); task.cancel(); try? FileManager.default.removeItem(at: directory) }
                let view = NavigationStack {
                    TranscriptionSettingsScreen(transcriber: settings, provider: provider, namesCount: 38, prepare: false)
                }.environment(\.horizontalSizeClass, sizeClass).environment(\.dynamicTypeSize, type)
                try await capture(view, root: root, name: "\(pose)-\(typeName)-screen", size: size,
                                  required: ["Cloud", "On iPhone", "Cloud Model", "Parakeet", "Parakeet Ultra", "Bark 3 Clean", "Apple", "Names from People", "42%", "Stop Parakeet Ultra"])
                let local = TranscriberSettings(defaults: try AccountSettings(database: RecapDatabase(path: ":memory:")), keys: FakeProviderKeys())
                local.configureDownloads(cached: { _ in false }, fetch: { _ in throw TranscriptionError.unavailable }, remove: { _ in })
                do { try await local.ensureDownloaded(.standard, wifi: false) } catch { }
                await local.requestDownload(.bark3Clean)
                let localProvider = ProviderSettings(defaults: try AccountSettings(database: RecapDatabase(path: ":memory:")), keys: FakeProviderKeys())
                let offline = NavigationStack {
                    TranscriptionSettingsScreen(transcriber: local, provider: localProvider, namesCount: 0, prepare: false)
                }.environment(\.horizontalSizeClass, sizeClass).environment(\.dynamicTypeSize, type)
                try await capture(offline, root: root, name: "\(pose)-\(typeName)-offline", size: size,
                                  required: ["Waiting for Wi-Fi", "Download failed", "Names from People"])
                let picker = NavigationStack {
                    CloudTranscriptionModelPicker(transcriber: settings, provider: provider,
                        load: { await settings.loadModels(client: client, keys: keys) })
                }.environment(\.horizontalSizeClass, sizeClass).environment(\.dynamicTypeSize, type)
                try await capture(picker, root: root, name: "\(pose)-\(typeName)-picker", size: size,
                                  required: ["Grok Speech to Text", "$0.10 / hour"])
                XCTAssertEqual(settings.models.map(\.id), ["x-ai/grok-stt-2.0"], "Opening automatically loads STT models only")
            }
        }
    }

    @MainActor private func capture<V: View>(_ view: V, root: URL, name: String, size: CGSize, required: [String]) async throws {
        LiveAccessibility.enable()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene); window.frame = CGRect(origin: .zero, size: size)
        window.traitOverrides.horizontalSizeClass = size.width > 500 ? .regular : .compact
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
        let rendered = host.view!
        do {
            func scrolls(_ view: UIView) -> [UIScrollView] { (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap(scrolls) }
            var visited: [String] = []
            for page in 0..<16 {
                rendered.layoutIfNeeded()
                let nodes = LiveAccessibility.elements(in: rendered)
                visited += nodes.map { $0.label + " " + ($0.object.accessibilityValue ?? "") }
                let image = UIGraphicsImageRenderer(size: size).image { _ in
                    XCTAssertTrue(rendered.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true))
                }
                try XCTUnwrap(image.pngData()).write(to: root.appendingPathComponent("\(name)-\(page).png"))
                let tree = nodes.map { ["label": $0.label, "value": $0.object.accessibilityValue ?? ""] }
                try JSONSerialization.data(withJSONObject: tree, options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent("\(name)-\(page).json"))
                guard let scroll = scrolls(rendered).max(by: { $0.contentSize.height < $1.contentSize.height }) else { break }
                let bottom = max(-scroll.adjustedContentInset.top, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
                if scroll.contentOffset.y >= bottom - 1 { break }
                scroll.setContentOffset(CGPoint(x: 0, y: min(bottom, scroll.contentOffset.y + size.height * 0.55)), animated: false)
                try await Task.sleep(for: .milliseconds(250))
            }
            for label in required { XCTAssertTrue(visited.contains { $0.contains(label) }, "\(name): missing \(label)") }
            XCTAssertFalse(visited.contains { $0.contains("Chat must not appear") })
        }
    }
}
