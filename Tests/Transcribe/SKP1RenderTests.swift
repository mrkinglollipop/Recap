import XCTest
import SwiftUI
import UIKit
@testable import Recap

final class SKP1RenderTests: XCTestCase {
    /// Transcription settings say what runs now, and Cloud Model reads as Cloud's own setting.
    @MainActor func testSettingsShowActiveEngineAndCloudModelUnderCloudInBothColorSchemes() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("SKP1-shots")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let keys = FakeProviderKeys()
        try keys.save(TestProviderSecrets.value, for: .openrouter)
        let token = UUID().uuidString
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ProviderStub.self]
        configuration.httpAdditionalHeaders = ["X-Recap-Test": token]
        ProviderStub.install(token: token, data: Data(#"{"data":[{"id":"x-ai/grok-stt-2.0","name":"Grok Speech to Text 2.0","architecture":{"input_modalities":["audio"],"output_modalities":["transcription"]},"pricing":{"prompt":"0.0000277777777778"}}]}"#.utf8), status: 200, headers: [:])
        defer { ProviderStub.remove(token: token) }
        let client = OpenRouterTranscriber(configuration: configuration)
        let provider = ProviderSettings(defaults: try AccountSettings(database: RecapDatabase(path: ":memory:")), keys: keys)
        let routes: [(String, TranscriberRoute)] = [
            ("cloud", CTX1Tests.route(.cloud)),
            ("nokey", CTX1Tests.route(.cloud, hasKey: false, parakeet: true))]
        for (state, route) in routes {
            for (pose, size) in [("folded", CGSize(width: 466, height: 678)), ("unfolded", CGSize(width: 951, height: 669))] {
                for (mode, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
                    let settings = TranscriberSettings(defaults: try AccountSettings(database: RecapDatabase(path: ":memory:")), keys: keys)
                    settings.choice = .cloud
                    await settings.loadModels(client: client, keys: keys)
                    settings.activeRoute = .resolve(choice: .cloud, onDeviceOnly: false, hasNetwork: true, hasKey: route.reason == nil,
                        parakeetCached: true, appleFallback: false, cloudFailure: nil, model: settings.model,
                        modelName: TranscriberRoute.modelName(settings.model, catalog: settings.models))
                    let view = NavigationStack {
                        TranscriptionSettingsScreen(transcriber: settings, provider: provider, namesCount: 12, prepare: false)
                    }.environment(\.colorScheme, scheme).preferredColorScheme(scheme)
                    try await LiveAccessibility.host(view, size: size) { rendered in
                        try await Task.sleep(for: .milliseconds(300))
                        let nodes = LiveAccessibility.elements(in: rendered)
                        let expected = state == "cloud" ? "Using Cloud · Grok Speech to Text 2.0" : "Cloud waiting for an OpenRouter key"
                        let active = try XCTUnwrap(nodes.first { $0.label.contains(expected) }, "\(state): the active-engine line")
                        let cloud = try XCTUnwrap(nodes.first { $0.label.hasPrefix("Cloud") && $0.label.contains("Most accurate") })
                        let model = try XCTUnwrap(nodes.first { $0.label.contains("Cloud Model") })
                        let skip = try XCTUnwrap(nodes.first { $0.label.contains("Skip silence") })
                        let phone = try XCTUnwrap(nodes.first { $0.label.hasPrefix("On iPhone") })
                        let y = { (node: LiveAccessibility.Node) in node.object.accessibilityFrame.minY }
                        XCTAssertLessThan(y(active), y(cloud), "The active engine is at the top")
                        XCTAssertLessThan(y(model), y(skip)); XCTAssertLessThan(y(skip), y(phone));
                        XCTAssertLessThan(y(cloud), y(model)); XCTAssertLessThan(y(model), y(phone), "Cloud Model sits directly under Cloud")
                        XCTAssertTrue((model.label + (model.object.accessibilityValue ?? "")).contains("Grok Speech to Text 2.0"), "The catalog name, not the raw id")
                        let image = UIGraphicsImageRenderer(size: size).image { _ in
                            XCTAssertTrue(rendered.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true))
                        }
                        let prefix = "settings-\(state)-\(pose)-\(mode)"
                        try XCTUnwrap(image.pngData()).write(to: root.appendingPathComponent(prefix + ".png"))
                    }
                }
            }
        }
    }
}
