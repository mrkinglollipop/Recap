import XCTest
import SwiftUI
import GRDB
@testable import Recap

@MainActor final class RemindersRenderTests: XCTestCase {
    private var savedPreferences: [String: Any] = [:]
    override func setUp() {
        super.setUp()
        for key in [RemindersPreferences.listID, RemindersPreferences.listTitle] {
            savedPreferences[key] = AccountSettings.standard.object(forKey: key)
        }
        AccountSettings.standard.set("list-1", forKey: RemindersPreferences.listID)
        AccountSettings.standard.set("Personal", forKey: RemindersPreferences.listTitle)
    }
    override func tearDown() {
        for key in [RemindersPreferences.listID, RemindersPreferences.listTitle] {
            if let value = savedPreferences[key] { AccountSettings.standard.set(value, forKey: key) }
            else { AccountSettings.standard.removeObject(forKey: key) }
        }
        super.tearDown()
    }
    private func fixture() throws -> (SearchFixture, RecapConversation, RecapSummaryContent) {
        let f = try SearchFixture()
        try f.chunk("I will send the footing photos.", f.t(0), f.t(5), announce: false)
        try f.database.queue.write { db in
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(41,?,?,'2026-05-28','closed')", arguments: [f.t(0), f.t(30)])
        }
        try f.summary(41, body: #"{"title":"Deck plans","gist":"Footing photos and a revised drawing."}"#)
        try f.database.queue.write { db in
            for (id, text) in [(1, "Send Dan the footing photos."), (2, "Dan will send the revised stair drawing.")] {
                try db.execute(sql: "INSERT INTO item(id,uid,conversation_id,run_id,kind,text,direction,confidence) VALUES(?,?,41,1,'promise',?,'i_owe','high')", arguments: [id, "fu1-\(id)", text])
                try db.execute(sql: "INSERT INTO item_source(item_id,segment_id,start_time,end_time,quote) VALUES(?,1,?,?,'fixture')", arguments: [id, f.t(0), f.t(5)])
            }
        }
        let card = try XCTUnwrap(TranscriptRepository(database: f.database, root: FileManager.default.temporaryDirectory, rewriteAfterCommit: false).recapConversations().first)
        let detail = try f.database.queue.read { db in
            try f.store.recapDetail(db, conversationID: 41, importID: nil, startTime: f.t(0), endTime: f.t(30))
        }
        return (f, card, RecapSummaryContent(detail: detail, conversation: card))
    }
    private func waitForLayout() async throws { try await Task.sleep(for: .milliseconds(400)) }
    private func scrolls(_ view: UIView) -> [UIScrollView] {
        (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap { scrolls($0) }
    }
    private func reveal(_ label: String, in view: UIView) async throws {
        guard let window = view.window else { return XCTFail("No live window") }
        var nodes = LiveAccessibility.elements(in: view)
        // Form virtualizes rows and revises its estimated content size as we scroll.
        // Walk the list until the requested live node exists; a single jump uses stale estimates.
        for _ in 0..<40 {
            if nodes.contains(where: { $0.label == label }) { break }
            for scroll in scrolls(view) where scroll.contentSize.height > scroll.bounds.height {
                let bottom = max(0, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
                scroll.setContentOffset(CGPoint(x: 0, y: min(bottom, scroll.contentOffset.y + scroll.bounds.height * 0.75)), animated: false)
            }
            try await waitForLayout(); nodes = LiveAccessibility.elements(in: view)
        }
        if !nodes.contains(where: { $0.label == label }) {
            try capture(view, name: "missing-control")
        }
        let node = try XCTUnwrap(nodes.first { $0.label == label }, label)
        let frame = window.convert(node.object.accessibilityFrame, from: window.screen.coordinateSpace)
        if let scroll = scrolls(view).first(where: { $0.contentSize.height > $0.bounds.height && $0.convert($0.bounds, to: window).contains(CGPoint(x: frame.midX, y: $0.convert($0.bounds, to: window).midY)) }) {
            var target = scroll.convert(frame, from: window); target.size.height = min(target.height, scroll.bounds.height)
            scroll.scrollRectToVisible(target, animated: false)
            try await waitForLayout()
        }
    }
    private func capture(_ view: UIView, name: String) throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("FU1-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let image = UIGraphicsImageRenderer(size: view.bounds.size).image { _ in
            XCTAssertTrue(view.drawHierarchy(in: view.bounds, afterScreenUpdates: true))
        }
        try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
        let nodes = LiveAccessibility.elements(in: view)
        try nodes.map { "\($0.description) value=\($0.object.accessibilityValue ?? "") frame=\($0.object.accessibilityFrame)" }.joined(separator: "\n")
            .write(to: folder.appendingPathComponent(name + "-tree.txt"), atomically: true, encoding: .utf8)
    }
    func testRenderedFollowUpsPickerAndSettingsInBothDuoPosesAtDefaultAndLargestType() async throws {
        let (f, card, content) = try fixture()
        let previousOpen = UserDefaults.standard.object(forKey: "RecapSampleOpen")
        UserDefaults.standard.set(0, forKey: "RecapSampleOpen")
        defer {
            if let previousOpen { UserDefaults.standard.set(previousOpen, forKey: "RecapSampleOpen") }
            else { UserDefaults.standard.removeObject(forKey: "RecapSampleOpen") }
        }
        for (pose, size, sizeClass) in [("folded", CGSize(width: 466, height: 678), UserInterfaceSizeClass.compact), ("unfolded", CGSize(width: 951, height: 669), .regular)] {
            for (font, type) in [("default", DynamicTypeSize.large), ("largest", .accessibility5)] {
                let base = "\(pose)-\(font)"
                let coordinator = AskCoordinator(database: f.database, service: nil, choices: AskModelSettings(keys: FakeKeys()))
                let recap = RecapsList(conversations: [card], updatedAt: nil, playback: nil, sample: true)
                    .environment(\.askCoordinator, coordinator).environment(\.dynamicTypeSize, type)
                    .environment(\.horizontalSizeClass, sizeClass).preferredColorScheme(.dark)
                try await LiveAccessibility.host(recap, size: size, sizeClass: sizeClass == .regular ? .regular : .compact) { view in
                    try await waitForLayout()
                    try await reveal("Send all to Reminders", in: view)
                    try capture(view, name: "recap-" + base)
                    let send = try XCTUnwrap(LiveAccessibility.elements(in: view).first { $0.label == "Send all to Reminders" && $0.isButton })
                    XCTAssertGreaterThanOrEqual(send.object.accessibilityFrame.height, 44)
                }
                let phone = RemindersHandoffTests.Phone()
                let handoff = RemindersHandoffModel(handoff: RemindersHandoff(database: f.database, phone: phone))
                let root = NavigationStack {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 24) {
                            Text(card.title).font(.title.bold())
                            RecapSummary(content: content, emptyText: "", handoff: handoff) { _ in }
                        }.padding(22)
                    }.navigationTitle("Recap")
                }.environment(\.dynamicTypeSize, type).environment(\.horizontalSizeClass, sizeClass).preferredColorScheme(.dark)
                try await LiveAccessibility.host(root, size: size, sizeClass: sizeClass == .regular ? .regular : .compact) { view in
                    try await waitForLayout()
                    try await reveal("Send all to Reminders", in: view)
                    try capture(view, name: "follow-ups-" + base)
                    let send = try XCTUnwrap(LiveAccessibility.elements(in: view).first { $0.label == "Send all to Reminders" && $0.isButton })
                    XCTAssertGreaterThanOrEqual(send.object.accessibilityFrame.height, 44)
                    XCTAssertTrue(send.object.accessibilityActivate())
                    try await waitForLayout()
                    XCTAssertEqual(phone.saved.count, 2)
                    try await reveal("Sent to Reminders", in: view)
                    try capture(view, name: "sent-" + base)
                    // Keep each pose's send test independent while retaining normal rendering.
                    try await f.database.queue.write { try $0.execute(sql: "DELETE FROM handoff") }
                }
                let picker = NavigationStack { RemindersListPicker(phone: phone) }
                    .environment(\.dynamicTypeSize, type).environment(\.horizontalSizeClass, sizeClass).preferredColorScheme(.dark)
                try await LiveAccessibility.host(picker, size: size, sizeClass: sizeClass == .regular ? .regular : .compact) { view in
                    try await waitForLayout()
                    let nodes = LiveAccessibility.elements(in: view)
                    XCTAssertTrue(nodes.contains { $0.label == "None" && $0.isButton })
                    XCTAssertTrue(nodes.contains { $0.label == "Personal" && $0.isSelected })
                    XCTAssertTrue(nodes.contains { $0.label == "Work" && $0.isButton })
                    try capture(view, name: "list-picker-" + base)
                }
                let settings = ProviderSettings(keys: FakeKeys())
                let screen = NavigationStack { FollowUpsSettingsScreen(preferences: settings.defaults) }
                    .environment(\.dynamicTypeSize, type).environment(\.horizontalSizeClass, sizeClass).preferredColorScheme(.dark)
                try await LiveAccessibility.host(screen, size: size, sizeClass: sizeClass == .regular ? .regular : .compact) { view in
                    try await waitForLayout()
                    try await reveal("List, Personal", in: view)
                    try capture(view, name: "settings-" + base)
                    XCTAssertTrue(LiveAccessibility.elements(in: view).contains { $0.label.contains("List") && $0.label.contains("Personal") && $0.isButton })
                }
            }
        }
    }
    func testNoneHidesActionsAndPickerSelectionPersists() async throws {
        let (_, _, content) = try fixture()
        AccountSettings.standard.set("", forKey: RemindersPreferences.listID)
        try await LiveAccessibility.host(ScrollView { RecapSummary(content: content, emptyText: "") { _ in } }, size: CGSize(width: 466, height: 678)) { view in
            XCTAssertFalse(LiveAccessibility.elements(in: view).contains { $0.label == "Send all to Reminders" })
        }
        let phone = RemindersHandoffTests.Phone()
        try await LiveAccessibility.host(NavigationStack { RemindersListPicker(phone: phone) }, size: CGSize(width: 466, height: 678)) { view in
            try await waitForLayout()
            let work = try XCTUnwrap(LiveAccessibility.elements(in: view).first { $0.label == "Work" && $0.isButton })
            XCTAssertTrue(work.object.accessibilityActivate()); try await waitForLayout()
            XCTAssertEqual(AccountSettings.standard.string(forKey: RemindersPreferences.listID), "list-2")
            XCTAssertEqual(AccountSettings.standard.string(forKey: RemindersPreferences.listTitle), "Work")
        }
    }
}
