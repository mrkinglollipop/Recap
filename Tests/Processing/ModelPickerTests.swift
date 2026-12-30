import XCTest
import SwiftUI
import UIKit
@testable import Recap

final class ModelPickerTests: XCTestCase {
    private func model(_ id: String, _ name: String) -> ProviderModel {
        ProviderModel(id: id, name: name, supportedParameters: ["tools", "response_format"],
            price: ProviderPriceSnapshot(prompt: "0.000003", completion: "0.000015", cached: nil,
                fetchedAt: Date(timeIntervalSince1970: 0)), contextLength: 200_000)
    }
    func testSearchMatchesNameIDMakerAndEveryTerm() {
        let value = model("anthropic/claude-sonnet", "Claude Sonnet")
        for query in ["claude", "SONNET", "anthropic", "anthropic/claude", " Anthropic sonnet ", ""] {
            XCTAssertTrue(value.matchesPickerSearch(query), query)
        }
        XCTAssertFalse(value.matchesPickerSearch("anthropic gemini"))
    }
    @MainActor func testFavoritesPersistAndArePinnedAndSearched() throws {
        let suite = "MSR." + UUID().uuidString
        let defaults = try XCTUnwrap(AccountSettings(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let models = [model("a/alpha", "Alpha"), model("z/zeta", "Zeta")]
        let store = ModelFavorites(defaults: defaults)
        store.toggle("z/zeta")
        let restored = ModelFavorites(defaults: defaults)
        XCTAssertEqual(restored.ids, ["z/zeta"])
        let sections = ModelPickerSections(models: models, favorites: restored.ids, query: "")
        XCTAssertEqual((sections.favorites + sections.others).map(\.id), ["z/zeta", "a/alpha"])
        XCTAssertEqual(ModelPickerSections(models: models, favorites: restored.ids, query: "zeta").favorites.map(\.id), ["z/zeta"])
        XCTAssertTrue(ModelPickerSections(models: models, favorites: restored.ids, query: "alpha").favorites.isEmpty)
        restored.toggle("z/zeta")
        XCTAssertTrue(ModelFavorites(defaults: defaults).ids.isEmpty)
    }
    /// Audit P4/F5: a model menu shows the default and the three used last; the rest go under More Models.
    @MainActor func testShortMenuKeepsDefaultAndRecentModelsAndMovesTheRest() throws {
        let suite = "MENU." + UUID().uuidString
        let defaults = try XCTUnwrap(AccountSettings(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let models = ["opus", "haiku", "fable", "sol", "astra", "neon"]
        // Nothing used yet: list order fills the top.
        var split = ModelCatalog.shortMenu(models, keep: "opus", recent: ModelCatalog.recent(defaults))
        XCTAssertEqual(split.top, ["opus", "haiku", "fable", "sol"])
        XCTAssertEqual(split.more, ["astra", "neon"])
        ModelCatalog.noteUse("neon", defaults)
        ModelCatalog.noteUse("opus", defaults)
        ModelCatalog.noteUse("astra", defaults)
        split = ModelCatalog.shortMenu(models, keep: "opus", recent: ModelCatalog.recent(defaults))
        XCTAssertEqual(split.top, ["opus", "astra", "neon", "haiku"])
        XCTAssertEqual(split.more, ["fable", "sol"])
        // A recent model no longer offered is skipped; a missing default is not invented.
        split = ModelCatalog.shortMenu(["haiku", "sol"], keep: "opus", recent: ["astra"])
        XCTAssertEqual(split.top, ["haiku", "sol"])
        XCTAssertTrue(split.more.isEmpty)
    }
    func testCatalogRecordedResponseFields() async throws {
        // Recorded response shape/values from the OpenRouter models reference example,
        // with supported_parameters augmented to pass Recap's existing compatibility filter.
        let sample = #"{"data":[{"id":"openai/gpt-4","name":"GPT-4","context_length":8192,"pricing":{"prompt":"0.00003","completion":"0.00006","image":"0","request":"0"},"supported_parameters":["temperature","top_p","max_tokens","tools","response_format"]}]}"#
        let token = UUID().uuidString
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ProviderStub.self]
        config.httpAdditionalHeaders = ["X-Recap-Test": token]
        ProviderStub.install(token: token, data: Data(sample.utf8), status: 200, headers: [:])
        defer { ProviderStub.remove(token: token) }
        let models = try await ProviderModelCatalog(configuration: config).models(key: TestProviderSecrets.value, shouldContinue: { true })
        let value = try XCTUnwrap(models.first)
        XCTAssertEqual(value.contextLength, 8192)
        XCTAssertEqual(value.price.prompt, "0.00003")
        XCTAssertEqual(value.price.completion, "0.00006")
        XCTAssertTrue(value.pickerDetails.contains("$30"))
        XCTAssertTrue(value.pickerDetails.contains("$60"))
        XCTAssertEqual(try JSONDecoder().decode(ProviderModel.self, from: JSONEncoder().encode(value)), value)
        let old = #"{"id":"a/b","name":"Old","supportedParameters":[],"price":{"fetchedAt":0}}"#
        XCTAssertNil(try JSONDecoder().decode(ProviderModel.self, from: Data(old.utf8)).contextLength)
    }
    @MainActor func testOpeningAutomaticallyLoadsAndOnDeviceOnlyDoesNotLoad() async throws {
        for blocked in [false, true] {
            var calls = 0
            let picker = ModelPickerView(title: "Processing model", current: "a/b", models: [],
                loading: false, message: nil, onDeviceOnly: blocked,
                load: { calls += 1 }, select: { _ in })
            try await LiveAccessibility.host(NavigationStack { picker }, size: CGSize(width: 466, height: 678)) { view in
                try await Task.sleep(nanoseconds: 200_000_000)
                XCTAssertEqual(calls, blocked ? 0 : 1)
                if blocked {
                    XCTAssertTrue(LiveAccessibility.elements(in: view).contains {
                        $0.label == "Turn off On-device only to load cloud models."
                    })
                }
            }
        }
    }
    @MainActor private func hostPicker<V: View>(_ view: V, size: CGSize, sizeClass: UIUserInterfaceSizeClass,
        body: (UIView) async throws -> Void) async throws {
        LiveAccessibility.enable()
        let host = UIHostingController(rootView: view)
        host.safeAreaRegions = []
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.traitOverrides.horizontalSizeClass = sizeClass
        let container = UIViewController()
        window.rootViewController = container
        container.addChild(host); container.view.addSubview(host.view); host.didMove(toParent: container)
        host.view.autoresizingMask = []
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        host.view.frame = CGRect(origin: .zero, size: size)
        host.view.layoutIfNeeded()
        try await Task.sleep(nanoseconds: 500_000_000)
        host.view.frame = CGRect(origin: .zero, size: size)
        host.view.layoutIfNeeded()
        XCTAssertEqual(host.view.bounds.size, size)
        try await body(host.view)
    }
    @MainActor func testPickerRendersSearchSelectionAndFavoritesInBothPosesAndTextSizes() async throws {
        let suite = "MSR.render." + UUID().uuidString
        let defaults = try XCTUnwrap(AccountSettings(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let favorites = ModelFavorites(defaults: defaults)
        favorites.toggle("anthropic/claude-sonnet")
        let models = [model("anthropic/claude-sonnet", "Claude Sonnet"), model("anthropic/claude-opus", "Claude Opus"), model("openai/gpt", "GPT")]
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("MSR-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (pose, size, sizeClass) in [("folded", CGSize(width: 466, height: 678), UIUserInterfaceSizeClass.compact),
                                       ("unfolded", CGSize(width: 951, height: 669), .regular)] {
            for (text, dynamicType) in [("default", DynamicTypeSize.large), ("largest", .accessibility5)] {
                let picker = ModelPickerView(title: "Answer model", current: models[0].id, models: models,
                    loading: false, message: nil, onDeviceOnly: false, load: {}, select: { _ in }, favorites: favorites)
                try await hostPicker(NavigationStack { picker }
                    .environment(\.dynamicTypeSize, dynamicType).environment(\.locale, Locale(identifier: "en_US"))
                    .frame(width: size.width, height: size.height),
                    size: size, sizeClass: sizeClass) { view in
                    try await Task.sleep(nanoseconds: 400_000_000)
                    func descendants(_ root: UIView) -> [UIView] {
                        [root] + root.subviews.flatMap { descendants($0) }
                    }
                    let search = try XCTUnwrap(descendants(view).compactMap { $0 as? UISearchBar }.first)
                    search.text = "claude"
                    search.delegate?.searchBar?(search, textDidChange: "claude")
                    try await Task.sleep(nanoseconds: 300_000_000)
                    XCTAssertEqual(search.text, "claude")
                    let nodes = LiveAccessibility.elements(in: view)
                    let labels = nodes.map(\.label)
                    XCTAssertTrue(labels.contains("Favorites"), labels.joined(separator: " | "))
                    XCTAssertTrue(nodes.contains { $0.label.contains("Claude Sonnet") && $0.isSelected })
                    XCTAssertFalse(labels.contains { $0 == "GPT" || $0.hasPrefix("GPT,") })
                    let name = "\(pose)-\(text)-search"
                    try nodes.map(\.description).joined(separator: "\n").write(to: folder.appendingPathComponent(name + "-tree.txt"), atomically: true, encoding: .utf8)
                    let geometry: [[String: Any]] = nodes.map { node in
                        let rect = node.object.accessibilityFrame
                        return ["AXLabel": node.label, "type": node.isButton ? "Button" : "StaticText",
                            "frame": ["x": rect.minX, "y": rect.minY, "width": rect.width, "height": rect.height]]
                    }
                    try JSONSerialization.data(withJSONObject: LiveAccessibility.jsonSafe(geometry), options: [.prettyPrinted, .sortedKeys])
                        .write(to: folder.appendingPathComponent(name + "-geometry.json"))
                    let image = UIGraphicsImageRenderer(size: size).image { _ in
                        XCTAssertTrue(view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true))
                    }
                    try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
                    // Target the final collection item rather than relying on estimated contentSize.
                    // Search can host its native collection outside the hosting view's own subtree.
                    let nativeRoot: UIView = view.window ?? view
                    let collections = descendants(nativeRoot).compactMap { $0 as? UICollectionView }
                    let hierarchy = descendants(nativeRoot).map { item in
                        "\(type(of: item)) \(item.frame)" + ((item as? UIScrollView).map {
                            " content=\($0.contentSize) offset=\($0.contentOffset)"
                        } ?? "")
                    }
                    try hierarchy.joined(separator: "\n").write(to: folder.appendingPathComponent(name + "-views.txt"), atomically: true, encoding: .utf8)
                    for collection in collections {
                        if let section = (0..<collection.numberOfSections).last(where: { collection.numberOfItems(inSection: $0) > 0 }) {
                            collection.scrollToItem(at: IndexPath(item: collection.numberOfItems(inSection: section) - 1,
                                section: section), at: .bottom, animated: false)
                        }
                    }
                    view.layoutIfNeeded()
                    try await Task.sleep(nanoseconds: 500_000_000)
                    let bottom = LiveAccessibility.elements(in: view)
                    XCTAssertTrue(bottom.contains { $0.label == "Favorite Claude Opus" })
                    try bottom.map(\.description).joined(separator: "\n").write(to: folder.appendingPathComponent(name + "-scrolled-tree.txt"), atomically: true, encoding: .utf8)
                    let scrolled = UIGraphicsImageRenderer(size: size).image { _ in
                        XCTAssertTrue(view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true))
                    }
                    try XCTUnwrap(scrolled.pngData()).write(to: folder.appendingPathComponent(name + "-scrolled.png"))

                }
            }
        }
    }
}
