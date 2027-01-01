import SwiftUI
import UIKit
import XCTest
@testable import Recap

final class OwnModelScreenTests: XCTestCase {
    @MainActor func testSetupStatesHaveAReadableNextActionInLightAndDark() async throws {
        let defaults = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        let items = FakeArchiveSecItems()
        let selection = OwnModelSelection(defaults: defaults, items: items)
        let provider = ProviderSettings(defaults: defaults, keys: FakeProviderKeys())
        let address = try OwnModelEndpoint("https://example.com")
        let long = OwnModelDescription(id: "A model with a deliberately very long name for the choice row")
        let stages: [(String, OwnModelSetupScreen.Stage, String)] = [
            ("address", .address, "Check"),
            ("checking", .checking, "Checking"),
            ("permission-denied", .permission, "Open iPhone Settings"),
            ("empty", .noModels, "Check Again"),
            ("models", .models(address, nil, [.init(id: "Example Model"), long]), "Use Model"),
        ]
        for (mode, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
            for (name, state, action) in stages {
                let view = OwnModelSetupScreen(provider: provider, selection: selection, stage: state)
                try await inspect(AnyView(view), name: name + "-" + mode, action: action, scheme: scheme)
            }
            try await inspect(AnyView(OwnModelAskFailureView(reason: "tools", message: nil, action: {})),
                              name: "ask-unsupported-" + mode, action: "Choose Another Model", scheme: scheme)
            try await inspect(AnyView(OwnModelAskFailureView(reason: "offline", message: nil, action: {})),
                              name: "ask-offline-" + mode, action: "Try Again", scheme: scheme)
            try await inspect(AnyView(OwnModelRecapWaitNotice()), name: "recap-waiting-" + mode,
                              action: "Waiting for your computer", scheme: scheme)
            _ = try selection.activate(endpoint: address, model: long, key: nil)
            let view = OwnModelSetupScreen(provider: provider, selection: selection)
            try await inspect(AnyView(view), name: "saved-" + mode, action: "Change Model", scheme: scheme)
            try selection.deactivate()
        }
    }

    @MainActor func testSetupCheckAllowsAutomaticButNotManualOnDeviceOnly() throws {
        let defaults = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        XCTAssertTrue(OwnModelSetupScreen.checkAllowed(defaults: defaults))
        defaults.set(NSNumber(value: 2), forKey: ServerProcessingMode.onDeviceOnlyKey)
        XCTAssertTrue(OwnModelSetupScreen.checkAllowed(defaults: defaults), "Automatic On-Device Only still allows setup Check")
        defaults.set(NSNumber(value: 1), forKey: ServerProcessingMode.onDeviceOnlyKey)
        XCTAssertFalse(OwnModelSetupScreen.checkAllowed(defaults: defaults), "Manual On-Device Only blocks setup Check")
    }

    @MainActor private func inspect(_ screen: AnyView, name: String, action: String, scheme: ColorScheme) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let size = scene.coordinateSpace.bounds.size
        let content = NavigationStack { screen }
            .environment(\.colorScheme, scheme).preferredColorScheme(scheme)
        try await LiveAccessibility.host(content, size: size, sizeClass: scene.traitCollection.horizontalSizeClass) { view in
            let elements = LiveAccessibility.elements(in: view)
            XCTAssertTrue(elements.contains { $0.label.localizedCaseInsensitiveContains(action) }, name)
            let image = UIGraphicsImageRenderer(bounds: view.bounds).image { _ in
                view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
            }
            let attachment = XCTAttachment(image: image)
            attachment.name = "Own Model \(name)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
}