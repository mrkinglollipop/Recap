import XCTest
import SwiftUI
@testable import Recap

/// "Before you see them": Today's Coming up carries a line from the last talk with someone invited.
/// Screens show the same sample event alone and with that line, folded and unfolded in light and dark mode.
final class BYS1RenderTests: XCTestCase {
    @MainActor func testComingUpWithAndWithoutLastTalk() async throws {
        let recaps = RecapSampleDay.conversations()
        let today = DayNavigation(conversations: recaps).today
        let restoreSidebar = LiveAccessibility.showSidebar()
        defer { restoreSidebar() }
        let en = Locale(identifier: "en_US")
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = .current
        let start = calendar.startOfDay(for: Date())
        func at(_ hours: Double) -> Date { start.addingTimeInterval(hours * 3600) }
        let now = at(9.5)
        let todayKey = DayLine.dayKey(for: now, timeZone: .current)
        let talk = DayPageContent.LastTalk(text: "Closing moved to Friday the 20th, $2,400 due at signing.", conversationID: 1, name: "Nora", when: "Nov 24")
        let long = DayPageContent.LastTalk(text: "Dan will send the footing photos before Thursday so the permit can go in.", conversationID: 2, name: "Dan", when: "Nov 21")
        for (stage, withTalks) in [("before", false), ("after", true)] {
            let events = [DayComingUp.Event(title: "Lunch with Nora", start: at(12), end: at(13), allDay: false, lastTalk: withTalks ? talk : nil),
                          DayComingUp.Event(title: "Deck call", start: at(15), end: at(15.5), allDay: false, lastTalk: withTalks ? long : nil),
                          DayComingUp.Event(title: "Dentist", start: at(16.5), end: at(17.5), allDay: false)]
            var content = DaySample.content(recaps, remember: true, now: now, locale: en)
            content.comingUp = DayComingUp.lines([], events: events, today: todayKey, now: now, timeZone: .current, locale: en)
            for (color, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
                let day = NavigationStack {
                    DayPageDetail(source: .sample(content, day: today), day: today, playback: nil, conversations: recaps, openRecap: { _ in })
                }
                try await capture(day, name: "\(stage)-folded-\(color)", size: CGSize(width: 466, height: 1080), width: .compact, scheme: scheme)
                try await capture(day, name: "\(stage)-unfolded-\(color)", size: CGSize(width: 951, height: 900), width: .regular, scheme: scheme)
            }
        }
    }

    @MainActor private func capture<V: View>(_ view: V, name: String, size: CGSize, width: UserInterfaceSizeClass, scheme: ColorScheme) async throws {
        LiveAccessibility.enable()
        let root = view.environment(\.dynamicTypeSize, .large).environment(\.horizontalSizeClass, width)
            .environment(\.locale, Locale(identifier: "en_US")).environment(\.colorScheme, scheme)
            .preferredColorScheme(scheme).frame(width: size.width, height: size.height)
        let host = UIHostingController(rootView: root); host.safeAreaRegions = []
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene); window.frame = CGRect(origin: .zero, size: size)
        window.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
        window.traitOverrides.horizontalSizeClass = width == .regular ? .regular : .compact
        let container = UIViewController(); window.rootViewController = container
        container.addChild(host); container.view.addSubview(host.view); host.didMove(toParent: container)
        host.view.autoresizingMask = []; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        host.view.frame = window.bounds; host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(700))
        host.view.frame = CGRect(origin: .zero, size: size); host.view.layoutIfNeeded()
        let nodes = LiveAccessibility.elements(in: host.view)
        XCTAssertTrue(nodes.contains { $0.label.hasPrefix("Coming up") }, "\(name) has no Coming up: \(nodes.map(\.label))")
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("build/BYS1-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var drawn = false
        let image = UIGraphicsImageRenderer(size: size).image { _ in drawn = host.view.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
        XCTAssertTrue(drawn)
        try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
    }
}
