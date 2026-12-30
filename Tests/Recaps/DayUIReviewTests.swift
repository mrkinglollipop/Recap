import XCTest
import SwiftUI
@testable import Recap

/// P17's rendered evidence: Home with the day line and the day page, folded (compact) and unfolded (regular),
/// from the DEBUG sample, saved under `build/p17-ui`, and the live accessibility tree of the same views (labels, traits,
/// order, buttons) against the mock, read from a hosted window (`LiveAccessibility`).
/// Native renders are review evidence, not a replacement for the device pass on the Duo simulator.
final class DayUIReviewTests: XCTestCase {
    private static let folded = CGSize(width: 466, height: 678)
    private static let unfolded = CGSize(width: 951, height: 669)

    /// Copied from PendantPauseUIReviewTests.capture, with a size class that is pinned twice: in the environment and on
    /// the window's traits, because a window on the Duo simulator can inherit regular width and render a folded screen two-pane.
    /// `inspect` runs on the hosting view while the window is up.
    @MainActor private func capture<V: View>(_ view: V, name: String, size: CGSize, sizeClass: UserInterfaceSizeClass,
                                             type: DynamicTypeSize = .large, inspect: ((UIView) -> Void)? = nil) async throws {
        let root = view.environment(\.dynamicTypeSize, type).environment(\.locale, Locale(identifier: "en_US"))
            .environment(\.horizontalSizeClass, sizeClass)
            .environment(\.colorScheme, .dark).preferredColorScheme(.dark).frame(width: size.width, height: size.height)
        let host = UIHostingController(rootView: root)
        host.safeAreaRegions = []
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene); window.frame = CGRect(origin: .zero, size: size)
        window.traitOverrides.horizontalSizeClass = sizeClass == .regular ? .regular : .compact
        let container = UIViewController()
        window.overrideUserInterfaceStyle = .dark
        window.rootViewController = container
        container.addChild(host); container.view.addSubview(host.view); host.didMove(toParent: container)
        host.view.autoresizingMask = []
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        host.view.frame = window.bounds; host.view.setNeedsLayout(); host.view.layoutIfNeeded()
        try await Task.sleep(nanoseconds: 500_000_000)
        host.view.frame = CGRect(origin: .zero, size: size); host.view.layoutIfNeeded()
        let renderer = UIGraphicsImageRenderer(size: size)
        var drawn = false
        let image = renderer.image { _ in drawn = host.view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true) }
        XCTAssertTrue(drawn, "The native view must render before its image is review evidence")
        let rootURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let folder = rootURL.appendingPathComponent("build/p17-ui")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
        inspect?(host.view)
    }

    /// The live accessibility tree of `view` hosted the way `capture` hosts it.
    @MainActor private func live<V: View>(_ view: V, size: CGSize, sizeClass: UserInterfaceSizeClass,
                                          type: DynamicTypeSize = .large) async throws -> [LiveAccessibility.Node] {
        let root = view.environment(\.dynamicTypeSize, type).environment(\.locale, Locale(identifier: "en_US"))
            .environment(\.horizontalSizeClass, sizeClass).environment(\.colorScheme, .dark).frame(width: size.width, height: size.height)
        return try await LiveAccessibility.host(root, size: size, sizeClass: sizeClass == .regular ? .regular : .compact) { LiveAccessibility.elements(in: $0) }
    }
    private static func forbidden(_ labels: [String]) -> [String] {
        labels.filter { $0.range(of: #"(?i)\b(follow-?ups?|needs you|open|done|due)\b"#, options: .regularExpression) != nil }
    }

    private var sample: [RecapConversation] { RecapSampleDay.conversations() }
    private var home: some View {
        RecapsList(conversations: sample, updatedAt: nil, playback: nil, sample: true, dayPage: DaySample.source(sample))
    }

    /// Catches a Home that loses its way to today's page, a Today header not exposed as a button, a folded header
    /// exposed as selected, and day totals back in the list (the day page's stat line is their one place). From the
    /// live tree.
    @MainActor func testRenderHomeFoldedOpensTodayFromItsHeader() async throws {
        try await capture(home, name: "home-folded", size: Self.folded, sizeClass: .compact)
        let text = try XCTUnwrap(DayLine.line(DaySample.counts(sample)))
        XCTAssertEqual(text, "Today · 4 conversations · 51\u{00A0}min")
        let nodes = try await live(home, size: Self.folded, sizeClass: .compact)
        XCTAssertEqual(nodes.filter { $0.label == "Today" && $0.isHeader }.count, 1)
        let today = try XCTUnwrap(nodes.first { $0.label == "Today" && $0.isHeader }, "\(nodes)")
        XCTAssertTrue(today.isButton); XCTAssertFalse(today.isSelected, "folded, the list marks nothing")
        let counts = try XCTUnwrap(DaySample.counts(sample)).text
        XCTAssertFalse(nodes.contains { $0.label.contains(counts) || $0.label == text }, "no totals in the list: \(nodes)")
        XCTAssertEqual(Self.forbidden([today.label, today.object.accessibilityValue ?? ""]), [])
    }
    /// Catches a page whose header, paragraph, sections or lines are missing or out of order, a title or section not
    /// exposed as a header, a line without exactly one play button, and follow-ups or status words on the page.
    @MainActor func testRenderDayPageFolded() async throws {
        let content = DaySample.content(sample)
        try await capture(DayPage(content: content, playback: nil), name: "day-folded", size: Self.folded, sizeClass: .compact)
        let nodes = try await live(DayPage(content: content, playback: nil), size: Self.folded, sizeClass: .compact)
        checkPage(nodes, content: content)
    }
    /// Catches a page that drops the line saying when the summary is written before the first rollup, or draws a section
    /// or play button then.
    @MainActor func testRenderDayPageNotWrittenYet() async throws {
        let content = DaySample.content(sample, written: false)
        XCTAssertNil(content.paragraph)
        try await capture(DayPage(content: content, playback: nil), name: "day-not-written", size: Self.folded, sizeClass: .compact)
        let nodes = try await live(DayPage(content: content, playback: nil), size: Self.folded, sizeClass: .compact)
        XCTAssertEqual(nodes.map(\.label), header(content) + [DayPageElement.pendingText])
        XCTAssertEqual(nodes.filter(\.isButton).map(\.label), [])
    }
    /// Catches an unfolded line not exposed as selected beside today's open page, a missing return control,
    /// and a detail column without the page.
    @MainActor func testRenderUnfoldedWithTheDayPageInTheDetailColumn() async throws {
        UserDefaults.standard.set(true, forKey: "RecapSampleOpenDay")
        defer { UserDefaults.standard.removeObject(forKey: "RecapSampleOpenDay") }
        try await capture(home, name: "unfolded-day", size: Self.unfolded, sizeClass: .regular)
        let nodes = try await live(home, size: Self.unfolded, sizeClass: .regular)
        // Part 1 replaced the day line with the day header: Today's header is the button, marked beside its open page.
        let today = try XCTUnwrap(nodes.first { $0.label == "Today" && $0.isHeader && $0.isButton }, "the header is in the tree: \(nodes)")
        XCTAssertTrue(today.isSelected, "beside today's open page")
        // HOM3: unfolded the list stays beside the page, with Today selected, so there is no extra return control.
        XCTAssertFalse(nodes.contains { $0.label == "Back to Recaps" && $0.isButton })
        let content = DaySample.content(sample)
        XCTAssertTrue(nodes.contains { $0.label == content.paragraph }, "the page fills the detail column")
        XCTAssertEqual(nodes.filter { $0.label.hasPrefix(DayPageElement.playLabel) && $0.isButton }.count, 5)
        XCTAssertFalse(DayHeading.isLineSelected(sizeClass: .regular, dayOpen: "1999-01-01", todayKey: DaySample.source(sample).todayKey))
    }
    /// Catches a page that loses a line or a play button when it stacks at the largest text size.
    @MainActor func testRenderFoldedPageAndHomeAtAccessibility5() async throws {
        let content = DaySample.content(sample)
        try await capture(DayPage(content: content, playback: nil), name: "day-AX5", size: Self.folded, sizeClass: .compact, type: .accessibility5)
        try await capture(home, name: "home-AX5", size: Self.folded, sizeClass: .compact, type: .accessibility5)
        checkPage(try await live(DayPage(content: content, playback: nil), size: Self.folded, sizeClass: .compact, type: .accessibility5), content: content)
    }
    /// Catches a line with no moment still showing a play button.
    @MainActor func testALineWithoutAMomentHasNoPlayButton() async throws {
        let moment = RollupStore.Anchor(segmentID: 1, startTime: 0, endTime: 1)
        let content = DayPageContent(title: "Today", meta: "Wed, Nov 11 · 1 conversation · 1 min", paragraph: "p", sections: [
            DayPageContent.Section(title: "Deck", lines: [DayPageContent.Line(text: "Has one", moment: moment), DayPageContent.Line(text: "Lost its items", moment: nil)])])
        try await capture(DayPage(content: content, playback: nil), name: "day-no-moment", size: Self.folded, sizeClass: .compact)
        let nodes = try await live(DayPage(content: content, playback: nil), size: Self.folded, sizeClass: .compact)
        let played = content.sections[0].lines[0]
        XCTAssertEqual(nodes.map(\.label), ["Today", "p", "Deck", "Has one", DayPageElement.playLabel(played), "Lost its items"])
    }

    /// What VoiceOver reads before the day sentence: the title, the date under it, and the one stat line.
    private func header(_ content: DayPageContent) -> [String] {
        var labels = ["Today"]
        if !content.date.isEmpty { labels.append(content.date) }
        let stats = DayStatLine.make(counts: content.counts, soFar: false, sleep: nil, day: nil)
        if !stats.isEmpty { labels.append(stats.spoken) }
        return labels
    }

    /// The page content, element by element, as VoiceOver reads it: the header and stat line, the paragraph, then each
    /// section's title and its lines, each line followed by its one play button. Headers and buttons by trait.
    private func checkPage(_ nodes: [LiveAccessibility.Node], content: DayPageContent, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(content.sections.flatMap(\.lines).count, 5, file: file, line: line)
        XCTAssertEqual(content.counts?.conversations, 4, file: file, line: line)
        var expected = header(content) + [content.paragraph ?? "<none>"]
        for section in content.sections {
            expected.append(section.title)
            for row in section.lines { expected += [row.text, DayPageElement.playLabel(row)] }
        }
        XCTAssertEqual(nodes.map(\.label), expected, file: file, line: line)
        XCTAssertEqual(nodes.filter(\.isHeader).map(\.label), ["Today", "Deck", "Club", "Garden"], file: file, line: line)
        XCTAssertEqual(nodes.filter(\.isButton).map(\.label), content.sections.flatMap(\.lines).map { DayPageElement.playLabel($0) },
                       file: file, line: line)
        XCTAssertEqual(Self.forbidden(nodes.map(\.label)), [], file: file, line: line)
    }
}
