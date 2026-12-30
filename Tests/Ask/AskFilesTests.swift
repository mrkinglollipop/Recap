import XCTest
import SwiftUI
import GRDB
@testable import Recap

@MainActor final class AskFilesTests: XCTestCase {
    private func model(_ f: MadeFixture) -> AskCoordinator {
        let name = "fl1." + UUID().uuidString, defaults = AccountSettings(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return AskCoordinator(database: f.database, service: nil, choices: AskModelSettings(defaults: defaults, keys: AskToolFixture.Keys()), madeFiles: f.files())
    }
    func testRenameReloadsEverySurfaceAndDeleteKeepsAnswerAndPurgesExports() async throws {
        let f = try MadeFixture(onDisk: true)
        let uid = try f.add(.document, spec: MadeFixture.simpleDocument)
        let model = model(f), original = try f.item(uid)
        let url = try await model.madeFiles!.file(uid: uid, format: .pdf)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        try model.renameFile(original, title: "  Cedar plan  ")
        XCTAssertEqual(model.files.first?.title, "Cedar plan")
        let reopened = self.model(f)
        XCTAssertEqual(reopened.files.first?.title, "Cedar plan")
        XCTAssertThrowsError(try model.renameFile(original, title: " \n "))
        XCTAssertEqual(model.files.first?.title, "Cedar plan")
        try model.deleteFile(try XCTUnwrap(model.files.first))
        XCTAssertTrue(model.files.isEmpty)
        XCTAssertNil(try f.store.madeItem(uid: uid))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        let answer = try await f.database.queue.read { try String.fetchOne($0, sql: "SELECT answer FROM ask_exchange") }
        let kinds = try await f.database.queue.read { try String.fetchAll($0, sql: "SELECT kind FROM owner_action ORDER BY at,id") }
        XCTAssertEqual(answer, "ok")
        XCTAssertEqual(kinds, ["made-rename", "made-delete"])
    }
    func testGroupsUseLocalMidnightCreationTimeAndStableNewestFirstOrder() throws {
        let f = try MadeFixture()
        let a = try f.add(.document, title: "A", spec: MadeFixture.simpleDocument)
        let b = try f.add(.document, title: "B", spec: MadeFixture.simpleDocument)
        let c = try f.add(.document, title: "C", spec: MadeFixture.simpleDocument)
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(identifier: "America/New_York")!
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-12T05:30:00Z"))
        let midnight = Int64(calendar.startOfDay(for: now).timeIntervalSince1970 * 1000)
        try f.database.queue.write { db in
            try db.execute(sql: "UPDATE made_item SET created_at=? WHERE uid IN (?,?)", arguments: [midnight, a, b])
            try db.execute(sql: "UPDATE made_item SET created_at=?,renamed_at=? WHERE uid=?", arguments: [midnight - 1, midnight + 1, c])
        }
        let groups = AskFileSections.groups(try f.store.madeItems(), now: now, calendar: calendar)
        XCTAssertEqual(groups.map(\.title), ["Today", "Earlier"])
        XCTAssertEqual(groups[0].files.map(\.title), ["B", "A"])
        XCTAssertEqual(groups[1].files.map(\.title), ["C"])
        XCTAssertEqual(AskFileSections.groups([], now: now, calendar: calendar).count, 0)
        XCTAssertEqual(AskFileSections.groups(groups[1].files, now: now, calendar: calendar).map(\.title), ["Earlier"])
    }
    func testSourceOpensStoredConversationAndImportLaneAndHandlesMissingSource() async throws {
        let f = try MadeFixture(onDisk: true) { sql in
            if sql.hasPrefix("SELECT t.id,t.segment_id,t.start_time,t.end_time,t.text,") {
                XCTAssertFalse(Thread.isMainThread, "Loading a recap must not block the main thread with a library scan")
            }
        }
        let model = model(f)
        // FIX1: a source opens a Home conversation only once transcript words exist.
        try await f.database.queue.write { db in
            for anchor in [f.threeAnchors[0], f.threeAnchors[2]] {
                try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(?,?,?,?, 'fixture')",
                               arguments: [anchor.segmentID, Double(anchor.startTime) / 1000, Double(anchor.endTime) / 1000, anchor.quote])
            }
        }
        for (index, title) in [(0, "Deck planning"), (2, "Pasted site notes")] {
            let uid = try f.add(.document, spec: MadeFixture.simpleDocument, anchors: [f.threeAnchors[index]])
            let item = try f.item(uid), source = try XCTUnwrap(AskFileSections.source(item))
            XCTAssertEqual(AskFileSections.sourceTitle(source), title)
            let sourceCard = try await model.sourceConversation(source)
            let card = try XCTUnwrap(sourceCard)
            if index == 0 { XCTAssertEqual(card.conversationID, 1); XCTAssertEqual(card.title, title) }
            else { XCTAssertEqual(card.importID, 1); XCTAssertTrue(card.isText) }
            let actionCard = try await model.actionConversation(index == 0 ? 1 : 3)
            XCTAssertEqual(actionCard?.id, card.id)
        }
        let uid = try f.add(.document, spec: MadeFixture.simpleDocument, anchors: [])
        XCTAssertNil(AskFileSections.source(try f.item(uid)))
        let source = try XCTUnwrap(AskFileSections.source(try f.store.madeItems().first { !$0.sources.isEmpty }!))
        try await f.database.queue.write { try $0.execute(sql: "DELETE FROM conversation") }
        let missing = try await model.sourceConversation(source)
        XCTAssertNil(missing)
    }
    func testFilesRenderBothDuoPosesAndLargestText() async throws {
        let f = try MadeFixture()
        let uid = try f.add(.document, spec: MadeFixture.simpleDocument)
        let costs = try f.add(.document, title: "Deck costs", spec: MadeFixture.simpleDocument)
        _ = try f.add(.document, title: "Garden notes", spec: MadeFixture.simpleDocument)
        try await f.database.queue.write { db in
            try db.execute(sql: "UPDATE made_item SET created_at=? WHERE uid IN (?,?)", arguments: [Int64(Date().timeIntervalSince1970 * 1000), uid, costs])
        }
        let model = model(f)
        for (pose, size, sizeClass) in [("folded", CGSize(width: 466, height: 678), UserInterfaceSizeClass.compact), ("unfolded", CGSize(width: 951, height: 669), .regular)] {
            for (font, type) in [("default", DynamicTypeSize.large), ("largest", .accessibility5)] {
                let root = AskFilesView(model: model).environment(\.askCoordinator, model)
                    .environment(\.dynamicTypeSize, type).environment(\.horizontalSizeClass, sizeClass).preferredColorScheme(.dark)
                try await LiveAccessibility.host(root, size: size, sizeClass: sizeClass == .regular ? .regular : .compact) { view in
                    try await Task.sleep(for: .milliseconds(400))
                    let nodes = LiveAccessibility.elements(in: view)
                    XCTAssertTrue(nodes.contains { $0.label == "Today" && $0.isHeader })
                    XCTAssertTrue(nodes.contains { $0.label == "From Deck planning" && $0.isButton })
                    // The tree goes in the failure message: Xcode Cloud keeps no render output from this test.
                    let tree: String = nodes.map { (node: LiveAccessibility.Node) -> String in
                        node.description + " id=" + (node.identifier ?? "")
                    }.joined(separator: " | ")
                    for label in ["Actions for Deck plan", "From Deck planning", "Preview Deck plan"] {
                        // Unfolded at the largest text, Deck costs fills the sidebar and Deck plan's row is
                        // below it, so the List has not built that row yet (b20261151's tree).
                        _ = try await LiveAccessibility.reveal(label, in: view)
                        let current = LiveAccessibility.elements(in: view)
                        let target = try XCTUnwrap(current.first { $0.label == label && $0.isButton }, "\(label) at \(pose) \(font): \(tree)")
                        XCTAssertGreaterThanOrEqual(target.object.accessibilityFrame.height, 43.5, label)
                        XCTAssertGreaterThanOrEqual(target.object.accessibilityFrame.width, 43.5, label)
                    }
                    try capture(view, name: "files-\(pose)-\(font)")
                    for scroll in scrollViews(view) where scroll.contentSize.height > scroll.bounds.height {
                        scroll.setContentOffset(CGPoint(x: 0, y: max(0, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)), animated: false)
                    }
                    try await Task.sleep(for: .milliseconds(200))
                    XCTAssertTrue(LiveAccessibility.elements(in: view).contains { $0.label == "Earlier" && $0.isHeader })
                    try capture(view, name: "files-bottom-\(pose)-\(font)")
                }
            }
        }
    }
    // The wide hosted toolbar does not expose every action to AX on the cover. Check cover bounds here;
    // the real inner-display sheet is exercised by FilesUITests and its exported native tree.
    func testRenameEditorKeepsCancelAndSaveAtBothTextSizes() async throws {
        let f = try MadeFixture(), model = model(f)
        let uid = try f.add(.document, spec: MadeFixture.simpleDocument)
        let file = try f.item(uid)
        for (font, type) in [("default", DynamicTypeSize.large), ("largest", .accessibility5)] {
            let root = AskFileRename(file: file, model: model).environment(\.dynamicTypeSize, type)
                .environment(\.horizontalSizeClass, .compact).preferredColorScheme(.dark)
            try await LiveAccessibility.host(root, size: CGSize(width: 466, height: 678)) { view in
                try await Task.sleep(for: .milliseconds(450))
                let window = try XCTUnwrap(view.window)
                let nodes = LiveAccessibility.elements(in: window)
                for label in ["Cancel", "Save"] {
                    let button = try XCTUnwrap(nodes.first { $0.label == label && $0.isButton }, nodes.map(\.description).joined(separator: "\n"))
                    let frame = view.convert(window.convert(button.object.accessibilityFrame, from: window.screen.coordinateSpace), from: window)
                    XCTAssertTrue(view.bounds.contains(frame), "\(label): \(frame), viewport: \(view.bounds)")
                }
                try capture(view, name: "rename-editor-folded-\(font)")
            }
        }
    }
    private func scrollViews(_ view: UIView) -> [UIScrollView] { (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews) }
    private func capture(_ view: UIView, name: String) throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("FL1-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let image = UIGraphicsImageRenderer(size: view.bounds.size).image { _ in XCTAssertTrue(view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)) }
        try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
        try LiveAccessibility.elements(in: view).map { "\($0.description) frame=\($0.object.accessibilityFrame)" }.joined(separator: "\n").write(to: folder.appendingPathComponent(name + "-tree.txt"), atomically: true, encoding: .utf8)
    }
}
