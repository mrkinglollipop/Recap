import XCTest
import SwiftUI
import GRDB
@testable import Recap

@MainActor final class PPL1RenderTests: XCTestCase {
    func testPeopleHeaderMatrix() async throws {
        let f = try SearchFixture()
        let prototype = SB5Fixtures(count: 11, peopleRow: true).conversation
        try await f.database.queue.write { db in
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(1,?,?,'2026-11-13','closed')", arguments: [prototype.startMilliseconds, prototype.endMilliseconds])
        }
        try f.summary(1, body: #"{"title":"Plans for the garden","gist":"Bring the garden plans on Saturday. We agreed on the next steps."}"#)
        let asks = AskCoordinator(database: f.database, service: nil,
            choices: AskModelSettings(defaults: try AccountSettings(database: f.database), keys: FakeKeys()))
        for (pose, size, sizeClass) in [("folded", CGSize(width: 466, height: 678), UserInterfaceSizeClass.compact),
                                       ("unfolded", CGSize(width: 951, height: 669), .regular)] {
            for (typeName, type) in [("default", DynamicTypeSize.large), ("AX5", .accessibility5)] {
                for (mode, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
                    let fixture = SB5Fixtures(count: 11, peopleRow: true)
                    let summary = ConversationPeopleSummary(try fixture.lineSpeakers(conversationID: 1, lines: []).speakers)
                    XCTAssertEqual(summary.chips.count, 5)
                    XCTAssertEqual(summary.reviewTitle, "6 unknown voices")
                    let view = NavigationStack {
                        RecapView(conversation: fixture.conversation, playback: nil, speakerStore: fixture)
                    }.environment(\.askCoordinator, asks).environment(\.horizontalSizeClass, sizeClass).environment(\.dynamicTypeSize, type)
                        .preferredColorScheme(scheme)
                    try await LiveAccessibility.host(view, size: size, sizeClass: sizeClass == .regular ? .regular : .compact) { rendered in
                        try await Task.sleep(for: .milliseconds(700))
                        var nodes = LiveAccessibility.elements(in: rendered)
                        XCTAssertFalse(nodes.contains { ["Not a Person", "Dismiss"].contains($0.label) })
                        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("PPL1-shots")
                        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                        let name = "header-\(pose)-\(typeName)-\(mode)"
                        @MainActor func save(_ suffix: String = "") throws {
                            let image = UIGraphicsImageRenderer(size: rendered.bounds.size).image { _ in
                                XCTAssertTrue(rendered.drawHierarchy(in: rendered.bounds, afterScreenUpdates: true))
                            }
                            try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + suffix + ".png"))
                            try LiveAccessibility.elements(in: rendered).map { "\($0.description) frame=\($0.object.accessibilityFrame)" }.joined(separator: "\n").write(to: folder.appendingPathComponent(name + suffix + "-tree.txt"), atomically: true, encoding: .utf8)
                        }
                        try save()
                        // #603: bubbles fold to one line behind "+N" (as on Today); the voices bubble always shows.
                        // Opening the rest in place shows every person.
                        if let more = nodes.first(where: { $0.label.hasPrefix("Show ") && $0.label.hasSuffix(" more people") && $0.isButton }) {
                            XCTAssertNotNil(nodes.first { $0.label == "6 unknown voices" && $0.isButton }, "\(name): the voices bubble shows while folded")
                            XCTAssertTrue(more.object.accessibilityActivate(), name)
                            try await Task.sleep(for: .milliseconds(700))
                            nodes = LiveAccessibility.elements(in: rendered)
                            try save("-expanded")
                        }
                        let labels = ["Dan", "Kai DeMarco", "Me, not sure", "Dana Whitfield, not sure", "Ivy, not sure", "6 unknown voices"]
                        for label in labels {
                            let chip = try XCTUnwrap(nodes.first { $0.label == label && $0.isButton }, "\(name): \(label) missing: \(nodes)")
                            XCTAssertGreaterThanOrEqual(chip.object.accessibilityFrame.height, 43.5)
                            XCTAssertGreaterThanOrEqual(chip.object.accessibilityFrame.minX, 0)
                            XCTAssertLessThanOrEqual(chip.object.accessibilityFrame.maxX, size.width + 1)
                        }
                        if type == .accessibility5 {
                            func scrollViews(_ view: UIView) -> [UIScrollView] {
                                ((view as? UIScrollView).map { [$0] } ?? []) + view.subviews.flatMap(scrollViews)
                            }
                            if let scroll = scrollViews(rendered).filter({ $0.contentSize.height > $0.bounds.height + 20 }).max(by: { $0.bounds.width < $1.bounds.width }) {
                                let maximum = scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom
                                var offset = min(scroll.bounds.height * 0.65, maximum), page = 1
                                while offset > 0 {
                                    scroll.setContentOffset(CGPoint(x: 0, y: offset), animated: false)
                                    try await Task.sleep(for: .milliseconds(120))
                                    try save("-scroll-\(page)")
                                    if offset >= maximum { break }
                                    offset = min(offset + scroll.bounds.height * 0.65, maximum); page += 1
                                    if page > 6 { break }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    func testRestoreUndoKeepsUnrelatedNamedVoice() async throws {
        let f = try VoiceGroupTests.Fixture(), cid = try f.conversation(0)
        let firstTurn = try f.turn(1, at: 0, seconds: 20, axis: 1)
        let secondTurn = try f.turn(2, at: 30_000, seconds: 20, axis: 2)
        let groups = try f.store.voiceGroups(conversationID: cid)
        let first = try XCTUnwrap(groups.first { $0.id == 1 })
        let person = try f.person("Dan")
        _ = try f.store.assign(groups.map(\.speaker), to: person)
        _ = try f.store.suppress(first.speaker, reason: .other)
        let model = UnknownVoicesModel(store: f.store, conversationID: cid)
        await model.reload()
        let other = try XCTUnwrap(model.conversationSpeakers.first { $0.nonPersonReason == .other })
        await model.restore(other)
        XCTAssertEqual(model.conversationSpeakers.first?.turnIDs.sorted(), [firstTurn, secondTurn].sorted())
        try await model.toasts.current?.undo?()
        XCTAssertEqual(model.conversationSpeakers.first { $0.turnIDs.contains(secondTurn) }?.personName, "Dan")
        XCTAssertNil(model.conversationSpeakers.first { $0.turnIDs.contains(secondTurn) }?.nonPersonReason)
        XCTAssertEqual(model.conversationSpeakers.first { $0.turnIDs.contains(firstTurn) }?.nonPersonReason, .other)
    }

    /// AUD-PPL1: a clip removed with "Mixed voices" is a clip, not a voice. It must not inflate the
    /// header's count or show up as a duplicate "Voice N · Dismissed" row in the conversation's list.
    func testMixedClipIsNotCountedOrListedAsAVoice() async throws {
        let f = try VoiceGroupTests.Fixture(), cid = try f.conversation(0)
        try f.turn(48, at: 0, seconds: 10, axis: 1, words: "Usable sample")
        let mixedTurn = try f.turn(48, at: 20_000, seconds: 40, axis: 1, words: "Two people speaking")
        try f.turn(49, at: 70_000, seconds: 20, axis: 2)
        let before = try f.store.speakers(conversationID: cid)
        XCTAssertEqual(ConversationPeopleSummary(before).reviewTitle, "2 unknown voices")
        let voice = try XCTUnwrap(before.first { $0.turnIDs.contains(mixedTurn) })
        let clip = try XCTUnwrap(f.store.clips(for: voice).first { $0.start == 20_000 })
        _ = try f.store.mixedVoices(clip, speaker: voice)
        let after = try f.store.speakers(conversationID: cid)
        XCTAssertTrue(after.contains { $0.turnIDs == [mixedTurn] && $0.namingDismissed }, "precondition: the removed clip stands alone")
        XCTAssertEqual(ConversationPeopleSummary(after).reviewTitle, "2 unknown voices")
        let model = UnknownVoicesModel(store: f.store, conversationID: cid)
        await model.reload()
        XCTAssertEqual(model.conversationSpeakers.map(\.displayLabel).sorted(), ["Voice 48", "Voice 49"])
    }

    func testOtherImmediatelyRefreshesUnnamedClusterAndSurvivesReopen() async throws {
        let k = try NonPersonVoiceTests.Kit(onDisk: true)
        let cid = try k.add(t0)
        let speaker = try k.speaker(cid)
        XCTAssertTrue(speaker.displayLabel.hasPrefix("Voice "))
        let model = UnknownVoicesModel(store: k.voices, conversationID: cid)
        await model.reload()
        await model.speakers.suppress(speaker, reason: .other)
        XCTAssertEqual(model.conversationSpeakers.first?.displayLabel, "Other")
        XCTAssertEqual(model.conversationSpeakers.first?.turnIDs, speaker.turnIDs)
        XCTAssertEqual(try k.lines(cid).first?.nonPersonReason?.tag, "Other")
        XCTAssertNotNil(model.toasts.current?.undo)
        try k.f.reopen()
        let reopened = SpeakerStore(database: k.f.database)
        XCTAssertEqual(try reopened.speakers(conversationID: cid).first?.displayLabel, "Other")
        XCTAssertEqual(try reopened.suppressedVoices().first?.reason?.rawValue, "other")
        await model.restore(try XCTUnwrap(model.conversationSpeakers.first))
        XCTAssertNil(model.conversationSpeakers.first?.nonPersonReason)
        try await model.toasts.current?.undo?()
        XCTAssertEqual(model.conversationSpeakers.first?.displayLabel, "Other")
    }
}
