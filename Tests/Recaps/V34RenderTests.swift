import XCTest
import SwiftUI
import GRDB
@testable import Recap

@MainActor final class V34RenderTests: XCTestCase {
    func testPriorityDropsLowerNoticesAndRoutesToTheRightDetail() {
        let choices: [(String?, String?, String?, String?, HomeStatusNotice.Kind?)] = [
            ("Work", "Pendant", "Paused", "Account", .task),
            (nil, "Pendant", "Paused", "Account", .pendant),
            (nil, nil, "Paused", "Account", .processing),
            (nil, nil, nil, "Account", .account), (nil, nil, nil, nil, nil)]
        for (task, pendant, processing, account, kind) in choices {
            let notice = HomeStatusNotice.choose(task: task, pendant: pendant, processing: processing, account: account)
            XCTAssertEqual(notice?.kind, kind)
            if let notice { XCTAssertEqual(notice.destination, kind == .pendant ? .pendant : .settings) }
        }
        // HDR1: only pairing is a Home row; paused, disconnected, warnings and low battery are on the pendant button.
        XCTAssertNil(HomeStatusNotice.pendant(paired: true))
        XCTAssertEqual(HomeStatusNotice.pendant(paired: false), "Pair your pendant to start recording")
        // The warning the row used to show is the sheet's text, behind the button's needs-attention badge.
        let unknownFault = "Unexpected capture failure"
        let sheetText = PendantStatusModel.warningText(for: unknownFault, connected: true, paused: false)
        XCTAssertEqual(sheetText, "Pendant recording failed; Recap will retry automatically.")
        XCTAssertEqual(PendantIconState.live(state: "Capturing", connected: true, warning: unknownFault).status, .error)
        XCTAssertFalse(try XCTUnwrap(sheetText).localizedCaseInsensitiveContains("Capture diagnostics"))
    }

    func testPairingLeavesMissingKeyGuidanceVisibleButStillHidesOtherWarnings() {
        let pairing = HomeStatusNotice(kind: .pendant, text: "Pair your pendant to start recording")
        let key = "Recaps wait for your Claude key. Add it in Settings"
        XCTAssertEqual(pairing.keyGuidanceBesidePairing(key), HomeStatusNotice(kind: .processing, text: key))
        XCTAssertEqual(pairing.keyGuidanceBesidePairing(key)?.destination, .settings)
        XCTAssertNil(pairing.keyGuidanceBesidePairing("Recaps paused. Check your key in Settings"))
        XCTAssertNil(pairing.keyGuidanceBesidePairing(nil))
        XCTAssertNil(HomeStatusNotice(kind: .processing, text: key).keyGuidanceBesidePairing(key))
    }

    /// Catches every row of a one-place day repeating that place, a row at another place losing it, and a hidden
    /// conversation deciding the day's main place.
    func testRowsNameAPlaceOnlyWhenItIsNotTheDaysMainPlace() throws {
        var cards = RecapSampleDay.conversations()
        let day = Calendar.current.startOfDay(for: cards[0].start)
        let sameDay = cards.indices.filter { Calendar.current.isDate(cards[$0].start, inSameDayAs: day) }
        XCTAssertGreaterThanOrEqual(sameDay.count, 3)
        for index in sameDay { cards[index].placeName = "Home" }
        cards[sameDay[0]].placeName = "Driveway"
        let group = try XCTUnwrap(RecapDayGroup.make(cards).first { $0.id == day })
        XCTAssertEqual(group.mainPlace, "Home")
        XCTAssertTrue(cards[sameDay[0]].homeMeta(mainPlace: group.mainPlace).hasSuffix("Driveway"))
        XCTAssertFalse(cards[sameDay[1]].homeMeta(mainPlace: group.mainPlace).contains("Home"))
        XCTAssertTrue(cards[sameDay[1]].homeMeta.contains("Home"), "the day page's cards keep the place")
        // Hidden conversations at another place never outvote the day's own.
        for index in sameDay.dropFirst() { cards[index].isAmbient = true }
        XCTAssertEqual(RecapDayGroup.make(cards).first { $0.id == day }?.mainPlace, "Driveway")
    }

    func testStatusButtonsActivateAndExposeOnlyOneNoticeAtAX5() async throws {
        for kind in [HomeStatusNotice.Kind.pendant, .processing, .account] {
            var pendant = 0, settings = 0
            let notice = HomeStatusNotice(kind: kind, text: "Selected notice")
            let view = HomeStatusRow(notice: notice, openPendant: { pendant += 1 }, openSettings: { settings += 1 })
                .environment(\.dynamicTypeSize, .accessibility5)
            try await LiveAccessibility.host(view, size: CGSize(width: 466, height: 678)) { host in
                let nodes = LiveAccessibility.elements(in: host)
                let buttons = nodes.filter(\.isButton)
                XCTAssertEqual(buttons.count, 1, "No invented Cancel action")
                let button = try XCTUnwrap(buttons.first)
                XCTAssertGreaterThanOrEqual(button.object.accessibilityFrame.height, 43.5)
                XCTAssertTrue(button.object.accessibilityActivate())
                XCTAssertEqual(pendant, kind == .pendant ? 1 : 0)
                XCTAssertEqual(settings, kind == .pendant ? 0 : 1)
            }
        }
    }

    func testSignedOutNoticeDoesNotOverlayOtherTabRoots() async throws {
        let fixture = try AccountTests.Fixture()
        fixture.model.recordingWithoutSetup = true
        let root = NavigationStack { Text("People tab content").navigationTitle("People") }
            .modifier(AccountLaunchGate(account: fixture.model))
        try await LiveAccessibility.host(root, size: CGSize(width: 440, height: 956)) { view in
            let nodes = LiveAccessibility.elements(in: view)
            XCTAssertTrue(nodes.contains { $0.label == "People tab content" })
            XCTAssertFalse(nodes.contains { $0.label.contains("Sign in to keep backing up") })
        }
    }

    func testHomeAtDeviceSizesTypeSizesAndAppearances() async throws {
        let restoreLaunch = LiveAccessibility.suspendSampleLaunchRequests()
        defer { restoreLaunch() }
        let database = try RecapDatabase(path: ":memory:")
        let collections = CollectionsModel(database: database)
        var cards = RecapSampleDay.conversations()
        for index in cards.indices { cards[index].placeName = ["Driveway", "Club", "Hardware store", "Back yard", "Home"][index] }
        cards[0].bookmarked = true
        // Native navigation chrome follows the simulator model, even in a resized hosting window.
        // Run on both the pinned Duo and a large-screen iPhone simulator to capture the native chrome.
        let phone = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] == "iPhone18,2"
        let poses: [(String, CGSize, UserInterfaceSizeClass)] = phone
            ? [("17-pro-max", CGSize(width: 440, height: 956), .compact)]
            : [("folded", CGSize(width: 466, height: 678), .compact), ("unfolded", CGSize(width: 951, height: 669), .regular)]
        for (pose, size, widthClass) in poses {
            for (text, type) in [("default", DynamicTypeSize.large), ("AX5", .accessibility5)] {
                for (mode, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
                    for state in ["home", "task", "pendant", "paused", "account", "empty"] {
                        let values = state == "empty" ? [] : cards
                        let root = RecapsList(conversations: values, updatedAt: .now, playback: nil, sample: true,
                            status: state == "task" ? "Transcribing audio" : "",
                            processingPause: ["task", "pendant", "paused"].contains(state) ? "Recaps paused. Check your key in Settings" : nil,
                            pendantProblem: ["task", "pendant"].contains(state) ? "Pair your pendant to start recording" : nil,
                            accountNotice: state == "home" || state == "empty" ? nil : "Recap is signed out. Sign in to keep backing up.",
                            overallTranscription: state == "task" ? .init(completed: 1500, total: 2400, remainingSeconds: 360) : nil,
                            dayPage: DaySample.source(values),
                            allConversations: values)
                            .environment(\.collections, collections)
                        try await capture(root, name: "\(state)-\(pose)-\(text)-\(mode)", size: size, widthClass: widthClass, type: type, scheme: scheme)
                    }
                }
            }
        }
    }

    private func capture<V: View>(_ view: V, name: String, size: CGSize, widthClass: UserInterfaceSizeClass,
                                 type: DynamicTypeSize, scheme: ColorScheme) async throws {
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
        try await Task.sleep(for: .milliseconds(350))
        host.view.layoutIfNeeded()
        let nodes = LiveAccessibility.elements(in: host.view)
        XCTAssertFalse(nodes.isEmpty)
        XCTAssertFalse(nodes.contains { $0.label == "Sample day" || $0.label == "Updated just now" || $0.label == "more" })
        let state = name.components(separatedBy: "-")[0]
        let statusLabels = ["Transcribing audio", "Pair your pendant to start recording", "Recaps paused. Check your key in Settings", "Recap is signed out. Sign in to keep backing up."]
        // HOM3: one warning row (pairing, processing or account); transcription has its own row at the top of Today.
        // The transcription row sits at the top of Today, which can be below the fold beside the Library.
        let expected = ["task": [statusLabels[1]], "pendant": [statusLabels[1]], "paused": [statusLabels[2]], "account": [statusLabels[3]]][state] ?? []
        XCTAssertLessThanOrEqual(nodes.filter { $0.label == statusLabels[0] }.count, state == "task" ? 1 : 0, name)
        let notices = nodes.filter { statusLabels.contains($0.label) && $0.label != statusLabels[0] }
        XCTAssertEqual(notices.map(\.label), expected, name)
        for notice in notices {
            XCTAssertTrue(notice.isButton, name)
            XCTAssertGreaterThanOrEqual(notice.object.accessibilityFrame.height, 43.5, name)
        }
        if name.hasPrefix("home-"), name.contains("-default-") {
            // Today is reached by its day header, a button; there is no separate Today card with totals.
            XCTAssertEqual(nodes.filter { $0.isHeader && $0.isButton && $0.label == "Today" }.count, 1, name)
            XCTAssertFalse(nodes.contains { $0.isButton && $0.label.hasPrefix("Today ·") }, name)
            // Organize part 1: Bookmarked and Folders are in the Files tab, not Home's bar.
            XCTAssertFalse(nodes.contains { $0.isButton && ["Bookmarked", "Collections", "Folders"].contains($0.label) }, name)
            XCTAssertFalse(nodes.contains { $0.label == "Hidden" }, "HDR1: Hidden is in the ⋯ menu: \(name)")
        }
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("V34-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            XCTAssertTrue(host.view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true))
        }
        try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
        try nodes.map { "\($0.description) frame=\($0.object.accessibilityFrame)" }.joined(separator: "\n")
            .write(to: folder.appendingPathComponent(name + "-tree.txt"), atomically: true, encoding: .utf8)
    }
}
