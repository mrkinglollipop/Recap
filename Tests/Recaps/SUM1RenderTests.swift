import XCTest
import SwiftUI
import GRDB
@testable import Recap

/// SUM1: the summary with known names tinted (linked in the gist), an unnamed voice as "someone",
/// and the person sheet a name opens, in both Duo poses at default and largest type.
@MainActor final class SUM1RenderTests: XCTestCase {
    private func fixture() throws -> (SearchFixture, RecapConversation, RecapSummaryContent) {
        let f = try SearchFixture()
        for (index, text) in ["Rent goes to $2,150 from March 1.", "Let's do the 12-month lease.", "I'll send the signed lease by Friday.", "I'll fix the hallway light."].enumerated() {
            try f.chunk(text, f.t(Double(index) * 6), f.t(Double(index) * 6 + 5), announce: false)
        }
        try f.database.queue.write { db in
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(41,?,?,'2026-05-28','closed')", arguments: [f.t(0), f.t(30)])
        }
        try f.summary(41, body: #"{"title":"Lease renewed at $2,150","gist":"You signed a 12-month renewal at $2,150 from March 1. Dana Whitfield will send the lease by Friday; Voice 3 will fix the hallway light."}"#)
        try f.database.queue.write { db in
            try db.execute(sql: "INSERT INTO person(id,name,is_self) VALUES(7,'Dana Whitfield',0)")
            try db.execute(sql: "INSERT INTO conversation_person(conversation_id,person_id,run_id) VALUES(41,7,1)")
            for (id, kind, text, start) in [(1, "decision", "You chose the 12-month lease.", 6.0),
                                            (2, "fact", "Dana said rent goes to $2,150 on March 1.", 0.0),
                                            (3, "promise", "Dana will send the signed lease by Friday.", 12.0),
                                            (4, "promise", "Voice 3 will fix the hallway light.", 18.0)] {
                try db.execute(sql: "INSERT INTO item(id,uid,conversation_id,run_id,kind,text,direction,person_id,confidence) VALUES(?,?,41,1,?,?,'owed_to_me',7,'high')",
                               arguments: [id, "sum1-\(id)", kind, text])
                try db.execute(sql: "INSERT INTO item_source(item_id,segment_id,start_time,end_time,quote) VALUES(?,1,?,?,'fixture')", arguments: [id, f.t(start), f.t(start + 5)])
            }
        }
        let card = try XCTUnwrap(TranscriptRepository(database: f.database, root: FileManager.default.temporaryDirectory, rewriteAfterCommit: false).recapConversations().first)
        let detail = try f.database.queue.read { db in
            try f.store.recapDetail(db, conversationID: 41, importID: nil, startTime: f.t(0), endTime: f.t(30))
        }
        return (f, card, RecapSummaryContent(detail: detail, conversation: card))
    }
    private func capture(_ view: UIView, name: String) throws -> [String] {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("SUM1-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let image = UIGraphicsImageRenderer(size: view.bounds.size).image { _ in
            XCTAssertTrue(view.drawHierarchy(in: view.bounds, afterScreenUpdates: true))
        }
        try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
        let lines = LiveAccessibility.elements(in: view).map { "\($0.description) frame=\($0.object.accessibilityFrame)" }
        try lines.joined(separator: "\n").write(to: folder.appendingPathComponent(name + "-tree.txt"), atomically: true, encoding: .utf8)
        return LiveAccessibility.elements(in: view).map(\.label)
    }

    func testSummaryNamesAndPersonSheetInBothDuoPosesAtDefaultAndLargestType() async throws {
        let (f, card, content) = try fixture()
        XCTAssertEqual(content.sections.map(\.title), ["Decisions", "Key points", "Commitments"])
        XCTAssertTrue(content.gist!.contains("someone will fix"))
        for (pose, size, sizeClass) in [("folded", CGSize(width: 466, height: 678), UserInterfaceSizeClass.compact), ("unfolded", CGSize(width: 951, height: 669), .regular)] {
            for (font, type) in [("default", DynamicTypeSize.large), ("largest", .accessibility5)] {
                let coordinator = AskCoordinator(database: f.database, service: nil, choices: AskModelSettings(keys: FakeKeys()))
                let root = NavigationStack {
                    RecapView(conversation: card, playback: nil)
                }.environment(\.askCoordinator, coordinator).environment(\.dynamicTypeSize, type)
                    .environment(\.horizontalSizeClass, sizeClass).preferredColorScheme(.dark)
                try await LiveAccessibility.host(root, size: size, sizeClass: sizeClass == .regular ? .regular : .compact) { view in
                    try await Task.sleep(for: .milliseconds(400))
                    let labels = try capture(view, name: "summary-\(pose)-\(font)")
                    XCTAssertFalse(labels.contains { $0.contains("Voice 3") }, "no voice label reaches the screen")
                    XCTAssertTrue(labels.contains { $0.contains("Dana Whitfield will send the lease") })
                }
                let sheet = RecapPersonSheet(personID: 7, ask: coordinator).environment(\.dynamicTypeSize, type)
                    .environment(\.horizontalSizeClass, sizeClass).preferredColorScheme(.dark)
                try await LiveAccessibility.host(sheet, size: size, sizeClass: sizeClass == .regular ? .regular : .compact) { view in
                    try await Task.sleep(for: .milliseconds(600))
                    let labels = try capture(view, name: "person-\(pose)-\(font)")
                    XCTAssertTrue(labels.contains { $0.contains("Dana Whitfield") })
                    XCTAssertTrue(labels.contains("Done"))
                }
            }
        }
    }
}
