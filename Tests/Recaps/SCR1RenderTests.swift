import XCTest
import SwiftUI
import UIKit
@testable import Recap

/// SCR1's cloud-lane matrix. A Mac writes these review artifacts to build/SCR1-shots.
@MainActor final class SCR1RenderTests: XCTestCase {
    private var folder: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("build/SCR1-shots")
    }

    func testAccountAndConversationPlayerToastMatrix() async throws {
        let account = try AccountTests.Fixture()
        await account.model.signIn(anchor: UIWindow())
        try account.model.saveProfile(name: "Sam", color: "Blue")
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let backup = AccountBackupState(status: .ready, protectedThrough: nil, lastSnapshot: now,
                                        result: .succeeded(at: now))
        let conversation = try XCTUnwrap(RecapSampleDay.conversations().first)
        let toasts = FixToasts()
        let fixer = ConversationFixer(actions: .init(combine: { _, _ in .init(id: 1) },
            separate: { _, _ in .init(id: 2) }, markNotConversation: { _, _ in .init(id: 3) },
            undo: { _ in }, joins: { _, _ in [] }), toasts: toasts)
        toasts.show(FixToast(title: "Mixed clip removed", undo: {}), seconds: 120)

        for (pose, size, sizeClass) in [
            ("folded", CGSize(width: 466, height: 678), UserInterfaceSizeClass.compact),
            ("unfolded", CGSize(width: 951, height: 669), .regular),
            ("ipad", CGSize(width: 1024, height: 768), .regular)
        ] {
            for (appearance, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
                let accountView = NavigationStack {
                    AccountBackupForm(account: account.model, backup: backup)
                }
                try await capture(AnyView(accountView), name: "account-\(pose)-\(appearance)", size: size,
                                  sizeClass: sizeClass, scheme: scheme) { nodes, _, _ in
                    XCTAssertEqual(nodes.filter { $0.label.contains("Backup") && $0.label.contains("Today") }.count, 1)
                    XCTAssertFalse(nodes.contains { $0.label.hasPrefix("Last snapshot:") || $0.label.hasPrefix("Backed up Today") })
                    for label in ["Back Up Now", "Back Up Over Cellular"] {
                        let control = try XCTUnwrap(nodes.first { $0.label.contains(label) })
                        if let view = control.object as? UIView {
                            XCTAssertNotEqual(view.tintColor, UIColor.systemRed, "\(label) is non-destructive")
                        }
                    }
                }

                let recap = RecapsList(conversations: [conversation], updatedAt: nil, playback: nil,
                                      sample: true, fixer: fixer, initialSelection: conversation.id)
                try await capture(AnyView(recap), name: "conversation-\(pose)-\(appearance)", size: size,
                                  sizeClass: sizeClass, scheme: scheme) { nodes, bounds, _ in
                    let toast = try XCTUnwrap(nodes.first { $0.label.contains("Mixed clip removed") })
                    XCTAssertTrue(bounds.contains(toast.object.accessibilityFrame))
                    if sizeClass == .regular {
                        XCTAssertGreaterThan(toast.object.accessibilityFrame.minX, 300,
                                             "the toast stays inside the detail column")
                    }
                    let player = try XCTUnwrap(nodes.first { $0.label == "Play audio" || $0.label == "Pause audio" })
                    XCTAssertLessThan(toast.object.accessibilityFrame.maxY, player.object.accessibilityFrame.minY + 1)
                }
            }
        }
    }

    private func capture(_ root: AnyView, name: String, size: CGSize, sizeClass: UserInterfaceSizeClass,
                         scheme: ColorScheme,
                         assertions: ([LiveAccessibility.Node], CGRect, UIView) throws -> Void) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try await LiveAccessibility.host(root.preferredColorScheme(scheme), size: size, sizeClass: sizeClass == .regular ? UIUserInterfaceSizeClass.regular : .compact) { view in
            view.window?.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
            try await Task.sleep(for: .milliseconds(500))
            let nodes = LiveAccessibility.elements(in: view)
            try assertions(nodes, view.window?.bounds ?? view.bounds, view)
            let image = UIGraphicsImageRenderer(size: size).image { _ in
                XCTAssertTrue(view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true))
            }
            try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
        }
    }
}
