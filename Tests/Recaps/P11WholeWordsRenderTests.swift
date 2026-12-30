import XCTest
import SwiftUI
import UIKit
@testable import Recap

/// P11: at the largest text size, Home's cards keep words intact and avoid leaving a dash or dot alone on a line.
/// Screenshots at default and AX5, folded and unfolded, go to P11-shots/.
@MainActor final class P11WholeWordsRenderTests: XCTestCase {
    func testTitleStepsDownOnlyAsFarAsItsLongestWordNeeds() {
        let title = "New conversation"
        XCTAssertEqual(WholeWords.largestFitting(title, style: .headline, width: 5_000, upTo: .accessibility5), .accessibility5)
        XCTAssertEqual(WholeWords.largestFitting(title, style: .headline, width: 0, upTo: .accessibility5), .accessibility5,
                       "Before the first measure nothing changes")
        XCTAssertEqual(WholeWords.largestFitting(title, style: .headline, width: 10, upTo: .xxxLarge), .xxxLarge,
                       "Below the accessibility sizes nothing changes")
        let narrow = WholeWords.largestFitting(title, style: .headline, width: 220, upTo: .accessibility5)
        XCTAssertLessThan(narrow, .accessibility5)
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(narrow))
        let font = UIFont.preferredFont(forTextStyle: .headline, compatibleWith: traits)
        XCTAssertLessThanOrEqual(("conversation" as NSString).size(withAttributes: [.font: font]).width, 220)
        XCTAssertEqual(WholeWords.largestFitting(title, style: .headline, width: 1, upTo: .accessibility5), .large,
                       "A width nothing fits stops at the default size")
    }

    /// The Transcription "Now" row split "Open-Router" at the largest size, folded. Its text column there is about
    /// 300 pt (466 pt screen less the list insets and the icon); the line's longest word must fit whole.
    func testTranscriptionNowLineKeepsOpenRouterWhole() {
        let line = "OpenRouter is out of credit. Using this iPhone."
        let size = WholeWords.largestFitting(line, style: .body, width: 300, upTo: .accessibility5)
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(size))
        let font = UIFont.preferredFont(forTextStyle: .body, compatibleWith: traits)
        XCTAssertLessThanOrEqual(("OpenRouter" as NSString).size(withAttributes: [.font: font]).width, 300)
        XCTAssertTrue(size.isAccessibilitySize, "Steps down only as far as needed, not to the default size")
    }

    func testTimeLineKeepsItsDashAndDotWithThePartBefore() {
        XCTAssertEqual(HomeConversationRow.keepTogether("3:50 – 3:56 PM · 6 min"), "3:50\u{00A0}– 3:56 PM\u{00A0}· 6 min")
    }

    func testHomeCardsFoldedAndUnfoldedAtDefaultAndLargestText() async throws {
        let restoreSidebar = LiveAccessibility.showSidebar()
        defer { restoreSidebar() }
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("P11-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let collections = CollectionsModel(database: try RecapDatabase(path: ":memory:"))
        let poses: [(String, CGSize, UserInterfaceSizeClass)] = [("folded", .init(width: 466, height: 678), .compact),
                                                                 ("unfolded", .init(width: 951, height: 669), .regular)]
        for (pose, size, cls) in poses {
            for (font, type) in [("default", DynamicTypeSize.large), ("AX5", .accessibility5)] {
                let list = RecapsList(conversations: RecapSampleDay.conversations(), updatedAt: nil, playback: nil, sample: true)
                    .environment(\.collections, collections)
                    .environment(\.horizontalSizeClass, cls).environment(\.dynamicTypeSize, type)
                try await LiveAccessibility.host(list, size: size, sizeClass: cls == .regular ? .regular : .compact) { view in
                    try await Task.sleep(for: .milliseconds(600))
                    let image = UIGraphicsImageRenderer(size: view.bounds.size).image { _ in
                        XCTAssertTrue(view.drawHierarchy(in: view.bounds, afterScreenUpdates: true))
                    }
                    try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent("home-\(pose)-\(font).png"))
                    let labels = LiveAccessibility.elements(in: view).map(\.label)
                    XCTAssertTrue(labels.contains { $0.contains("New conversation") }, "\(pose) \(font): no card")
                }
            }
        }
    }
}
