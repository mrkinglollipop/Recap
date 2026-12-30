import XCTest
import SwiftUI
import GRDB
@testable import Recap

@MainActor final class CALS3RenderTests: XCTestCase {
    private func capture(_ view: UIView, _ name: String) throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("CALS3-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let image = UIGraphicsImageRenderer(size: view.bounds.size).image { _ in
            XCTAssertTrue(view.drawHierarchy(in: view.bounds, afterScreenUpdates: true))
        }
        try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
        try LiveAccessibility.elements(in: view).map { "\($0.description) frame=\($0.object.accessibilityFrame)" }
            .joined(separator: "\n").write(to: folder.appendingPathComponent(name + "-tree.txt"), atomically: true, encoding: .utf8)
    }
    private func scrolls(_ view: UIView) -> [UIScrollView] {
        (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap(scrolls)
    }
    private func revealCalendar(in view: UIView) async throws {
        guard let window = view.window else { return XCTFail("Missing live window") }
        let label = "From calendar: Coffee with Dana"
        let node = try XCTUnwrap(LiveAccessibility.elements(in: view).first { $0.label == label })
        let frame = window.convert(node.object.accessibilityFrame, from: window.screen.coordinateSpace)
        if let scroll = scrolls(view).first(where: { $0.contentSize.height > $0.bounds.height }) {
            scroll.scrollRectToVisible(scroll.convert(frame, from: window), animated: false)
            try await Task.sleep(for: .milliseconds(300))
            let revealed = try XCTUnwrap(LiveAccessibility.elements(in: view).first { $0.label == label })
            let rect = window.convert(revealed.object.accessibilityFrame, from: window.screen.coordinateSpace)
            XCTAssertTrue(scroll.convert(scroll.bounds, to: window).insetBy(dx: -1, dy: -1).contains(rect), "The whole line must be visible above playback after scrolling")
        }
    }
    func testCalendarLineComponentWrapsAtBothDuoWidthsDefaultAndAX5() async throws {
        for (pose, size, sizeClass) in [("folded", CGSize(width: 466, height: 678), UserInterfaceSizeClass.compact), ("unfolded", CGSize(width: 951, height: 669), .regular)] {
            for (font, type) in [("default", DynamicTypeSize.large), ("AX5", .accessibility5)] {
                let root = VStack(spacing: 16) {
                    Text("Launch budget agreed").font(.title.bold()).multilineTextAlignment(.center)
                    RecapCalendarLine(title: "Coffee with Dana") {}
                    Text("May 28 · 2:00–2:45 PM").font(.subheadline).foregroundStyle(.secondary)
                    Spacer()
                }.padding(22).environment(\.dynamicTypeSize, type).environment(\.horizontalSizeClass, sizeClass).preferredColorScheme(.dark)
                try await LiveAccessibility.host(root, size: size, sizeClass: sizeClass == .regular ? .regular : .compact) { view in
                    let node = try XCTUnwrap(LiveAccessibility.elements(in: view).first { $0.label == "From calendar: Coffee with Dana" })
                    XCTAssertGreaterThanOrEqual(node.object.accessibilityFrame.height, 44)
                    XCTAssertTrue(view.convert(view.bounds, to: nil).contains(node.object.accessibilityFrame))
                    try capture(view, "line-\(pose)-\(font)")
                }
            }
        }
    }
    func testRecapCalendarLineAtBothDuoWidthsDefaultAndAX5() async throws {
        let f = try SearchFixture()
        try f.chunk("We agreed on the budget.", f.t(0), f.t(30), announce: false)
        try await f.database.queue.write { db in
            try db.execute(sql: "INSERT INTO calendar_event(id,event_id,occurrence,title,start_time,end_time,attendees) VALUES(1,'fixture',0,'Coffee with Dana',?,?,?)", arguments: [f.t(0), f.t(2700), "[\"Dana Ruiz\"]"])
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state,calendar_event_id) VALUES(41,?,?,'2026-05-28','closed',1)", arguments: [f.t(0), f.t(30)])
        }
        try f.summary(41, body: #"{"title":"Launch budget agreed","gist":"You agreed on the launch budget."}"#)
        let card = try XCTUnwrap(TranscriptRepository(database: f.database, root: FileManager.default.temporaryDirectory, rewriteAfterCommit: false).recapConversations().first)
        for (pose, size, sizeClass) in [("folded", CGSize(width: 466, height: 678), UserInterfaceSizeClass.compact), ("unfolded", CGSize(width: 951, height: 669), .regular)] {
            for (font, type) in [("default", DynamicTypeSize.large), ("AX5", .accessibility5)] {
                let coordinator = AskCoordinator(database: f.database, service: nil, choices: AskModelSettings(keys: FakeKeys()))
                let root = NavigationStack { RecapView(conversation: card, playback: nil, onDeleteConversation: {}) }
                    .environment(\.askCoordinator, coordinator).environment(\.dynamicTypeSize, type)
                    .environment(\.horizontalSizeClass, sizeClass).preferredColorScheme(.dark)
                try await LiveAccessibility.host(root, size: size, sizeClass: sizeClass == .regular ? .regular : .compact) { view in
                    try await Task.sleep(for: .milliseconds(500))
                    try await revealCalendar(in: view)
                    let nodes = LiveAccessibility.elements(in: view)
                    let node = try XCTUnwrap(nodes.first { $0.label.contains("From calendar: Coffee with Dana") })
                    XCTAssertTrue(node.object.accessibilityHint?.contains("Unlink") == true)
                    let bounds = view.convert(view.bounds, to: nil)
                    XCTAssertGreaterThanOrEqual(node.object.accessibilityFrame.height, 44)
                    XCTAssertTrue(bounds.insetBy(dx: -1, dy: -1).contains(node.object.accessibilityFrame), "Invite line must remain visible and wrap at AX5")
                    try capture(view, "recap-\(pose)-\(font)")
                }
            }
        }
    }
    func testInviteSuggestionsNeverAssignUntilChosen() async throws {
        let model = RecapSpeakers(toasts: FixToasts())
        let fake = PT1BRenderTests.FakeSpeakers(third: PT1BRenderTests.unknown)
        model.configure(store: fake)
        model.inviteAttendees = ["Dana Ruiz"]
        await model.reload()
        XCTAssertNil(fake.third.personID)
        let sheet = WhoIsThisSheet(speaker: PT1BRenderTests.unknown, model: model, playback: nil)
        try await LiveAccessibility.host(sheet, size: CGSize(width: 466, height: 678)) { view in
            try await Task.sleep(for: .milliseconds(400))
            for scroll in scrolls(view) where scroll.contentSize.height > scroll.bounds.height {
                scroll.setContentOffset(CGPoint(x: 0, y: scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom), animated: false)
            }
            try await Task.sleep(for: .milliseconds(300))
            let suggestion = try XCTUnwrap(LiveAccessibility.elements(in: view).first { $0.label == "Dana Ruiz" })
            XCTAssertTrue(suggestion.isButton)
            XCTAssertEqual(suggestion.object.accessibilityHint, "Name this voice only if you recognize it")
            XCTAssertNil(fake.third.personID, "Opening suggestions must not assign a speaker")
            try capture(view, "invite-suggestions")
        }
        await model.chooseInviteAttendee("Dana Ruiz", for: PT1BRenderTests.unknown)
        XCTAssertEqual(fake.third.personName, "Dana Ruiz")
        XCTAssertEqual(fake.third.assignment, .owner)
    }
}
