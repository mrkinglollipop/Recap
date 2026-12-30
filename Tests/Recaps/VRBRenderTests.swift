import XCTest
import SwiftUI
@testable import Recap

/// Approved VR-B surfaces in a live window, all eight Duo × Dynamic Type × appearance combinations.
@MainActor final class VRBRenderTests: XCTestCase {
    final class Fake: VoiceGroupEditing {
        var groups: [VoiceGroup] = []
        var mixed: [VoiceClip] = []
        init() {
            let quotes = ["We can pour the footings Thursday if it stays dry.", "I’ll send the revised quote tonight.", "The cedar is back-ordered until the ninth.", "Let’s keep the window where it is.", "Can you grab the level from the truck?", "Thanks, that works for me."]
            let titles = ["Site walk", "Deck estimate", "Call with supplier", "Kitchen plans", "Site walk", "Lunch at Rosa’s"]
            let now = Int64(Date().timeIntervalSince1970 * 1000)
            groups = [(48, 6, 14), (12, 4, 9), (31, 3, 5), (7, 2, 3), (52, 1, 2), (55, 1, 1), (80, 1, 0)].map { id, count, minutes in
                let history = (0..<count).map { index in
                    VoiceGroupConversation(id: Int64(index + 1), title: titles[index], at: now - Int64(index) * 86_400_000,
                        turnIDs: [Int64(id * 10 + index)], clip: SpeakerClip(segmentID: Int64(index + 1), audioPath: "fixture", start: now - Int64(index) * 86_400_000, end: now - Int64(index) * 86_400_000 + 8_000), text: quotes[index])
                }
                let speaker = ConversationSpeaker(number: id, turnIDs: [Int64(id * 10)], personID: nil, personName: nil, isOwner: false,
                    assignment: .none, confidence: nil, seconds: Double(minutes * 60), firstStart: now, clusters: [Int64(id)])
                return VoiceGroup(id: Int64(id), speaker: speaker, conversations: history, seconds: Double(minutes * 60), isShort: id == 80)
            }
        }
        func voiceGroups(conversationID: Int64?) throws -> [VoiceGroup] { groups.filter { group in conversationID.map { id in group.conversations.contains { $0.id == id } } ?? true } }
        func split(cluster: Int64, conversations: Set<Int64>) throws -> VoiceClusterChange { VoiceClusterChange(clusters: [:]) }
        func undo(_ change: VoiceClusterChange) throws {}
        func assign(_ speakers: [ConversationSpeaker], to personID: Int64) throws -> [SpeakerTagChange] { [] }
        func assign(_ speakers: [ConversationSpeaker], toNewPersonNamed name: String) throws -> [SpeakerTagChange] { [] }
        func undo(_ changes: [SpeakerTagChange]) throws {}
        func lineSpeakers(conversationID: Int64, lines: [TranscriptChunk]) throws -> (speakers: [ConversationSpeaker], numbers: [Int64: Int]) { (groups.map(\.speaker), [:]) }
        func clips(for speaker: ConversationSpeaker, maxMilliseconds: Int64) throws -> [SpeakerClip] { groups.first { $0.id == speaker.clusters.first }?.conversations.compactMap(\.clip) ?? [] }
        func assign(_ speaker: ConversationSpeaker, to personID: Int64, now: Int64) throws -> SpeakerTagChange { SpeakerTagChange(turnIDs: speaker.turnIDs, previousPersonID: nil, createdPersonID: nil, personID: personID, since: now) }
        func assign(_ speaker: ConversationSpeaker, toNewPersonNamed name: String, now: Int64) throws -> SpeakerTagChange { try assign(speaker, to: 9, now: now) }
        func undo(_ change: SpeakerTagChange) throws {}
        func forgetVoice(personID: Int64) throws {}
        func people() throws -> [SpeakerPerson] { [.init(id: 1, name: "Me", isSelf: true), .init(id: 2, name: "Nora", isSelf: false)] }
        func suppress(_ speaker: ConversationSpeaker, reason: NonPersonReason?) throws -> VoiceEdit { .profile(1) }
        func mixedVoices(_ clip: SpeakerClip, speaker: ConversationSpeaker?) throws -> VoiceEdit { .mixed([]) }
        func undoVoiceEdit(_ edit: VoiceEdit) throws {}
        func suppressedVoices() throws -> [SuppressedVoice] { [.init(id: 1, kind: "non_person", reason: .media)] }
        func mixedClips() throws -> [VoiceClip] { mixed }
        /// VOICE3: Voice 31 sounds like TV; Voice 7 is close to Voice 12; nine voices already sorted.
        func voiceBacklog(groups: [VoiceGroup]) throws -> VoiceBacklog { VoiceBacklog(media: [31], similar: [12: [12, 7]], sorted: 9) }
    }
    final class Playback: SpeakerClipPlayback {
        var played: SpeakerClip?
        var stops = 0
        func playClip(_ clip: SpeakerClip) async throws { played = clip }
        func stop() { stops += 1 }
    }
    private let poses: [(String, CGSize, UserInterfaceSizeClass)] = [
        ("folded", .init(width: 466, height: 678), .compact), ("unfolded", .init(width: 951, height: 669), .regular)]
    private func capture(_ view: UIView, _ name: String) throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("build/VRB-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let image = UIGraphicsImageRenderer(size: view.bounds.size).image { _ in XCTAssertTrue(view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)) }
        try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
        try LiveAccessibility.elements(in: view).map { "\($0.description) frame=\($0.object.accessibilityFrame)" }.joined(separator: "\n")
            .write(to: folder.appendingPathComponent(name + ".txt"), atomically: true, encoding: .utf8)
    }
    private func scrollViews(_ view: UIView) -> [UIScrollView] { (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews) }
    /// Scrolls the page's list down until a row whose label contains `label` is laid out.
    private func reveal(_ label: String, in view: UIView) async throws -> Bool {
        for _ in 0..<16 {
            if LiveAccessibility.elements(in: view).contains(where: { $0.label.contains(label) }) { return true }
            guard let scroll = scrollViews(view).max(by: { $0.bounds.width < $1.bounds.width }) else { return false }
            scroll.setContentOffset(.init(x: 0, y: min(scroll.contentOffset.y + 200, max(0, scroll.contentSize.height - scroll.bounds.height))), animated: false)
            try await Task.sleep(for: .milliseconds(100))
        }
        return false
    }
    /// Waits until the live accessibility tree under `view` has an element matching `match` (a model finishing its
    /// load, a page appearing), checking every 50 ms; fails with `what` if none appears within `seconds`.
    private func element(_ what: String, in view: UIView, seconds: TimeInterval = 5,
                         where match: (LiveAccessibility.Node) -> Bool) async throws -> LiveAccessibility.Node {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            view.layoutIfNeeded()
            if let found = LiveAccessibility.elements(in: view).first(where: match) { return found }
            try await Task.sleep(for: .milliseconds(50))
        }
        return try XCTUnwrap(LiveAccessibility.elements(in: view).first(where: match), "\(what) did not appear within \(seconds) s")
    }
    private func node(_ label: String, _ view: UIView) throws -> LiveAccessibility.Node {
        try XCTUnwrap(LiveAccessibility.elements(in: view).first { $0.label == label }, "Missing \(label)")
    }
    func testRenderListenFirstLibraryAndSelectionAcrossDuoTypeAndAppearance() async throws {
        for (pose, size, sizeClass) in poses {
            for (font, type) in [("default", DynamicTypeSize.large), ("AX5", .accessibility5)] {
                for (appearance, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
                    for state in ["library", "select"] {
                        let model = UnknownVoicesModel(store: Fake())
                        await model.reload()
                        let view = UnknownVoicesPage(model: model, playback: Playback(),
                            selecting: state == "select", picked: state == "select" ? [48, 12, 7] : [])
                        let root = view.environment(\.dynamicTypeSize, type).environment(\.horizontalSizeClass, sizeClass).preferredColorScheme(scheme)
                        try await LiveAccessibility.host(root, size: size, sizeClass: sizeClass == .regular ? .regular : .compact) { hosted in
                            hosted.window?.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
                            try await Task.sleep(for: .milliseconds(600))
                            try capture(hosted, "\(state)-\(pose)-\(font)-\(appearance)")
                            let elements = LiveAccessibility.elements(in: hosted)
                            XCTAssertFalse(elements.contains { $0.label == "Voice 80" }, "short voices start folded")
                            if state == "select" {
                                _ = try node("Name 3", hosted)
                                _ = try node("Not a Person", hosted)
                                let name = try node("Name 3", hosted)
                                XCTAssertTrue(name.isButton)
                            } else {
                                XCTAssertTrue(elements.contains { $0.label.contains("6 voices left") }, "progress counts the whole backlog")
                                // At AX5 the progress and TV rows fill the first screen; a real List keeps later rows lazy.
                                let found48 = try await reveal("Voice 48", in: hosted)
                                XCTAssertTrue(found48)
                                let foundSimilar = try await reveal("Voice 12 + 1 similar", in: hosted)
                                XCTAssertTrue(foundSimilar, "similar voices are one row")
                                XCTAssertFalse(LiveAccessibility.elements(in: hosted).contains { $0.label.contains("Voice 31") }, "TV voices sit in their own group")
                                // Dismiss All is a secondary toolbar action, which iOS puts in the navigation bar's
                                // overflow menu; UIKit will not open that menu in a hosted window (RecapDeletionTests),
                                // so this render checks the list itself.
                                XCTAssertFalse(elements.contains { ["Name Them", "Not the Same"].contains($0.label) })
                            }
                        }
                    }
                }
            }
        }
    }

    func testHeardOnceAndSelectOpenTheSharedListenFirstPicker() async throws {
        let fake = Fake()
        let model = UnknownVoicesModel(store: fake)
        await model.reload()
        try await LiveAccessibility.host(UnknownVoicesPage(model: model, playback: Playback()), size: poses[0].1) { view in
            XCTAssertFalse(LiveAccessibility.elements(in: view).contains { $0.label.contains("Voice 80") }, "short voices never enter review")
            XCTAssertTrue(try node("Select", view).object.accessibilityActivate())
            try await Task.sleep(for: .milliseconds(300))
            let row = try XCTUnwrap(LiveAccessibility.elements(in: view).first { $0.isButton && $0.label.contains("Voice 55") })
            XCTAssertTrue(row.object.accessibilityActivate())
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertTrue(try node("Name 1", view).object.accessibilityActivate())
            try await Task.sleep(for: .milliseconds(800))
            let sheet = try XCTUnwrap(view.window?.rootViewController?.presentedViewController?.view)
            _ = try node("Play Clip", sheet)
            if let someoneElse = LiveAccessibility.elements(in: sheet).first(where: { $0.identifier == "speaker.someoneElse" }) {
                XCTAssertTrue(someoneElse.object.accessibilityActivate())
                try await Task.sleep(for: .milliseconds(300))
            }
            // The clip leads the sheet, so the people list continues below the medium detent's fold.
            let addNew = try await LiveAccessibility.reveal("Add New", in: sheet)
            XCTAssertNotNil(addNew, "Add New below the clip")
            let nora = try await LiveAccessibility.reveal("Nora", in: sheet)
            XCTAssertNotNil(nora)
            XCTAssertFalse(LiveAccessibility.elements(in: sheet).contains { $0.label == "Name Them" })
            _ = try node("Cancel", sheet)
            view.window?.rootViewController?.dismiss(animated: false)
        }
    }

    func testSwitchingSamplesSharesOnePlaybackStateAndCancelsPreviousTimer() async throws {
        let player = VoiceReviewPlayback(), playback = Playback()
        let first = SpeakerClip(segmentID: 1, audioPath: "first", start: 0, end: 8_000)
        let second = SpeakerClip(segmentID: 2, audioPath: "second", start: 0, end: 8_000)
        player.toggle(first, playback: playback)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(player.clip, first)
        XCTAssertEqual(playback.played, first)
        player.toggle(second, playback: playback)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(player.clip, second)
        XCTAssertEqual(playback.played, second)
        XCTAssertEqual(playback.stops, 1)
        player.toggle(second, playback: playback)
        XCTAssertNil(player.clip)
        XCTAssertEqual(playback.stops, 2)
    }

    /// Catches the People entry hiding while the library still holds something reachable only through it: dismissed
    /// voices under Not People (to undo a wrong dismissal) or voices to confirm for a known person.
    func testPeopleEntryShowsWhileTheLibraryHasAnythingToOpen() {
        XCTAssertFalse(UnknownVoicesModel.hasContent(groups: 0, known: 0, suppressed: 0))
        XCTAssertTrue(UnknownVoicesModel.hasContent(groups: 0, known: 0, suppressed: 2), "Not People stays reachable")
        XCTAssertTrue(UnknownVoicesModel.hasContent(groups: 0, known: 1, suppressed: 0), "Voices to confirm stay reachable")
        XCTAssertTrue(UnknownVoicesModel.hasContent(groups: 3, known: 0, suppressed: 0))
    }

    func testPeopleEntryOpensUnknownVoicesWithoutRequiringANamedPerson() async throws {
        let f = try VoiceGroupTests.Fixture()
        try f.conversation(0); try f.turn(48, at: 0)
        let people = PeopleTopicsModel(database: f.database)
        let ask = AskCoordinator(database: f.database, service: nil, choices: AskModelSettings(defaults: try AccountSettings(database: f.database)))
        try await LiveAccessibility.host(PeopleView(model: people, ask: ask), size: poses[0].1) { view in
            // The entry shows only once the voices have loaded (it hides while the library is empty), so wait for
            // that load to publish rather than for a fixed time.
            let entry = try await element("Unknown voices entry", in: view) { $0.isButton && $0.label.contains("Unknown Voices") }
            try capture(view, "people-entry-folded-default-light")
            XCTAssertTrue(entry.label.contains("1"))
            XCTAssertTrue(entry.object.accessibilityActivate())
            _ = try await element("Voice 48 on the Unknown voices page", in: view) { $0.label.contains("Voice 48") }
            let back = try XCTUnwrap(LiveAccessibility.elements(in: view).first { $0.isButton && $0.label == "People" })
            XCTAssertTrue(back.object.accessibilityActivate())
            _ = try await element("Unknown voices entry after going back", in: view) { $0.isButton && $0.label.contains("Unknown Voices") }
        }
    }

    func testVoiceRowOpensListenFirstSheetAndPlaysCleanSample() async throws {
        let model = UnknownVoicesModel(store: Fake()), playback = Playback()
        await model.reload()
        try await LiveAccessibility.host(UnknownVoicesPage(model: model, playback: playback), size: poses[0].1) { view in
            // The row's tap opens the sheet; its combined accessibility element activates the row's own
            // Play button, so VoiceOver reaches the sheet through the row's Review Voice action.
            let row = try XCTUnwrap(LiveAccessibility.elements(in: view).first { $0.label.contains("Voice 48") })
            let review = try XCTUnwrap(row.object.accessibilityCustomActions?.first { $0.name == "Review Voice" }, "\(row)")
            let handler = try XCTUnwrap(review.actionHandler)
            XCTAssertTrue(handler(review))
            try await Task.sleep(for: .milliseconds(700))
            let sheet = try XCTUnwrap(view.window?.rootViewController?.presentedViewController?.view)
            let play = try node("Play Clip", sheet)
            XCTAssertGreaterThanOrEqual(play.object.accessibilityFrame.height, 43.5)
            XCTAssertTrue(play.object.accessibilityActivate())
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(playback.played, model.groups[0].conversations[0].clip)
            if let someoneElse = LiveAccessibility.elements(in: sheet).first(where: { $0.identifier == "speaker.someoneElse" }) {
                XCTAssertTrue(someoneElse.object.accessibilityActivate())
                try await Task.sleep(for: .milliseconds(300))
            }
            let addNew = try await LiveAccessibility.reveal("Add New", in: sheet)
            XCTAssertNotNil(addNew, "Add New below the clip")
            let nora = try await LiveAccessibility.reveal("Nora", in: sheet)
            XCTAssertNotNil(nora)
            XCTAssertFalse(LiveAccessibility.elements(in: sheet).contains { ["Name Them", "Not the Same", "Split Off 1"].contains($0.label) })
        }
    }

    func testNotPeopleRestoresThroughNP1() async throws {
        let f = try VoiceGroupTests.Fixture()
        try f.conversation(0); try f.turn(48, at: 0)
        let group = try XCTUnwrap(f.store.voiceGroups().first)
        _ = try f.store.suppress(group.speaker, reason: .media)
        let model = UnknownVoicesModel(store: f.store)
        await model.reload()
        try await LiveAccessibility.host(NavigationStack { NotPeopleVoicesPage(model: model, playback: Playback()) }, size: poses[0].1) { view in
            XCTAssertTrue(try node("Undo TV or media", view).object.accessibilityActivate())
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertEqual(model.groups.map(\.id), [48])
            XCTAssertTrue(model.suppressed.isEmpty)
        }
    }

    func testSB5ChipOpensSamePageScopedToConversationAndCancelCloses() async throws {
        let f = try VoiceGroupTests.Fixture()
        let cid = try f.conversation(0)
        for id in 1...4 { try f.turn(Int64(id), at: Int64(id) * 10_000, seconds: 20, axis: id) }
        let other = try f.conversation(1_000_000)
        try f.turn(1, at: 1_000_000, axis: 1)
        try f.turn(99, at: 1_050_000, axis: 10)
        let scoped = UnknownVoicesModel(store: f.store, conversationID: cid)
        await scoped.reload()
        XCTAssertEqual(scoped.groups.count, 4)
        XCTAssertEqual(scoped.groups.first?.conversations.count, 2)
        XCTAssertFalse(scoped.groups.contains { $0.id == 99 })
        let conversation = RecapConversation(id: "vrb", startMilliseconds: 0, endMilliseconds: 99_999, lines: [], conversationID: cid, aiTitle: "Site walk")
        let view = NavigationStack { RecapView(conversation: conversation, playback: nil, speakerStore: f.store, clipPlayback: Playback()) }
        try await LiveAccessibility.host(view, size: poses[0].1) { hosted in
            try await Task.sleep(for: .milliseconds(700))
            XCTAssertTrue(try node("4 unknown voices", hosted).object.accessibilityActivate())
            try await Task.sleep(for: .milliseconds(900))
            let sheet = try XCTUnwrap(hosted.window?.rootViewController?.presentedViewController?.view)
            _ = try node("Voices in This Conversation", sheet)
            XCTAssertFalse(LiveAccessibility.elements(in: sheet).contains { $0.label.contains("Voice 99") })
            XCTAssertTrue(LiveAccessibility.elements(in: sheet).contains { $0.label == "Voice 1" })
            XCTAssertTrue(try node("Cancel", sheet).object.accessibilityActivate())
            for _ in 0..<60 {
                if hosted.window?.rootViewController?.presentedViewController == nil { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertNil(hosted.window?.rootViewController?.presentedViewController)
        }
        XCTAssertEqual(try f.store.voiceGroups(conversationID: other).count, 2)
    }
}
