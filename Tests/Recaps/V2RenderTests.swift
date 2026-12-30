import XCTest
import SwiftUI
import UIKit
import GRDB
@testable import Recap

/// V2 changes colour only. Render real views, with synthetic data, in every approved viewport.
@MainActor final class V2RenderTests: XCTestCase {
    func testAccentAndQuietTextAcrossAllViewports() async throws {
        let database = try RecapDatabase(path: ":memory:")
        let store = PeopleTopicsStore(database: database)
        let topic = try store.createTopic(title: "Deck rebuild")
        try store.setPinned(id: topic, true)
        let person = try store.addPerson(name: "Theo")
        let people = PeopleTopicsModel(database: database)
        people.reload()
        let asks = AskCoordinator(database: database, service: nil,
            choices: AskModelSettings(defaults: try AccountSettings(database: database), keys: FakeKeys()))
        let account = try AccountTests.Fixture()
        let unavailable = try AccountTests.Fixture()
        unavailable.remote.error = URLError(.cannotConnectToHost)
        await unavailable.model.signIn(anchor: UIWindow())
        let devices = try AccountDevicesTests.Fixture()
        await devices.model.load()
        let voice = PersonVoiceModel(personID: 3, store: PT1BRenderTests.FakeSpeakers(third: PT1BRenderTests.unknown), name: "Theo")
        let feed = try ClaudeFeedTests.Fixture()
        await feed.start([ClaudeFeedTests.item(1, "save_to_recap")])
        let refreshed = await feed.client.refresh()
        XCTAssertTrue(refreshed)
        let samples = RecapSampleDay.conversations()
        let conversation = try XCTUnwrap(samples.first)
        let fixer = ConversationFixer(actions: .init(combine: { _, _ in .init(id: 1) },
            separate: { _, _ in .init(id: 2) }, markNotConversation: { _, _ in .init(id: 3) },
            undo: { _ in }, joins: { _, _ in [] }), toasts: FixToasts())
        let clip = SpeakerClip(segmentID: 1, audioPath: "", start: 0, end: 6_000)
        let clock = ManualScheduler()
        let suite = "V2.capture." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let session = CaptureSession(transport: ScriptedTransport(), persistence: MemoryPersistence(), scheduler: clock, preferences: defaults)
        let screens: [(String, AnyView)] = [
            ("home", AnyView(RecapsList(conversations: samples, updatedAt: nil, playback: nil, sample: true))),
            ("recap", AnyView(NavigationStack { RecapView(conversation: conversation, playback: nil) })),
            ("transcript", AnyView(NavigationStack { RecapView(conversation: conversation, playback: nil, openMode: .transcript) })),
            ("separate", AnyView(NavigationStack { RecapView(conversation: conversation, playback: nil, openMode: .separate, fixer: fixer, previewCutLine: conversation.lines.dropFirst().first?.id) })),
            ("combine", AnyView(CombineWithSheet(conversation: conversation, candidates: samples, onCombine: { _ in }))),
            ("people", AnyView(PeopleView(model: people, ask: asks))),
            ("person", AnyView(NavigationStack { PersonPage(model: people, ask: asks, personID: person) })),
            ("topics", AnyView(TopicsView(model: people, ask: asks))),
            ("topic", AnyView(NavigationStack { TopicPage(model: people, ask: asks, topicID: topic) })),
            ("imports", AnyView(NavigationStack { ImportsView(model: .fixture("imports")) })),
            ("import-progress", AnyView(ImportProgressView(model: .fixture("progress")).padding(24))),
            ("import-done", AnyView(ImportProgressView(model: .fixture("added")).padding(24))),
            ("pendant", AnyView(PendantSheet(sample: false, previewModel: PendantPauseUIReviewTests.fixture("recording")))),
            ("firmware", AnyView(NavigationStack { FirmwareUpdateContent(state: .available("3.0.21"), installed: "3.0.20") })),
            ("ask", AnyView(AskSheet(model: asks))),
            ("voice", AnyView(NavigationStack { VoicePage(name: "Theo", model: voice, playback: PT1BRenderTests.SilentPlayback()) })),
            ("clip", AnyView(SpeakerClipPlayer(clips: [clip], index: .constant(0), playback: PT1BRenderTests.SilentPlayback(), quote: { _ in "Cedar for the deck boards." }).padding(24))),
            ("account", AnyView(AccountSetupView(account: account.model))),
            ("account-error", AnyView(AccountSetupView(account: unavailable.model))),
            ("devices", AnyView(NavigationStack { SignedInIPhonesView(model: devices.model) })),
            ("recovery-error", AnyView(RecoveryCodeField(text: .constant(""), error: "Group 4 doesn’t match. Check it and try again.").padding(24))),
            ("activity", AnyView(NavigationStack { Form { ClaudeActivityList(feed: feed.client) } })),
            ("diagnostics", AnyView(NavigationStack { Form { MicDiagnosticsRows(mic: session.mic, now: clock.now) } })),
            ("day", AnyView(DayPage(content: DaySample.content(samples), playback: nil)))
        ]
        for (pose, size, sizeClass) in [
            ("folded", CGSize(width: 466, height: 678), UserInterfaceSizeClass.compact),
            ("unfolded", CGSize(width: 951, height: 669), .regular),
            ("17-pro-max", CGSize(width: 440, height: 956), .compact)
        ] {
            for (typeName, type) in [("default", DynamicTypeSize.large), ("AX5", .accessibility5)] {
                for (mode, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
                    for (screen, view) in screens {
                        try await capture(view, name: "\(screen)-\(pose)-\(typeName)-\(mode)", size: size,
                            sizeClass: sizeClass, type: type, scheme: scheme)
                    }
                }
            }
        }
    }

    private func capture(_ view: AnyView, name: String, size: CGSize, sizeClass: UserInterfaceSizeClass,
                         type: DynamicTypeSize, scheme: ColorScheme) async throws {
        LiveAccessibility.enable()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.traitOverrides.horizontalSizeClass = sizeClass == .regular ? .regular : .compact
        window.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
        let root = view.environment(\.horizontalSizeClass, sizeClass).environment(\.dynamicTypeSize, type)
            .environment(\.colorScheme, scheme).environment(\.locale, Locale(identifier: "en_US"))
            .preferredColorScheme(scheme).frame(width: size.width, height: size.height)
        let host = UIHostingController(rootView: root)
        host.safeAreaRegions = []
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        host.view.frame = window.bounds
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        host.view.layoutIfNeeded()
        let nodes = LiveAccessibility.elements(in: host.view)
        XCTAssertFalse(nodes.isEmpty, "\(name) must expose its real UI")
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("V2-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            XCTAssertTrue(host.view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true))
        }
        try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
        try nodes.map(\.description).joined(separator: "\n").write(to: folder.appendingPathComponent(name + "-tree.txt"), atomically: true, encoding: .utf8)
    }
}
