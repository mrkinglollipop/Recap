import XCTest
import SwiftUI
@testable import Recap

/// Home's day sections previously rebuilt `homeConversations`,
/// `selectableIDs` (even outside Select mode with empty rows), Today's `queuedAudio`, and opened quiet days' detail
/// entries repeatedly per evaluated section. These tests lock both exact work counts and behavior parity.
@MainActor final class HomeListScanTests: XCTestCase {
    private let locale = Locale(identifier: "en_US")
    private var calendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "America/New_York")!
        cal.locale = locale
        return cal
    }

    private func history(days: Int, perDay: Int, now: Date, includeAmbient: Bool = false,
                         quietDayOffset: Int? = nil) -> [RecapConversation] {
        var cards: [RecapConversation] = []
        var id: Int64 = 1
        let today = calendar.startOfDay(for: now)
        for day in 0..<days {
            let date = calendar.date(byAdding: .day, value: -day, to: today)!
            for index in 0..<perDay {
                let start = Int64(date.addingTimeInterval(Double(8 * 3600 + index * 1800)).timeIntervalSince1970 * 1000)
                let line = TranscriptChunk(id: id, segmentID: id, start: Double(start) / 1000, end: Double(start) / 1000 + 30,
                                           text: "Note from Nora \(id).", audioPath: "fixture")
                var card = RecapConversation(id: "talk-\(id)", startMilliseconds: start, endMilliseconds: start + 600_000,
                                             lines: [line], conversationID: id,
                                             aiTitle: "Check-in \(id)", aiGist: "Summary \(id).")
                card.placeName = index.isMultiple(of: 3) ? "Cedar Park" : "Harbor Office"
                if includeAmbient, index == 0, day.isMultiple(of: 4) {
                    card.isAmbient = true
                }
                // Use indices 1 and 2 so both quiet cards stay non-ambient (index 0 can be ambient when day % 4 == 0).
                if let quietDayOffset, day == quietDayOffset, (index == 1 || index == 2) {
                    card.quietSignal = true
                    card.quietDetails = [.init(uid: "u-\(id)", text: "Reminder \(id).")]
                }
                cards.append(card)
                id += 1
            }
        }
        return cards.sorted { $0.startMilliseconds > $1.startMilliseconds }
    }

    // MARK: - Reference baseline (old eager rules)

    private func oldHomeGroups(dayGroups: [RecapDayGroup], conversations: [RecapConversation],
                               now: Date, showsToday: Bool) -> [RecapDayGroup] {
        let filtered = conversations.filter { !$0.isAmbient }
        let ids = Set(filtered.map(\.id))
        var groups = dayGroups.compactMap { group -> RecapDayGroup? in
            let rows = group.conversations.filter { ids.contains($0.id) }
            return rows.isEmpty ? nil : RecapDayGroup(id: group.id, conversations: rows, mainPlace: group.mainPlace)
        }
        let today = calendar.startOfDay(for: now)
        if showsToday, !groups.contains(where: { $0.id == today }) {
            groups.insert(RecapDayGroup(id: today, conversations: []), at: 0)
        }
        return groups
    }

    // MARK: - Pure plan work-count & parity tests

    func testHomeGroupsReuseFilteredSnapshotAndMatchBaseline() throws {
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 24, hour: 14)))
        let cards = history(days: 40, perDay: 10, now: now, includeAmbient: true)
        let dayGroups = RecapDayGroup.make(cards, calendar: calendar)
        let listed = cards.filter { !$0.isAmbient }

        for showsToday in [true, false] {
            let actual = HomeListScanPlan.homeGroups(from: dayGroups, listed: listed,
                                                     now: now, showsToday: showsToday, calendar: calendar)
            let expected = oldHomeGroups(dayGroups: dayGroups, conversations: cards, now: now, showsToday: showsToday)
            XCTAssertEqual(actual.map(\.id), expected.map(\.id))
            XCTAssertEqual(actual.map(\.mainPlace), expected.map(\.mainPlace))
            XCTAssertEqual(actual.map { $0.conversations.map(\.id) }, expected.map { $0.conversations.map(\.id) })
        }

        // Empty Today: synthetic Today section is inserted only when showsToday is true.
        let pastOnly = cards.filter { !calendar.isDate($0.start, inSameDayAs: now) }
        let pastGroups = RecapDayGroup.make(pastOnly, calendar: calendar)
        let withToday = HomeListScanPlan.homeGroups(from: pastGroups, listed: pastOnly.filter { !$0.isAmbient },
                                                    now: now, showsToday: true, calendar: calendar)
        let withoutToday = HomeListScanPlan.homeGroups(from: pastGroups, listed: pastOnly.filter { !$0.isAmbient },
                                                       now: now, showsToday: false, calendar: calendar)
        let todayStart = calendar.startOfDay(for: now)
        XCTAssertEqual(withToday.first?.id, todayStart)
        XCTAssertEqual(withToday.first?.conversations, [])
        XCTAssertEqual(withoutToday.first?.id, pastGroups.first?.id)
    }

    func testSelectableDayRowsGatedWhenNotSelectingOrEmpty() {
        var calls = 0
        let selectable: () -> Set<Int64> = {
            calls += 1
            return Set([10, 20, 30])
        }

        // Outside Select mode: never computes selectable IDs.
        for _ in 0..<40 {
            let rows = HomeListScanPlan.selectableDayRows(rows: [10, 20], selecting: false, selectable: selectable)
            XCTAssertEqual(rows, [])
        }
        XCTAssertEqual(calls, 0, "selectableIDs must not run when not selecting")

        // In Select mode with empty rows: never computes selectable IDs.
        XCTAssertEqual(HomeListScanPlan.selectableDayRows(rows: [], selecting: true, selectable: selectable), [])
        XCTAssertEqual(calls, 0, "selectableIDs must not run for an empty day")

        // In Select mode with rows (including folded multi-row IDs): intersects cleanly.
        let matched = HomeListScanPlan.selectableDayRows(rows: [10, 30, 99], selecting: true, selectable: selectable)
        XCTAssertEqual(matched, Set([10, 30]))
        XCTAssertEqual(calls, 1)

        // Disjoint rows yield empty set.
        let disjoint = HomeListScanPlan.selectableDayRows(rows: [99, 100], selecting: true, selectable: selectable)
        XCTAssertEqual(disjoint, [])
        XCTAssertEqual(calls, 2)
    }

    func testQuietEntriesSkippedWhenClosedAndMatchDetailsWhenOpen() {
        var first = RecapConversation(id: "q1", startMilliseconds: 0, endMilliseconds: 60_000, lines: [],
                                      conversationID: 1, aiTitle: "Brief A", aiGist: "Short.")
        first.quietSignal = true
        first.quietDetails = [.init(uid: "u1", text: "Call Dana."), .init(uid: "u2", text: "Shared note.")]
        var second = RecapConversation(id: "q2", startMilliseconds: 120_000, endMilliseconds: 180_000, lines: [],
                                       conversationID: 2, aiTitle: "Brief B", aiGist: "Short.")
        second.quietSignal = true
        second.quietDetails = [.init(uid: "u3", text: "Shared note."), .init(uid: "u4", text: "Bring forms.")]
        let quiet = [first, second]

        var buildCalls = 0
        let build: ([RecapConversation]) -> [QuietConversations.Entry] = { items in
            buildCalls += 1
            return QuietConversations.details(items)
        }

        // Closed quiet section: entries are not rendered, so detail deduplication is skipped.
        XCTAssertTrue(HomeListScanPlan.quietEntries(quiet, open: false, build: build).isEmpty)
        XCTAssertEqual(buildCalls, 0)

        // Empty quiet slice: skipped even when open.
        XCTAssertTrue(HomeListScanPlan.quietEntries([], open: true, build: build).isEmpty)
        XCTAssertEqual(buildCalls, 0)

        // Open quiet section: builds once, preserving order and dropping repeated details.
        let entries = HomeListScanPlan.quietEntries(quiet, open: true, build: build)
        XCTAssertEqual(buildCalls, 1)
        XCTAssertEqual(entries.map(\.id), ["q1", "q2"])
        XCTAssertEqual(entries.map(\.details), [["Call Dana.", "Shared note."], ["Bring forms."]])
    }

    // MARK: - Hosted RecapsList scan-count regression tests

    private func host(_ home: some View, check: () throws -> Void) async throws {
        let size = CGSize(width: 466, height: 678)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.traitOverrides.horizontalSizeClass = .compact
        let host = UIHostingController(rootView: home.environment(\.horizontalSizeClass, .compact)
            .frame(width: size.width, height: size.height))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        host.view.frame = window.bounds
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(600))
        host.view.layoutIfNeeded()
        try check()
    }

    func testHostedHomeReusesFilteredSnapshotQueueAndSkipsHeaderSelectableScan() async throws {
        let restoreLaunch = LiveAccessibility.suspendSampleLaunchRequests()
        defer { restoreLaunch() }
        let now = Date()
        let cards = history(days: 40, perDay: 10, now: now, includeAmbient: true, quietDayOffset: 0)
        let todayStart = Int64(calendar.startOfDay(for: now).timeIntervalSince1970 * 1000)
        let unlisted = SegmentTranscriptionProgress(segmentID: 99_999, importID: nil,
                                                    start: todayStart + 3_600_000, end: todayStart + 3_660_000,
                                                    progress: .init(completed: 30, total: 100), pending: true)
        let home = RecapsList(conversations: cards, updatedAt: now, playback: nil, sample: true,
                              transcriptionProgress: [unlisted], overallTranscription: unlisted.progress,
                              transcriptionBusy: true, dayPage: DaySample.source(cards),
                              foldsProcessing: false, initialProcessingOpen: false)
        HomeListScanMetrics.reset()
        try await host(home) {
            XCTAssertGreaterThan(HomeListScanMetrics.sidebarListPasses, 0)
            XCTAssertEqual(HomeListScanMetrics.homeFilterCalls, HomeListScanMetrics.sidebarListPasses,
                           "homeConversations must be computed once per sidebarList pass, not once per day section")
            XCTAssertGreaterThan(HomeListScanMetrics.todayQueuePasses, 0)
            XCTAssertEqual(HomeListScanMetrics.queuedAudioCalls, HomeListScanMetrics.todayQueuePasses,
                           "Today's queuedAudio must be computed once per daySection pass, not recomputed in queuedRow")
            XCTAssertGreaterThan(HomeListScanMetrics.dayHeadingCalls, 0)
            XCTAssertEqual(HomeListScanMetrics.listSelectableBuilds, 0,
                           "listSelectableBuilds must stay 0 outside Select mode")
            XCTAssertLessThan(HomeListScanMetrics.selectableIDsCalls, 4,
                              "selectableIDs must not run once per day across 40 days when not selecting")
            XCTAssertGreaterThan(HomeListScanMetrics.quietClosedSections, 0)
            XCTAssertEqual(HomeListScanMetrics.quietDetailsCalls, 0, "closed quiet sections must not build compact rows")
        }
    }

    func testHostedEmptyTodayReusesFilteredSnapshot() async throws {
        let restoreLaunch = LiveAccessibility.suspendSampleLaunchRequests()
        defer { restoreLaunch() }
        let now = Date()
        let pastDate = calendar.date(byAdding: .day, value: -2, to: now)!
        let cards = history(days: 5, perDay: 2, now: pastDate)
        let home = RecapsList(conversations: cards, updatedAt: now, playback: nil, sample: true,
                              dayPage: DaySample.source(cards), foldsProcessing: false, initialProcessingOpen: false)
        HomeListScanMetrics.reset()
        try await host(home) {
            XCTAssertGreaterThan(HomeListScanMetrics.sidebarListPasses, 0)
            XCTAssertEqual(HomeListScanMetrics.homeFilterCalls, HomeListScanMetrics.sidebarListPasses,
                           "emptyToday and all day sections must reuse the single homeConversations snapshot")
        }
    }

    func testHostedSelectingHomeComputesSelectableIDsOncePerListPass() async throws {
        let restoreLaunch = LiveAccessibility.suspendSampleLaunchRequests()
        defer { restoreLaunch() }
        let now = Date()
        let cards = history(days: 15, perDay: 4, now: now, includeAmbient: true)
        let collections = CollectionsModel(database: try RecapDatabase(path: ":memory:"))
        let home = RecapsList(conversations: cards, updatedAt: now, playback: nil, sample: true,
                              dayPage: DaySample.source(cards), initialSelecting: true,
                              foldsProcessing: false, initialProcessingOpen: false)
            .environment(\.collections, collections)
        HomeListScanMetrics.reset()
        try await host(home) {
            XCTAssertGreaterThan(HomeListScanMetrics.sidebarListPasses, 0)
            XCTAssertEqual(HomeListScanMetrics.homeFilterCalls, HomeListScanMetrics.sidebarListPasses)
            XCTAssertGreaterThan(HomeListScanMetrics.dayHeadingCalls, 0)
            XCTAssertGreaterThan(HomeListScanMetrics.listSelectableBuilds, 0,
                                 "Select mode must activate for this test to exercise shared selectableIDs")
            XCTAssertLessThanOrEqual(HomeListScanMetrics.listSelectableBuilds, HomeListScanMetrics.sidebarListPasses,
                                     "selectableIDs is built at most once per rendered selecting list")
            XCTAssertLessThan(HomeListScanMetrics.selectableIDsCalls, HomeListScanMetrics.dayHeadingCalls,
                              "selectableIDs must not run once per day header in Select mode")
        }
    }
}