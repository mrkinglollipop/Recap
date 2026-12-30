import XCTest
import SwiftUI
@testable import Recap

@MainActor final class PPL3RenderTests: XCTestCase {
    private func capture(_ view: UIView, _ name: String) throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("PPL3-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let image = UIGraphicsImageRenderer(size: view.bounds.size).image { _ in XCTAssertTrue(view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)) }
        try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
        try LiveAccessibility.elements(in: view).map(\.description).joined(separator: "\n")
            .write(to: folder.appendingPathComponent(name + ".txt"), atomically: true, encoding: .utf8)
    }
    func testNamedVoiceReassignmentAndMixedClipsStayOutOfReviewLightAndDark() async throws {
        for (appearance, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
            let fake = NP1RenderTests.Fake()
            fake.namedPeople = [.init(id: 1, name: "Me", isSelf: true), .init(id: 2, name: "Dana", isSelf: false),
                                .init(id: 3, name: "Nora", isSelf: false), .init(id: 4, name: "Kai DeMarco", isSelf: false)]
            let model = PersonVoiceModel(personID: 2, store: fake, name: "Dana")
            await model.reload()
            // VOICE2 (#216): "Are these Dana?" is back on the voice page; the fake suggests one unsure match.
            XCTAssertEqual(model.checks.count, 1)
            XCTAssertNotEqual(model.status, "Not learned yet")
            let page = NavigationStack { VoicePage(name: "Dana", model: model, playback: SPK1RenderTests.SilentPlayback()) }.preferredColorScheme(scheme)
            try await LiveAccessibility.host(page, size: .init(width: 466, height: 900)) { view in
                try await Task.sleep(for: .milliseconds(500))
                try capture(view, "named-" + appearance)
                let nodes = LiveAccessibility.elements(in: view)
                XCTAssertFalse(nodes.contains { ["Not a Person", "Dismiss", "Not People", "Mixed Clips"].contains($0.label) })
                XCTAssertTrue(nodes.contains { $0.label == "That’s Dana" }, "the unsure match is one tap")
                // The review sits above the learned clips, so a clip's This is… may start below the fold.
                let revealed = try await LiveAccessibility.reveal("This is…", in: view)
                let edit = try XCTUnwrap(revealed)
                XCTAssertTrue(edit.object.accessibilityActivate())
                try await Task.sleep(for: .milliseconds(500))
                let window = try XCTUnwrap(view.window)
                try capture(window, "reassign-" + appearance)
                // The clip now leads the sheet, so the people list continues below the medium detent's fold.
                let sheet = try XCTUnwrap(view.window?.rootViewController?.presentedViewController?.view)
                let addNew = try await LiveAccessibility.reveal("Add New", in: sheet)
                XCTAssertNotNil(addNew, "Add New below the clip")
                // Not a Person and Mixed Voices live in the sheet's More menu, which UIKit will not present
                // from accessibilityActivate in a hosted window (RecapDeletionTests); NP1 runs those actions.
                XCTAssertTrue(LiveAccessibility.elements(in: window).contains { $0.label == "More" && $0.isButton })
            }
            let review = VRBRenderTests.Fake()
            review.groups = []
            review.mixed = [.init(turnID: 99, clip: .init(segmentID: 1, audioPath: "fixture", start: 0, end: 8_000),
                                  text: "But anyway what else?", seconds: 8)]
            let unknown = UnknownVoicesModel(store: review); await unknown.reload()
            try await LiveAccessibility.host(UnknownVoicesPage(model: unknown, playback: nil).preferredColorScheme(scheme), size: .init(width: 466, height: 900)) { view in
                try await Task.sleep(for: .milliseconds(500))
                try capture(view, "mixed-clips-hidden-" + appearance)
                let nodes = LiveAccessibility.elements(in: view)
                XCTAssertTrue(nodes.contains { $0.label.hasPrefix("Not People") }, "the Not People row reads with its count")
                XCTAssertFalse(nodes.contains { $0.label == "Needs a look" || $0.label == "Who is this?" || $0.label.contains("But anyway") })
            }
        }
    }
}
