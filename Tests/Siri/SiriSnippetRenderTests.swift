import XCTest
import SwiftUI
@testable import Recap

/// Fixture host on the oracle's pinned simulator; no Siri chrome or mock outline is rendered.
final class SiriSnippetRenderTests: XCTestCase {
    private var day: SiriDayRecap {
        let page = DayPageContent(title: "Today", meta: "", paragraph: "A quiet morning at home, then the deck call. You chose cedar and owe Mike photos. Lunch with Dana was mostly the club schedule.", sections: [
            .init(title: "Deck", lines: [.init(text: "Going with cedar boards.", moment: nil), .init(text: "This second line must not appear.", moment: nil)]),
            .init(title: "Club", lines: [.init(text: "Dana takes Thursdays from March.", moment: nil)]),
            .init(title: "Not shown", lines: [.init(text: "A third section must not appear.", moment: nil)])])
        return SiriDayRecap(day: "2026-11-12", header: "Today · 5 conversations · 59min · 4 places", page: page)
    }
    private var promised: SiriPromised {
        let words = ["Send the club schedule", "Call about the field trip by Friday", "Bring the folding tables"]
        let titles = ["Lunch at Rosie's", "Phone call", "Market lot"]
        let weekdays = ["Tue", "Mon", "Nov 2"]
        return SiriPromised(title: "Dana", rows: words.indices.map { index in
            SiriFollowUp(entity: FollowUpEntity(id: "fixture-\(index)", words: words[index], person: "Dana", day: "2026-11-12", saidDate: ""),
                         conversationID: "\(index)", conversationTitle: titles[index], weekday: weekdays[index], anchor: nil)
        }, emptyDialog: "No follow-ups for Dana.")
    }

    @MainActor private func capture<V: View>(_ view: V, name: String, size: CGSize, scheme: ColorScheme,
                                             type: DynamicTypeSize = .large) async throws -> [LiveAccessibility.Node] {
        LiveAccessibility.enable()
        let root = VStack(spacing: 0) {
            Spacer(minLength: 0)
            view.padding(.horizontal, 16)
                .padding(.bottom, size.height > 700 ? 88 : 70)
        }.frame(width: size.width, height: size.height)
            .background(Color(uiColor: .systemGroupedBackground))
            .environment(\.colorScheme, scheme).preferredColorScheme(scheme)
            .environment(\.dynamicTypeSize, type).environment(\.horizontalSizeClass, .compact)
            .environment(\.locale, Locale(identifier: "en_US"))
        let host = UIHostingController(rootView: root); host.safeAreaRegions = []
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene); window.frame = CGRect(origin: .zero, size: size)
        window.traitOverrides.horizontalSizeClass = .compact
        window.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
        let container = UIViewController(); window.rootViewController = container
        container.addChild(host); container.view.addSubview(host.view); host.didMove(toParent: container)
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        host.view.frame = CGRect(origin: .zero, size: size); host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(500))
        host.view.frame = CGRect(origin: .zero, size: size); host.view.layoutIfNeeded()
        let format = UIGraphicsImageRendererFormat(); format.scale = 2
        var drawn = false
        let image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            drawn = host.view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true)
        }
        XCTAssertTrue(drawn)
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("SIRI3-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
        return LiveAccessibility.elements(in: host.view)
    }

    @MainActor func testRenderEightApprovedSnippetVariants() async throws {
        for (device, size) in [("promax", CGSize(width: 440, height: 956)), ("folded", CGSize(width: 466, height: 678))] {
            for (mode, scheme) in [("light", ColorScheme.light), ("dark", ColorScheme.dark)] {
                let dayNodes = try await capture(DayRecapSnippet(answer: day), name: "day-\(device)-\(mode)", size: size, scheme: scheme)
                let labels = dayNodes.map(\.label).joined(separator: "\n")
                XCTAssertTrue(labels.contains(day.header))
                XCTAssertTrue(labels.contains(day.page.paragraph!))
                XCTAssertTrue(labels.contains("Going with cedar boards."))
                XCTAssertTrue(labels.contains("Dana takes Thursdays from March."))
                XCTAssertFalse(labels.contains("second line must not appear"))
                XCTAssertFalse(labels.contains("third section must not appear"))
                let promiseNodes = try await capture(PromisedSnippet(answer: promised), name: "promised-\(device)-\(mode)", size: size, scheme: scheme)
                let promiseLabels = promiseNodes.map(\.label).joined(separator: "\n")
                XCTAssertTrue(promiseLabels.contains("Dana"))
                for row in promised.rows { XCTAssertTrue(promiseLabels.contains(row.entity.words)); XCTAssertTrue(promiseLabels.contains(row.meta)) }
            }
        }
    }

    @MainActor func testMissingRollupRendersHeaderOnlyAndLargeTypeKeepsStoredWords() async throws {
        let missing = SiriDayRecap(day: day.day, header: day.header, page: DayPageContent(title: "Today", meta: "", paragraph: nil, sections: []))
        let nodes = try await LiveAccessibility.host(DayRecapSnippet(answer: missing), size: CGSize(width: 466, height: 678), sizeClass: .compact) {
            LiveAccessibility.elements(in: $0)
        }
        XCTAssertEqual(nodes.map(\.label).joined(separator: "\n"), day.header)
        let large = DayRecapSnippet(answer: day).environment(\.dynamicTypeSize, .accessibility3)
        let largeNodes = try await LiveAccessibility.host(large, size: CGSize(width: 466, height: 1200), sizeClass: .compact) { LiveAccessibility.elements(in: $0) }
        XCTAssertTrue(largeNodes.map(\.label).joined(separator: "\n").contains(day.page.paragraph!))
    }
}
