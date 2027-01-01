import XCTest
import SwiftUI
import UIKit
import GRDB
import FoundationModels
@testable import Recap

/// Empty Home's direct start: one import entry without a pendant, then pairing, then what recaps need while neither Apple's model nor a key can write one.
@MainActor final class FirstStartHomeTests: XCTestCase {
    private static let poses: [(String, CGSize, UserInterfaceSizeClass)] = [
        ("iphone", CGSize(width: 402, height: 874), .compact),
        ("duo-folded", CGSize(width: 466, height: 678), .compact),
        ("duo-unfolded", CGSize(width: 951, height: 669), .regular)
    ]

    func testRecapHelpIsTrueOnlyWithoutAModelKeyOrSignedInServer() {
        let unavailable = SystemLanguageModel.Availability.unavailable(.deviceNotEligible)
        XCTAssertTrue(HomeEmptyStart.showsRecapHelp(apple: unavailable, keysAbsent: true, signedIn: false))
        XCTAssertFalse(HomeEmptyStart.showsRecapHelp(apple: .available, keysAbsent: true, signedIn: false))
        XCTAssertFalse(HomeEmptyStart.showsRecapHelp(apple: .unavailable(.modelNotReady), keysAbsent: true, signedIn: false))
        XCTAssertFalse(HomeEmptyStart.showsRecapHelp(apple: unavailable, keysAbsent: false, signedIn: false))
        XCTAssertFalse(HomeEmptyStart.showsRecapHelp(apple: unavailable, keysAbsent: true, signedIn: true))
    }

    func testDownloadingAppleModelHidesRecapHelp() throws {
        let items = FakeArchiveSecItems()
        let keys = KeyStore(secItems: items)
        var help = try HomeEmptyStart.showsRecapHelp(apple: .unavailable(.modelNotReady), keys: keys, items: items)
        XCTAssertFalse(help, "A model still downloading must not be told to turn on Apple Intelligence")
        help = try HomeEmptyStart.showsRecapHelp(apple: .unavailable(.deviceNotEligible), keys: keys, items: items)
        XCTAssertTrue(help, "A device without the model can still add a key")
    }

    func testExplicitPersonalModelHidesMissingKeyNoticeWithoutAnAPIKey() throws {
        let items = FakeArchiveSecItems()
        let defaults = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        let keys = KeyStore(secItems: items)
        let apple = SystemLanguageModel.Availability.unavailable(.deviceNotEligible)
        XCTAssertTrue(try HomeEmptyStart.showsRecapHelp(apple: apple, keys: keys, items: items, defaults: defaults))
        try OwnModelSelection(defaults: defaults, items: items).activate(endpoint: OwnModelEndpoint("desk.local:1234"),
                                                                        model: .init(id: "fixture"), key: nil)
        XCTAssertFalse(try HomeEmptyStart.showsRecapHelp(apple: apple, keys: keys, items: items, defaults: defaults))
    }

    func testSavedServerAddressWithoutSignInStillShowsRecapHelp() throws {
        let items = FakeArchiveSecItems()
        let keys = KeyStore(secItems: items)
        let unavailable = SystemLanguageModel.Availability.unavailable(.deviceNotEligible)
        try RecapServerChoiceStore(items: items).save("recap.example.com")
        var help = try HomeEmptyStart.showsRecapHelp(apple: unavailable, keys: keys, items: items)
        XCTAssertTrue(help, "A saved server address without a sign-in cannot write recaps")
        try AccountSessionStore(items: items).save(AccountSession(token: "fixture", accountID: "fixture-account",
                                                                  appleUser: "fixture-sub", created: false))
        help = try HomeEmptyStart.showsRecapHelp(apple: unavailable, keys: keys, items: items)
        XCTAssertFalse(help, "A signed-in server may write recaps")
        help = try HomeEmptyStart.showsRecapHelp(apple: .available, keys: keys, items: items)
        XCTAssertFalse(help, "Apple's model writes recaps")
    }

    func testEmptyHomeStartShowsOnlyAfterASuccessfulLoad() async throws {
        let notLoaded = try await emptyHomeLabels(updatedAt: nil)
        XCTAssertFalse(notLoaded.contains { $0.contains(HomeEmptyStart.importTitle) }, "A library not loaded yet must not flash the import row")
        XCTAssertFalse(notLoaded.contains { $0.contains(HomeEmptyStart.recapHelp) }, "A library not loaded yet must not show the recap line")
        let model = try await failedLoadModel()
        XCTAssertNil(model.updatedAt)
        XCTAssertNotNil(model.recapWarning)
        let failed = try await emptyHomeLabels(updatedAt: model.updatedAt, warning: model.recapWarning, conversations: model.conversations)
        XCTAssertFalse(failed.contains { $0.contains(HomeEmptyStart.importTitle) }, "A failed first load must keep the import row hidden")
        XCTAssertFalse(failed.contains { $0.contains(HomeEmptyStart.recapHelp) }, "A failed first load must keep the recap line hidden")
        let loaded = try await emptyHomeLabels(updatedAt: .now)
        XCTAssertTrue(loaded.contains { $0.contains(HomeEmptyStart.importTitle) }, "An empty library after its first load shows the import row")
        XCTAssertTrue(loaded.contains { $0.contains(HomeEmptyStart.recapHelp) }, "An empty library after its first load shows the recap line")
    }

    private func emptyHomeLabels(updatedAt: Date?, sample: Bool = false, warning: String? = nil,
                                 conversations: [RecapConversation] = []) async throws -> [String] {
        var labels: [String] = []
        try await LiveAccessibility.host(RecapsList(conversations: conversations, updatedAt: updatedAt, playback: nil, sample: sample,
                                                    warning: warning, pendantProblem: HomeStatusNotice.pendant(paired: false),
                                                    needsRecapHelp: true, dayPage: emptyDayPage()),
                                         size: CGSize(width: 402, height: 874)) { host in
            labels = LiveAccessibility.elements(in: host).map(\.label)
        }
        return labels
    }

    private func failedLoadModel() async throws -> TranscriptsModel {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("first-start-failed-" + UUID().uuidString)
        let storage = try RecapStorage(root: root)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let repository = try TranscriptRepository(storage: storage)
        let coordinator = TranscriptionCoordinator(repository: repository, storage: storage) { FirstStartSilentEngine() }
        let model = TranscriptsModel(storage: storage, repository: repository, coordinator: coordinator,
                                     isActive: { true }, scheduler: FirstStartNoScheduler())
        try storage.database.queue.close()
        model.reloadRecaps()
        let deadline = Date().addingTimeInterval(5)
        while model.recapWarning == nil, Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        return model
    }

    func testEmptyHomeRowsLeadAndActivate() async throws {
        var imports = 0
        try await LiveAccessibility.host(HomeEmptyImportRow(open: { imports += 1 }), size: CGSize(width: 402, height: 200)) { host in
            let button = try XCTUnwrap(LiveAccessibility.elements(in: host).first { $0.isButton && $0.label == HomeEmptyStart.importTitle })
            XCTAssertTrue(button.object.accessibilityActivate())
            XCTAssertGreaterThanOrEqual(button.object.accessibilityFrame.height, 43.5)
        }
        XCTAssertEqual(imports, 1)

        var settings = 0
        try await LiveAccessibility.host(HomeEmptyRecapHelp(openSettings: { settings += 1 }), size: CGSize(width: 402, height: 240)) { host in
            let nodes = LiveAccessibility.elements(in: host)
            XCTAssertTrue(nodes.contains { $0.label == HomeEmptyStart.recapHelp })
            let button = try XCTUnwrap(nodes.first { $0.isButton && $0.label == HomeEmptyStart.aiSettings })
            XCTAssertGreaterThanOrEqual(button.object.accessibilityFrame.height, 43.5)
            XCTAssertTrue(button.object.accessibilityActivate())
        }
        XCTAssertEqual(settings, 1)
    }

    func testEmptyHomeShowsImportPairingAndRecapHelpInOrder() async throws {
        let database = try RecapDatabase(path: ":memory:")
        let collections = CollectionsModel(database: database)
        for (pose, size, widthClass) in Self.poses {
            for (mode, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
                for (typeName, type) in [("default", DynamicTypeSize.large), ("ax5", .accessibility5)] {
                    for (prefix, showsHelp) in [("empty-home", true), ("empty-home-no-help", false)] {
                        let root = RecapsList(conversations: [], updatedAt: .now, playback: nil, sample: true,
                                              pendantProblem: HomeStatusNotice.pendant(paired: false), needsRecapHelp: showsHelp,
                                              dayPage: emptyDayPage())
                            .environment(\.collections, collections)
                        let name = "\(prefix)-\(pose)-\(mode)-\(typeName)"
                        try await capture(root, name: name, size: size, widthClass: widthClass, type: type, scheme: scheme) { nodes in
                            let labels = nodes.map(\.label)
                            let importIndex = try XCTUnwrap(labels.firstIndex(of: HomeEmptyStart.importTitle), name)
                            let pairingIndex = try XCTUnwrap(labels.firstIndex(of: "Pair your pendant to start recording"), name)
                            XCTAssertLessThan(importIndex, pairingIndex, name)
                            let importButton = try XCTUnwrap(nodes.first { $0.isButton && $0.label == HomeEmptyStart.importTitle }, name)
                            let pairingButton = try XCTUnwrap(nodes.first { $0.isButton && $0.label == "Pair your pendant to start recording" }, name)
                            XCTAssertGreaterThanOrEqual(importButton.object.accessibilityFrame.height, 43.5, name)
                            XCTAssertGreaterThanOrEqual(pairingButton.object.accessibilityFrame.height, 43.5, name)
                            XCTAssertTrue(labels.contains { $0.contains(HomeEmptyStart.noPendantNeed) }, name)
                            if showsHelp {
                                let helpIndex = try XCTUnwrap(labels.firstIndex { $0.contains(HomeEmptyStart.recapHelp) }, name)
                                let aiIndex = try XCTUnwrap(labels.firstIndex { $0.contains(HomeEmptyStart.aiSettings) }, name)
                                XCTAssertLessThan(pairingIndex, helpIndex, name)
                                XCTAssertLessThan(helpIndex, aiIndex, name)
                                let aiButton = try XCTUnwrap(nodes.first { $0.isButton && $0.label.contains(HomeEmptyStart.aiSettings) }, name)
                                XCTAssertGreaterThanOrEqual(aiButton.object.accessibilityFrame.height, 43.5, name)
                            } else {
                                XCTAssertFalse(labels.contains { $0.contains(HomeEmptyStart.recapHelp) }, name)
                                XCTAssertFalse(labels.contains { $0.contains(HomeEmptyStart.aiSettings) }, name)
                            }
                        }
                    }
                }
            }
        }
    }

    func testConversationsHideTheEmptyHomeStartAndPairedPendantHidesPairing() async throws {
        let card = try XCTUnwrap(RecapSampleDay.conversations().first)
        try await LiveAccessibility.host(RecapsList(conversations: [card], updatedAt: .now, playback: nil, sample: true,
                                                    pendantProblem: HomeStatusNotice.pendant(paired: false), needsRecapHelp: true),
                                         size: CGSize(width: 402, height: 874)) { host in
            let labels = LiveAccessibility.elements(in: host).map(\.label)
            XCTAssertFalse(labels.contains { $0.contains(HomeEmptyStart.importTitle) })
            XCTAssertFalse(labels.contains { $0.contains(HomeEmptyStart.recapHelp) })
            XCTAssertFalse(labels.contains { $0.contains(HomeEmptyStart.aiSettings) })
            XCTAssertTrue(labels.contains("Pair your pendant to start recording"))
        }
        try await LiveAccessibility.host(RecapsList(conversations: [], updatedAt: .now, playback: nil, sample: true,
                                                    needsRecapHelp: false, dayPage: emptyDayPage()),
                                         size: CGSize(width: 402, height: 874)) { host in
            let labels = LiveAccessibility.elements(in: host).map(\.label)
            XCTAssertTrue(labels.contains { $0.contains(HomeEmptyStart.importTitle) })
            XCTAssertFalse(labels.contains(HomeEmptyStart.recapHelp))
            XCTAssertFalse(labels.contains(HomeEmptyStart.aiSettings))
            XCTAssertFalse(labels.contains("Pair your pendant to start recording"))
        }
    }

    /// A real unrecorded Today page for the unfolded detail column, not the sample day's written summary.
    private func emptyDayPage() -> DayPageSource {
        let now = Date()
        let day = DayLine.dayKey(for: now, timeZone: .current)
        let content = DayPageContent.make(day: day, counts: DayLine.Counts(conversations: 0, minutes: 0, places: 0),
                                          rollup: nil, now: now, timeZone: .current, locale: Locale(identifier: "en_US"))
        return .sample(content, day: day)
    }

    private func capture<V: View>(_ view: V, name: String, size: CGSize, widthClass: UserInterfaceSizeClass,
                                  type: DynamicTypeSize, scheme: ColorScheme, check: ([LiveAccessibility.Node]) throws -> Void) async throws {
        LiveAccessibility.enable()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.traitOverrides.horizontalSizeClass = widthClass == .regular ? .regular : .compact
        window.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
        let root = view.environment(\.horizontalSizeClass, widthClass).environment(\.dynamicTypeSize, type)
            .environment(\.colorScheme, scheme).environment(\.locale, Locale(identifier: "en_US"))
            .preferredColorScheme(scheme).frame(width: size.width, height: size.height)
        let host = UIHostingController(rootView: root); host.safeAreaRegions = []
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        host.view.frame = window.bounds; host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(400))
        host.view.layoutIfNeeded()
        var nodes = LiveAccessibility.elements(in: host.view)
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("build/first-start-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try save(host.view, size: size, to: folder.appendingPathComponent(name + ".png"))
        if type == .accessibility5 {
            for scroll in scrollViews(host.view) {
                let bottom = max(-scroll.adjustedContentInset.top, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
                var y = scroll.contentOffset.y
                while y < bottom - 1 {
                    y = min(bottom, y + scroll.bounds.height * 0.6)
                    scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: y), animated: false)
                    try await Task.sleep(for: .milliseconds(150))
                    nodes += LiveAccessibility.elements(in: host.view)
                }
            }
            try save(host.view, size: size, to: folder.appendingPathComponent(name + "-bottom.png"))
        }
        try check(nodes)
    }

    private func save(_ view: UIView, size: CGSize, to url: URL) throws {
        view.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            XCTAssertTrue(view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true))
        }
        try XCTUnwrap(image.pngData()).write(to: url)
    }

    private func scrollViews(_ view: UIView) -> [UIScrollView] {
        (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
    }
}

private struct FirstStartNoScheduler: TranscriptCatchUpScheduling {
    func after(_ seconds: TimeInterval, _ action: @escaping @MainActor () -> Void) -> () -> Void { {} }
}
private final class FirstStartSilentEngine: STTEngine {
    let results: AsyncThrowingStream<TimedTranscript, Error>
    private let continuation: AsyncThrowingStream<TimedTranscript, Error>.Continuation
    init() {
        let pair = AsyncThrowingStream<TimedTranscript, Error>.makeStream()
        results = pair.stream; continuation = pair.continuation
    }
    func ingest(_ pcm: PCMChunk) async throws {}
    func finish() async throws { continuation.finish() }
}
