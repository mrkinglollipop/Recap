import XCTest
import SwiftUI
import UIKit
import UserNotifications
@testable import Recap

/// SB9: on every split screen, an open sidebar stays open through the things the owner does not
/// control: leaving and returning to the app, the scene going inactive, the size class changing
/// (fold/unfold or an app-switcher snapshot at another size), and a delivered notification.
/// Each case starts on the unfolded Duo's real regular-width scene sizes (tall 669x951 and wide
/// 951x669), drives the event in a hosted window, and reads the actual UIKit split afterwards.
@MainActor final class SB9SidebarLifecycleTests: XCTestCase {
    final class Phase: ObservableObject { @Published var value: ScenePhase = .active }
    private struct Phased<Content: View>: View {
        @ObservedObject var phase: Phase
        let content: Content
        var body: some View { content.environment(\.scenePhase, phase.value) }
    }
    enum Event: String, CaseIterable { case backgroundForeground, inactiveActive, sizeClassRoundTrip, notification }
    private static let tall = CGSize(width: 669, height: 951), wide = CGSize(width: 951, height: 669), folded = CGSize(width: 466, height: 678)
    private static let key = "recaps.sidebarShown"
    private var saved: Any?

    override func setUp() async throws {
        saved = UserDefaults.standard.object(forKey: Self.key)
        UserDefaults.standard.set(true, forKey: Self.key)
    }
    override func tearDown() async throws {
        if let saved { UserDefaults.standard.set(saved, forKey: Self.key) } else { UserDefaults.standard.removeObject(forKey: Self.key) }
        SiriOpening.shared.consumed()
    }

    // MARK: Screens

    private struct World {
        let edits: PeopleTopicsModel
        let ask: AskCoordinator
        let database: RecapDatabase
    }
    private func world() throws -> World {
        let db = try RecapDatabase(path: ":memory:")
        try db.queue.write { db in
            try db.execute(sql: """
                INSERT INTO person(id,name,owner_named) VALUES(2,'Theo Brandt',1);
                INSERT INTO thread(id,title,owner_named,pinned,topic_summary) VALUES(2,'Deck rebuild',1,1,'Cedar boards.');
                """)
        }
        let ask = AskCoordinator(database: db, service: nil, choices: AskModelSettings(defaults: try AccountSettings(database: db)))
        let edits = PeopleTopicsModel(database: db); edits.reload(); ask.reload()
        return World(edits: edits, ask: ask, database: db)
    }
    private func settings() throws -> ProviderSettings {
        let store = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        store.set(true, forKey: "processing.onDeviceOnly")
        return ProviderSettings(defaults: store, keys: FakeProviderKeys())
    }

    func testPeopleSidebarStaysOpen() async throws {
        let w = try world()
        try await check("People", link: .person(2)) { AnyView(PeopleView(model: w.edits, ask: w.ask)) }
    }
    func testTopicsSidebarStaysOpen() async throws {
        let w = try world()
        try await check("Topics", link: .topic(2)) { AnyView(TopicsView(model: w.edits, ask: w.ask)) }
    }
    func testFilesSidebarStaysOpen() async throws {
        let w = try world()
        try await check("Files") { AnyView(AskFilesView(model: w.ask).environment(\.askCoordinator, w.ask)) }
    }
    // Unknown voices left this suite with 02b10f04: the page is now one NavigationStack list whose
    // rows open the listen-first sheet, so it has no sidebar to keep open.
    func testSettingsSidebarStaysOpen() async throws {
        let provider = try settings()
        try await check("Settings") { AnyView(ProviderSettingsView(settings: provider, importModel: ImportsModel(sample: true))) }
    }
    func testImportsSidebarStaysOpen() async throws {
        let provider = try settings()
        try await check("Imports") {
            AnyView(ProviderSettingsView(settings: provider, importModel: ImportsModel(sample: true), showImports: true))
        }
    }
    func testRecapsSidebarStaysOpen() async throws {
        try await check("Recaps") {
            let sample = RecapSampleDay.conversations()
            return AnyView(TabView {
                Tab("Recaps", systemImage: "waveform") {
                    RecapsList(conversations: sample, updatedAt: nil, playback: nil, sample: true,
                               dayPage: DaySample.source(sample))
                }
            })
        }
    }

    // MARK: Harness

    private func check(_ screen: String, link: SiriOpening.Destination? = nil, make: () -> AnyView) async throws {
        for start in [Self.tall, Self.wide] {
            for event in Event.allCases {
                let phase = Phase()
                let pose = start == Self.tall ? "tall" : "wide"
                try await LiveAccessibility.host(Phased(phase: phase, content: make()), size: start, sizeClass: .regular) { view in
                    let window = try XCTUnwrap(view.window)
                    try await settle(window, 900)
                    let before = state(window)
                    XCTAssertTrue(before.open, "\(screen) \(pose): the sidebar starts open (\(before))")
                    try await perform(event, window: window, start: start, phase: phase, link: link)
                    try await settle(window, 1500)
                    let after = state(window)
                    XCTAssertTrue(after.open, "\(screen) \(pose) \(event.rawValue): an open sidebar must stay open (\(after))")
                    XCTAssertEqual(UserDefaults.standard.object(forKey: Self.key) as? Bool, true,
                                   "\(screen) \(pose) \(event.rawValue): only the toggle may change the saved choice")
                }
                SiriOpening.shared.consumed()
            }
        }
    }

    private func perform(_ event: Event, window: UIWindow, start: CGSize, phase: Phase, link: SiriOpening.Destination?) async throws {
        let other = start == Self.tall ? Self.wide : Self.tall
        switch event {
        case .backgroundForeground:
            // Leaving the app: inactive, background, the system's snapshots at the folded size and at
            // the other orientation, then back in the original pose.
            phase.value = .inactive; try await settle(window, 200)
            phase.value = .background; try await settle(window, 200)
            try await resize(window, Self.folded, .compact)
            try await resize(window, other, .regular)
            try await resize(window, start, .regular)
            phase.value = .inactive; try await settle(window, 200)
            phase.value = .active
        case .inactiveActive:
            // App switcher or Notification Center: inactive with an other-orientation snapshot.
            phase.value = .inactive; try await settle(window, 200)
            try await resize(window, other, .regular)
            try await resize(window, start, .regular)
            phase.value = .active
        case .sizeClassRoundTrip:
            // Fold and unfold while the app stays active.
            try await resize(window, Self.folded, .compact)
            try await resize(window, start, .regular)
        case .notification:
            // A notification arrives while Recap is away (the phone buzzes) and is opened from its
            // banner: Recap comes back through inactive with the system's other-orientation snapshot,
            // the app's real notification-response handler routes it, and the scene is active again.
            phase.value = .inactive; try await settle(window, 200)
            phase.value = .background; try await settle(window, 200)
            try await resize(window, other, .regular)
            try await resize(window, start, .regular)
            phase.value = .inactive; try await settle(window, 200)
            let formatter = DateFormatter(); formatter.dateFormat = "yyyy-MM-dd"; formatter.locale = Locale(identifier: "en_US_POSIX")
            XCTAssertTrue(EveningRecap.shared.handleTap(category: EveningRecap.category, day: formatter.string(from: Date()),
                                                        action: UNNotificationDefaultActionIdentifier))
            if let link { SiriOpening.shared.open(link) }
            phase.value = .active
        }
    }

    private func resize(_ window: UIWindow, _ size: CGSize, _ sizeClass: UIUserInterfaceSizeClass) async throws {
        window.traitOverrides.horizontalSizeClass = sizeClass
        window.frame = CGRect(origin: .zero, size: size)
        window.layoutIfNeeded()
        try await settle(window, 500)
    }
    private func settle(_ window: UIWindow, _ milliseconds: Int) async throws {
        try await Task.sleep(for: .milliseconds(milliseconds))
        window.layoutIfNeeded()
    }

    struct SplitState: CustomStringConvertible {
        let found: Bool, collapsed: Bool, mode: UISplitViewController.DisplayMode, primaryWidth: CGFloat
        var open: Bool { found && !collapsed && mode != .secondaryOnly && primaryWidth >= 300 }
        var description: String { "split=\(found) collapsed=\(collapsed) displayMode=\(mode.rawValue) primaryWidth=\(primaryWidth)" }
    }
    private func state(_ window: UIWindow) -> SplitState {
        guard let split = splitController(window.rootViewController) else {
            return SplitState(found: false, collapsed: false, mode: .automatic, primaryWidth: 0)
        }
        let primary = split.viewController(for: .primary)?.view
        let frame = primary.flatMap { view in view.window == nil || view.isHidden ? nil : view.convert(view.bounds, to: window) } ?? .zero
        let visibleWidth = frame.intersection(window.bounds).width
        return SplitState(found: true, collapsed: split.isCollapsed, mode: split.displayMode, primaryWidth: visibleWidth.isFinite ? visibleWidth : 0)
    }
    private func splitController(_ root: UIViewController?) -> UISplitViewController? {
        guard let root else { return nil }
        if let split = root as? UISplitViewController { return split }
        for child in root.children { if let split = splitController(child) { return split } }
        return nil
    }
}
