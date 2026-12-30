import XCTest
import SwiftUI
@testable import Recap

/// VCE1: the reorganized "Voices in this conversation" sheet in a live window on the iPhone Duo sizes.
@MainActor final class VCE1RenderTests: XCTestCase {
    final class Fake: VoiceGroupEditing {
        var speakers = VCE1Tests.sample
        var undone: [VoiceEdit] = []
        func voiceGroups(conversationID: Int64?) throws -> [VoiceGroup] { [] }
        func split(cluster: Int64, conversations: Set<Int64>) throws -> VoiceClusterChange { VoiceClusterChange(clusters: [:]) }
        func undo(_ change: VoiceClusterChange) throws {}
        func assign(_ speakers: [ConversationSpeaker], to personID: Int64) throws -> [SpeakerTagChange] { [] }
        func assign(_ speakers: [ConversationSpeaker], toNewPersonNamed name: String) throws -> [SpeakerTagChange] { [] }
        func undo(_ changes: [SpeakerTagChange]) throws {}
        func lineSpeakers(conversationID: Int64, lines: [TranscriptChunk]) throws -> (speakers: [ConversationSpeaker], numbers: [Int64: Int]) { (speakers, [:]) }
        func clips(for speaker: ConversationSpeaker, maxMilliseconds: Int64) throws -> [SpeakerClip] {
            [SpeakerClip(segmentID: Int64(speaker.number), audioPath: "fixture", start: speaker.firstStart, end: speaker.firstStart + 8_000)]
        }
        func assign(_ speaker: ConversationSpeaker, to personID: Int64, now: Int64) throws -> SpeakerTagChange { SpeakerTagChange(turnIDs: speaker.turnIDs, previousPersonID: nil, createdPersonID: nil, personID: personID, since: now) }
        func assign(_ speaker: ConversationSpeaker, toNewPersonNamed name: String, now: Int64) throws -> SpeakerTagChange { try assign(speaker, to: 9, now: now) }
        func undo(_ change: SpeakerTagChange) throws {}
        func forgetVoice(personID: Int64) throws {}
        func people() throws -> [SpeakerPerson] { [.init(id: 1, name: "Me", isSelf: true), .init(id: 2, name: "Dan", isSelf: false)] }
        func suppress(_ speaker: ConversationSpeaker, reason: NonPersonReason?) throws -> VoiceEdit { .profile(1) }
        func mixedVoices(_ clip: SpeakerClip, speaker: ConversationSpeaker?) throws -> VoiceEdit { .mixed([]) }
        func undoVoiceEdit(_ edit: VoiceEdit) throws { undone.append(edit) }
        func suppressedVoices() throws -> [SuppressedVoice] { [] }
        func mixedClips() throws -> [VoiceClip] { [] }
    }
    private let poses: [(String, CGSize, UserInterfaceSizeClass)] = [
        ("folded", .init(width: 466, height: 678), .compact), ("unfolded", .init(width: 951, height: 669), .regular)]

    private func capture(_ view: UIView, _ name: String) throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("build/vce1-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let image = UIGraphicsImageRenderer(size: view.bounds.size).image { _ in XCTAssertTrue(view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)) }
        try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
        try LiveAccessibility.elements(in: view).map { "\($0.description) frame=\($0.object.accessibilityFrame)" }.joined(separator: "\n")
            .write(to: folder.appendingPathComponent(name + ".txt"), atomically: true, encoding: .utf8)
    }
    private func node(_ label: String, _ view: UIView) throws -> LiveAccessibility.Node {
        try XCTUnwrap(LiveAccessibility.elements(in: view).first { $0.label == label }, "Missing \(label)")
    }
    /// Scrolls the sheet's list to its end, so the rows a List loads lazily are on screen.
    private func scrollToEnd(_ view: UIView) async throws {
        func scrollViews(_ view: UIView) -> [UIScrollView] { ((view as? UIScrollView).map { [$0] } ?? []) + view.subviews.flatMap(scrollViews) }
        guard let scroll = scrollViews(view).max(by: { $0.contentSize.height < $1.contentSize.height }) else { return }
        let end = max(0, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
        scroll.setContentOffset(CGPoint(x: 0, y: end), animated: false)
        try await Task.sleep(for: .milliseconds(300))
    }
    /// A model whose owner row was just named, so the inline result and the toast both show.
    private func namedModel(_ fake: Fake = Fake()) async -> UnknownVoicesModel {
        let model = UnknownVoicesModel(store: fake, conversationID: 1)
        await model.reload()
        let me = try! XCTUnwrap(fake.speakers.first { $0.isOwner })
        let unnamed = ConversationSpeaker(number: me.number, turnIDs: me.turnIDs, personID: nil, personName: nil, isOwner: false,
                                          assignment: .none, confidence: nil, seconds: me.seconds, firstStart: me.firstStart)
        await model.speakers.assign(unnamed, to: SpeakerPerson(id: 1, name: "Me", isSelf: true))
        return model
    }

    func testFoldedUnfoldedAndAX5OnTheDuo() async throws {
        for (pose, size, sizeClass) in poses {
            for (font, type) in [("default", DynamicTypeSize.large), ("AX5", .accessibility5)] {
                for state in ["folded", "unfolded"] {
                    let model = await namedModel()
                    XCTAssertEqual(model.speakers.justNamed, 3, "the scoped model finds the named row")
                    let open = state == "unfolded"
                    let view = UnknownVoicesPage(model: model, playback: VRBRenderTests.Playback(), onClose: {},
                                                 notPeopleOpen: open, openGroups: open ? ["reason-background"] : [])
                    let root = view.environment(\.dynamicTypeSize, type).environment(\.horizontalSizeClass, sizeClass).preferredColorScheme(.light)
                    try await LiveAccessibility.host(root, size: size, sizeClass: sizeClass == .regular ? .regular : .compact) { hosted in
                        hosted.window?.overrideUserInterfaceStyle = .light
                        try await Task.sleep(for: .milliseconds(700))
                        try capture(hosted, "group-\(state)-duo-\(pose)-\(font)")
                        let elements = LiveAccessibility.elements(in: hosted)
                        let me = try node("Me", hosted)
                        XCTAssertTrue(me.isButton)
                        XCTAssertEqual(me.object.accessibilityValue, "✓ Now recognizing · 14 min")
                        _ = try node("More for Me", hosted)
                        let toast = try node("Now recognizing Me", hosted)
                        if type == .large {
                            XCTAssertEqual(try node("Dan", hosted).object.accessibilityValue, "9 min · Recognized automatically")
                            XCTAssertEqual(try node("Dana Whitfield", hosted).object.accessibilityValue, "3 min · Named by you")
                            let fold = try node("Not people, 8", hosted)
                            XCTAssertEqual(fold.object.accessibilityValue, open ? "Expanded" : "Collapsed")
                            // The toast lives in its own bottom strip: the last row ends above it.
                            if !open { XCTAssertLessThanOrEqual(fold.object.accessibilityFrame.maxY, toast.object.accessibilityFrame.minY) }
                        }
                        if !open { XCTAssertFalse(elements.contains { $0.label.hasPrefix("Mark as Person") || $0.label.hasPrefix("Restore") }) }
                        if open {
                            try await scrollToEnd(hosted)
                            try capture(hosted, "group-\(state)-duo-\(pose)-\(font)-scrolled")
                            if type == .large {
                                _ = try node("Background noise, 3 voices", hosted)
                                _ = try node("Mark as Person, 0:15 · at 12:03", hosted)
                                _ = try node("Other, 2 voices", hosted)
                                XCTAssertFalse(LiveAccessibility.elements(in: hosted).contains { $0.label.hasPrefix("Mark as Person, 0:25") }, "Other stays folded")
                                _ = try node("Mark as Person, TV or media", hosted)
                                _ = try node("Restore, Voice 70", hosted)
                                XCTAssertFalse(LiveAccessibility.elements(in: hosted).contains { $0.label == "Mark as Person, Background noise" }, "a merged row has no single Mark as Person")
                            }
                        }
                    }
                }
            }
        }
    }

    func testFoldRowUnfoldsAndClipButtonsRestoreAndPlay() async throws {
        let fake = Fake()
        let model = UnknownVoicesModel(store: fake, conversationID: 1)
        await model.reload()
        let playback = VRBRenderTests.Playback()
        try await LiveAccessibility.host(UnknownVoicesPage(model: model, playback: playback), size: poses[0].1) { hosted in
            try await Task.sleep(for: .milliseconds(600))
            XCTAssertTrue(try node("Not people, 8", hosted).object.accessibilityActivate())
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertTrue(try node("Background noise, 3 voices", hosted).object.accessibilityActivate())
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertTrue(try node("Play 0:31 · at 2:14", hosted).object.accessibilityActivate())
            try await Task.sleep(for: .milliseconds(400))
            XCTAssertEqual(playback.played?.segmentID, 1, "plays the clip Who is this? loads")
            try await scrollToEnd(hosted)
            XCTAssertTrue(try node("Mark as Person, TV or media", hosted).object.accessibilityActivate())
            try await Task.sleep(for: .milliseconds(400))
            XCTAssertEqual(fake.undone, [.profile(1007)])
            XCTAssertTrue(try node("Restore, Voice 69", hosted).object.accessibilityActivate())
            try await Task.sleep(for: .milliseconds(400))
            XCTAssertEqual(fake.undone, [.profile(1007), .profile(1008)])
            _ = try node("Voice restored", hosted)
        }
        model.player.stop()
    }
}
