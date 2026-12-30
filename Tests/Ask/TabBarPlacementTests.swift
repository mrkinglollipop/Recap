import XCTest
import CoreGraphics
@testable import Recap

/// PROMAX1: Search and Ask leave the bottom toolbar only where the tab bar lies along the bottom and takes its row.
final class TabBarPlacementTests: XCTestCase {
    func testRegularIPhoneTabBarRunsAlongTheBottom() {
        // 17 Pro Max upright: the bar spans the bottom edge, including the home indicator.
        let window = CGRect(x: 0, y: 0, width: 440, height: 956)
        XCTAssertTrue(TabBarPlacement.runsAlongBottom(tabBar: CGRect(x: 0, y: 873, width: 440, height: 83), hidden: false, window: window))
    }
    func testDuoSideBarTabBarLeavesTheBottomRowFree() {
        // Duo unfolded and folded: the tab bar stands upright in the side bar, so the bottom toolbar keeps its items.
        XCTAssertFalse(TabBarPlacement.runsAlongBottom(tabBar: CGRect(x: 868, y: 0, width: 83, height: 669), hidden: false,
                                                       window: CGRect(x: 0, y: 0, width: 951, height: 669)))
        XCTAssertFalse(TabBarPlacement.runsAlongBottom(tabBar: CGRect(x: 383, y: 0, width: 83, height: 678), hidden: false,
                                                       window: CGRect(x: 0, y: 0, width: 466, height: 678)))
    }
    func testHiddenOrMissingTabBarChangesNothing() {
        let window = CGRect(x: 0, y: 0, width: 440, height: 956)
        XCTAssertFalse(TabBarPlacement.runsAlongBottom(tabBar: CGRect(x: 0, y: 873, width: 440, height: 83), hidden: true, window: window))
        XCTAssertFalse(TabBarPlacement.runsAlongBottom(tabBar: .zero, hidden: false, window: window))
    }
    func testTopTabBarIsNotAlongTheBottom() {
        // A bar across the top (as on iPad) never shares the bottom toolbar's row.
        XCTAssertFalse(TabBarPlacement.runsAlongBottom(tabBar: CGRect(x: 0, y: 24, width: 1024, height: 50), hidden: false,
                                                       window: CGRect(x: 0, y: 0, width: 1024, height: 1366)))
    }
    func testTabBarStepsAsideForSelectionOnlyOnCompactWidth() {
        XCTAssertTrue(TabBarPlacement.hidesForSelection(selecting: true, compactWidth: true))
        XCTAssertFalse(TabBarPlacement.hidesForSelection(selecting: false, compactWidth: true))
        // Duo unfolded keeps its side tab control, which does not cover the bottom toolbar.
        XCTAssertFalse(TabBarPlacement.hidesForSelection(selecting: true, compactWidth: false))
    }
}
