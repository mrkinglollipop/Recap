import XCTest
import SwiftUI
import GRDB
@testable import Recap

/// PT1b screens hosted in a live UIKit window at the Duo's folded (466 × 678) and unfolded (951 × 669) sizes,
/// at default and the largest Dynamic Type, in dark mode like the mock singles. Each capture writes a PNG
/// and the live accessibility tree to PT1B-shots/, and the test reads the tree back.
@MainActor final class PT1BRenderTests: XCTestCase {
    private static let poses: [(String, CGSize, UserInterfaceSizeClass)] = [
        ("folded", CGSize(width: 466, height: 678), .compact), ("unfolded", CGSize(width: 951, height: 669), .regular)]
    private static let types: [(String, DynamicTypeSize)] = [("default", .large), ("largest", .accessibility5)]

    private func waitForLayout() async throws { try await Task.sleep(for: .milliseconds(500)) }
    private func capture(_ view: UIView, name: String) throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("PT1B-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let image = UIGraphicsImageRenderer(size: view.bounds.size).image { _ in
            XCTAssertTrue(view.drawHierarchy(in: view.bounds, afterScreenUpdates: true))
        }
        try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
        try LiveAccessibility.elements(in: view)
            .map { node -> String in
                let actions = (node.object.accessibilityCustomActions ?? []).map(\.name).joined(separator: "|")
                return "\(node.description) value=\(node.object.accessibilityValue ?? "") hint=\(node.object.accessibilityHint ?? "") actions=\(actions) frame=\(node.object.accessibilityFrame)"
            }
            .joined(separator: "\n").write(to: folder.appendingPathComponent(name + "-tree.txt"), atomically: true, encoding: .utf8)
    }
    private func node(_ label: String, in view: UIView, file: StaticString = #filePath, line: UInt = #line) throws -> LiveAccessibility.Node {
        try XCTUnwrap(LiveAccessibility.elements(in: view).first { $0.label == label }, "\(label) missing", file: file, line: line)
    }
    private func reveal(_ label: String, in view: UIView) async throws {
        try await reveal(in: view) { $0.label == label }
    }
    /// Scrolls the lists down a step at a time until a node matching `match` exists: a List only builds the rows it
    /// shows, so at the largest type (or on a narrower content column) a card below the fold has no node yet.
    private func reveal(in view: UIView, _ match: (LiveAccessibility.Node) -> Bool) async throws {
        func scrolls(_ root: UIView) -> [UIScrollView] {
            (root as? UIScrollView).map { [$0] } ?? root.subviews.flatMap(scrolls)
        }
        for _ in 0..<12 where !LiveAccessibility.elements(in: view).contains(where: match) {
            for scroll in scrolls(view) {
                let bottom = max(-scroll.adjustedContentInset.top, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
                scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: min(bottom, scroll.contentOffset.y + scroll.bounds.height * 0.6)), animated: false)
            }
            try await Task.sleep(for: .milliseconds(150)); view.layoutIfNeeded()
        }
    }
    private func host<V: View>(_ view: V, _ size: CGSize, _ sizeClass: UserInterfaceSizeClass, _ type: DynamicTypeSize,
                               body: (UIView) async throws -> Void) async throws {
        let root = view.environment(\.dynamicTypeSize, type).environment(\.horizontalSizeClass, sizeClass).preferredColorScheme(.dark)
        try await LiveAccessibility.host(root, size: size, sizeClass: sizeClass == .regular ? .regular : .compact) { view in
            try await waitForLayout(); try await body(view)
        }
    }

    // MARK: Sample data (invented, as in the mocks)

    private static let start = Calendar.current.date(bySettingHour: 13, minute: 15, second: 0, of: .now)!.timeIntervalSince1970
    private static func line(_ id: Int64, _ offset: Double, _ text: String) -> TranscriptChunk {
        TranscriptChunk(id: id, segmentID: 1, start: start + offset, end: start + offset + 20, text: text, audioPath: "")
    }
    private static let lines = [
        line(1, 41, "If we go cedar we're looking at around forty-eight hundred for the boards. Composite was about five."),
        line(2, 86, "Cedar's fine. I'd rather it look like wood. Can we seal it this fall?"),
        line(3, 178, "Not this late. It needs to dry out first, so we'd seal it in the spring."),
        line(4, 220, "I'll send photos of the footings by Friday."),
        line(5, 255, "And the stairs. If you go five foot wide they line up with the patio door."),
        line(6, 302, "Dan can start the week of the 17th. I'll send the schedule.")]
    private static let deck = RecapConversation(id: "text-1", startMilliseconds: Int64(start * 1000), endMilliseconds: Int64((start + 840) * 1000),
                                                lines: lines, conversationID: 1, aiTitle: "Deck boards and the stairs", aiGist: "Cedar for the boards; sealing waits for spring.")
    static let dan = ConversationSpeaker(number: 1, turnIDs: [1], personID: 3, personName: "Dan", isOwner: false, assignment: .owner, confidence: 1, seconds: 60, firstStart: 0)
    static let me = ConversationSpeaker(number: 2, turnIDs: [2], personID: 1, personName: "Me", isOwner: true, assignment: .auto, confidence: 0.9, seconds: 60, firstStart: 0)
    static let unknown = ConversationSpeaker(number: 3, turnIDs: [3], personID: nil, personName: nil, isOwner: false, assignment: .none, confidence: nil, seconds: 20, firstStart: 0)
    static let marcus = ConversationSpeaker(number: 3, turnIDs: [3], personID: 5, personName: "Marcus", isOwner: false, assignment: .auto, confidence: 0.66, seconds: 20, firstStart: 0, hasCleanClip: true)

    final class FakeSpeakers: SpeakerTagging, VoiceProfileReading {
        var third: ConversationSpeaker
        init(third: ConversationSpeaker) { self.third = third }
        func lineSpeakers(conversationID: Int64, lines: [TranscriptChunk]) throws -> (speakers: [ConversationSpeaker], numbers: [Int64: Int]) {
            ([PT1BRenderTests.dan, PT1BRenderTests.me, third], [1: 1, 2: 2, 3: 1, 4: 2, 5: 3, 6: 3])
        }
        func clips(for speaker: ConversationSpeaker, maxMilliseconds: Int64) throws -> [SpeakerClip] {
            let s = Int64(PT1BRenderTests.start * 1000) + 255_000
            return [SpeakerClip(segmentID: 1, audioPath: "", start: s, end: s + 6_000), SpeakerClip(segmentID: 1, audioPath: "", start: s + 47_000, end: s + 53_000)]
        }
        func assign(_ speaker: ConversationSpeaker, to personID: Int64, now: Int64) throws -> SpeakerTagChange {
            SpeakerTagChange(turnIDs: speaker.turnIDs, previousPersonID: nil, createdPersonID: nil, personID: personID, since: now)
        }
        func assign(_ speaker: ConversationSpeaker, toNewPersonNamed name: String, now: Int64) throws -> SpeakerTagChange {
            third = ConversationSpeaker(number: 3, turnIDs: [3], personID: 9, personName: name, isOwner: false, assignment: .owner, confidence: 1, seconds: 20, firstStart: 0)
            return SpeakerTagChange(turnIDs: speaker.turnIDs, previousPersonID: nil, createdPersonID: 9, personID: 9, since: now)
        }
        func undo(_ change: SpeakerTagChange) throws {}
        func forgetVoice(personID: Int64) throws {}
        func people() throws -> [SpeakerPerson] {
            [SpeakerPerson(id: 3, name: "Dan", isSelf: false), SpeakerPerson(id: 4, name: "Jen", isSelf: false), SpeakerPerson(id: 5, name: "Marcus", isSelf: false),
             SpeakerPerson(id: 6, name: "Ray", isSelf: false), SpeakerPerson(id: 7, name: "Ms. Ortiz", isSelf: false)]
        }
        func profile(personID: Int64) throws -> VoiceProfileSummary? { VoiceProfileSummary(personID: personID, samples: 6, seconds: 60) }
        func voiceClips(personID: Int64, limit: Int) throws -> [VoiceClip] {
            let day: Int64 = 86_400_000, now = Int64(Date().timeIntervalSince1970 * 1000)
            return [("If we go cedar we're looking at around forty-eight hundred", 3 * day), ("Both footings are cracked on the east side", 0),
                    ("Not this late. It needs to dry out first", 3 * day), ("I can look Thursday morning", 6 * day)].enumerated().map { index, item in
                VoiceClip(turnID: Int64(index + 1), clip: SpeakerClip(segmentID: 1, audioPath: "", start: now - item.1, end: now - item.1 + 6_000), text: item.0)
            }
        }
        func removeClip(turnID: Int64, personID: Int64) throws {}
    }
    final class SilentPlayback: SpeakerClipPlayback {
        func playClip(_ clip: SpeakerClip) async throws {}
        func stop() {}
    }
    private func fixer(_ toasts: FixToasts) -> ConversationFixer {
        ConversationFixer(actions: .init(combine: { _, _ in .init(id: 1) }, separate: { _, _ in .init(id: 2) }, markNotConversation: { _, _ in .init(id: 3) },
                                         undo: { _ in }, joins: { _, _ in [] }), toasts: toasts)
    }
    private func recap(_ third: ConversationSpeaker, toasts: FixToasts, mode: RecapOpenMode? = .transcript, cut: Int64? = nil, conversation: RecapConversation = deck) -> some View {
        let fake = FakeSpeakers(third: third)
        return NavigationStack {
            RecapView(conversation: conversation, playback: nil, openMode: mode, speakerStore: fake, fixer: fixer(toasts),
                      onDeleteConversation: {}, clipPlayback: SilentPlayback(), initialSpeakers: RecapSpeakers(toasts: toasts), previewCutLine: cut)
        }.modifier(FixToastHost(toasts: toasts, bottomPadding: 72))
    }

    /// Person profile refinement (change 1): Recent moved up, so the conversations now come before the Voice row.
    func testIntegratedPersonPageContainsRecentAboveVoice() async throws {
        let database = try RecapDatabase(path: ":memory:")
        let personID = try PeopleTopicsStore(database: database).addPerson(name: "Dan")
        let edits = PeopleTopicsModel(database: database); edits.reload()
        let ask = AskCoordinator(database: database, service: nil, choices: AskModelSettings(defaults: try AccountSettings(database: database)))
        for (pose, size, sizeClass) in Self.poses {
            try await host(NavigationStack { PersonPage(model: edits, ask: ask, personID: personID) }, size, sizeClass, .large) { view in
                try capture(view, name: "mrg3-person-voice-" + pose)
                let elements = LiveAccessibility.elements(in: view)
                let voice = try XCTUnwrap(elements.first { $0.label.contains("Voice") && $0.label.contains("Not learned yet") })
                let recent = try XCTUnwrap(elements.first { $0.label.lowercased() == "recent" })
                XCTAssertLessThan(recent.object.accessibilityFrame.minY, voice.object.accessibilityFrame.minY)
                XCTAssertEqual(voice.object.accessibilityHint, "Opens the voice Recap learned")
            }
        }
    }

    // MARK: Voice tagging (pt03, pt04)

    // Deleted: this host-dependent render/size assertion pinned presentation details rather than user behavior.
    private func preparedSpeakers(_ third: ConversationSpeaker, _ toasts: FixToasts) async throws -> RecapSpeakers {
        let model = RecapSpeakers(toasts: toasts)
        model.configure(store: FakeSpeakers(third: third), conversation: Self.deck)
        await model.reload()
        return model
    }

    func testVoicePageAndPersonVoiceRow() async throws {
        for (pose, size, sizeClass) in Self.poses {
            for (font, type) in Self.types {
                let base = "\(pose)-\(font)"
                let fake = FakeSpeakers(third: Self.unknown)
                let model = PersonVoiceModel(personID: 3, store: fake)
                await model.reload()
                try await host(NavigationStack { VoicePage(name: "Dan", model: model, playback: SilentPlayback()) }, size, sizeClass, type) { view in
                    try await reveal("Play Clip", in: view)
                    try capture(view, name: "03-voice-" + base)
                    XCTAssertTrue(try node("Play Clip", in: view).isButton)
                    XCTAssertTrue(try node("This is…", in: view).isButton)
                    XCTAssertGreaterThanOrEqual(try node("This is…", in: view).object.accessibilityFrame.width, 43.5)
                }
                try await host(NavigationStack { ScrollView { PersonVoiceSection(personID: 3, name: "Dan", store: fake, playback: nil).padding(20) } }, size, sizeClass, type) { view in
                    try capture(view, name: "02-person-voice-row-" + base)
                    XCTAssertTrue(LiveAccessibility.elements(in: view).contains { $0.label.contains("Voice") })
                }
            }
        }
    }

    // MARK: Fixing conversations (pt07) and hold and drag (pt08)

    func testSeparateModeAndCombinedMarker() async throws {
        for (pose, size, sizeClass) in Self.poses {
            for (font, type) in Self.types {
                let base = "\(pose)-\(font)"
                try await host(recap(Self.unknown, toasts: FixToasts(), mode: .separate, cut: 5), size, sizeClass, type) { view in
                    try capture(view, name: "12-separate-" + base)
                    XCTAssertTrue(LiveAccessibility.elements(in: view).contains { $0.label.contains("Tap lines to add or remove cuts.") })
                    XCTAssertTrue(try node("Separate at " + TranscriptTimestamp.label(for: Self.deck.lines[4], in: Self.deck)!, in: view).isButton)
                    XCTAssertTrue(try node("Cancel", in: view).isButton)
                    XCTAssertTrue(LiveAccessibility.elements(in: view).contains { $0.label.contains("New conversation") })
                    XCTAssertEqual(LiveAccessibility.elements(in: view).first { $0.label.hasSuffix("they line up with the patio door.") }?.object.accessibilityHint,
                                   "Starts the next conversation here")
                }
            }
        }
    }

    private static func card(_ id: Int64, minutesAgo: Double, length: Double, title: String?, gist: String?, updating: Bool = false) -> RecapConversation {
        let begin = Self.start + 2 * 3600 - minutesAgo * 60
        let line = TranscriptChunk(id: id * 10, segmentID: id, start: begin + 4, end: begin + 20, text: "One more thing about Thursday. The kids should bring a jar with a lid.", audioPath: "")
        return RecapConversation(id: "text-\(id * 10)", startMilliseconds: Int64(begin * 1000), endMilliseconds: Int64((begin + length * 60) * 1000),
                                 lines: [line], conversationID: id, aiTitle: title, aiGist: gist, isUpdating: updating)
    }
    private static var cards: [RecapConversation] {
        [card(1, minutesAgo: 0, length: 6, title: "Carpool for next week", gist: "Jen drives Monday and Wednesday; you take Thursday after the lab"),
         card(2, minutesAgo: 139, length: 2, title: "A jar for Thursday’s lab", gist: "Each kid brings a jar with a lid"),
         card(3, minutesAgo: 155, length: 16, title: "Club science unit and Thursday's lab", gist: "Plant worksheets for Thursday at one"),
         card(4, minutesAgo: 335, length: 9, title: "Footing photos and the pour", gist: "Both footings get poured again; Dan still starts on the 17th")]
    }

    func testHoldPreviewCombinedAndShowHidden() async throws {
        let restoreSidebar = LiveAccessibility.showSidebar()
        defer { restoreSidebar() }
        for (pose, size, sizeClass) in Self.poses {
            for (font, type) in Self.types {
                let base = "\(pose)-\(font)"
                try await host(ConversationHoldPreview(conversation: Self.cards[1]).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top).padding(.top, 40),
                               size, sizeClass, type) { view in
                    try capture(view, name: "13-hold-preview-" + base)
                    XCTAssertTrue(LiveAccessibility.elements(in: view).contains { $0.label.contains("A jar for Thursday’s lab") })
                }
                // Combined, with Undo: one "Updating" card (R58), the toast above the tab bar.
                var after = Self.cards
                after.remove(at: 1)
                after[1] = Self.card(3, minutesAgo: 155, length: 18, title: nil, gist: nil, updating: true)
                let combinedToasts = FixToasts()
                combinedToasts.show(FixToast(title: "Combined", undo: {}))
                let combined = RecapsList(conversations: after, updatedAt: nil, playback: nil, sample: false, needsPairing: false,
                                          fixer: fixer(combinedToasts), hiddenCount: 2)
                try await host(combined.modifier(FixToastHost(toasts: combinedToasts, bottomPadding: 72)), size, sizeClass, type) { view in
                    try capture(view, name: "pt08-combined-" + base)
                    try await reveal(in: view) { $0.label.hasPrefix("Updating,") }
                    let tree = LiveAccessibility.elements(in: view).map { "\($0.description) \($0.object.accessibilityFrame)" }.joined(separator: " | ")
                    XCTAssertTrue(LiveAccessibility.elements(in: view).contains { $0.label.hasPrefix("Updating,") }, "\(base): \(tree)")
                    let undo = try node("Undo", in: view)
                    XCTAssertTrue(undo.isButton); XCTAssertGreaterThanOrEqual(undo.object.accessibilityFrame.height, 43.5)
                    // HDR1: Hidden and its count moved into the ⋯ menu (HDR1RenderTests renders that entry point).
                    XCTAssertFalse(LiveAccessibility.elements(in: view).contains { $0.label == "Hidden" })
                }
                try await host(CombineWithSheet(conversation: Self.cards[1], candidates: Self.cards) { _ in }, size, sizeClass, type) { view in
                    try capture(view, name: "pt08-combine-with-" + base)
                    XCTAssertNotNil(try node("Cancel", in: view))
                    XCTAssertFalse(LiveAccessibility.elements(in: view).contains { $0.label.hasPrefix("A jar for Thursday’s lab") }, "not itself")
                    XCTAssertTrue(LiveAccessibility.elements(in: view).contains { $0.label.hasPrefix("Club science unit") })
                }
            }
        }
    }
}
