import XCTest
import SwiftUI
import GRDB
@testable import Recap

@MainActor final class V9RenderTests: XCTestCase {
    private let summary = "Cedar boards at about $4,800, stairs five feet wide. Footings are in. Work starts the week of the 23rd, and sealing waits until spring."
    private func world() throws -> (RecapDatabase, PeopleTopicsModel, AskCoordinator, String) {
        let db = try RecapDatabase(path: ":memory:")
        try db.queue.write { db in
            try db.execute(sql: """
                INSERT INTO segment(id,uid,start_time) VALUES(1,'v9-preview-segment',1793718900);
                INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(1,1793718900000,1793719740000,'2026-11-03','closed');
                INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(1,'extract','1',1,'apple_fm','fixture',1,1,'device',1);
                INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation','1','{"title":"Cedar or composite for the deck","gist":"You chose cedar. Stairs five feet wide. Sealing waits until spring."}',1,1);
                INSERT INTO person(id,name,owner_named) VALUES(2,'Theo Brandt',1);
                INSERT INTO thread(id,title,owner_named,pinned,topic_summary) VALUES(2,'Deck rebuild',1,1,?);
                INSERT INTO conversation_person(conversation_id,person_id,run_id) VALUES(1,2,1); INSERT INTO conversation_thread VALUES(1,2,1);
                """, arguments: [summary])
        }
        let store = AskStore(database: db)
        let uid = try db.queue.write { db in
            let ids = try store.beginExchange(db, threadID: nil, question: "Make notes", scope: .everything, scopeLabel: "")
            return try store.addMadeItem(db, exchangeID: ids.exchangeID, exchangeUID: ids.exchangeUID, kind: .file, title: "Deck plan", spec: "", specVersion: 2,
                sources: [.init(segmentID: 1, startTime: 1793718900000, endTime: 1793719740000, quote: "Cedar")], format: "txt", filename: "notes.txt", content: Data("Cedar boards: $4,800. Stairs five feet wide. Seal in spring.".utf8))
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("V9-files-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let ask = AskCoordinator(database: db, service: nil, choices: AskModelSettings(defaults: try AccountSettings(database: db)), madeFiles: MadeFiles(root: root, database: db, renderers: .live()))
        let edits = PeopleTopicsModel(database: db); edits.reload(); ask.reload()
        return (db, edits, ask, uid)
    }

    func testConversationCardsReadStoredGist() throws {
        let (_, edits, _, _) = try world()
        let personRows = try edits.store!.conversations(person: 2)
        let topicRows = try edits.store!.conversations(topic: 2)
        XCTAssertEqual(personRows.first?.gist, "You chose cedar. Stairs five feet wide. Sealing waits until spring.")
        XCTAssertEqual(personRows, topicRows)
    }

    func testSiriOpeningSelectsCompactDetails() async throws {
        let (_, edits, ask, _) = try world()
        // A second person, so the page Siri opens must be Theo's own and not the list (which would show both names).
        _ = try edits.store!.addPerson(name: "Mara Quill"); edits.reload()
        defer { SiriOpening.shared.consumed() }
        SiriOpening.shared.open(.person(2))
        try await LiveAccessibility.host(PeopleView(model: edits, ask: ask), size: CGSize(width: 466, height: 678), sizeClass: .compact) { view in
            try await Task.sleep(for: .milliseconds(500))
            // Person profile refinement: the person page opens on its header and Recent; the Voice row is a scroll down.
            let nodes = LiveAccessibility.elements(in: view)
            XCTAssertTrue(nodes.contains { $0.label == "Theo Brandt" }, "Siri opens the person it named")
            XCTAssertFalse(nodes.contains { $0.label.contains("Mara Quill") }, "On Theo's page, not the people list")
            XCTAssertTrue(nodes.contains { $0.label == "Recent" })
            XCTAssertNil(SiriOpening.shared.destination)
        }
        SiriOpening.shared.open(.topic(2))
        try await LiveAccessibility.host(TopicsView(model: edits, ask: ask), size: CGSize(width: 466, height: 678), sizeClass: .compact) { view in
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertTrue(LiveAccessibility.elements(in: view).contains { $0.label == summary })
            XCTAssertNil(SiriOpening.shared.destination)
        }
    }

    func testPeopleTopicsFilesMatrix() async throws {
        let (_, edits, ask, uid) = try world()
        let emptyPerson = try edits.store!.addPerson(name: "New Person"); edits.reload()
        let emptyDB = try RecapDatabase(path: ":memory:")
        let emptyEdits = PeopleTopicsModel(database: nil)
        let emptyAsk = AskCoordinator(database: emptyDB, service: nil, choices: AskModelSettings(defaults: try AccountSettings(database: emptyDB)))
        let poses: [(String, CGSize, UIUserInterfaceSizeClass)] = [
            ("folded", CGSize(width: 466, height: 678), .compact),
            ("unfolded", CGSize(width: 951, height: 669), .regular),
            ("17promax", CGSize(width: 440, height: 956), .compact)]
        for (pose, size, sizeClass) in poses {
            for (typeName, type) in [("default", DynamicTypeSize.large), ("AX5", .accessibility5)] {
                for (mode, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
                    let screens: [(String, AnyView)] = [
                        ("people", AnyView(PeopleView(model: edits, ask: ask))),
                        ("person", AnyView(PeopleView(model: edits, ask: ask, initialSelection: 2))),
                        ("topics", AnyView(TopicsView(model: edits, ask: ask))),
                        ("topic", AnyView(TopicsView(model: edits, ask: ask, initialSelection: 2))),
                        ("files", AnyView(AskFilesView(model: ask))),
                        ("file-detail", AnyView(AskFilesView(model: ask, initialSelection: uid))),
                        ("people-empty", AnyView(PeopleView(model: emptyEdits, ask: emptyAsk))),
                        ("topics-empty", AnyView(TopicsView(model: emptyEdits, ask: emptyAsk))),
                        ("files-empty", AnyView(AskFilesView(model: emptyAsk))),
                        ("person-empty", AnyView(NavigationStack { PersonPage(model: edits, ask: ask, personID: emptyPerson) }))]
                    for (screen, view) in screens {
                        let root = view.environment(\.dynamicTypeSize, type).preferredColorScheme(scheme)
                        try await LiveAccessibility.host(root, size: size, sizeClass: sizeClass) { view in
                            try await Task.sleep(for: .milliseconds(screen == "file-detail" ? 1400 : 250))
                            let nodes = LiveAccessibility.elements(in: view)
                            if screen == "topic" { XCTAssertTrue(nodes.contains { $0.label == summary }, "Whole summary must remain accessible") }
                            if screen == "people" && pose == "unfolded" && typeName == "default" {
                                XCTAssertTrue(nodes.contains { $0.label == "Select a Person" })
                                XCTAssertTrue(nodes.contains { $0.label.contains("Theo Brandt") })
                            }
                            let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("V9-shots")
                            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                            let name = "\(screen)-\(pose)-\(typeName)-\(mode)"
                            let image = UIGraphicsImageRenderer(size: size).image { _ in XCTAssertTrue(view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)) }
                            try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
                            try nodes.map(\.description).joined(separator: "\n").write(to: folder.appendingPathComponent(name + "-tree.txt"), atomically: true, encoding: .utf8)
                        }
                    }
                }
            }
        }
    }
}
