import XCTest
import SwiftUI
import GRDB
@testable import Recap

@MainActor final class PT1CRenderTests: XCTestCase {
    func testTopicPageWithAndWithoutSummaryFoldedAndUnfolded() async throws {
        let database = try RecapDatabase(path: ":memory:")
        let store = PeopleTopicsStore(database: database)
        let topic = try store.createTopic(title: "Deck rebuild")
        try store.setPinned(id: topic, true)
        let model = PeopleTopicsModel(database: database)
        let ask = AskCoordinator(database: database, service: nil, choices: AskModelSettings(defaults: try AccountSettings(database: database)))
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("PT1C-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for hasSummary in [false, true] {
            try await database.queue.write { try $0.execute(sql: "UPDATE thread SET topic_summary=? WHERE id=?", arguments: [hasSummary ? "Cedar, about $4,800. Dan starts Nov 17." : "", topic]) }
            model.reload()
            for (pose, size, sizeClass) in [("folded", CGSize(width: 466, height: 678), UIUserInterfaceSizeClass.compact), ("unfolded", CGSize(width: 951, height: 669), .regular)] {
                let root = NavigationStack { TopicPage(model: model, ask: ask, topicID: topic) }
                    .preferredColorScheme(.dark)
                try await LiveAccessibility.host(root, size: size, sizeClass: sizeClass) { view in
                    try await Task.sleep(for: .milliseconds(500))
                    let nodes = LiveAccessibility.elements(in: view)
                    XCTAssertTrue(nodes.contains { $0.label == "Deck rebuild" })
                    XCTAssertEqual(nodes.contains { $0.label == "Cedar, about $4,800. Dan starts Nov 17." }, hasSummary)
                    let name = pose + (hasSummary ? "-summary" : "-empty")
                    let image = UIGraphicsImageRenderer(size: size).image { _ in
                        XCTAssertTrue(view.drawHierarchy(in: view.bounds, afterScreenUpdates: true))
                    }
                    try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
                    try nodes.map(\.description).joined(separator: "\n").write(to: folder.appendingPathComponent(name + "-tree.txt"), atomically: true, encoding: .utf8)
                }
            }
        }
    }
}
