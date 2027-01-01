import XCTest
import SwiftUI
import UIKit
@testable import Recap

/// The rules every split screen shares (ToggleOnlySplitView): only the saved choice decides the
/// regular-width columns, and the UIKit split is put back to it only when active and expanded.
final class SB9SplitPresentationTests: XCTestCase {
    func testSavedChoiceIsTheOnlyRegularVisibility() {
        XCTAssertEqual(SplitPresentation.visibility(shown: true), .all)
        XCTAssertEqual(SplitPresentation.visibility(shown: false), .detailOnly)
    }
    func testRegularWidthNeverRequestsTheCollapsedDetailColumn() {
        for column in [NavigationSplitViewColumn.sidebar, .content, .detail] {
            XCTAssertEqual(SplitPresentation.compactColumn(column, regular: true), .sidebar)
            XCTAssertEqual(SplitPresentation.compactColumn(column, regular: false), column)
        }
    }
    func testCorrectionPutsTheSavedChoiceBackOnlyWhenActiveAndExpanded() {
        typealias Mode = UISplitViewController.DisplayMode
        XCTAssertEqual(SplitPresentation.correction(shown: true, regular: true, active: true, collapsed: false, mode: .secondaryOnly), .showPrimary)
        XCTAssertEqual(SplitPresentation.correction(shown: false, regular: true, active: true, collapsed: false, mode: .oneBesideSecondary), .hidePrimary)
        XCTAssertEqual(SplitPresentation.correction(shown: false, regular: true, active: true, collapsed: false, mode: .oneOverSecondary), .hidePrimary)
        for mode in [Mode.oneBesideSecondary, .oneOverSecondary] {
            XCTAssertNil(SplitPresentation.correction(shown: true, regular: true, active: true, collapsed: false, mode: mode))
        }
        XCTAssertNil(SplitPresentation.correction(shown: false, regular: true, active: true, collapsed: false, mode: .secondaryOnly))
        // Background snapshots, folded navigation and an unsettled split are left to the system.
        for shown in [true, false] {
            for mode in [Mode.secondaryOnly, .oneBesideSecondary] {
                XCTAssertNil(SplitPresentation.correction(shown: shown, regular: true, active: false, collapsed: false, mode: mode))
                XCTAssertNil(SplitPresentation.correction(shown: shown, regular: false, active: true, collapsed: false, mode: mode))
                XCTAssertNil(SplitPresentation.correction(shown: shown, regular: true, active: true, collapsed: true, mode: mode))
            }
            XCTAssertNil(SplitPresentation.correction(shown: shown, regular: true, active: true, collapsed: false, mode: .automatic))
        }
    }
    func testOnlyTheToggleWritesTheSavedChoice() throws {
        // Source check: the preference key appears in exactly one place, and nothing else assigns it.
        let app = RepoFile.url("App")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil)).compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" }
        var owners: [String] = []
        var splits: [String] = []
        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            if source.contains("recaps.sidebarShown") { owners.append(file.lastPathComponent) }
            if source.contains("NavigationSplitView(") || source.contains("columnVisibility:") { splits.append(file.lastPathComponent) }
        }
        XCTAssertEqual(owners, ["ToggleOnlySplitView.swift"])
        XCTAssertEqual(splits, ["ToggleOnlySplitView.swift"], "Every split view in the app goes through the toggle-only adapter")
    }

    @MainActor func testSlowPreferenceReadDoesNotBlockInitialPresentationOrWriteBack() async {
        let reading = expectation(description: "stored preference read started")
        let release = DispatchSemaphore(value: 0)
        let written = expectation(description: "explicit toggle writes new choice")
        let preference = SidebarPreference(read: {
            reading.fulfill()
            XCTAssertEqual(release.wait(timeout: .now() + 3), .success, "The read blocked the main actor")
            return false
        }, write: { shown in
            XCTAssertTrue(shown)
            written.fulfill()
        })
        let load = Task { await preference.hydrate() }
        await fulfillment(of: [reading], timeout: 5)
        XCTAssertEqual(SplitPresentation.visibility(shown: preference.shown), .all)
        XCTAssertFalse(preference.loaded)
        release.signal()
        await load.value
        XCTAssertEqual(SplitPresentation.visibility(shown: preference.shown), .detailOnly)
        preference.toggle()
        await fulfillment(of: [written], timeout: 5)
        XCTAssertEqual(SplitPresentation.visibility(shown: preference.shown), .all)
    }
}
