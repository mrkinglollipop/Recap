import XCTest
import SwiftUI
import GRDB
@testable import Recap

@MainActor final class V8SearchRenderTests: XCTestCase {
    private func files() throws -> AskCoordinator {
        let database = try RecapDatabase(path: ":memory:")
        let store = AskStore(database: database)
        try database.queue.write { db in
            let exchange = try store.beginExchange(db, threadID: nil, question: "Make notes", scope: .everything, scopeLabel: "")
            for title in ["Deck plan", "Garden notes"] {
                _ = try store.addMadeItem(db, exchangeID: exchange.exchangeID, exchangeUID: exchange.exchangeUID,
                    kind: .file, title: title, spec: "", specVersion: 2, sources: [],
                    format: "txt", filename: "notes.txt", content: Data("Cedar boards".utf8))
            }
        }
        let model = AskCoordinator(database: database, service: nil,
                                   choices: AskModelSettings(defaults: try AccountSettings(database: database)))
        model.reload()
        return model
    }

    func testMatchingLinesRemainSeparateButtonsWithTimeChipsAtAX5() async throws {
        let search = try SearchLaunch.makeSampleSearch()
        let expected = try XCTUnwrap(search.ownerSearch("cedar").groups.first?.hits.first)
        var opened: [(Int64, Int64, String?)] = []
        let screen = SearchScreen(search: search, query: .constant("cedar")) { segment, start, uid in
            opened.append((segment, start, uid)); return true
        }.environment(\.dynamicTypeSize, .accessibility5)
        try await LiveAccessibility.host(screen, size: CGSize(width: 466, height: 678)) { view in
            try await Task.sleep(for: .milliseconds(600))
            let nodes = LiveAccessibility.elements(in: view)
            let button = try XCTUnwrap(nodes.first { $0.isButton && $0.label.contains(expected.anchor.quote) })
            XCTAssertTrue(button.isButton)
            XCTAssertTrue(button.label.contains(expected.anchor.quote))
            XCTAssertGreaterThanOrEqual(button.object.accessibilityFrame.height, 44)
            XCTAssertTrue(button.object.accessibilityActivate())
            XCTAssertEqual(opened.count, 1)
            XCTAssertEqual(opened.first?.0, expected.anchor.segmentID)
            XCTAssertEqual(opened.first?.1, expected.anchor.start)
            XCTAssertEqual(opened.first?.2, expected.importUID)
        }
    }

    func testSearchMatrix() async throws {
        let restoreLaunch = LiveAccessibility.suspendSampleLaunchRequests()
        defer { restoreLaunch() }
        let cards = RecapSampleDay.conversations()
        let search = try SearchLaunch.makeSampleSearch(conversations: cards)
        let files = try files()
        let phone = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] == "iPhone18,2"
        let poses: [(String, CGSize, UIUserInterfaceSizeClass)] = phone
            ? [("17promax", CGSize(width: 440, height: 956), .compact)]
            : [("folded", CGSize(width: 466, height: 678), .compact),
               ("unfolded", CGSize(width: 951, height: 669), .regular),
               ("17promax", CGSize(width: 440, height: 956), .compact)]
        for (pose, size, sizeClass) in poses {
            for (typeName, type) in [("default", DynamicTypeSize.large), ("AX5", .accessibility5)] {
                for (mode, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
                    let screens: [(String, AnyView)] = [
                        ("recaps", AnyView(RecapsList(conversations: cards, updatedAt: nil, playback: nil, sample: true))),
                        ("results", AnyView(RecapsList(conversations: cards, updatedAt: nil, playback: nil, sample: true, initialSearch: "cedar"))),
                        ("recaps-no-results", AnyView(RecapsList(conversations: cards, updatedAt: nil, playback: nil, sample: true, initialSearch: "xylophone"))),
                        ("recaps-empty-search", AnyView(NavigationStack {
                            SearchScreen(search: search, query: .constant("")) { _, _, _ in false }
                                .navigationTitle("Recaps")
                                .searchable(text: .constant(""), placement: .navigationBarDrawer(displayMode: .always), prompt: "Search recaps")
                        })),
                        ("files-empty-search", AnyView(NavigationStack {
                            SearchEmptyState().navigationTitle("Files")
                                .searchable(text: .constant(""), placement: .navigationBarDrawer(displayMode: .always), prompt: "Search files")
                        })),
                        ("files", AnyView(AskFilesView(model: files))),
                        ("files-filtered", AnyView(AskFilesView(model: files, initialSearch: "deck"))),
                        ("files-no-results", AnyView(AskFilesView(model: files, initialSearch: "xylophone")))]
                    for (name, screen) in screens {
                        let root = screen.environment(\.dynamicTypeSize, type)
                            .environment(\.horizontalSizeClass, sizeClass == .regular ? .regular : .compact)
                            .preferredColorScheme(scheme)
                        try await LiveAccessibility.host(root, size: size, sizeClass: sizeClass) { view in
                            try await Task.sleep(for: .milliseconds(650))
                            let nodes = LiveAccessibility.elements(in: view)
                            if name == "results" {
                                XCTAssertTrue(nodes.contains { $0.label == "2 conversations" }, "\(pose) \(typeName) \(mode)")
                                XCTAssertTrue(nodes.contains { $0.isButton && $0.label.localizedCaseInsensitiveContains("cedar") })
                            }
                            if name.contains("no-results") {
                                XCTAssertTrue(nodes.contains { $0.label.contains("No Results") }, "\(name) \(pose)")
                            }
                            if name == "files-filtered" {
                                XCTAssertTrue(nodes.contains { $0.label.contains("Deck plan") })
                                XCTAssertFalse(nodes.contains { $0.label.contains("Garden notes") })
                            }
                            let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                                .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("V8-shots")
                            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                            let prefix = "\(name)-\(pose)-\(typeName)-\(mode)"
                            let image = UIGraphicsImageRenderer(size: size).image { _ in
                                XCTAssertTrue(view.drawHierarchy(in: view.bounds, afterScreenUpdates: true))
                            }
                            try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(prefix + ".png"))
                            try nodes.map(\.description).joined(separator: "\n")
                                .write(to: folder.appendingPathComponent(prefix + "-tree.txt"), atomically: true, encoding: .utf8)
                        }
                    }
                }
            }
        }
    }
}
