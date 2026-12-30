import XCTest
import SwiftUI
@testable import Recap

/// CALU1: Today's Coming up, folded and unfolded in light and dark mode. On the same sample day,
/// "before" has only the commitment lines and "after" adds the calendar events.
final class CALU1RenderTests: XCTestCase {
    @MainActor func testComingUpWithCalendarEventsBeforeAndAfter() async throws {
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
        let tomorrowKey = DayLine.dayKey(daysBefore: -1, of: now, timeZone: .current)
        let saidAt = Int64(at(-14).timeIntervalSince1970 * 1000)
        let said = [DayComingUp.Said(text: "Send Dan the two footing photos", due: todayKey, direction: "i_owe", owner: nil, saidAt: saidAt, itemID: 1, uid: "u1"),
                    DayComingUp.Said(text: "Jen confirms the carpool schedule", due: tomorrowKey, direction: "they_owe", owner: "Jen", saidAt: saidAt, itemID: 2, uid: "u2")]
        let events = [DayComingUp.Event(title: "Dentist", start: at(14), end: at(15), allDay: false),
                      DayComingUp.Event(title: "Club science lab", start: at(37), end: at(39), allDay: false),
                      DayComingUp.Event(title: "Jordan's birthday", start: at(24), end: at(48), allDay: true)]
        for (stage, withEvents) in [("before", false), ("after", true)] {
            var content = DaySample.content(recaps, remember: true, now: now, locale: en)
            content.comingUp = DayComingUp.lines(said, events: withEvents ? events : [], today: todayKey, now: now, timeZone: .current, locale: en)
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
            .appendingPathComponent("build/CALU1-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var drawn = false
        let image = UIGraphicsImageRenderer(size: size).image { _ in drawn = host.view.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
        XCTAssertTrue(drawn)
        try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
    }
}
