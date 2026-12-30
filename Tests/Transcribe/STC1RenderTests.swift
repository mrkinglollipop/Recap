import XCTest
import SwiftUI
import UIKit
@testable import Recap

final class STC1RenderTests: XCTestCase {
    @MainActor func testCloudDefaultAndPricedSelectionInBothPosesAndColorSchemes() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("STC1-shots")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let keys = FakeProviderKeys()
        try keys.save(TestProviderSecrets.value, for: .openrouter)
        let token = UUID().uuidString
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ProviderStub.self]
        configuration.httpAdditionalHeaders = ["X-Recap-Test": token]
        ProviderStub.install(token: token, data: Data(#"{"data":[{"id":"x-ai/grok-stt-2.0","name":"SpaceXAI: Grok STT 2.0","architecture":{"input_modalities":["audio"],"output_modalities":["transcription"]},"pricing":{"prompt":"0.0000277777777778"}},{"id":"not-stt","name":"Chat must not appear","architecture":{"input_modalities":["text"],"output_modalities":["text"]}}]}"#.utf8), status: 200, headers: [:])
        defer { ProviderStub.remove(token: token) }
        let client = OpenRouterTranscriber(configuration: configuration)
        let provider = ProviderSettings(defaults: try AccountSettings(database: RecapDatabase(path: ":memory:")), keys: keys)
        for (pose, size, sizeClass) in [("folded", CGSize(width: 466, height: 678), UserInterfaceSizeClass.compact), ("unfolded", CGSize(width: 951, height: 669), .regular)] {
            for (mode, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
                let settings = TranscriberSettings(defaults: try AccountSettings(database: RecapDatabase(path: ":memory:")), keys: keys)
                await settings.loadModels(client: client, keys: keys)
                XCTAssertEqual(settings.models.map(\.id), ["x-ai/grok-stt-2.0"])
                let view = NavigationStack {
                    Form { TranscriberSettingsSection(transcriber: settings, provider: provider) }.navigationTitle("Settings")
                }.environment(\.horizontalSizeClass, sizeClass).environment(\.colorScheme, scheme).preferredColorScheme(scheme)
                try await LiveAccessibility.host(view, size: size) { rendered in
                    try await Task.sleep(for: .milliseconds(300))
                    let nodes = LiveAccessibility.elements(in: rendered)
                    XCTAssertTrue(nodes.contains { ($0.label + ($0.object.accessibilityValue ?? "")).contains("$0.10 / hour") })
                    XCTAssertFalse(nodes.contains { $0.label.contains("Chat must not appear") })
                    let image = UIGraphicsImageRenderer(size: size).image { _ in
                        XCTAssertTrue(rendered.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true))
                    }
                    let prefix = "\(pose)-\(mode)"
                    try XCTUnwrap(image.pngData()).write(to: root.appendingPathComponent(prefix + ".png"))
                    let tree: [[String: Any]] = nodes.map { node in
                        let frame = node.object.accessibilityFrame
                        return ["label": node.label, "value": node.object.accessibilityValue ?? "", "button": node.isButton, "frame": [frame.minX, frame.minY, frame.width, frame.height]]
                    }
                    try JSONSerialization.data(withJSONObject: LiveAccessibility.jsonSafe(tree), options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent(prefix + ".json"))
                }
            }
        }
    }
}
