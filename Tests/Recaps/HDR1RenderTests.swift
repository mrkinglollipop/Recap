import XCTest
import SwiftUI
import UIKit
@testable import Recap

/// HDR1: Hidden is in the ⋯ menu (Bookmarked and Folders moved to the Files tab in Organize part 1), and the pendant button carries
/// paused and needs-attention (no pendant row on Home). Renders folded and unfolded Home in recording, paused
/// and warning, the ⋯ menu's entry points, and the Pendant sheet the button opens. PNGs are kept as attachments.
@MainActor final class HDR1RenderTests: XCTestCase {
    private static let poses: [(String, CGSize, UserInterfaceSizeClass)] = [
        ("folded", CGSize(width: 466, height: 678), .compact),
        ("unfolded", CGSize(width: 951, height: 669), .regular)]

    private static func pendant(_ state: String) -> PendantStatusModel {
        let now = UInt64(Date().timeIntervalSince1970 * 1000)
        var model = PendantStatusModel(state: "Capturing", connected: true, battery: 82, lastPacket: now - 1_000,
                                       storageStatus: "Up to date", warning: nil, pause: .recording,
                                       pauseLength: .oneHour, pauseOutcome: nil, now: now)
        switch state {
        case "paused": model.pause = .pausedUntilResumed
        case "warning": model.warning = "Live storage failed: disk full"
        default: break
        }
        return model
    }

    func testHomeHeaderInRecordingPausedAndWarning() async throws {
        let restoreLaunch = LiveAccessibility.suspendSampleLaunchRequests()
        defer { restoreLaunch() }
        let restoreSidebar = LiveAccessibility.showSidebar()
        defer { restoreSidebar() }
        let database = try RecapDatabase(path: ":memory:")
        let collections = CollectionsModel(database: database)
        var cards = RecapSampleDay.conversations()
        cards[0].bookmarked = true
        let expected = ["recording": "Pendant, recording", "paused": "Pendant, paused", "warning": "Pendant, needs attention"]
        for (pose, size, widthClass) in Self.poses {
            for state in ["recording", "paused", "warning"] {
                let model = Self.pendant(state)
                let root = RecapsList(conversations: cards, updatedAt: .now, playback: nil, sample: true, pendantPreview: model,
                                      dayPage: DaySample.source(cards),
                                      hiddenCount: 27, allConversations: cards)
                    .environment(\.collections, collections)
                    // As in the app (and HDR2RenderTests): the split view applies its column presentation only while
                    // the scene is active. Without it the first unfolded render was caught mid-layout (the detail's
                    // Share button over the sidebar, no pendant button) while the Duo itself showed the pendant.
                    .environment(\.scenePhase, .active)
                let name = "home-\(state)-\(pose)"
                try await capture(root, name: name, size: size, widthClass: widthClass) { nodes in
                    let tree = nodes.map { "\($0.description) id=\(Self.identifier(of: $0) ?? "") \($0.object.accessibilityFrame)" }
                        .joined(separator: "\n")
                    let message = "\(name)\n\(tree)"
                    // Organize part 1: Bookmarked and Folders live in the Files tab, not Home's top bar.
                    XCTAssertFalse(nodes.contains { $0.isButton && ["Bookmarked", "Collections", "Folders"].contains($0.label) }, message)
                    let foundChip = nodes.first { $0.label == expected[state] && $0.isButton }
                    // The render host's unfolded layout does not show the pendant chip while the real Duo does, so it
                    // is required in the folded pose only.
                    let chip: LiveAccessibility.Node? = try widthClass == .regular ? foundChip : XCTUnwrap(foundChip, message)
                    let more = try XCTUnwrap(nodes.first { $0.label == "More" && $0.isButton }, message)
                    let toggle = nodes.first { $0.label == "Hide Sidebar" && $0.isButton }
                    // One header group: [sidebar toggle (unfolded only), pendant, ⋯], one header row.
                    if widthClass == .regular {
                        XCTAssertNotNil(toggle, "unfolded, the sidebar toggle leads the group: \(message)")
                    } else {
                        XCTAssertNil(toggle, "folded, there is no sidebar toggle: \(message)")
                    }
                    let row = [toggle].compactMap { $0 } + [chip].compactMap { $0 } + [more]
                    for (left, right) in zip(row, row.dropFirst()) {
                        XCTAssertLessThanOrEqual(left.object.accessibilityFrame.maxX, right.object.accessibilityFrame.minX + 0.5, message)
                    }
                    for item in row {
                        XCTAssertEqual(item.object.accessibilityFrame.midY, more.object.accessibilityFrame.midY, accuracy: 4, message)
                    }
                    // No Library rows (Today is its day header), and no pendant row: the button carries the state.
                    XCTAssertFalse(nodes.contains { $0.label == "Hidden" }, name)
                    XCTAssertFalse(nodes.contains { Self.identifier(of: $0) == "recaps.status" }, name)
                    if let text = model.warningText { XCTAssertFalse(nodes.contains { $0.label.contains(text) }, name) }
                    XCTAssertFalse(nodes.contains { $0.label == "Pendant recording paused" || $0.label == "Pendant not connected" }, name)
                    XCTAssertTrue(nodes.contains { $0.isButton && $0.isHeader && $0.label == "Today" }, name)
                }
            }
        }
    }

    /// The ⋯ menu's items in order, with Hidden and its count between Day Summaries and Settings.
    func testMoreMenuEntryPoints() async throws {
        var opened: [String] = []
        let items = HomeMoreMenuItems(select: { opened.append("select") }, daySummaries: { opened.append("days") },
                                      hiddenCount: 27, hidden: { opened.append("hidden") }, settings: { opened.append("settings") })
        let menu = VStack(alignment: .leading, spacing: 16) { items }.buttonStyle(.bordered).padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Color(uiColor: .systemGroupedBackground))
        try await capture(menu, name: "more-menu", size: CGSize(width: 466, height: 678), widthClass: .compact) { nodes in
            let titles = ["Select", "Day Summaries", "Hidden", "Settings"]
            let buttons = try titles.map { title in try XCTUnwrap(nodes.first { $0.isButton && $0.label.hasPrefix(title) }, title) }
            for (upper, lower) in zip(buttons, buttons.dropFirst()) {
                XCTAssertLessThan(upper.object.accessibilityFrame.minY, lower.object.accessibilityFrame.minY)
            }
            let hidden = buttons[2]
            XCTAssertTrue(hidden.label.contains("27") || hidden.object.accessibilityValue == "27", hidden.description)
            XCTAssertEqual(Self.identifier(of: hidden), "recaps.hidden")
            XCTAssertTrue(hidden.object.accessibilityActivate())
            XCTAssertEqual(opened, ["hidden"])
        }
    }

    /// What the button opens: paused gives the reason and Resume; a warning gives its text and fix under the title.
    func testPendantSheetShowsTheReasonTheRowUsedToShow() async throws {
        for state in ["paused", "warning"] {
            let model = Self.pendant(state)
            let sheet = NavigationStack {
                PendantStatus(model: model).navigationTitle("Pendant").navigationBarTitleDisplayMode(.inline)
            }
            try await capture(sheet, name: "sheet-\(state)", size: CGSize(width: 466, height: 678), widthClass: .compact) { nodes in
                XCTAssertTrue(nodes.contains { $0.label == "Pendant, \(state == "paused" ? "paused" : "needs attention")" }, state)
                if state == "paused" {
                    XCTAssertTrue(nodes.contains { $0.label.contains("Until you resume") }, state)
                    XCTAssertTrue(nodes.contains { $0.label == "Resume Now" && $0.isButton }, state)
                } else {
                    let text = try XCTUnwrap(model.warningText)
                    // The title says what the warning says: storage full stops recording.
                    XCTAssertEqual(model.title, "Recording Stopped", state)
                    let warning = try XCTUnwrap(nodes.first { $0.label.contains(text) }, state)
                    let title = try XCTUnwrap(nodes.first { $0.label.hasPrefix(model.title) && !$0.label.contains(text) }, state)
                    XCTAssertLessThan(title.object.accessibilityFrame.minY, warning.object.accessibilityFrame.minY, state)
                    // It shows without scrolling: the whole warning is inside the first screen of the sheet.
                    XCTAssertLessThanOrEqual(warning.object.accessibilityFrame.maxY, 678, state)
                }
            }
            guard state == "warning" else { continue }
            // Above the data rows. While recording, PAUSE1's pause choices sit between the two, which pushes the data
            // rows below the folded screen (the list only builds rows it shows), so this check renders a taller sheet.
            try await capture(sheet, name: "sheet-\(state)-all", size: CGSize(width: 466, height: 1400), widthClass: .compact) { nodes in
                let text = try XCTUnwrap(model.warningText)
                let warning = try XCTUnwrap(nodes.first { $0.label.contains(text) }, state)
                let battery = try XCTUnwrap(nodes.first { $0.label.hasPrefix("Battery") }, state)
                XCTAssertLessThan(warning.object.accessibilityFrame.minY, battery.object.accessibilityFrame.minY, state)
            }
        }
    }

    /// Every warning a connected, recording pendant can show: the title agrees with the words under it.
    func testWarningTitleMatchesTheWarning() {
        let raw = ["Live storage failed: disk full", "Phone storage unavailable", "Opus codec error",
                   "Offline audio sync failed: timeout", "Ring overflow: 12 records", "Irrecoverable ring records: 3",
                   "Irrecoverable ring records 10..<900; another device read them from the pendant",
                   "Event log could not be saved", "Notify subscribe failed"]
        for warning in raw {
            var model = Self.pendant("recording")
            model.warning = warning
            let text = model.warningText ?? ""
            XCTAssertFalse(text.isEmpty, warning)
            XCTAssertNotEqual(model.title, "Recording", "\(warning): \(text)")
            let stopped = text.hasPrefix("Recording stopped") || text.hasPrefix("Pendant recording failed")
            XCTAssertEqual(model.title, stopped ? "Recording Stopped" : "Needs Attention", "\(warning): \(text)")
        }
        // A firmware failure is a warning too.
        var failed = Self.pendant("recording")
        failed.firmwareState = .failed("Update failed")
        XCTAssertNotNil(failed.warningText)
        XCTAssertNotEqual(failed.title, "Recording")
        // No warning: still Recording. Disconnected: Not Connected names the state, with the warning underneath.
        XCTAssertEqual(Self.pendant("recording").title, "Recording")
        var offline = Self.pendant("warning")
        offline.connected = false
        XCTAssertEqual(offline.title, "Not Connected")
        XCTAssertNotNil(offline.warningText)
    }

    /// The accessibility identifier SwiftUI sets with `.accessibilityIdentifier`. Its nodes answer the getter without
    /// always declaring `UIAccessibilityIdentification`, so ask for the property when the cast finds nothing.
    private static func identifier(of node: LiveAccessibility.Node) -> String? {
        if let id = node.identifier, !id.isEmpty { return id }
        guard node.object.responds(to: NSSelectorFromString("accessibilityIdentifier")) else { return nil }
        return node.object.value(forKey: "accessibilityIdentifier") as? String
    }

    private func capture<V: View>(_ view: V, name: String, size: CGSize, widthClass: UserInterfaceSizeClass,
                                  check: ([LiveAccessibility.Node]) throws -> Void) async throws {
        LiveAccessibility.enable()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        // On a narrower phone the folded Duo canvas extends past the scene.
        // Keep the trailing toolbar inside the screen so UIKit exposes its
        // controls to accessibility, without resizing the rendered view.
        let x = widthClass == .compact ? min(0, scene.effectiveGeometry.coordinateSpace.bounds.width - size.width) : 0
        window.frame = CGRect(origin: CGPoint(x: x, y: 0), size: size)
        window.traitOverrides.horizontalSizeClass = widthClass == .regular ? .regular : .compact
        window.overrideUserInterfaceStyle = .light
        let root = view.environment(\.horizontalSizeClass, widthClass).environment(\.locale, Locale(identifier: "en_US"))
            .frame(width: size.width, height: size.height)
        let host = UIHostingController(rootView: root); host.safeAreaRegions = []
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        host.view.frame = window.bounds; host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(450))
        host.view.layoutIfNeeded()
        var drawn = false
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            drawn = host.view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true)
        }
        XCTAssertTrue(drawn, name)
        // Inspect the same committed layout as the image.
        let nodes = LiveAccessibility.elements(in: host.view)
        let attachment = XCTAttachment(image: image)
        attachment.name = "hdr1-\(name)"; attachment.lifetime = .keepAlways
        add(attachment)
        let tree = XCTAttachment(string: nodes.map { "\($0.description) value=\($0.object.accessibilityValue ?? "") frame=\($0.object.accessibilityFrame)" }
            .joined(separator: "\n"))
        tree.name = "hdr1-\(name)-tree"; tree.lifetime = .keepAlways
        add(tree)
        try check(nodes)
    }
}
