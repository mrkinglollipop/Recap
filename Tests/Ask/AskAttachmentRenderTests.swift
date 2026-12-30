import XCTest
import SwiftUI
import Speech
@testable import Recap

@MainActor final class AskAttachmentRenderTests: XCTestCase {
    func testSpeechAvailabilityOnPinnedSimulator() async {
        let available = SpeechTranscriber.isAvailable
        let installed = await SpeechTranscriber.installedLocales
        print("ASK2 SpeechTranscriber available=\(available), installedLocales=\(installed.map(\.identifier))")
        XCTAssertFalse(UnavailableAskDictation().available)
    }
    func testUnavailableLiveMicIsHidden() async throws {
        let suite = "ask2.unavailable." + UUID().uuidString, defaults = AccountSettings(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AskCoordinator(database: nil, service: nil, choices: AskModelSettings(defaults: defaults, keys: AskToolFixture.Keys()))
        let nodes = try await LiveAccessibility.host(AskSheet(model: model), size: CGSize(width: 466, height: 678), sizeClass: .compact) { LiveAccessibility.elements(in: $0) }
        XCTAssertTrue(nodes.contains { $0.label == "Attach file" })
        XCTAssertFalse(nodes.contains { $0.label == "Dictate question" })
        model.addAttachment(AskAttachmentTests.text); model.draft = "Compare the attached plan."
        try await capture(model, name: "input-unavailable-folded-light", size: CGSize(width: 466, height: 678), sizeClass: .compact, scheme: .light, sent: false)
    }
    func testRenderInputAndSentChipsFoldedUnfoldedLightDark() async throws {
        for (name, size, sizeClass) in [("folded", CGSize(width: 466, height: 678), UserInterfaceSizeClass.compact), ("unfolded", CGSize(width: 951, height: 669), .regular)] {
            for (mode, scheme) in [("light", ColorScheme.light), ("dark", ColorScheme.dark)] {
                let f = try AskToolFixture()
                let suite = "ask2.render." + UUID().uuidString, defaults = AccountSettings(suiteName: suite)!
                defer { defaults.removePersistentDomain(forName: suite) }
                let choices = AskModelSettings(defaults: defaults, keys: AskToolFixture.Keys())
                let model = AskCoordinator(database: f.database, service: f.service(AskFakeHTTP([AskToolFixture.response(text: "Cedar boards cost $4,800.")])), choices: choices, dictation: AskDictationFake())
                model.draft = "Compare the attached plan."
                model.addAttachment(AskAttachmentTests.text)
                try await capture(model, name: "input-\(name)-\(mode)", size: size, sizeClass: sizeClass, scheme: scheme, sent: false)
                model.submit(); await model.settle()
                model.addAttachment(AskAttachmentTests.pdf)
                try await capture(model, name: "sent-\(name)-\(mode)", size: size, sizeClass: sizeClass, scheme: scheme, sent: true)
            }
        }
    }
    private func capture(_ model: AskCoordinator, name: String, size: CGSize, sizeClass: UserInterfaceSizeClass, scheme: ColorScheme, sent: Bool) async throws {
        LiveAccessibility.enable()
        let root = AskSheet(model: model).environment(\.horizontalSizeClass, sizeClass).environment(\.colorScheme, scheme).preferredColorScheme(scheme)
        let host = UIHostingController(rootView: root); host.safeAreaRegions = []
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene); window.frame = CGRect(origin: .zero, size: size)
        window.traitOverrides.horizontalSizeClass = sizeClass == .compact ? .compact : .regular
        window.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
        let container = UIViewController(); window.rootViewController = container
        container.addChild(host); container.view.addSubview(host.view); host.didMove(toParent: container)
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        host.view.frame = CGRect(origin: .zero, size: size); host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(500))
        host.view.frame = CGRect(origin: .zero, size: size); host.view.layoutIfNeeded()
        let nodes = LiveAccessibility.elements(in: host.view)
        let labels = nodes.map(\.label).joined(separator: "\n")
        XCTAssertTrue(labels.contains("Attach file"), labels)
        XCTAssertEqual(labels.contains("Dictate question"), model.dictationAvailable, labels)
        XCTAssertTrue(labels.contains(sent ? "Remove attachment: plan.pdf" : "Remove attachment: notes.txt"), labels)
        if sent { XCTAssertTrue(labels.contains("Open attachment: notes.txt"), labels) }
        let format = UIGraphicsImageRendererFormat(); format.scale = 2
        var drawn = false
        let image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            drawn = host.view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true)
        }
        XCTAssertTrue(drawn)
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("ASK2-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
        try nodes.map(\.description).joined(separator: "\n").write(to: folder.appendingPathComponent(name + "-tree.txt"), atomically: true, encoding: .utf8)
    }
}
