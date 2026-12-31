import XCTest
import SwiftUI
@testable import Recap

@MainActor final class HOME1Tests: XCTestCase {
    func testTodayExistsOnceWithoutAnyCardsAndAcrossLocalMidnight() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 14, hour: 23, minute: 59)))
        let today = calendar.startOfDay(for: now)
        XCTAssertEqual(HomeDayHeading.days(conversations: [], now: now, calendar: calendar), [today])
        let card = RecapConversation(id: "one", startMilliseconds: Int64(now.timeIntervalSince1970 * 1000), endMilliseconds: Int64(now.timeIntervalSince1970 * 1000) + 60_000, lines: [])
        XCTAssertEqual(HomeDayHeading.days(conversations: [card, card], now: now, calendar: calendar), [today])
        let tomorrow = now.addingTimeInterval(120)
        XCTAssertEqual(HomeDayHeading.days(conversations: [card], now: tomorrow, calendar: calendar), [calendar.startOfDay(for: tomorrow), today])
    }

    func testEmptyAndNonemptyTodayInBothThemesAndDynamicType() async throws {
        let restoreLaunchRequests = LiveAccessibility.suspendSampleLaunchRequests()
        defer { restoreLaunchRequests() }
        let now = Date()
        let calendar = Calendar.current
        let sample = RecapSampleDay.conversations(now: now, calendar: calendar)
        let previousDay = try XCTUnwrap(calendar.date(byAdding: .day, value: -1, to: now))
        let yesterday = sample.filter { calendar.isDate($0.start, inSameDayAs: previousDay) }
        for (state, cards) in [("empty", yesterday), ("nonempty", sample), ("no-history", [])] {
            for (mode, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
                for (typeName, type) in [("default", DynamicTypeSize.large), ("AX5", .accessibility5)] {
                    let root = RecapsList(conversations: cards, updatedAt: nil, playback: nil, sample: true,
                        needsPairing: state == "nonempty" ? nil : true,
                        dayPage: DaySample.source(cards, written: false, now: now, calendar: calendar))
                        .environment(\.horizontalSizeClass, .compact)
                        .environment(\.dynamicTypeSize, type)
                        .environment(\.colorScheme, scheme).preferredColorScheme(scheme)
                    try await LiveAccessibility.host(root, size: CGSize(width: 466, height: 678)) { host in
                        try await Task.sleep(for: .milliseconds(350))
                        let nodes = LiveAccessibility.elements(in: host)
                        // One "Today" header, and it is the button to the day page (no Today card, no Summary link).
                        // At AX5 the empty Home start pushes Today below the fold of the lazy List.
                        var revealedToday = nodes.first { $0.isHeader && $0.label == "Today" }
                        if revealedToday == nil { revealedToday = try await LiveAccessibility.reveal("Today", in: host) }
                        let today = try XCTUnwrap(revealedToday, nodes.map(\.description).joined(separator: "\n"))
                        let currentNodes = LiveAccessibility.elements(in: host)
                        XCTAssertEqual(currentNodes.filter { $0.isHeader && $0.label.hasPrefix("Today") }.count, 1)
                        XCTAssertTrue(today.isButton, "Today's day recap remains reachable")
                        if state != "nonempty" {
                            // At AX5 the warning row can push the empty line below the fold.
                            if type == .large { XCTAssertTrue(nodes.contains { $0.label == "Nothing recorded yet today" }) }
                            // home1-audit: the status row names the pendant problem; the empty line must not repeat it,
                            // and an empty Today carries no "0 conversations · 0 min" counter.
                            XCTAssertEqual(nodes.filter { $0.label.contains("Pair your pendant to start recording") }.count, 1,
                                           nodes.map(\.label).joined(separator: "\n"))
                            XCTAssertEqual(today.label, "Today")
                            XCTAssertFalse(nodes.contains { $0.label.contains("0 conversations") || $0.label.contains("0\u{00A0}min") })
                            if let initialToday = nodes.first(where: { $0.isHeader && $0.label == "Today" }),
                               let older = nodes.first(where: { $0.isHeader && $0.label == "Yesterday" }) {
                                XCTAssertLessThan(initialToday.object.accessibilityFrame.minY, older.object.accessibilityFrame.minY)
                            }
                        } else {
                            XCTAssertFalse(nodes.contains { $0.label == "Nothing recorded yet today" })
                            XCTAssertTrue(nodes.contains { $0.label == sample[0].accessibilityLabel })
                        }
                        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                            .deletingLastPathComponent().appendingPathComponent("HOME1-shots")
                        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                        let name = "today-\(state)-\(mode)-\(typeName)"
                        try saveScreenshot(of: host, to: folder.appendingPathComponent(name + ".png"))
                        try nodes.map(\.description).joined(separator: "\n").write(to: folder.appendingPathComponent(name + "-tree.txt"), atomically: true, encoding: .utf8)
                        if state != "nonempty", type == .large {
                            XCTAssertTrue(today.object.accessibilityActivate(), "\(name): Today must respond to accessibility activation")
                            let pending = try await LiveAccessibility.reveal(DayPageElement.pendingText, in: host)
                            XCTAssertNotNil(pending, "\(name): opening Today must show the unwritten day page. \(LiveAccessibility.sceneDiagnostics(host))")
                        }
                    }
                }
            }
        }
    }

    private func saveScreenshot(of host: UIView, to url: URL) throws {
        host.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(size: host.bounds.size).image { context in
            host.layer.render(in: context.cgContext)
        }
        let png = try XCTUnwrap(image.pngData(), "\(url.lastPathComponent): encode the hosted Today view as a PNG")
        let pixels = try XCTUnwrap(Pixels(png: png), "\(url.lastPathComponent): decode the captured PNG")
        // A uniform canvas also encodes as a PNG. Check for drawn content without comparing a baseline.
        let background = pixels.rgba(0, 0)
        let hasContent = (0..<pixels.height).contains { y in
            (0..<pixels.width).contains { x in pixels.rgba(x, y) != background }
        }
        XCTAssertTrue(hasContent, "\(url.lastPathComponent): the Today screenshot must contain rendered content")
        try png.write(to: url)
    }
}
