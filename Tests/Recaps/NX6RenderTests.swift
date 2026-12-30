import XCTest
import SwiftUI
@testable import Recap

/// NX6: the clean-voice review queue and listen-first sheet remain usable across device sizes.
@MainActor final class NX6RenderTests: XCTestCase {
    private let poses: [(String, CGSize, UserInterfaceSizeClass)] = [
        ("folded", .init(width: 466, height: 678), .compact),
        ("unfolded", .init(width: 951, height: 669), .regular)
    ]

    private func capture(_ view: UIView, _ name: String) throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("build/NX6-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let image = UIGraphicsImageRenderer(size: view.bounds.size).image { _ in
            XCTAssertTrue(view.drawHierarchy(in: view.bounds, afterScreenUpdates: true))
        }
        try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
    }

    func testLibraryQueueAcrossDuoAndIPad() async throws {
        let devices = poses + [("ipad", CGSize(width: 1024, height: 1366), UserInterfaceSizeClass.regular)]
        for (pose, size, sizeClass) in devices {
            let fake = VRBRenderTests.Fake()
            let seed = fake.groups[0]
            fake.groups = (1...8).map { id in
                VoiceGroup(id: Int64(id), speaker: seed.speaker, conversations: seed.conversations,
                           seconds: seed.seconds - Double(id), isShort: false)
            }
            fake.mixed = [.init(turnID: 90, clip: .init(segmentID: 7, audioPath: "fixture", start: 10_000, end: 18_000),
                                text: "Two people", seconds: 8)]
            let model = UnknownVoicesModel(store: fake); await model.reload()
            let page = UnknownVoicesPage(model: model, playback: nil).environment(\.horizontalSizeClass, sizeClass)
            try await LiveAccessibility.host(page, size: size, sizeClass: sizeClass == .regular ? UIUserInterfaceSizeClass.regular : .compact) { view in
                try await Task.sleep(for: .milliseconds(600))
                try capture(view, "library-\(pose)")
                let elements = LiveAccessibility.elements(in: view)
                XCTAssertFalse(elements.contains { $0.label == "Needs a look" || $0.label.contains("Two people") })
                // VOICE3: every voice heard in several conversations is listed, under the sorted progress.
                XCTAssertTrue(elements.contains { $0.label.contains("8 voices left") })
                XCTAssertTrue(elements.contains { $0.label.hasPrefix("Voice 1") })
                XCTAssertFalse(elements.contains { $0.label.hasPrefix("Show ") && $0.label.hasSuffix(" More") }, "only Heard Once folds")
            }
        }
    }

    /// Owner follow-up: the confirmation decision is listen-first on phone and iPad, and the
    /// potentially long people list is not introduced until the owner asks for someone else.
    func testListenFirstConfirmationAtIPhoneAndIPadSizes() async throws {
        let devices: [(String, CGSize, UserInterfaceSizeClass)] = [
            ("iphone", .init(width: 390, height: 844), .compact),
            ("ipad", .init(width: 1024, height: 1366), .regular)
        ]
        // "Is this you?" is the unsure match (below VoiceLabels.sureAt). PT1BRenderTests.me is a sure
        // match at 0.9, which goes straight to the people list.
        let unsureMe = ConversationSpeaker(number: 2, turnIDs: [2], personID: 1, personName: "Me", isOwner: true,
                                           assignment: .auto, confidence: 0.6, seconds: 60, firstStart: 0)
        XCTAssertEqual(VoiceLabels.style(unsureMe), .unsure)
        for (device, size, sizeClass) in devices {
            let model = RecapSpeakers()
            model.configure(store: PT1BRenderTests.FakeSpeakers(third: unsureMe), conversationID: 1)
            await model.reload()
            let sheet = WhoIsThisSheet(speaker: unsureMe, model: model, playback: nil)
                .environment(\.horizontalSizeClass, sizeClass)
            try await LiveAccessibility.host(sheet, size: size, sizeClass: sizeClass == .regular ? UIUserInterfaceSizeClass.regular : .compact) { view in
                var initial: [LiveAccessibility.Node] = []
                for _ in 0..<20 {
                    initial = LiveAccessibility.elements(in: view)
                    if initial.contains(where: { $0.label == "Play Clip" }) && initial.contains(where: { $0.label == "Yes, That’s Me" }) { break }
                    try await Task.sleep(for: .milliseconds(100))
                }
                let play = try XCTUnwrap(initial.first { $0.label == "Play Clip" }, "listen-first player missing from \(device)")
                // A bordered List button does not always carry its identifier into the accessibility node.
                let yes = try XCTUnwrap(initial.first { $0.identifier == "speaker.confirm" || $0.label == "Yes, That’s Me" },
                                        "confirmation control missing from \(device): \(initial)")
                let someoneElse = try XCTUnwrap(initial.first { $0.identifier == "speaker.someoneElse" || $0.label == "Someone Else" },
                                                "listen-first alternative missing from \(device)")
                XCTAssertLessThan(play.object.accessibilityFrame.minY, yes.object.accessibilityFrame.minY)
                XCTAssertTrue(yes.isButton)
                XCTAssertTrue(someoneElse.isButton)
                XCTAssertFalse(initial.contains { $0.label == "Add New" })
                try capture(view, "confirm-me-\(device)")

                XCTAssertTrue(someoneElse.object.accessibilityActivate())
                try await Task.sleep(for: .milliseconds(350))
                let picking = LiveAccessibility.elements(in: view)
                XCTAssertTrue(picking.contains { $0.label == "Search people" })
                // Add New follows every recent person, below the clip, so it can start below the fold.
                let addNew = try await LiveAccessibility.reveal("Add New", in: view)
                XCTAssertNotNil(addNew, "Add New after Someone else on \(device): \(LiveAccessibility.elements(in: view))")
                try capture(view, "confirm-me-\(device)-someone-else")
            }
        }
    }
}
