import XCTest
import SwiftUI
@testable import Recap

/// Exercise system Back for recaps and the explicit return action for the day split detail.
final class H1BNavigationTests: XCTestCase {
    @MainActor func testSystemBackReturnsFromRecapToList() async throws {
        UserDefaults.standard.set(3, forKey: "RecapSampleOpen")
        defer { UserDefaults.standard.removeObject(forKey: "RecapSampleOpen") }
        try await checkBack(day: false)
    }

    @MainActor func testDayBackReturnsToList() async throws {
        UserDefaults.standard.set(true, forKey: "RecapSampleOpenDay")
        defer { UserDefaults.standard.removeObject(forKey: "RecapSampleOpenDay") }
        try await checkBack(day: true)
    }

    @MainActor func testDayBackClearsUnfoldedDetail() async throws {
        UserDefaults.standard.set(true, forKey: "RecapSampleOpenDay")
        defer { UserDefaults.standard.removeObject(forKey: "RecapSampleOpenDay") }
        let sample = RecapSampleDay.conversations()
        let home = RecapsList(conversations: sample, updatedAt: nil, playback: nil, sample: true,
                              dayPage: DaySample.source(sample))
            .environment(\.horizontalSizeClass, .regular)
        try await LiveAccessibility.host(home, size: CGSize(width: 951, height: 669), sizeClass: .regular) { view in
            try await Task.sleep(for: .milliseconds(500))
            // HOM3: unfolded, the list stays beside the page and Today's page is the default detail,
            // so there is no return control and never an empty "Select a recap".
            XCTAssertFalse(LiveAccessibility.elements(in: view).contains { $0.label == "Back to Recaps" })
            XCTAssertFalse(LiveAccessibility.elements(in: view).contains { $0.label == "Select a recap" })
            // Home refinement (#343) removed the page's meta line; today's written summary marks Today's page.
            let paragraph = try XCTUnwrap(DaySample.content(sample).paragraph)
            XCTAssertTrue(LiveAccessibility.elements(in: view).contains { $0.label == paragraph })
        }
    }

    @MainActor private final class Query: ObservableObject {
        @Published var text = "cedar"
    }
    private struct Results: View {
        @ObservedObject var query: Query
        let search: KeywordSearch
        var body: some View {
            SearchScreen(search: search, query: $query.text) { _, _, _ in false }
        }
    }
    @MainActor func testSearchFieldBindingKeepsExistingResults() async throws {
        let query = Query()
        let results = Results(query: query, search: try SearchLaunch.makeSampleSearch())
        try await LiveAccessibility.host(results, size: CGSize(width: 466, height: 678)) { view in
            try await Task.sleep(for: .milliseconds(400))
            XCTAssertTrue(LiveAccessibility.elements(in: view).contains { $0.label == "2 conversations" })
            query.text = "carpool"
            try await Task.sleep(for: .milliseconds(400))
            let labels = LiveAccessibility.elements(in: view).map(\.label)
            XCTAssertTrue(labels.contains("1 conversation"), "\(labels)")
            XCTAssertFalse(labels.contains("2 conversations"))
            query.text = ""
            try await Task.sleep(for: .milliseconds(100))
            let cleared = LiveAccessibility.elements(in: view).map(\.label)
            // A cleared query shows nothing, not "No Results".
            XCTAssertFalse(cleared.contains("No Results"), "\(cleared)")
            XCTAssertFalse(cleared.contains("1 conversation"))
        }
    }

    @MainActor private func checkBack(day: Bool) async throws {
        let sample = RecapSampleDay.conversations()
        let home = RecapsList(conversations: sample, updatedAt: nil, playback: nil, sample: true,
                              dayPage: DaySample.source(sample))
            .environment(\.horizontalSizeClass, .compact)
        try await LiveAccessibility.host(home, size: CGSize(width: 466, height: 678)) { view in
            try await Task.sleep(for: .milliseconds(500))
            let nodes = LiveAccessibility.elements(in: view)
            XCTAssertEqual(nodes.contains { $0.label == "Back to Recaps" }, day)
            if day {
                XCTAssertTrue(nodes.contains { $0.label == DaySample.content(sample).paragraph })
            } else {
                XCTAssertTrue(nodes.contains { $0.label == "Playback speed" && $0.isButton })
                XCTAssertTrue(nodes.contains { $0.label == "Playback position" })
            }
            if day {
                let back = try XCTUnwrap(nodes.first { $0.label == "Back to Recaps" && $0.isButton })
                try activate(back)
            } else {
                let root = try XCTUnwrap(view.window?.rootViewController)
                let navigation = try XCTUnwrap(controllers(root).compactMap { $0 as? UINavigationController }.first { $0.viewControllers.count > 1 })
                XCTAssertNotNil(navigation.navigationBar.backItem, "The collapsed split view supplies system Back")
                XCTAssertFalse(try XCTUnwrap(navigation.navigationBar.topItem).hidesBackButton)
                XCTAssertNotNil(navigation.popViewController(animated: false))
            }
            try await Task.sleep(for: .milliseconds(500))
            let returned = LiveAccessibility.elements(in: view)
            XCTAssertTrue(returned.contains { $0.label == sample[0].accessibilityLabel && $0.isButton }, "Back returns to list: \(returned)")
            XCTAssertFalse(returned.contains { $0.label == "Playback position" })
        }
    }

    @MainActor private func activate(_ node: LiveAccessibility.Node) throws {
        if let button = node.object as? UIControl {
            let event: UIControl.Event = button.allControlEvents.contains(.primaryActionTriggered) ? .primaryActionTriggered : .touchUpInside
            button.sendActions(for: event)
        } else {
            XCTAssertTrue(node.object.accessibilityActivate())
        }
    }

    @MainActor private func controllers(_ root: UIViewController) -> [UIViewController] {
        [root] + root.children.flatMap { controllers($0) }
    }
}
