import XCTest
import SwiftUI
import UIKit
@testable import Recap

/// HDR2: the Recaps header matches the reference layout (`docs/design/today-header/unf.png`, `a-rec.png`).
/// Folded: [pendant, ⋯] in the one header row, with no title (Bookmarked and Folders moved to the Files tab in Organize
/// part 1). Unfolded: the same group, led by the sidebar toggle. No "Recaps" title on any pose (the selected tab names it).
/// Without a paired pendant the pendant button is absent from both.
/// Renders folded and unfolded Home with no pendant, recording and paused; PNGs are kept as attachments.
@MainActor final class HDR2RenderTests: XCTestCase {
    private static let poses: [(String, CGSize, UserInterfaceSizeClass)] = [
        ("folded", CGSize(width: 466, height: 678), .compact),
        ("plain-iphone", CGSize(width: 402, height: 874), .compact),
        ("unfolded", CGSize(width: 951, height: 669), .regular)]

    private static func pendant(_ state: String) -> PendantStatusModel? {
        guard state != "none" else { return nil }
        let now = UInt64(Date().timeIntervalSince1970 * 1000)
        var model = PendantStatusModel(state: "Capturing", connected: true, battery: 82, lastPacket: now - 1_000,
                                       storageStatus: "Up to date", warning: nil, pause: .recording,
                                       pauseLength: .oneHour, pauseOutcome: nil, now: now)
        if state == "paused" { model.pause = .pausedUntilResumed }
        return model
    }

    func testHeaderRowMatchesTheMock() async throws {
        let restoreLaunch = LiveAccessibility.suspendSampleLaunchRequests()
        defer { restoreLaunch() }
        let restoreSidebar = LiveAccessibility.showSidebar()
        defer { restoreSidebar() }
        let database = try RecapDatabase(path: ":memory:")
        let collections = CollectionsModel(database: database)
        var cards = RecapSampleDay.conversations()
        cards[0].bookmarked = true
        let chipLabels = ["recording": "Pendant, recording", "paused": "Pendant, paused"]
        for (pose, size, widthClass) in Self.poses {
            for state in ["none", "recording", "paused"] {
                let root = RecapsList(conversations: cards, updatedAt: .now, playback: nil, sample: true,
                                      needsPairing: state == "none" ? true : nil, pendantPreview: Self.pendant(state),
                                      dayPage: DaySample.source(cards),
                                      hiddenCount: 27, allConversations: cards)
                    .environment(\.collections, collections)
                    .environment(\.scenePhase, .active)
                let name = "home-\(state)-\(pose)"
                try await capture(root, name: name, size: size, widthClass: widthClass) { nodes in
                    let tree = nodes.map { "\($0.description) \($0.object.accessibilityFrame)" }.joined(separator: "\n")
                    // One line, so CI logs that keep only "error:" lines still show the whole tree.
                    let message = "\(name): " + tree.replacingOccurrences(of: "\n", with: " | ")
                    // Organize part 1: Bookmarked and Folders live in the Files tab.
                    XCTAssertFalse(nodes.contains { $0.isButton && ["Bookmarked", "Collections", "Folders"].contains($0.label) }, message)
                    let more = try frame(of: "More", in: nodes, message)
                    let toggle = nodes.first { $0.isButton && $0.label == "Hide Sidebar" }?.object.accessibilityFrame
                    let chip = chipLabels[state].flatMap { label in nodes.first { $0.isButton && $0.label == label } }?.object.accessibilityFrame

                    // No "Recaps" title on any pose (the selected tab names the screen): the bar holds only its glass
                    // group, and the list's first day header starts below it, never under the glass (B9).
                    let listColumn = widthClass == .regular ? RecapsList.sidebarWidth + 1 : size.width
                    XCTAssertFalse(nodes.contains {
                        $0.label == "Recaps" && !$0.isButton && $0.object.accessibilityFrame.maxX <= listColumn
                    }, "no title: \(message)")
                    let today = try XCTUnwrap(nodes.first { $0.isButton && $0.isHeader && $0.label == "Today" }?.object.accessibilityFrame, message)
                    XCTAssertGreaterThanOrEqual(today.minY, more.maxY - 0.5, "the list starts under the bar: \(message)")

                    // The group: sidebar toggle (unfolded only), pendant (when there is one), then ⋯.
                    if widthClass == .regular {
                        XCTAssertNotNil(toggle, "unfolded, the sidebar toggle is in the header: \(message)")
                    } else {
                        XCTAssertNil(toggle, "folded, there is no sidebar toggle: \(message)")
                    }
                    if state == "none" {
                        XCTAssertNil(chip, message)
                        XCTAssertFalse(nodes.contains { $0.isButton && ($0.label.hasPrefix("Pendant") || $0.label == "Not paired") },
                                       "no pendant, no pendant button: \(message)")
                        XCTAssertTrue(nodes.contains { $0.label == "Pair your pendant to start recording" && $0.isButton }, message)
                    } else {
                        XCTAssertNotNil(chip, message)
                    }
                    let row = [toggle, chip, more].compactMap { $0 }
                    // One row, in the mock's order, inside the column the header belongs to (never the Duo side bar).
                    for (left, right) in zip(row, row.dropFirst()) {
                        XCTAssertLessThanOrEqual(left.maxX, right.minX + 0.5, message)
                    }
                    for item in row {
                        XCTAssertEqual(item.midY, more.midY, accuracy: 4, message)
                        XCTAssertLessThan(item.midY, 120, "in the header row at the top: \(message)")
                    }
                    let column = widthClass == .regular ? RecapsList.sidebarWidth + 1 : size.width
                    XCTAssertLessThanOrEqual(more.maxX, column, "the header stays in its own column: \(message)")
                }
            }
        }
    }

    private func frame(of label: String, in nodes: [LiveAccessibility.Node], _ message: String) throws -> CGRect {
        try XCTUnwrap(nodes.first { $0.isButton && $0.label == label }, "\(label): \(message)").object.accessibilityFrame
    }

    private func capture<V: View>(_ view: V, name: String, size: CGSize, widthClass: UserInterfaceSizeClass,
                                  check: ([LiveAccessibility.Node]) throws -> Void) async throws {
        LiveAccessibility.enable()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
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
        let nodes = LiveAccessibility.elements(in: host.view)
        var drawn = false
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            drawn = host.view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true)
        }
        XCTAssertTrue(drawn, name)
        let attachment = XCTAttachment(image: image)
        attachment.name = "hdr2-\(name)"; attachment.lifetime = .keepAlways
        add(attachment)
        let tree = XCTAttachment(string: nodes.map { "\($0.description) value=\($0.object.accessibilityValue ?? "") frame=\($0.object.accessibilityFrame)" }
            .joined(separator: "\n"))
        tree.name = "hdr2-\(name)-tree"; tree.lifetime = .keepAlways
        add(tree)
        try check(nodes)
    }
}
