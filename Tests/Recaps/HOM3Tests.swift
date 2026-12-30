import XCTest
import SwiftUI
@testable import Recap

/// HOM3: the Apple-style Home list.
@MainActor final class HOM3Tests: XCTestCase {
    // MARK: Today route

    func testClosingARecapOpenedOverTheDayPageReturnsToIt() {
        var route = HomeRoute()
        route.openDay("2026-11-14")
        route.openRecap("sample-1")
        XCTAssertEqual(route.detail(regular: false, todayKey: "2026-11-14"), .recap("sample-1"))
        XCTAssertEqual(route.dayOpen, "2026-11-14", "opening a recap no longer drops the day page")
        route.closeRecap()
        XCTAssertEqual(route.detail(regular: false, todayKey: "2026-11-14"), .day("2026-11-14"))
        XCTAssertEqual(route.detail(regular: true, todayKey: "2026-11-14"), .day("2026-11-14"))
    }

    func testUnfoldedWithNothingOpenTheDetailIsTodaysPage() {
        var route = HomeRoute()
        XCTAssertEqual(route.detail(regular: true, todayKey: "2026-11-14"), .day("2026-11-14"))
        XCTAssertEqual(route.shownDay(regular: true, todayKey: "2026-11-14"), "2026-11-14")
        XCTAssertEqual(route.detail(regular: false, todayKey: "2026-11-14"), .empty, "folded, the list shows")
        XCTAssertNil(route.shownDay(regular: false, todayKey: "2026-11-14"), "folded, no header is tinted")
        // A recap opened from the list, then closed: unfolded falls back to today's page again.
        route.openRecap("sample-2")
        XCTAssertNil(route.shownDay(regular: true, todayKey: "2026-11-14"), "the open recap's row is marked instead")
        route.closeRecap()
        XCTAssertEqual(route.detail(regular: true, todayKey: "2026-11-14"), .day("2026-11-14"))
        XCTAssertEqual(route.shownDay(regular: true, todayKey: "2026-11-14"), "2026-11-14")
        // Another day open: that day is the detail and its header, not Today's, is tinted.
        route.openDay("2026-11-13")
        XCTAssertEqual(route.detail(regular: true, todayKey: "2026-11-14"), .day("2026-11-13"))
        XCTAssertEqual(route.shownDay(regular: true, todayKey: "2026-11-14"), "2026-11-13")
        route.closeDay()
        XCTAssertEqual(route.detail(regular: true, todayKey: "2026-11-14"), .day("2026-11-14"))
        // Opening a day closes the recap.
        route.openRecap("sample-3"); route.openDay("2026-11-14")
        XCTAssertNil(route.selection)
    }

    // MARK: Transcription wording

    func testProgressWordsAndUnlistedQueue() {
        let progress = TranscriptionProgress(completed: 95, total: 100, remainingSeconds: 50)
        XCTAssertEqual(HomeTranscription.detail(progress, busy: true, waitReason: nil), "95%, about 1 min left")
        XCTAssertEqual(HomeTranscription.detail(progress, busy: false, waitReason: nil), "Queued · 95%")
        XCTAssertEqual(HomeTranscription.detail(progress, busy: true, waitReason: "Waiting for Wi-Fi"), "Waiting for Wi-Fi · 95%")
        // A provider problem this iPhone works around: the card says only that it is transcribing.
        let notice = HomeTranscription.cloudFailureNotice(.outOfCredit, allowsPhoneFallback: true)
        XCTAssertEqual(HomeTranscription.detail(progress, busy: true, waitReason: notice, card: true), "Transcribing · 95%")
        XCTAssertEqual(HomeTranscription.detail(progress, busy: true, waitReason: "Waiting for Wi-Fi", card: true), "Waiting for Wi-Fi · 95%")
        XCTAssertEqual(HomeTranscription.detail(.init(completed: 5, total: 10), busy: true, waitReason: nil), "50%")
        let card = RecapConversation(id: "audio-1", startMilliseconds: 1_000_000, endMilliseconds: 1_600_000, lines: [])
        let covered = SegmentTranscriptionProgress(segmentID: 1, importID: nil, start: 1_100_000, end: 1_200_000, progress: progress, pending: true)
        let queued = SegmentTranscriptionProgress(segmentID: 2, importID: nil, start: 2_000_000, end: 2_100_000, progress: progress, pending: true)
        let done = SegmentTranscriptionProgress(segmentID: 3, importID: nil, start: 3_000_000, end: 3_100_000, progress: progress, pending: false)
        XCTAssertEqual(HomeTranscription.unlisted([covered, queued, done], conversations: [card]).map(\.segmentID), [2])
        XCTAssertEqual(HomeTranscription.queuedTitle(count: 3, busy: true, waiting: false), "Transcribing 3 recordings")
        XCTAssertEqual(HomeTranscription.queuedTitle(count: 1, busy: false, waiting: false), "Transcription queued")
    }

    func testCloudJobsQueuedShowQueuedCountAndDurableProgress() {
        let cloudJobs = 33
        let progress = TranscriptionProgress(completed: 8, total: 40)
        XCTAssertEqual(HomeTranscription.queuedTitle(count: cloudJobs, busy: false, waiting: false), "Transcription queued")
        XCTAssertEqual(HomeTranscription.detail(progress, busy: false, waitReason: nil), "Queued · 20%")
    }

    /// B1: catches a folded ongoing talk's row counting its span (the quiet gap between parts included) while the day's
    /// total (`DayLine.counts`) sums its rows, so the In progress row and the day page showed different lengths.
    func testAnOngoingRowCountsItsMinutesTheWayTheDayTotalDoes() throws {
        let start: Int64 = 1_794_700_800_000
        var first = RecapConversation(id: "text-1", startMilliseconds: start, endMilliseconds: start + 20 * 60_000, lines: [], conversationID: 1)
        var second = RecapConversation(id: "text-2", startMilliseconds: start + 25 * 60_000, endMilliseconds: start + 40 * 60_000, lines: [],
                                       conversationID: 2)
        first.isOpen = true; second.isOpen = true
        let card = try XCTUnwrap(ConversationGrouping.foldOngoing([first, second]).first)
        XCTAssertEqual(card.ongoingParts.count, 2, "one card for the talk")
        let rowSum = DayLine.minutes(startMilliseconds: first.startMilliseconds, endMilliseconds: first.endMilliseconds)
            + DayLine.minutes(startMilliseconds: second.startMilliseconds, endMilliseconds: second.endMilliseconds)
        XCTAssertEqual(card.countedMinutes, rowSum, "the parts, as the day's SQL total counts its rows")
        XCTAssertLessThan(card.countedMinutes, Int(card.length / 60), "not the span")
        XCTAssertTrue(card.ongoingMeta(mainPlace: nil).contains(DayLine.length(minutes: rowSum)))
        XCTAssertEqual(DaySample.counts([card], now: card.start)?.minutes, rowSum, "the sample day uses the same rule")
    }

    /// NX4: the selected Today row uses normal-size text, so its foreground/background pair must
    /// meet WCAG AA rather than relying on the old translucent-white treatment.
    func testSidebarTodaySelectionContrastMeetsAA() {
        let selectedBlue = (red: 0.0, green: 0.30, blue: 0.64)
        let white = (red: 1.0, green: 1.0, blue: 1.0)
        XCTAssertGreaterThanOrEqual(contrast(white, selectedBlue), 4.5)

        // RecapQuietText's catalog values against the system grouped backgrounds used by the list.
        XCTAssertGreaterThanOrEqual(contrast((94.0 / 255, 94.0 / 255, 99.0 / 255),
                                             (242.0 / 255, 242.0 / 255, 247.0 / 255)), 4.5)
        XCTAssertGreaterThanOrEqual(contrast((174.0 / 255, 174.0 / 255, 178.0 / 255),
                                             (28.0 / 255, 28.0 / 255, 30.0 / 255)), 4.5)
    }

    // MARK: Rendered

    func testFoldedUnfoldedAndAX5InBothAppearances() async throws {
        let restoreLaunch = LiveAccessibility.suspendSampleLaunchRequests()
        defer { restoreLaunch() }
        let restoreSidebar = LiveAccessibility.showSidebar()
        defer { restoreSidebar() }
        let database = try RecapDatabase(path: ":memory:")
        let collections = CollectionsModel(database: database)
        var cards = RecapSampleDay.transcribing().before
        cards[1].bookmarked = true
        var hidden = RecapSampleDay.conversations()[2]
        hidden.isAmbient = true; hidden.hiddenReason = "media"
        let listed = cards.filter { $0.id != hidden.id }
        let all = listed + [hidden]
        let audio = cards[0]
        let progress = [SegmentTranscriptionProgress(segmentID: 9, importID: nil, start: audio.startMilliseconds, end: audio.endMilliseconds,
                                                     progress: .init(completed: 95, total: 100, remainingSeconds: 50), pending: true)]
        let poses: [(String, CGSize, UserInterfaceSizeClass)] = [("folded", CGSize(width: 466, height: 678), .compact),
                                                                 ("unfolded", CGSize(width: 951, height: 669), .regular)]
        for (pose, size, widthClass) in poses {
            for (text, type) in [("default", DynamicTypeSize.large), ("AX5", .accessibility5)] {
                for (mode, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
                    let name = "\(pose)-\(text)-\(mode)"
                    let root = RecapsList(conversations: listed, updatedAt: .now, playback: nil, sample: true,
                                          pendantProblem: "Pair your pendant to start recording", transcriptionProgress: progress,
                                          dayPage: DaySample.source(listed),
                                          hiddenCount: 1, allConversations: all)
                        .environment(\.collections, collections)
                    try await capture(root, name: name, size: size, widthClass: widthClass, type: type, scheme: scheme) { nodes in
                        let tree = name + ": " + nodes.map { "\($0.description) value=\($0.object.accessibilityValue ?? "") \($0.object.accessibilityFrame)" }.joined(separator: " | ")
                        XCTAssertFalse(nodes.contains { $0.label == "Transcribing audio" }, "no big progress card: \(name)")
                        let warning = try XCTUnwrap(nodes.first { $0.label == "Pair your pendant to start recording" }, name)
                        XCTAssertTrue(warning.isButton, name)
                        XCTAssertEqual(nodes.filter { $0.isHeader && $0.label == "Today" }.count, 1, tree)
                        // The day header is the way to the day page: no Today card, no Summary link, no totals in the list.
                        let today = try XCTUnwrap(nodes.first { $0.isHeader && $0.label == "Today" }, tree)
                        XCTAssertTrue(today.isButton, "the day header opens the day: \(tree)")
                        XCTAssertFalse(nodes.contains { $0.label.hasPrefix("Today ·") || $0.label == "Today summary" }, tree)
                        let ring = nodes.filter { ($0.object.accessibilityValue ?? "").contains("95%") }
                        // At AX5 unfolded the row can sit below the fold; it must never show twice.
                        XCTAssertEqual(ring.count, type == .large ? 1 : min(ring.count, 1), "progress shows once, in its own row: \(name)")
                        XCTAssertFalse(nodes.contains { $0.label == hidden.accessibilityLabel }, "hidden rows stay out of Home")
                        XCTAssertFalse(nodes.contains { $0.label == "Select" || $0.label == "Settings" || $0.label == "Day summaries" }, "in the ⋯ menu")
                        XCTAssertTrue(nodes.contains { $0.label == "More" && $0.isButton }, name)
                        if type == .large {
                            XCTAssertLessThan(warning.object.accessibilityFrame.minY, today.object.accessibilityFrame.minY, name)
                            XCTAssertEqual(today.isSelected, widthClass == .regular, "unfolded, Today's header is marked while its page shows: \(name)")
                            // HDR1: Hidden is in the ⋯ menu, which sits in the top bar above the list. Organize part 1:
                            // Bookmarked and Folders are in the Files tab.
                            let more = try XCTUnwrap(nodes.first { $0.label == "More" && $0.isButton }, name)
                            XCTAssertFalse(nodes.contains { $0.label == "Hidden" }, name)
                            XCTAssertFalse(nodes.contains { $0.isButton && ["Bookmarked", "Collections", "Folders"].contains($0.label) }, tree)
                            XCTAssertLessThanOrEqual(more.object.accessibilityFrame.maxY, today.object.accessibilityFrame.minY, "in the top bar: \(name)")
                        }
                        if widthClass == .regular {
                            // The day page's one stat line, which begins with the day's conversation count.
                            let count = try XCTUnwrap(DaySample.content(listed).counts?.conversations, name)
                            XCTAssertTrue(nodes.contains { $0.label.hasPrefix(DayStatLine.conversations(count) + ", ") },
                                          "today's page is the default detail: \(name)")
                        }
                    }
                }
            }
        }
    }

    private func contrast(_ first: (red: Double, green: Double, blue: Double),
                          _ second: (red: Double, green: Double, blue: Double)) -> Double {
        func luminance(_ color: (red: Double, green: Double, blue: Double)) -> Double {
            func linear(_ channel: Double) -> Double {
                channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(color.red) + 0.7152 * linear(color.green) + 0.0722 * linear(color.blue)
        }
        let values = [luminance(first), luminance(second)].sorted()
        return (values[1] + 0.05) / (values[0] + 0.05)
    }

    func testUnfoldedDayPageStaysReachableAfterOpeningARecap() async throws {
        let restoreLaunch = LiveAccessibility.suspendSampleLaunchRequests()
        defer { restoreLaunch() }
        let cards = RecapSampleDay.conversations()
        let root = RecapsList(conversations: cards, updatedAt: nil, playback: nil, sample: true,
                              dayPage: DaySample.source(cards, written: false))
        try await LiveAccessibility.host(root.environment(\.horizontalSizeClass, .regular), size: CGSize(width: 951, height: 669), sizeClass: .regular) { view in
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertTrue(LiveAccessibility.elements(in: view).contains { $0.label == DayPageElement.pendingText }, "default detail")
            let row = try XCTUnwrap(LiveAccessibility.elements(in: view).first { $0.isButton && $0.label.contains(cards[0].accessibilityLabel) })
            XCTAssertTrue(row.object.accessibilityActivate())
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertFalse(LiveAccessibility.elements(in: view).contains { $0.label == DayPageElement.pendingText })
            let today = try XCTUnwrap(LiveAccessibility.elements(in: view).first { $0.isButton && $0.isHeader && $0.label == "Today" })
            XCTAssertFalse(today.isSelected)
            XCTAssertTrue(today.object.accessibilityActivate())
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertTrue(LiveAccessibility.elements(in: view).contains { $0.label == DayPageElement.pendingText }, "the day page is one tap back")
            XCTAssertTrue(try XCTUnwrap(LiveAccessibility.elements(in: view).first { $0.isButton && $0.isHeader && $0.label == "Today" }).isSelected)
        }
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
        try await Task.sleep(for: .milliseconds(450))
        host.view.layoutIfNeeded()
        var nodes = LiveAccessibility.elements(in: host.view)
        if type.isAccessibilitySize {
            // At AX5 the pendant notice alone can fill the unfolded sidebar, and the lazy list builds no nodes for the
            // Today section below it. Scroll each list a page at a time and add the nodes that appear, once each.
            func scrolls(_ view: UIView) -> [UIScrollView] { (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap(scrolls) }
            func key(_ node: LiveAccessibility.Node) -> String { "\(node.label)|\(node.traits.rawValue)|\(node.object.accessibilityValue ?? "")" }
            var seen = Set(nodes.map(key))
            for _ in 0..<8 where !nodes.contains(where: { $0.isHeader && $0.isButton && $0.label == "Today" }) {
                for scroll in scrolls(host.view) where scroll.contentSize.height > scroll.bounds.height {
                    let bottom = scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom
                    scroll.setContentOffset(CGPoint(x: 0, y: min(scroll.contentOffset.y + scroll.bounds.height * 0.6, bottom)), animated: false)
                }
                host.view.layoutIfNeeded()
                for node in LiveAccessibility.elements(in: host.view) where seen.insert(key(node)).inserted { nodes.append(node) }
            }
        }
        // Screenshots: build/hom3-shots in this checkout.
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("build/hom3-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            XCTAssertTrue(host.view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true))
        }
        try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
        try nodes.map { "\($0.description) value=\($0.object.accessibilityValue ?? "") frame=\($0.object.accessibilityFrame)" }
            .joined(separator: "\n").write(to: folder.appendingPathComponent(name + "-tree.txt"), atomically: true, encoding: .utf8)
        try check(nodes)
    }
}

extension LiveAccessibility {
    /// HOM3: Home's lists are lazy, so rows below the fold are not in the tree. Scrolls each list down a page
    /// at a time until `match` appears.
    @MainActor static func reveal(in view: UIView, _ match: (Node) -> Bool) async throws -> Node? {
        func scrolls(_ root: UIView) -> [UIScrollView] { (root as? UIScrollView).map { [$0] } ?? root.subviews.flatMap(scrolls) }
        for _ in 0..<12 {
            if let found = elements(in: view.window ?? view).first(where: match) { return found }
            for scroll in scrolls(view) where scroll.contentSize.height > scroll.bounds.height {
                let bottom = scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom
                scroll.setContentOffset(CGPoint(x: 0, y: min(scroll.contentOffset.y + scroll.bounds.height * 0.6, bottom)), animated: false)
            }
            try await Task.sleep(for: .milliseconds(150))
        }
        return elements(in: view.window ?? view).first(where: match)
    }
}
