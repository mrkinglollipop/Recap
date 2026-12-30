import XCTest
import SwiftUI
@testable import Recap

/// REL1: real SwiftUI renders of the Related row under a recap, folded and unfolded, Light and Dark,
/// written to build/rel1-shots for review (Mac CI keeps them as the render-shots artifact).
@MainActor final class RecapRelatedRenderTests: XCTestCase {
    private let links: [RelatedLinks.Link] = [
        .init(id: 1, kind: .web, title: "Western Red Cedar Decking", why: "The boards you and Dan picked", url: URL(string: "https://www.realcedar.com/decking/")!, site: "realcedar.com"),
        .init(id: 2, kind: .place, title: "Home Depot", why: "Where Dan is ordering the boards", url: URL(string: "https://maps.apple.com/?q=Home%20Depot")!, site: "Maps"),
    ]

    func testRelatedRowRenders() async throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("build/rel1-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (pose, size, sizeClass) in [("folded", CGSize(width: 466, height: 678), UIUserInterfaceSizeClass.compact), ("unfolded", CGSize(width: 951, height: 669), .regular)] {
            for (mode, scheme) in [("light", ColorScheme.light), ("dark", ColorScheme.dark)] {
                let root = ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Today · 2:10 PM · 24 min").font(.footnote).foregroundStyle(.secondary)
                        Text("Deck plans with Dan").font(.title.bold())
                        Text("You and Dan settled on **cedar boards** and **five-foot stairs**. Dan starts the week of **Nov 17**.")
                        RecapRelatedSection(links: links, open: { _ in }, dismiss: { _ in })
                    }.padding(24)
                }
                .background(Color(uiColor: .systemBackground))
                .preferredColorScheme(scheme)
                try await LiveAccessibility.host(root, size: size, sizeClass: sizeClass) { view in
                    let nodes = LiveAccessibility.elements(in: view)
                    let labels = nodes.map(\.label).joined(separator: "\n")
                    XCTAssertTrue(labels.contains("Related"), labels)
                    XCTAssertTrue(labels.contains("Western Red Cedar Decking"), labels)
                    for node in nodes where node.isButton { XCTAssertGreaterThanOrEqual(node.object.accessibilityFrame.height, 44, node.label) }
                    let image = UIGraphicsImageRenderer(size: size).image { _ in
                        XCTAssertTrue(view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true))
                    }
                    try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent("related-\(pose)-\(mode).png"))
                }
            }
        }
    }

    /// CTX2: two sources under the point they explain share one card; only a marked link shows its why.
    func testInlineLinksRenderUnderTheirPoint() async throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("build/ctx2-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let inline: [RelatedLinks.Link] = [
            .init(id: 3, kind: .web, title: "Apple Developer System Status", why: "Shows whether TestFlight is up now", url: URL(string: "https://developer.apple.com/system-status/")!,
                  site: "developer.apple.com", anchor: "uid-a", detail: true),
            .init(id: 4, kind: .web, title: "TestFlight", why: "Invites", url: URL(string: "https://developer.apple.com/testflight/")!, site: "developer.apple.com", anchor: "uid-a"),
        ]
        for (pose, size, sizeClass) in [("folded", CGSize(width: 466, height: 678), UIUserInterfaceSizeClass.compact), ("unfolded", CGSize(width: 951, height: 669), .regular)] {
            for (mode, scheme) in [("light", ColorScheme.light), ("dark", ColorScheme.dark)] {
                let root = ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("TestFlight was down, so the build couldn't go out.")
                        RecapInlineLinks(links: inline, open: { _ in }, dismiss: { _ in })
                        Text("Resend the invite once it's back.")
                    }.padding(24)
                }
                .background(Color(uiColor: .systemBackground))
                .preferredColorScheme(scheme)
                try await LiveAccessibility.host(root, size: size, sizeClass: sizeClass) { view in
                    let nodes = LiveAccessibility.elements(in: view)
                    let labels = nodes.map(\.label)
                    let sentence = labels.firstIndex { $0.contains("TestFlight was down") }
                    let link = labels.firstIndex { $0.contains("Apple Developer System Status") }
                    let next = labels.firstIndex { $0.contains("Resend the invite") }
                    XCTAssertNotNil(sentence); XCTAssertNotNil(link); XCTAssertNotNil(next)
                    if let sentence, let link, let next { XCTAssertTrue(sentence < link && link < next, labels.joined(separator: "\n")) }
                    for node in nodes where node.isButton { XCTAssertGreaterThanOrEqual(node.object.accessibilityFrame.height, 44, node.label) }
                    let image = UIGraphicsImageRenderer(size: size).image { _ in
                        XCTAssertTrue(view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true))
                    }
                    try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent("inline-\(pose)-\(mode).png"))
                }
            }
        }
    }
}
