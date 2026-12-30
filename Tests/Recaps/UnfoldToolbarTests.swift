import XCTest
import SwiftUI
@testable import Recap

/// Unfolding the Duo with a recap open moves it from the collapsed stack into the detail column's own navigation
/// controller. The inset player and the Ask spark (R168) must stay on screen and in the accessibility tree afterwards,
/// as they are when the app launches unfolded.
///
/// Note: a hosted window does not reproduce the real hinge transition (cover to inner display plus rotation), which is
/// what hid the column's toolbar on the device; this guards the hosted compact-to-regular contract. The hinge itself is
/// recorded in UNFOLD-REPORT.md; this test does not drive the physical hinge.
final class UnfoldToolbarTests: XCTestCase {
    @MainActor func testRecapBottomBarSurvivesCompactToRegular() async throws {
        UserDefaults.standard.set(0, forKey: "RecapSampleOpen")
        defer { UserDefaults.standard.removeObject(forKey: "RecapSampleOpen") }
        let name = "unfold.tests." + UUID().uuidString, defaults = try XCTUnwrap(AccountSettings(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let coordinator = AskCoordinator(database: nil, service: nil,
                                         choices: AskModelSettings(defaults: defaults, keys: AskToolFixture.Keys(), catalog: AskUIModelTests.Catalog()))
        let sample = RecapSampleDay.conversations()
        // Hosted the way AskRoot hosts it: the split view inside the app's TabView.
        let home = TabView {
            Tab("Recaps", systemImage: "waveform") {
                RecapsList(conversations: sample, updatedAt: nil, playback: nil, sample: true,
                           dayPage: DaySample.source(sample))
            }
        }.environment(\.askCoordinator, coordinator)
        let controls = ["Play audio", "Playback speed", "New question"]
        // The folded Duo cover screen, then the inner screen, in points.
        try await LiveAccessibility.host(home, size: CGSize(width: 466, height: 678)) { view in
            try await Task.sleep(for: .milliseconds(500))
            let folded = LiveAccessibility.elements(in: view).map(\.label)
            for control in controls { XCTAssertTrue(folded.contains(control), "Folded shows \(control): \(folded)") }

            let start = try XCTUnwrap(LiveAccessibility.elements(in: view).first { $0.label == "Play audio" })
            XCTAssertTrue(start.object.accessibilityActivate())
            try await Task.sleep(for: .milliseconds(150))
            try capture(view, pose: "folded")
            let window = try XCTUnwrap(view.window)
            window.traitOverrides.horizontalSizeClass = .regular
            window.frame = CGRect(origin: .zero, size: CGSize(width: 951, height: 669))
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(800))

            let unfolded = LiveAccessibility.elements(in: view).map(\.label)
            XCTAssertTrue(unfolded.contains("Playback position"), "The recap stays open after unfolding: \(unfolded)")
            for control in ["Pause audio", "Playback speed", "New question"] { XCTAssertTrue(unfolded.contains(control), "Unfolded still shows \(control): \(unfolded)") }
            // Playback is inside the detail safe-area inset, independent of the toolbar.
            let nodes = LiveAccessibility.elements(in: view)
            let play = try XCTUnwrap(nodes.first { $0.label == "Pause audio" })
            let speed = try XCTUnwrap(nodes.first { $0.label == "Playback speed" })
            let slider = try XCTUnwrap(nodes.first { $0.label == "Playback position" })
            XCTAssertEqual(play.object.accessibilityFrame.midY, speed.object.accessibilityFrame.midY, accuracy: 2)
            XCTAssertEqual(play.object.accessibilityFrame.midY, slider.object.accessibilityFrame.midY, accuracy: 2)
            XCTAssertTrue(window.bounds.contains(play.object.accessibilityFrame))
            XCTAssertTrue(window.bounds.contains(speed.object.accessibilityFrame))
            // Home refinement D3: Ask moved from the bottom bar to the top bar (the side column), so the check is that it
            // is on screen after unfolding, not that a bottom toolbar holds it.
            let ask = try XCTUnwrap(nodes.first { $0.label == "New question" }, "Ask stays after unfolding: \(unfolded)")
            XCTAssertTrue(window.bounds.contains(ask.object.accessibilityFrame), "Ask is on screen after unfolding")
            try capture(view, pose: "unfolded")
            window.traitOverrides.horizontalSizeClass = .compact
            window.frame = CGRect(origin: .zero, size: CGSize(width: 466, height: 678))
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(500))
            let refolded = LiveAccessibility.elements(in: view).map(\.label)
            for control in ["Pause audio", "Playback speed", "Playback position", "New question"] {
                XCTAssertTrue(refolded.contains(control), "Refolding keeps playback and Ask: \(refolded)")
            }
            try capture(view, pose: "refolded")
        }
    }

    @MainActor private func capture(_ view: UIView, pose: String) throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("V67-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let image = UIGraphicsImageRenderer(size: view.bounds.size).image { _ in
            XCTAssertTrue(view.drawHierarchy(in: view.bounds, afterScreenUpdates: true))
        }
        try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent("unfold-hosted-" + pose + ".png"))
        try LiveAccessibility.elements(in: view).map { "\($0.label) | \($0.object.accessibilityFrame)" }
            .joined(separator: "\n").write(to: folder.appendingPathComponent("unfold-hosted-" + pose + ".txt"), atomically: true, encoding: .utf8)
    }
}
