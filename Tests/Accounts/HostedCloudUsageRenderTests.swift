import SwiftUI
import UIKit
@testable import Recap
import XCTest

final class HostedCloudUsageRenderTests: XCTestCase {
    @MainActor func testMonthlyUsageAndPausedNoticeRenderInBothThemes() async throws {
        let json = """
        {"features":["audio","recap","ask","summary"],"stop_reason":null,"request_limits":{},
        "audio":{"used":216000000,"reserved":0,"limit":216000000,"reset_at_ms":1800000000000},
        "recap":{"used":132,"reserved":0,"limit":300,"reset_at_ms":1800000000000},
        "ask":{"used":94,"reserved":0,"limit":300,"reset_at_ms":1800000000000},
        "summary":{"used":20,"reserved":0,"limit":400,"reset_at_ms":1799971200000}}
        """
        let usage = try JSONDecoder().decode(HostedCloudUsage.self, from: Data(json.utf8))
        let model = HostedCloudUsageModel(state: .ready(usage)) {
            XCTFail("Rendering a captured usage snapshot must not read the network.")
            return usage
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let size = scene.effectiveGeometry.coordinateSpace.bounds.size
        let sizeClass = scene.traitCollection.horizontalSizeClass
        for (appearance, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
            for type in [DynamicTypeSize.large, .accessibility5] {
                let screen = NavigationStack { HostedCloudUsageScreen(model: model, changeSetup: {}, refreshOnAppear: false) }
                    .environment(\.dynamicTypeSize, type).environment(\.colorScheme, scheme).preferredColorScheme(scheme)
                    .modifier(RecapThemeRoot())
                try await LiveAccessibility.host(screen, size: size, sizeClass: sizeClass) { view in
                    let nodes = LiveAccessibility.elements(in: view)
                    XCTAssertTrue(nodes.contains { $0.isHeader && $0.label == "Recap Cloud" })
                    attach(view, name: "recap-cloud-usage-\(appearance)-\(type.isAccessibilitySize ? "AX5" : "default")")
                }
                let homeNotice = HostedCloudLimitNotice(notice: try XCTUnwrap(HostedCloudUsageNotice.make(from: usage)), viewUsage: {})
                    .environment(\.dynamicTypeSize, type).environment(\.colorScheme, scheme).preferredColorScheme(scheme)
                    .modifier(RecapThemeRoot())
                try await LiveAccessibility.host(homeNotice, size: size, sizeClass: sizeClass) { view in
                    let nodes = LiveAccessibility.elements(in: view)
                    XCTAssertTrue(nodes.contains { $0.label.contains("Cloud transcription paused") })
                    XCTAssertTrue(nodes.contains { $0.label == "View Usage" && $0.isButton })
                }
            }
        }
    }

    @MainActor func testSignedOutUsageRendersSignInAgain() async throws {
        let model = HostedCloudUsageModel(state: .signedOut) {
            XCTFail("Rendering a signed-out snapshot must not read the network.")
            throw HostedCloudUsageClient.Failure.signedOut
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let size = scene.effectiveGeometry.coordinateSpace.bounds.size
        let sizeClass = scene.traitCollection.horizontalSizeClass
        let screen = NavigationStack { HostedCloudUsageScreen(model: model, changeSetup: {}, refreshOnAppear: false) }
            .modifier(RecapThemeRoot())
        try await LiveAccessibility.host(screen, size: size, sizeClass: sizeClass) { view in
            let nodes = LiveAccessibility.elements(in: view)
            XCTAssertTrue(nodes.contains { $0.label.contains("Sign in again") })
            XCTAssertTrue(nodes.contains { $0.label == "Check Again" && $0.isButton })
        }
    }

    @MainActor func testHostedAudioJobNoticeRendersLimitAndReset() async throws {
        let model = HostedCloudUsageModel(state: .signedOut) {
            XCTFail("The job notice must not read the network.")
            throw HostedCloudUsageClient.Failure.signedOut
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let size = scene.effectiveGeometry.coordinateSpace.bounds.size
        for (appearance, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
            for (label, wait) in [
                ("quota", ServerProcessingEngine.HostedAudioWait(reason: "hosted-pause:quota-exceeded", resetAt: 1_800_000_000_000)),
                ("too-long", .init(reason: "hosted-audio-too-long", resetAt: nil))
            ] {
                let view = List { HostedCloudHomeNotice(model: model, audioWait: wait, viewUsage: {}) }
                    .preferredColorScheme(scheme)
                    .modifier(RecapThemeRoot())
                try await LiveAccessibility.host(view, size: size, sizeClass: scene.traitCollection.horizontalSizeClass) { root in
                    let words = LiveAccessibility.elements(in: root).map { $0.label }.joined(separator: " ")
                    XCTAssertTrue(words.contains("Recording continues. Audio stays on this iPhone."))
                    XCTAssertEqual(words.contains("Resets "), label == "quota")
                    XCTAssertEqual(words.contains("too long"), label == "too-long")
                    attach(root, name: "hosted-audio-home-" + label + "-" + appearance)
                }
            }
        }
    }

    @MainActor private func attach(_ view: UIView, name: String) {
        let screenshot = UIGraphicsImageRenderer(size: view.bounds.size).image { _ in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
