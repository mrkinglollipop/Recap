import XCTest
import SwiftUI
@testable import Recap

/// SPK1 screens in a live UIKit window at the Duo's folded (466 × 678) and unfolded (951 × 669) sizes, default and
/// largest Dynamic Type, dark mode. Each capture writes a PNG and the accessibility tree to SPK1-shots/.
/// The fixture has an auto-matched "Me", a named person, an unsure match and library-wide unnamed voice numbers.
@MainActor final class SPK1RenderTests: XCTestCase {
    private static let poses: [(String, CGSize, UserInterfaceSizeClass)] = [
        ("folded", CGSize(width: 466, height: 678), .compact), ("unfolded", CGSize(width: 951, height: 669), .regular)]
    private static let types: [(String, DynamicTypeSize)] = [("default", .large), ("largest", .accessibility5)]

    private func capture(_ view: UIView, name: String) throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("SPK1-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let image = UIGraphicsImageRenderer(size: view.bounds.size).image { _ in
            XCTAssertTrue(view.drawHierarchy(in: view.bounds, afterScreenUpdates: true))
        }
        try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
        try LiveAccessibility.elements(in: view)
            .map { "\($0.description) value=\($0.object.accessibilityValue ?? "") hint=\($0.object.accessibilityHint ?? "") frame=\($0.object.accessibilityFrame)" }
            .joined(separator: "\n").write(to: folder.appendingPathComponent(name + "-tree.txt"), atomically: true, encoding: .utf8)
    }
    private func node(_ label: String, in view: UIView, file: StaticString = #filePath, line: UInt = #line) throws -> LiveAccessibility.Node {
        try XCTUnwrap(LiveAccessibility.revealed(in: view) { $0.label == label }, "\(label) missing", file: file, line: line)
    }
    private func reveal(_ label: String, in view: UIView) async throws {
        func scrolls(_ root: UIView) -> [UIScrollView] {
            (root as? UIScrollView).map { [$0] } ?? root.subviews.flatMap(scrolls)
        }
        for _ in 0..<12 {
            if has(label, in: view) { return }
            for scroll in scrolls(view) {
                let bottom = max(-scroll.adjustedContentInset.top, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
                scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: min(bottom, scroll.contentOffset.y + scroll.bounds.height * 0.6)), animated: false)
            }
            try await Task.sleep(for: .milliseconds(150))
            view.layoutIfNeeded()
        }
    }
    /// SwiftUI does not surface identifiers in this tree; chips are the buttons with the chip hints. Since #603 a named
    /// person's bubble opens their page ("Opens their page"); a guess still opens Who is this?.
    private static let chipHints: Set<String> = ["Check who this is", "Name this voice in every conversation", "Opens their page"]
    private func isChip(_ node: LiveAccessibility.Node) -> Bool { Self.chipHints.contains(node.object.accessibilityHint ?? "") }
    private func has(_ label: String, in view: UIView) -> Bool { LiveAccessibility.elements(in: view).contains { $0.label.contains(label) } }
    private func host<V: View>(_ view: V, _ size: CGSize, _ sizeClass: UserInterfaceSizeClass, _ type: DynamicTypeSize,
                               body: (UIView) async throws -> Void) async throws {
        let root = view.environment(\.dynamicTypeSize, type).environment(\.horizontalSizeClass, sizeClass).preferredColorScheme(.dark)
        try await LiveAccessibility.host(root, size: size, sizeClass: sizeClass == .regular ? .regular : .compact) { view in
            try await Task.sleep(for: .milliseconds(500)); try await body(view)
        }
    }

    // MARK: Fixtures (invented words)

    private static let start = Calendar.current.date(bySettingHour: 13, minute: 15, second: 0, of: .now)!.timeIntervalSince1970
    private static var pinned: Date { Date(timeIntervalSince1970: start) }
    private static func line(_ id: Int64, _ offset: Double, _ text: String) -> TranscriptChunk {
        TranscriptChunk(id: id, segmentID: 1, start: start + offset, end: start + offset + 20, text: text, audioPath: "")
    }
    private static let lines = [
        line(1, 41, "If we go cedar we're looking at around forty-eight hundred for the boards."),
        line(2, 86, "Cedar's fine. I'd rather it look like wood. Can we seal it this fall?"),
        line(3, 178, "Not this late. It needs to dry out first, so we'd seal it in the spring."),
        line(4, 220, "I'll send photos of the footings by Friday."),
        line(5, 255, "And the stairs. If you go five foot wide they line up with the patio door."),
        line(6, 302, "Dan can start the week of the 17th. I'll send the schedule.")]
    private static let deck = RecapConversation(id: "text-1", startMilliseconds: Int64(start * 1000), endMilliseconds: Int64((start + 840) * 1000),
                                                lines: lines, conversationID: 1, aiTitle: "Deck boards and the stairs", aiGist: "Cedar for the boards.")
    static let me = ConversationSpeaker(number: 1, turnIDs: [2, 4], personID: 1, personName: "Me", isOwner: true, assignment: .auto, confidence: 0.88, seconds: 90, firstStart: 0)
    static let dan = ConversationSpeaker(number: 2, turnIDs: [1], personID: 3, personName: "Dan", isOwner: false, assignment: .owner, confidence: 1, seconds: 60, firstStart: 0)
    static let voice12 = ConversationSpeaker(number: 3, turnIDs: [3], personID: nil, personName: nil, isOwner: false, assignment: .none, confidence: nil,
                                             seconds: 40, firstStart: 0, clusters: [12])
    static let voice3 = ConversationSpeaker(number: 4, turnIDs: [5], personID: nil, personName: nil, isOwner: false, assignment: .none, confidence: nil,
                                            seconds: 20, firstStart: 0, clusters: [3])
    static let marcus = ConversationSpeaker(number: 5, turnIDs: [6], personID: 5, personName: "Marcus", isOwner: false, assignment: .auto, confidence: 0.66,
                                            seconds: 15, firstStart: 0, clusters: [7])

    final class Fake: SpeakerTagging, VoiceProfileReading {
        var speakers: [ConversationSpeaker]
        var numbers: [Int64: Int]
        var withChecks = true
        /// Pinned to today 1:15 PM, so the days and "hours ago" do not depend on when the suite runs.
        static let now = Int64(SPK1RenderTests.start * 1000)
        init(speakers: [ConversationSpeaker] = [SPK1RenderTests.me, SPK1RenderTests.dan, SPK1RenderTests.voice12, SPK1RenderTests.voice3, SPK1RenderTests.marcus],
             numbers: [Int64: Int] = [1: 2, 2: 1, 3: 3, 4: 1, 5: 4, 6: 5]) { self.speakers = speakers; self.numbers = numbers }
        func lineSpeakers(conversationID: Int64, lines: [TranscriptChunk]) throws -> (speakers: [ConversationSpeaker], numbers: [Int64: Int]) { (speakers, numbers) }
        func clips(for speaker: ConversationSpeaker, maxMilliseconds: Int64) throws -> [SpeakerClip] {
            // A check's voice: its own clip first, as the real store's `clip(for:)` gives the same longest turn.
            if let check = try voiceChecks(personID: 1, limit: 5).first(where: { $0.speaker.turnIDs == speaker.turnIDs }) { return [check.clip] }
            let s = Int64(SPK1RenderTests.start * 1000) + 178_000
            return [SpeakerClip(segmentID: 1, audioPath: "", start: s, end: s + 6_000), SpeakerClip(segmentID: 1, audioPath: "", start: s + 40_000, end: s + 47_000)]
        }
        func assign(_ speaker: ConversationSpeaker, to personID: Int64, now: Int64) throws -> SpeakerTagChange {
            SpeakerTagChange(turnIDs: speaker.turnIDs, previousPersonID: nil, createdPersonID: nil, personID: personID, since: now)
        }
        func assign(_ speaker: ConversationSpeaker, toNewPersonNamed name: String, now: Int64) throws -> SpeakerTagChange {
            SpeakerTagChange(turnIDs: speaker.turnIDs, previousPersonID: nil, createdPersonID: 9, personID: 9, since: now)
        }
        func undo(_ change: SpeakerTagChange) throws {}
        func forgetVoice(personID: Int64) throws {}
        func people() throws -> [SpeakerPerson] {
            [SpeakerPerson(id: 1, name: "Me", isSelf: true), SpeakerPerson(id: 3, name: "Dan", isSelf: false), SpeakerPerson(id: 4, name: "Jen", isSelf: false),
             SpeakerPerson(id: 5, name: "Marcus", isSelf: false), SpeakerPerson(id: 6, name: "Ray", isSelf: false)]
        }
        // The owner's voice page: 24 conversations, two unsure matches, clips over three days.
        func profile(personID: Int64) throws -> VoiceProfileSummary? { VoiceProfileSummary(personID: personID, samples: 10, seconds: 80) }
        func recognizedConversations(personID: Int64) throws -> Int { 24 }
        func voiceChecks(personID: Int64, limit: Int) throws -> [VoiceCheck] {
            guard withChecks else { return [] }
            let now = Self.now
            return [(0.64, "Can you grab the ladder from the garage?", 3 * 3_600_000), (0.71, "Thursday works if the rain holds off.", 26 * 3_600_000)]
                .enumerated().map { index, item in
                    let at = now - Int64(item.2)
                    let speaker = ConversationSpeaker(number: 0, turnIDs: [Int64(100 + index)], personID: 1, personName: "Me", isOwner: true, assignment: .auto,
                                                      confidence: item.0, seconds: 9, firstStart: at)
                    return VoiceCheck(speaker: speaker, clip: SpeakerClip(segmentID: 1, audioPath: "", start: at, end: at + 8_000), text: item.1, at: at)
                }
        }
        func voiceClips(personID: Int64, limit: Int) throws -> [VoiceClip] {
            let hour: Int64 = 3_600_000, now = Self.now
            let items: [(String, Int64, Double)] = [
                ("Let's do the cedar, it's fine", 1 * hour, 9), ("I'll call the inspector after lunch", 2 * hour, 7),
                ("Both footings are cracked on the east side", 4 * hour, 10), ("Can you send me the quote", 5 * hour, 4),
                ("Sounds good, see you then", 3 * hour, 2),
                ("We should leave by eight", 26 * hour, 8), ("I can look Thursday morning", 28 * hour, 6), ("No, the other one", 30 * hour, 3),
                ("That works for me", 27 * hour, 5),
                ("If we go cedar we're looking at forty-eight hundred", 74 * hour, 8)]
            return items.enumerated().map { index, item in
                let at = now - item.1
                return VoiceClip(turnID: Int64(index + 1), clip: SpeakerClip(segmentID: 1, audioPath: "", start: at, end: at + 6_000), text: item.0, seconds: item.2)
            }
        }
        func removeClip(turnID: Int64, personID: Int64) throws {}
    }
    final class SilentPlayback: SpeakerClipPlayback {
        func playClip(_ clip: SpeakerClip) async throws {}
        func stop() {}
    }
    private func recap(_ fake: Fake, toasts: FixToasts, mode: RecapOpenMode? = nil) -> some View {
        NavigationStack {
            RecapView(conversation: Self.deck, playback: nil, openMode: mode, speakerStore: fake, clipPlayback: SilentPlayback(), initialSpeakers: RecapSpeakers(toasts: toasts))
        }.modifier(FixToastHost(toasts: toasts, bottomPadding: 72))
    }

    // MARK: People in this conversation

    func testPeopleChipsAtTheTopAndAChipOpensWhoIsThis() async throws {
        for (pose, size, sizeClass) in Self.poses {
            for (font, type) in Self.types {
                let base = "\(pose)-\(font)"
                try await host(recap(Fake(), toasts: FixToasts()), size, sizeClass, type) { view in
                    try capture(view, name: "01-people-chips-summary-" + base)
                    let elements = LiveAccessibility.elements(in: view)
                    // PPL1 keeps people and guesses here; unnamed voices share the review chip. #603 omitted the confirmed owner;
                    // #758 shows the owner first on the conversation page but still leaves them out of Today.
                    let chips = elements.filter(isChip).map(\.label)
                    XCTAssertEqual(chips, ["Me", "Dan", "Marcus, not sure"], base)
                    let guess = try node("Marcus, not sure", in: view)
                    let review = try node("2 unknown voices", in: view)
                    XCTAssertTrue(review.isButton)
                    XCTAssertEqual(review.object.accessibilityHint, "Review voices in this conversation")
                    XCTAssertTrue(guess.isButton)
                    XCTAssertGreaterThanOrEqual(guess.object.accessibilityFrame.height, 43.5)
                    XCTAssertEqual(guess.object.accessibilityHint, "Check who this is")
                    XCTAssertTrue(elements.contains { $0.label == "Me" && $0.isButton }, "#758: the owner's bubble shows first: \(base)")
                    // The chips sit above the Summary / Transcript switch.
                    if font == "default" {
                        let pages = try XCTUnwrap(elements.first { $0.label == "Summary" || $0.label.hasPrefix("Recap view") })
                        XCTAssertLessThan(guess.object.accessibilityFrame.minY, pages.object.accessibilityFrame.minY)
                    }
                    // The suggested-name chip opens the existing confirmation sheet.
                    XCTAssertTrue(guess.object.accessibilityActivate())
                    try await Task.sleep(for: .milliseconds(1200))
                    let sheet = try XCTUnwrap(view.window?.rootViewController?.presentedViewController?.view, "the chip presents a sheet")
                    try capture(sheet, name: "03-who-is-this-from-chip-" + base)
                    XCTAssertTrue(has("Marcus", in: sheet), "the sheet is for the suggested person")
                    XCTAssertTrue(try node("Play Clip", in: sheet).isButton)
                    XCTAssertNotNil(try node("Cancel", in: sheet))
                    view.window?.rootViewController?.dismiss(animated: false)
                }
                try await host(recap(Fake(), toasts: FixToasts(), mode: .transcript), size, sizeClass, type) { view in
                    try capture(view, name: "02-people-chips-transcript-" + base)
                    // Run labels stay, and read as buttons with the library number.
                    let label = try XCTUnwrap(LiveAccessibility.revealed(in: view) { $0.label == "Voice 12, not named" && $0.object.accessibilityHint == "Tag who this is" })
                    XCTAssertTrue(label.isButton); XCTAssertGreaterThanOrEqual(label.object.accessibilityFrame.height, 43.5)
                }
            }
        }
    }

    func testOneVoiceHasNoPeopleRow() async throws {
        let alone = Fake(speakers: [Self.me], numbers: [1: 1, 2: 1, 3: 1, 4: 1, 5: 1, 6: 1])
        try await host(recap(alone, toasts: FixToasts()), Self.poses[0].1, .compact, .large) { view in
            try capture(view, name: "04-one-voice-review-entry-folded-default")
            // PPL1 supersedes SPK1's single-voice hiding policy; #603 leaves the confirmed owner out, so only the
            // voices bubble stays, one tap from the review; #758 adds the owner's own bubble.
            XCTAssertEqual(LiveAccessibility.elements(in: view).filter(isChip).map(\.label), ["Me"])
            XCTAssertTrue(try node("Voices", in: view).isButton)
        }
    }

    // MARK: The organized voice page

    func testVoicePageCheckTheseAndDays() async throws {
        for (pose, size, sizeClass) in Self.poses {
            for (font, type) in Self.types {
                let base = "\(pose)-\(font)"
                let model = PersonVoiceModel(personID: 1, store: Fake(), name: "Me", isSelf: true)
                await model.reload()
                try await host(NavigationStack { VoicePage(name: "Me", model: model, playback: SilentPlayback(), now: Self.pinned) }, size, sizeClass, type) { view in
                    try capture(view, name: "05-voice-page-" + base)
                    XCTAssertTrue(has("Learning", in: view))
                    XCTAssertTrue(has("Recognized in 24 conversations", in: view))
                    // VOICE2 (#216) brought "Are these you?" back: unsure matches are one tap on the voice page.
                    XCTAssertEqual(model.checks.count, 2)
                    try await reveal("Are These You?", in: view)
                    XCTAssertTrue(has("Are These You?", in: view))
                    // The review uses full-height icon controls; at AX5 the header may precede the lazy review row.
                    try await reveal("That’s Me", in: view)
                    let confirm = try node("That’s Me", in: view)
                    XCTAssertTrue(confirm.isButton); XCTAssertGreaterThanOrEqual(confirm.object.accessibilityFrame.height, 43.5)
                    try await reveal("Not Me", in: view)
                    let not = try node("Not Me", in: view)
                    XCTAssertTrue(not.isButton); XCTAssertGreaterThanOrEqual(not.object.accessibilityFrame.height, 43.5)
                }
                // The days, without checks above them (a lazy list only builds the rows on screen).
                let clipsOnly = Fake(); clipsOnly.withChecks = false
                let days = PersonVoiceModel(personID: 1, store: clipsOnly, name: "Me", isSelf: true)
                await days.reload()
                try await host(NavigationStack { VoicePage(name: "Me", model: days, playback: SilentPlayback(), now: Self.pinned) }, size, sizeClass, type) { view in
                    try await reveal("Today · 5 clips", in: view)
                    try capture(view, name: "05b-voice-days-" + base)
                    try await reveal("Today · 5 clips", in: view)
                    XCTAssertTrue(has("Today · 5 clips", in: view))
                    XCTAssertFalse(has("Are These You?", in: view))
                    if font == "default" {
                        try await reveal("Show All 5", in: view)
                        XCTAssertTrue(try node("Show All 5", in: view).isButton)
                        // Folded to the best three: the 2 s clip of today is not shown.
                        XCTAssertFalse(has("Can you send me the quote", in: view))
                        XCTAssertTrue(has("hours ago", in: view) || has("hour ago", in: view) || has("minutes ago", in: view), "relative times")
                    }
                }
                // Show All opens that day.
                if font == "default" {
                    let today = Calendar.current.startOfDay(for: Self.pinned)
                    try await host(NavigationStack { VoicePage(name: "Me", model: days, playback: SilentPlayback(), openDays: [today], now: Self.pinned) }, size, sizeClass, type) { view in
                        try capture(view, name: "06-voice-page-show-all-" + base)
                        // The fourth clip of today, hidden while folded to three, is shown (the fifth and "Show fewer" may sit below the fold).
                        try await reveal("Can you send me the quote", in: view)
                        XCTAssertTrue(has("Can you send me the quote", in: view))
                    }
                }
                // "Not me" opens the correct flow: the sheet without Me, with "Someone else".
                let check = try XCTUnwrap(try Fake().voiceChecks(personID: 1, limit: 1).first)
                model.speakers.quotes[check.clip] = check.text
                try await host(WhoIsThisSheet(speaker: check.speaker, model: model.speakers, playback: SilentPlayback(), correcting: true), size, sizeClass, type) { view in
                    try await reveal("Play Clip", in: view)
                    try capture(view, name: "07-not-me-" + base)
                    XCTAssertTrue(has("Who Is This?", in: view))
                    XCTAssertTrue(try node("Play Clip", in: view).isButton)
                    if font == "default" {
                        XCTAssertTrue(has("Add New", in: view))
                        XCTAssertFalse(LiveAccessibility.elements(in: view).contains { $0.label == "Me" }, "the wrong match is not offered")
                        XCTAssertTrue(has("Can you grab the ladder", in: view), "the clip's words")
                    }
                }
                try await host(NavigationStack { ScrollView { PersonVoiceSection(personID: 1, name: "Me", store: Fake(), playback: nil, isSelf: true).padding(20) } },
                               size, sizeClass, type) { view in
                    try capture(view, name: "08-person-voice-row-" + base)
                    XCTAssertFalse(has("2 to check", in: view))
                }
            }
        }
    }
}
