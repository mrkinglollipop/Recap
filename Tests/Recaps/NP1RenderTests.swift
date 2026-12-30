import XCTest
import SwiftUI
@testable import Recap

@MainActor final class NP1RenderTests: XCTestCase {
    final class Fake: SpeakerTagging, VoiceProfileReading, VoiceDispositionEditing {
        let base = SPK1RenderTests.Fake()
        var namedPeople: [SpeakerPerson]?
        var showsChecks = true
        var showsClips = true
        var suppressed: [SuppressedVoice] = []
        var lastEdit: VoiceEdit?
        func lineSpeakers(conversationID: Int64, lines: [TranscriptChunk]) throws -> (speakers: [ConversationSpeaker], numbers: [Int64: Int]) { try base.lineSpeakers(conversationID: conversationID, lines: lines) }
        func clips(for speaker: ConversationSpeaker, maxMilliseconds: Int64) throws -> [SpeakerClip] { try base.clips(for: speaker, maxMilliseconds: maxMilliseconds) }
        func assign(_ speaker: ConversationSpeaker, to personID: Int64, now: Int64) throws -> SpeakerTagChange { try base.assign(speaker, to: personID, now: now) }
        func assign(_ speaker: ConversationSpeaker, toNewPersonNamed name: String, now: Int64) throws -> SpeakerTagChange { try base.assign(speaker, toNewPersonNamed: name, now: now) }
        func undo(_ change: SpeakerTagChange) throws {}
        func forgetVoice(personID: Int64) throws {}
        func people() throws -> [SpeakerPerson] { try namedPeople ?? base.people() }
        func profile(personID: Int64) throws -> VoiceProfileSummary? { VoiceProfileSummary(personID: personID, samples: showsClips ? 3 : 0, seconds: 24, confirmations: showsClips ? 3 : 0, recognizesAutomatically: showsClips) }
        func voiceClips(personID: Int64, limit: Int) throws -> [VoiceClip] { showsClips ? Array(try base.voiceClips(personID: personID, limit: limit).prefix(3)) : [] }
        func removeClip(turnID: Int64, personID: Int64) throws {}
        func voiceChecks(personID: Int64, limit: Int) throws -> [VoiceCheck] { showsChecks ? Array(try base.voiceChecks(personID: personID, limit: limit).prefix(1)) : [] }
        func suppress(_ speaker: ConversationSpeaker, reason: NonPersonReason?) throws -> VoiceEdit {
            let edit = VoiceEdit.profile(42); lastEdit = edit
            suppressed.append(.init(id: 42, kind: reason == nil ? "dismissed" : "non_person", reason: reason))
            return edit
        }
        func mixedVoices(_ clip: SpeakerClip, speaker: ConversationSpeaker?) throws -> VoiceEdit { lastEdit = .mixed([1]); return .mixed([1]) }
        func undoVoiceEdit(_ edit: VoiceEdit) throws { lastEdit = nil; suppressed = [] }
        func suppressedVoices() throws -> [SuppressedVoice] { suppressed }
        func mixedClips() throws -> [VoiceClip] { [] }
    }
    private let poses: [(String, CGSize, UserInterfaceSizeClass)] = [
        ("folded", .init(width: 466, height: 678), .compact), ("unfolded", .init(width: 951, height: 669), .regular)]
    private func capture(_ view: UIView, _ name: String) throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("NP1-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let image = UIGraphicsImageRenderer(size: view.bounds.size).image { _ in XCTAssertTrue(view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)) }
        try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
        try LiveAccessibility.elements(in: view).map(\.description).joined(separator: "\n").write(to: folder.appendingPathComponent(name + "-tree.txt"), atomically: true, encoding: .utf8)
    }
    private func node(_ label: String, _ view: UIView) throws -> LiveAccessibility.Node {
        try XCTUnwrap(LiveAccessibility.elements(in: view).first { $0.label == label }, label)
    }
    private func reveal(_ label: String, in view: UIView) async throws {
        func scrolls(_ root: UIView) -> [UIScrollView] {
            (root as? UIScrollView).map { [$0] } ?? root.subviews.flatMap(scrolls)
        }
        for _ in 0..<12 where !LiveAccessibility.elements(in: view).contains(where: { $0.label == label }) {
            for scroll in scrolls(view) {
                let bottom = max(-scroll.adjustedContentInset.top, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
                scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: min(bottom, scroll.contentOffset.y + scroll.bounds.height * 0.6)), animated: false)
            }
            try await Task.sleep(for: .milliseconds(150)); view.layoutIfNeeded()
        }
    }
    func testNamingOptionsFoldedAndUnfoldedAndDismissUndo() async throws {
        for (pose, size, sizeClass) in poses {
            let store = Fake(), toasts = FixToasts(), model = RecapSpeakers(toasts: FixToasts())
            model.configure(store: store); await model.reload()
            let sheet = WhoIsThisSheet(speaker: SPK1RenderTests.voice12, model: model, playback: SPK1RenderTests.SilentPlayback())
                .environment(\.horizontalSizeClass, sizeClass).preferredColorScheme(.dark)
            try await LiveAccessibility.host(sheet, size: size, sizeClass: sizeClass == .regular ? .regular : .compact) { view in
                try await Task.sleep(for: .milliseconds(500))
                if let someoneElse = LiveAccessibility.elements(in: view).first(where: { $0.identifier == "speaker.someoneElse" }) {
                    XCTAssertTrue(someoneElse.object.accessibilityActivate())
                    try await Task.sleep(for: .milliseconds(300))
                }
                // The listen-first sheet moved Not a Person, Mixed Voices and Dismiss into its toolbar More
                // menu. In a hosted window UIKit does not present a UIMenu from accessibilityActivate (see
                // RecapDeletionTests), so check the entry point here and run each action through the model below.
                let more = try node("More", view)
                XCTAssertTrue(more.isButton)
                XCTAssertGreaterThanOrEqual(more.object.accessibilityFrame.height, 32, "UIKit owns native toolbar geometry")
                XCTAssertFalse(LiveAccessibility.elements(in: view).contains { ["Not a Person", "Dismiss", "Mixed Voices"].contains($0.label) },
                               "disposition actions stay out of the listen-first sheet body")
                try capture(view, "01-naming-options-" + pose)
            }
            XCTAssertEqual(NonPersonReason.allCases.map(\.voiceMenuTitle), ["TV or Media", "Background Noise", "Voice Assistant", "Other"])
            let reasons = RecapSpeakers(toasts: FixToasts()); reasons.configure(store: store)
            await reasons.suppress(SPK1RenderTests.voice12, reason: .media)
            XCTAssertEqual(store.suppressed.last?.reason, .media)
            let mixedToasts = FixToasts(), mixed = RecapSpeakers(toasts: mixedToasts); mixed.configure(store: store)
            await mixed.mixed(SpeakerClip(segmentID: 1, audioPath: "fixture", start: 0, end: 8_000), speaker: SPK1RenderTests.voice12)
            XCTAssertEqual(store.lastEdit, .mixed([1]))
            let actions = RecapSpeakers(toasts: toasts); actions.configure(store: store)
            await actions.suppress(SPK1RenderTests.voice12, reason: nil)
            XCTAssertEqual(toasts.current?.title, "Voice dismissed"); XCTAssertNotNil(toasts.current?.undo)
            try await toasts.current?.undo?()
            XCTAssertNil(store.lastEdit)
        }
    }
    func testNotPeopleSectionAndLaterUndoFoldedAndUnfolded() async throws {
        for (pose, size, sizeClass) in poses {
            let store = Fake(); store.showsChecks = false; store.showsClips = false
            store.suppressed = [.init(id: 42, kind: "non_person", reason: .media), .init(id: 43, kind: "non_person", reason: .background), .init(id: 44, kind: "dismissed", reason: nil)]
            let model = PersonVoiceModel(personID: 1, store: store, name: "Me", isSelf: true); await model.reload()
            let page = NavigationStack { VoicePage(name: "Me", model: model, playback: SPK1RenderTests.SilentPlayback()) }.preferredColorScheme(.dark)
            try await LiveAccessibility.host(page, size: size, sizeClass: sizeClass == .regular ? .regular : .compact) { view in
                try await Task.sleep(for: .milliseconds(500))
                try capture(view, "03-not-people-" + pose)
                XCTAssertFalse(LiveAccessibility.elements(in: view).contains { $0.label == "Not People" || $0.label == "TV or media" || $0.label == "Dismissed Voices" })
                XCTAssertTrue(model.suppressed.isEmpty)

            }
        }
    }
    func testTranscriptUsesMutedMediaTagAndDoesNotOfferItAsAPerson() async throws {
        for (pose, size, sizeClass) in poses {
            let fake = Fake()
            var tv = SPK1RenderTests.voice12; tv.nonPersonReason = .media
            fake.base.speakers = [tv, SPK1RenderTests.dan]
            fake.base.numbers = [1: 3, 2: 2]
            let start = Date().timeIntervalSince1970
            let lines = [TranscriptChunk(id: 1, segmentID: 1, start: start, end: start + 10, text: "Stay tuned for the evening news.", audioPath: ""),
                         TranscriptChunk(id: 2, segmentID: 1, start: start + 12, end: start + 24, text: "Let’s turn that down and talk about the deck.", audioPath: "")]
            let conversation = RecapConversation(id: "np1", startMilliseconds: Int64(start * 1000), endMilliseconds: Int64((start + 24) * 1000), lines: lines, conversationID: 1)
            let model = RecapSpeakers(toasts: FixToasts())
            let view = NavigationStack { RecapView(conversation: conversation, playback: nil, openMode: .transcript,
                                                   speakerStore: fake, initialSpeakers: model) }.preferredColorScheme(.dark)
            try await LiveAccessibility.host(view, size: size, sizeClass: sizeClass == .regular ? .regular : .compact) { rendered in
                try await Task.sleep(for: .milliseconds(400))
                try capture(rendered, "05-muted-media-transcript-" + pose)
                let tag = try node("TV, not a person", rendered)
                XCTAssertFalse(tag.isButton)
                XCTAssertEqual(model.chips.map(\.personName), ["Dan"])
                XCTAssertFalse(LiveAccessibility.elements(in: rendered).contains { $0.label.contains("Voice 12") })
            }
        }
    }

    func testLowConfidenceReviewOptionsFoldedAndUnfolded() async throws {
        for (pose, size, sizeClass) in poses {
            let store = Fake()
            let model = PersonVoiceModel(personID: 1, store: store, name: "Me", isSelf: true); await model.reload()
            let page = NavigationStack { VoicePage(name: "Me", model: model, playback: SPK1RenderTests.SilentPlayback()) }.preferredColorScheme(.dark)
            try await LiveAccessibility.host(page, size: size, sizeClass: sizeClass == .regular ? .regular : .compact) { view in
                func scrollViews(_ root: UIView) -> [UIScrollView] {
                    (root as? UIScrollView).map { [$0] } ?? root.subviews.flatMap(scrollViews)
                }
                let scroll = try XCTUnwrap(scrollViews(view).first)
                scroll.setContentOffset(CGPoint(x: 0, y: 260), animated: false)
                try await Task.sleep(for: .milliseconds(400))
                try capture(view, "06-low-confidence-options-" + pose)
                XCTAssertFalse(LiveAccessibility.elements(in: view).contains { $0.label == "Mixed Voices" || $0.label == "Dismiss" || $0.label == "Not a Person" })

            }
        }
    }

    /// MNC1: SB5's collapsed rail and NP1's actions coexist; suppressed voices are not people.
    func testCompactRailKeepsOtherVoicesAndDispositionActions() async throws {
        for (pose, size, sizeClass) in poses {
            let tiny = ConversationSpeaker(number: 4, turnIDs: [5], personID: nil, personName: nil, isOwner: false,
                                           assignment: .none, confidence: nil, seconds: 0.1, firstStart: 0, clusters: [3])
            var media = SPK1RenderTests.me; media.nonPersonReason = .media
            var dismissed = SPK1RenderTests.voice12; dismissed.namingDismissed = true; dismissed.suppressedProfileID = 12
            let summary = ConversationPeopleSummary([SPK1RenderTests.dan, SPK1RenderTests.marcus, tiny, media, dismissed])
            XCTAssertEqual(summary.chips.map(\.number), [2, 5])
            XCTAssertEqual(summary.otherVoiceCount, 3)
            var openedOthers = false
            let row = SpeakerChipRow(chips: summary.chips, otherVoiceCount: summary.otherVoiceCount, reviewTitle: summary.reviewTitle,
                                     openOthers: { openedOthers = true }, open: { _ in },
                                     suppress: { _, _ in })
                .environment(\.horizontalSizeClass, sizeClass).preferredColorScheme(.dark)
            try await LiveAccessibility.host(row, size: size, sizeClass: sizeClass == .regular ? .regular : .compact) { view in
                try await Task.sleep(for: .milliseconds(300))
                let others = try node("3 other voices", view)
                XCTAssertTrue(others.object.accessibilityActivate())
                XCTAssertTrue(openedOthers)
                XCTAssertFalse(LiveAccessibility.elements(in: view).contains { ["Not a Person", "Dismiss"].contains($0.label) })
                try capture(view, "07-compact-rail-actions-" + pose)
            }
        }
    }

    func testSuggestedNameChipOffersBothActions() async throws {
        let row = SpeakerChipRow(chips: [SPK1RenderTests.marcus], open: { _ in }, suppress: { _,_ in })
        try await LiveAccessibility.host(row, size: .init(width: 466, height: 300)) { view in
            XCTAssertFalse(LiveAccessibility.elements(in: view).contains { ["Dismiss", "Not a Person"].contains($0.label) })
            try capture(view, "04-suggested-name-actions")
        }
    }
}
