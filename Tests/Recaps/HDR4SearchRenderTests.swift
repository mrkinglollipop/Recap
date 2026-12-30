import XCTest
import SwiftUI
import UIKit
@testable import Recap

/// HDR4 addendum (`docs/handoff/briefs/hdr4-search.md`): Home's system search is reachable on every pose. On a plain
/// iPhone it is the search item in the bottom bar (where the round search button was before HDR1), with Ask a top-bar
/// item since the home refinement (D3); unfolded it is in the sidebar column. Compact on iPhone Duo (the CI simulator, folded or at a plain-iPhone
/// window size) the system's vertical side column holds the tab bar and the search item. Home is hosted the way AskRoot hosts it (inside the app's
/// TabView, with an Ask coordinator, so the spark fills the bottom bar as it does in the app). The older
/// `T2UIReviewTests` render had no coordinator, so its bottom bar never held the spark and it could not see this.
@MainActor final class HDR4SearchRenderTests: XCTestCase {
    private static let poses: [(String, CGSize, UIUserInterfaceSizeClass)] = [
        ("folded", CGSize(width: 466, height: 678), .compact),
        ("plain-iphone", CGSize(width: 402, height: 874), .compact),
        ("unfolded", CGSize(width: 951, height: 669), .regular)]

    func testHomeSearchEntryOnEveryPose() async throws {
        let restoreLaunch = LiveAccessibility.suspendSampleLaunchRequests()
        defer { restoreLaunch() }
        let restoreSidebar = LiveAccessibility.showSidebar()
        defer { restoreSidebar() }
        let suite = "hdr4.search." + UUID().uuidString
        let defaults = try XCTUnwrap(AccountSettings(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let coordinator = AskCoordinator(database: nil, service: nil,
                                         choices: AskModelSettings(defaults: defaults, keys: AskToolFixture.Keys()))
        let sample = RecapSampleDay.conversations()
        for (pose, size, widthClass) in Self.poses {
            let home = TabView {
                Tab("Recaps", systemImage: "waveform") {
                    RecapsList(conversations: sample, updatedAt: nil, playback: nil, sample: true,
                               dayPage: DaySample.source(sample))
                        .environment(\.horizontalSizeClass, widthClass == .regular ? UserInterfaceSizeClass.regular : .compact)
                }
                Tab("People", systemImage: "person.2") { Text("People") }
            }
                .environment(\.askCoordinator, coordinator)
                .environment(\.locale, Locale(identifier: "en_US"))
            try await LiveAccessibility.host(home, size: size, sizeClass: widthClass) { view in
                try await Task.sleep(for: .milliseconds(500))
                view.layoutIfNeeded()
                let nodes = LiveAccessibility.elements(in: view)
                let tree = nodes.map { "\($0.description) \($0.object.accessibilityFrame)" }.joined(separator: "\n")
                attach(view, tree: tree, name: "hdr4-search-\(pose)")
                // One line, so CI logs that keep only "error:" lines still show the whole tree.
                let message = "\(pose): " + tree.replacingOccurrences(of: "\n", with: " | ")
                let window = try XCTUnwrap(view.window)

                let search = try XCTUnwrap(nodes.first { $0.label == "Search" || $0.label == "Search recaps" },
                                           "Home has a search field or Search button: \(message)")
                let searchFrame = search.object.accessibilityFrame
                XCTAssertFalse(searchFrame.isEmpty, message)
                XCTAssertTrue(window.bounds.contains(searchFrame), "search is on screen: \(message)")
                // No header icon was dropped to make room.
                for label in ["More"] {
                    XCTAssertTrue(nodes.contains { $0.isButton && $0.label == label }, "\(label) is still in the header: \(message)")
                }
                if widthClass == .regular {
                    XCTAssertLessThanOrEqual(searchFrame.maxX, RecapsList.sidebarWidth + 1,
                                             "unfolded search belongs to the sidebar column: \(message)")
                } else {
                    let spark = try XCTUnwrap(nodes.first { $0.label == "New question" }, "the Ask spark stays: \(message)")
                    let sparkFrame = spark.object.accessibilityFrame
                    let tab = try XCTUnwrap(nodes.first { $0.isButton && $0.label == "People" }, "the tab bar: \(message)").object.accessibilityFrame
                    if tab.minX > window.bounds.midX {
                        // iPhone Duo (the CI simulator, at any window width): the system puts the tab bar and the
                        // system search item in the vertical side column, beside the content
                        // (docs/design/hig-mocks/NOTES.md: "Folded: a search item in the ... side column").
                        XCTAssertGreaterThanOrEqual(searchFrame.minX, tab.minX - 12, "search is in the side column: \(message)")
                        XCTAssertLessThanOrEqual(searchFrame.maxX, tab.maxX + 12, "search is in the side column: \(message)")
                    } else {
                        // A plain iPhone: search keeps the bottom bar.
                        XCTAssertGreaterThan(searchFrame.midY, window.bounds.midY, "search is in the bottom bar: \(message)")
                    }
                    // Home refinement D3: Ask is a top-bar item (the Duo's side column, at its top), never a bottom-bar
                    // button floating over the rows.
                    XCTAssertTrue(window.bounds.contains(sparkFrame), "Ask is on screen: \(message)")
                    XCTAssertLessThan(sparkFrame.midY, window.bounds.midY, "Ask sits at the top: \(message)")
                }
            }
        }
    }

    /// PROMAX1: on a regular iPhone (17 Pro Max) the tab bar runs along the bottom and takes the bottom bar's row
    /// (`controlsAboveTabBar`, set by AskRoot from the measured tab bar). Home's search is then the system search field
    /// at the top of the list. The navigation-bar drawer never showed there (Home's list sits in a NavigationStack in
    /// the split view's sidebar column), so this checks for a real search field on screen, above the tab bar.
    func testHomeSearchFieldAtTopAboveBottomTabBar() async throws {
        let restoreLaunch = LiveAccessibility.suspendSampleLaunchRequests()
        defer { restoreLaunch() }
        let suite = "promax.search." + UUID().uuidString
        let defaults = try XCTUnwrap(AccountSettings(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let coordinator = AskCoordinator(database: nil, service: nil,
                                         choices: AskModelSettings(defaults: defaults, keys: AskToolFixture.Keys()))
        let sample = RecapSampleDay.conversations()
        let size = CGSize(width: 440, height: 956)
        let home = TabView {
            Tab("Recaps", systemImage: "waveform") {
                RecapsList(conversations: sample, updatedAt: nil, playback: nil, sample: true,
                           dayPage: DaySample.source(sample))
                    .environment(\.horizontalSizeClass, .compact)
            }
            Tab("People", systemImage: "person.2") { Text("People") }
        }
            .environment(\.controlsAboveTabBar, true)
            .environment(\.askCoordinator, coordinator)
            .environment(\.locale, Locale(identifier: "en_US"))
        try await LiveAccessibility.host(home, size: size, sizeClass: .compact) { view in
            // The search bar is a UIKit view in the list's top safe-area bar; wait for that field itself to be
            // published (the same bounded render-pass poll `host` uses), not for a fixed time.
            // iOS 27.3 publishes the field to VoiceOver through an element of its own (labelled with the prompt, without
            // the field's identifier), so the field is found in the view tree and its VoiceOver element by its label.
            var nodes = LiveAccessibility.elements(in: view)
            for _ in 0..<40 where Self.searchField(in: view) == nil || !nodes.contains(where: { $0.label == "Search recaps" }) {
                try await Task.sleep(nanoseconds: 50_000_000)
                view.layoutIfNeeded()
                nodes = LiveAccessibility.elements(in: view)
            }
            let tree = nodes.map { "\($0.description) \($0.object.accessibilityFrame)" }.joined(separator: "\n")
            attach(view, tree: tree, name: "promax-search")
            let message = tree.replacingOccurrences(of: "\n", with: " | ")
            let window = try XCTUnwrap(view.window)

            let field = try XCTUnwrap(Self.searchField(in: view), "Home has the system search field: \(message)")
            XCTAssertEqual(field.placeholder, "Search recaps")
            let node = try XCTUnwrap(nodes.first { $0.label == "Search recaps" }, "VoiceOver reaches the search field: \(message)")
            let frame = field.convert(field.bounds, to: nil)
            XCTAssertFalse(frame.isEmpty, message)
            XCTAssertTrue(node.object.accessibilityFrame.intersects(frame), "the VoiceOver element is the field: \(message)")
            XCTAssertTrue(window.bounds.contains(frame), "search is on screen: \(message)")
            XCTAssertLessThan(frame.midY, window.bounds.height / 3, "search sits at the top of the list: \(message)")
            // The CI simulator is an iPhone Duo, whose tab bar stands in a side column; on a regular iPhone it is below.
            let tab = try XCTUnwrap(nodes.first { $0.isButton && $0.label == "People" }, "the tab bar: \(message)")
            let tabFrame = tab.object.accessibilityFrame
            if tabFrame.midY > window.bounds.midY {
                XCTAssertLessThan(frame.maxY, tabFrame.minY, "search is clear of the tab bar: \(message)")
            }
            XCTAssertFalse(nodes.contains { $0.isButton && $0.label == "Search" }, "no second search item: \(message)")
        }
    }

    /// PROMAX1: fast typing in Home's top search bar. Focusing the field switches Home from its list to the search
    /// results; the bar must be the same UISearchBar across that switch, or the keystrokes typed during it are lost
    /// (simulator: "cedar" typed quickly became "ce"). Types a key every 30 ms, faster than a person.
    func testHomeSearchFieldKeepsFastTypingAcrossResultsSwitch() async throws {
        let restoreLaunch = LiveAccessibility.suspendSampleLaunchRequests()
        defer { restoreLaunch() }
        let suite = "promax.typing." + UUID().uuidString
        let defaults = try XCTUnwrap(AccountSettings(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let coordinator = AskCoordinator(database: nil, service: nil,
                                         choices: AskModelSettings(defaults: defaults, keys: AskToolFixture.Keys()))
        let sample = RecapSampleDay.conversations()
        let home = TabView {
            Tab("Recaps", systemImage: "waveform") {
                RecapsList(conversations: sample, updatedAt: nil, playback: nil, sample: true,
                           dayPage: DaySample.source(sample))
                    .environment(\.horizontalSizeClass, .compact)
            }
            Tab("People", systemImage: "person.2") { Text("People") }
        }
            .environment(\.controlsAboveTabBar, true)
            .environment(\.askCoordinator, coordinator)
            .environment(\.locale, Locale(identifier: "en_US"))
        try await LiveAccessibility.host(home, size: CGSize(width: 440, height: 956), sizeClass: .compact) { view in
            var found = Self.searchField(in: view)
            for _ in 0..<40 where found == nil {
                try await Task.sleep(nanoseconds: 50_000_000)
                view.layoutIfNeeded()
                found = Self.searchField(in: view)
            }
            let field = try XCTUnwrap(found, "Home has its search field")
            let bar = try XCTUnwrap(Self.searchBar(containing: field), "the field belongs to a UISearchBar")

            XCTAssertTrue(field.becomeFirstResponder())
            for letter in "cedar" {
                field.insertText(String(letter))
                try await Task.sleep(nanoseconds: 30_000_000)
            }
            // Wait for the results switch itself: the home list's day sections leave the tree once results show.
            // Bounded, like `host`'s own render-pass poll; if it never happens the assertions below say so.
            @MainActor func listShowing() -> Bool {
                LiveAccessibility.elements(in: view).contains { $0.identifier?.hasPrefix("recaps.day.") == true }
            }
            for _ in 0..<80 where listShowing() {
                try await Task.sleep(nanoseconds: 50_000_000)
                view.layoutIfNeeded()
            }
            XCTAssertFalse(listShowing(), "typing switched Home from its list to search results")

            let after = try XCTUnwrap(Self.searchField(in: view), "the search field is still on screen")
            XCTAssertTrue(after === field, "the same search field survives the switch to results")
            XCTAssertTrue(Self.searchBar(containing: after) === bar, "the same UISearchBar survives the switch to results")
            XCTAssertNotNil(field.window, "the typed-into field is still in the window")
            XCTAssertEqual(after.text, "cedar", "every fast keystroke is kept")
            XCTAssertTrue(after.isFirstResponder, "the field keeps focus while typing")
            field.resignFirstResponder()
        }
    }

    private static func searchField(in view: UIView) -> UISearchTextField? {
        if let field = view as? UISearchTextField, field.accessibilityIdentifier == "recaps.search", field.window != nil {
            return field
        }
        for child in view.subviews {
            if let field = searchField(in: child) { return field }
        }
        return nil
    }

    private static func searchBar(containing field: UIView) -> UISearchBar? {
        var view = field.superview
        while let current = view, !(current is UISearchBar) { view = current.superview }
        return view as? UISearchBar
    }

    private func attach(_ view: UIView, tree: String, name: String) {
        var drawn = false
        let image = UIGraphicsImageRenderer(size: view.bounds.size).image { _ in
            drawn = view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
        XCTAssertTrue(drawn, name)
        let shot = XCTAttachment(image: image)
        shot.name = name; shot.lifetime = .keepAlways
        add(shot)
        let text = XCTAttachment(string: tree)
        text.name = name + "-tree"; text.lifetime = .keepAlways
        add(text)
    }
}
