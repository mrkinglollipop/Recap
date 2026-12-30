import XCTest
import SwiftUI
import GRDB
@testable import Recap

/// Real recap header and summary, including wrapping chips and playable source rows.
@MainActor final class V5RenderTests: XCTestCase {
    static func fixture() throws -> (SearchFixture, RecapConversation, RecapSummaryContent) {
        let f = try SearchFixture()
        let points: [(String, String, Double)] = [
            ("decision", "Cedar boards, not composite.", 134),
            ("decision", "Stairs five feet wide, in line with the patio door.", 362),
            ("fact", "Cedar is about $4,800. Composite is about $5,000.", 41),
            ("fact", "The boards need to dry before sealing.", 178),
            ("promise", "Dan will send a written quote by Monday.", 665),
            ("promise", "You’ll measure the patio door.", 740)
        ]
        for (_, text, offset) in points { try f.chunk(text, f.t(offset), f.t(offset + 12), announce: false) }
        try f.database.queue.write { db in
            try db.execute(sql: "INSERT INTO place(id,name,lat,lon,created_at) VALUES(1,'Back yard',0,0,0)")
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state,place_id) VALUES(41,?,?,'2026-05-28','closed',1)", arguments: [f.t(0), f.t(840)])
            try db.execute(sql: "INSERT INTO person(id,name,is_self) VALUES(2,'Dan',0)")
        }
        try f.summary(41, body: #"{"title":"Cedar or composite for the deck","gist":"Dan walked the back yard and priced the deck two ways. You chose cedar and want the stairs five feet wide. Sealing waits until spring."}"#)
        try f.database.queue.write { db in
            try db.execute(sql: "INSERT INTO conversation_person(conversation_id,person_id,run_id) VALUES(41,2,1)")
        }
        for (index, point) in points.enumerated() {
            try f.database.queue.write { db in
                try db.execute(sql: "INSERT INTO item(id,uid,conversation_id,run_id,kind,text,direction,confidence) VALUES(?,?,41,1,?,?,'none','high')", arguments: [index + 1, "v5-\(index)", point.0, point.1])
                try db.execute(sql: "INSERT INTO item_source(item_id,segment_id,start_time,end_time,quote) VALUES(?,1,?,?,'fixture')", arguments: [index + 1, f.t(point.2), f.t(point.2 + 12)])
            }
        }
        let card = try XCTUnwrap(TranscriptRepository(database: f.database, root: FileManager.default.temporaryDirectory, rewriteAfterCommit: false).recapConversations().first)
        let detail = try f.database.queue.read { try f.store.recapDetail($0, conversationID: 41, importID: nil, startTime: f.t(0), endTime: f.t(840)) }
        XCTAssertEqual(detail.placeName, "Back yard")
        return (f, card, RecapSummaryContent(detail: detail, conversation: card))
    }

    func testRecapAcrossThreeSizesDefaultAndAX5LightAndDark() async throws {
        let (f, card, _) = try Self.fixture()
        let collections = CollectionsModel(database: f.database, toasts: FixToasts())
        _ = try collections.store.create(name: "House projects", adding: 41)
        collections.reload()
        let asks = AskCoordinator(database: f.database, service: nil,
            choices: AskModelSettings(defaults: try AccountSettings(database: f.database), keys: FakeKeys()))
        let people = PeopleTopicsModel(database: f.database)
        let fixer = ConversationFixer(actions: .init(combine: { _, _ in .init(id: 1) }, separate: { _, _ in .init(id: 2) },
            markNotConversation: { _, _ in .init(id: 3) }, undo: { _ in }, joins: { _, _ in [] }), toasts: FixToasts())
        let previous = UserDefaults.standard.object(forKey: "RecapSampleOpen")
        UserDefaults.standard.set(0, forKey: "RecapSampleOpen")
        defer {
            if let previous { UserDefaults.standard.set(previous, forKey: "RecapSampleOpen") }
            else { UserDefaults.standard.removeObject(forKey: "RecapSampleOpen") }
        }
        for (pose, size, width) in [("folded", CGSize(width: 466, height: 678), UserInterfaceSizeClass.compact),
                                   ("unfolded", CGSize(width: 951, height: 669), .regular),
                                   ("17-pro-max", CGSize(width: 440, height: 956), .compact)] {
            for (typeName, type) in [("default", DynamicTypeSize.large), ("AX5", .accessibility5)] {
                for (mode, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
                    let root = RecapsList(conversations: [card], updatedAt: nil, playback: nil, sample: true,
                        speakerStore: SB5Fixtures(count: 2), onDelete: { _, _ in }, fixer: fixer)
                        .environment(\.askCoordinator, asks).environment(\.collections, collections).environment(\.peopleTopics, people)
                    try await capture(root, name: "recap-\(pose)-\(typeName)-\(mode)", size: size,
                        width: width, type: type, scheme: scheme)
                }
            }
        }
    }

    func testTimeChipRowPlaysTheResolvedSourceAtAX5() async throws {
        let (_, _, content) = try Self.fixture()
        var moments: [RecapSummaryContent.Moment] = []
        let root = ScrollView { RecapSummary(content: content, emptyText: "") { moments.append($0) }.padding(16) }
            .environment(\.dynamicTypeSize, .accessibility5)
        try await LiveAccessibility.host(root, size: CGSize(width: 466, height: 1800)) { view in
            let nodes = LiveAccessibility.elements(in: view)
            let row = try XCTUnwrap(nodes.first { $0.label == "Cedar boards, not composite." && $0.isButton })
            // D6: the chip and the hint carry the moment's clock time where the transcript has one, else its offset (2:14).
            let moment = try XCTUnwrap(content.sections.first?.points.first?.moment)
            XCTAssertEqual(row.object.accessibilityHint, "Plays this moment at \(RecapSummary.chipTime(moment))")
            XCTAssertGreaterThanOrEqual(row.object.accessibilityFrame.height, 44)
            XCTAssertTrue(row.object.accessibilityActivate())
            XCTAssertEqual(moments.map(\.offset), [134])
            XCTAssertEqual(moments.first?.lineID, content.sections.first?.points.first?.moment?.lineID)
            XCTAssertFalse(nodes.contains { $0.label.hasPrefix("Play at ") }, "The time label stays within the single row button")
        }
    }

    private func capture<V: View>(_ view: V, name: String, size: CGSize, width: UserInterfaceSizeClass,
                                  type: DynamicTypeSize, scheme: ColorScheme) async throws {
        LiveAccessibility.enable()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.traitOverrides.horizontalSizeClass = width == .regular ? .regular : .compact
        window.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
        let root = view.environment(\.horizontalSizeClass, width).environment(\.dynamicTypeSize, type)
            .environment(\.colorScheme, scheme).preferredColorScheme(scheme)
            .environment(\.locale, Locale(identifier: "en_US")).frame(width: size.width, height: size.height)
        let host = UIHostingController(rootView: root)
        host.safeAreaRegions = []
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        host.view.frame = window.bounds; host.view.layoutIfNeeded()
        // #603: people bubbles leave out the confirmed owner ("Me"), as Today does. #618: the header's bookmark shows
        // only once set; bookmarking is in ⋯ and the hold menu.
        let required = ["Cedar or composite for the deck", "Dan", "House projects", "Share", "More"]
        var nodes: [LiveAccessibility.Node] = []
        for _ in 0..<60 {
            host.view.layoutIfNeeded()
            nodes = LiveAccessibility.elements(in: host.view)
            if required.allSatisfy({ title in nodes.contains { $0.label == title } }),
               nodes.contains(where: { $0.label.contains("Back yard") }) { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        for title in required {
            XCTAssertTrue(nodes.contains { $0.label == title }, "\(name): \(title) missing: \(nodes)")
        }
        XCTAssertTrue(nodes.contains { $0.label.contains("Back yard") }, "\(name): saved place is in the metadata")
        XCTAssertFalse(nodes.contains { $0.label == "Recap" && $0.isHeader })
        let title = try XCTUnwrap(nodes.first { $0.label == "Cedar or composite for the deck" && $0.isHeader })
        XCTAssertTrue(nodes.contains { $0.label == "Me" && $0.isButton }, "\(name): #758 shows the owner's bubble first")
        XCTAssertFalse(nodes.contains { $0.label == "Bookmark" && $0.isButton }, "\(name): no header bookmark until one is set")
        let chip = try XCTUnwrap(nodes.first { $0.label == "Me" && $0.isButton }, "\(name): the first people bubble (the owner, #758)")
        XCTAssertEqual(title.object.accessibilityFrame.minX, chip.object.accessibilityFrame.minX, accuracy: 1)
        let titleStartY = title.object.accessibilityFrame.minY
        try save(host.view, name: name)
        let candidates = scrollViews(host.view).filter {
            $0.contentSize.height > $0.bounds.height + 20
                && $0.bounds.width > size.width / 4 && $0.bounds.height > size.height / 3
        }
        // The detail can precede the sidebar in UIKit's subview order. Use its actual
        // right-hand position rather than selecting the last scroll view in the tree.
        if let scroll = candidates.max(by: {
            $0.convert($0.bounds, to: host.view).minX < $1.convert($1.bounds, to: host.view).minX
        }) {
            let maxOffset = scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom
            var offset = min(scroll.bounds.height * 0.65, maxOffset), page = 1
            while offset > 0 {
                scroll.setContentOffset(CGPoint(x: 0, y: offset), animated: false)
                try await Task.sleep(for: .milliseconds(120))
                if page == 1, let movedTitle = LiveAccessibility.elements(in: host.view).first(where: {
                    $0.label == "Cedar or composite for the deck" && $0.isHeader
                }) {
                    XCTAssertLessThan(movedTitle.object.accessibilityFrame.minY, titleStartY - 1,
                                      "\(name): scroll the recap detail, not the sidebar")
                }
                try save(host.view, name: name + "-scroll-\(page)")
                if offset >= maxOffset { break }
                offset = min(offset + scroll.bounds.height * 0.65, maxOffset); page += 1
                if page > 12 { XCTFail("Unexpected recap scroll length"); break }
            }
        }
    }
    private func scrollViews(_ view: UIView) -> [UIScrollView] {
        ((view as? UIScrollView).map { [$0] } ?? []) + view.subviews.flatMap(scrollViews)
    }
    private func save(_ view: UIView, name: String) throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("V5-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let image = UIGraphicsImageRenderer(size: view.bounds.size).image { _ in
            XCTAssertTrue(view.drawHierarchy(in: view.bounds, afterScreenUpdates: true))
        }
        try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
        try LiveAccessibility.elements(in: view).map { "\($0.description) frame=\($0.object.accessibilityFrame) hint=\($0.object.accessibilityHint ?? "")" }
            .joined(separator: "\n").write(to: folder.appendingPathComponent(name + "-tree.txt"), atomically: true, encoding: .utf8)
    }
}
