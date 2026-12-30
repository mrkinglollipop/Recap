import XCTest
import SwiftUI
@testable import Recap

final class DNAV2RenderTests: XCTestCase {
    @MainActor func testNavigationHomeUnwrittenAndCalendarRenderMatrix() async throws {
        let recaps = RecapSampleDay.conversations()
        let index = DayNavigation(conversations: recaps)
        let today = index.today
        let previous = try XCTUnwrap(index.previous(today))
        for (pose, size, width) in [("compact", CGSize(width: 466, height: 678), UserInterfaceSizeClass.compact),
                                   ("expanded", CGSize(width: 951, height: 669), .regular)] {
            for (text, type) in [("default", DynamicTypeSize.large), ("AX5", .accessibility5)] {
                for (color, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
                    let suffix = "\(pose)-\(text)-\(color)"
                    let day = NavigationStack {
                        DayPageDetail(source: DaySample.source(recaps), day: today, playback: nil, conversations: recaps, openRecap: { _ in })
                    }
                    try await capture(day, name: "day-" + suffix, size: size, width: width, type: type, scheme: scheme,
                                      required: ["Previous day, ", "Next day", index.spokenDate(today)])
                    let unwritten = NavigationStack {
                        DayPageDetail(source: DaySample.source(recaps), day: previous, playback: nil, conversations: recaps, openRecap: { _ in })
                    }
                    try await capture(unwritten, name: "unwritten-" + suffix, size: size, width: width, type: type, scheme: scheme,
                                      // Folded the page ends with the day's conversations; unfolded the list beside it has them.
                                      // #343: the row is titled "New conversation" and its spoken state is "Writing recap".
                                      required: width == .regular ? [DayPageElement.pendingText] : [DayPageElement.pendingText, "Writing recap"])
                    let home = RecapsList(conversations: recaps, updatedAt: nil, playback: nil, sample: true,
                                          dayPage: DaySample.source(recaps))
                    try await capture(home, name: "home-" + suffix, size: size, width: width, type: type, scheme: scheme,
                                      required: ["More", "Today"])
                    let calendar = NavigationStack {
                        ScrollView {
                            VStack(alignment: .leading, spacing: RecapSpacing.large) {
                                Text("Dots mark days with recordings.")
                                RecordingDayCalendar(index: index, selected: today, select: { _ in }).frame(minHeight: 380)
                            }.padding(RecapSpacing.large)
                        }.navigationTitle("Choose a day").navigationBarTitleDisplayMode(.inline)
                    }
                    try await capture(calendar, name: "picker-" + suffix, size: size, width: width, type: type, scheme: scheme,
                                      required: ["Choose a day"])
                }
            }
        }
    }

    @MainActor func testCalendarOnlyAllowsMarkedDaysAndDeliversSelection() {
        let index = DayNavigation(conversations: RecapSampleDay.conversations())
        var selected: String?
        let picker = RecordingDayCalendar(index: index, selected: index.today) { selected = $0 }
        let coordinator = picker.makeCoordinator()
        let selection = UICalendarSelectionSingleDate(delegate: coordinator)
        let date = RollupScopes.date(index.today, timeZone: .current)!
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = .current
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        XCTAssertTrue(coordinator.dateSelection(selection, canSelectDate: components))
        XCTAssertNotNil(coordinator.calendarView(UICalendarView(), decorationFor: components))
        coordinator.dateSelection(selection, didSelectDate: components)
        XCTAssertEqual(selected, index.today)
        let gap = calendar.dateComponents([.year, .month, .day], from: calendar.date(byAdding: .day, value: -10, to: date)!)
        XCTAssertFalse(coordinator.dateSelection(selection, canSelectDate: gap))
        XCTAssertNil(coordinator.calendarView(UICalendarView(), decorationFor: gap))
        selected = nil
        coordinator.dateSelection(selection, didSelectDate: gap)
        XCTAssertNil(selected)
    }

    @MainActor private func capture<V: View>(_ view: V, name: String, size: CGSize, width: UserInterfaceSizeClass,
                                             type: DynamicTypeSize, scheme: ColorScheme, required: [String]) async throws {
        LiveAccessibility.enable()
        let root = view.environment(\.dynamicTypeSize, type).environment(\.horizontalSizeClass, width)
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
        try await Task.sleep(for: .milliseconds(500))
        host.view.frame = CGRect(origin: .zero, size: size); host.view.layoutIfNeeded()
        let nodes = LiveAccessibility.elements(in: host.view)
        for word in required { XCTAssertTrue(nodes.contains { $0.label.contains(word) }, "\(name) missing \(word): \(nodes)") }
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("DNAV2-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var drawn = false
        let image = UIGraphicsImageRenderer(size: size).image { _ in drawn = host.view.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
        XCTAssertTrue(drawn)
        try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
        let tree: [[String: Any]] = nodes.map {
            let frame = $0.object.accessibilityFrame
            return ["label": $0.label, "button": $0.isButton, "header": $0.isHeader,
                    "x": frame.minX, "y": frame.minY, "width": frame.width, "height": frame.height]
        }
        try JSONSerialization.data(withJSONObject: LiveAccessibility.jsonSafe(tree), options: [.prettyPrinted, .sortedKeys]).write(to: folder.appendingPathComponent(name + ".json"))
    }
}
