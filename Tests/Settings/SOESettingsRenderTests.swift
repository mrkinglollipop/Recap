import XCTest
import SwiftUI
import UIKit
import GRDB
@testable import Recap

final class SOESettingsRenderTests: XCTestCase {
    @MainActor func testAccountAndClaudeFoldedUnfoldedDefaultAX5() async throws {
        let account = try AccountTests.Fixture()
        await account.model.signIn(anchor: UIWindow())
        try account.model.saveProfile(name: "Sam", color: "Cyan")
        try await account.db.queue.write { try $0.execute(sql: "UPDATE profile SET recovery_verified_at=1,audio_store='icloud' WHERE id=1") }
        account.model.reloadStep()
        let deletion = AccountDeletionTests.Fixture()
        account.model.deletion = deletion.model
        let unfinished = try AccountTests.Fixture()
        await unfinished.model.signIn(anchor: UIWindow())
        try unfinished.model.saveProfile(name: "Sam", color: "Cyan")
        unfinished.apple.state = .notFound
        await unfinished.model.checkCredential(force: true)
        let sampleDate = Calendar.current.date(bySettingHour: 9, minute: 41, second: 0, of: Date())!
        let now = Int64(sampleDate.timeIntervalSince1970 * 1000)
        let clean = AccountBackupState(status: .ready, protectedThrough: now, lastSnapshot: now)
        let warnings = AccountBackupState(status: .notWriter, protectedThrough: now,
            lastSnapshot: now - 4 * SnapshotBackup.day, usage: SnapshotBackup.budget, recodeNeeded: true,
            notices: [ArchiveAccountEvent(id: 1, kind: "session-started", at: now, deviceLabel: "iPhone", method: nil)])
        let off = try MirrorUploaderTests.Fixture()
        let active = try MirrorUploaderTests.Fixture()
        let paused = try MirrorUploaderTests.Fixture()
        let refused = try MirrorUploaderTests.Fixture()
        defer { for f in [off, active, paused, refused] { f.uploader.stop() } }
        for f in [active, paused, refused] { for i in 0..<3 { _ = try f.seed(Int64(i)) } }
        for f in [off, active, paused, refused] { await f.uploader.bind(f.session) }
        active.http.before = { request in if request.url?.path.hasPrefix("/v1/mirror/conversations/") == true { try? await Task.sleep(for: .seconds(120)) } }
        paused.http.before = { request in if request.url?.path.hasPrefix("/v1/mirror/conversations/") == true { paused.uploader.cancelBackfill() } }
        refused.http.wire.responses = [(409, "{\"error\":\"not-writer\"}")]
        for f in [active, paused, refused] { f.uploader.setEnabled(true) }
        try await MirrorUploaderTests().eventually { refused.uploader.writerClaimRequired && paused.uploader.completed == 1 }

        for (pose, size, sizeClass) in [("folded", CGSize(width: 466, height: 678), UserInterfaceSizeClass.compact),
                                       ("unfolded", CGSize(width: 951, height: 669), .regular)] {
            for (typeName, type) in [("default", DynamicTypeSize.large), ("AX5", .accessibility5)] {
                for (state, backup, required) in [("ready", clean, ["Backup", "Back Up Now", "Back Up Over Cellular", "Recovery Code", "Passkeys", "Signed-In iPhones", "Audio Archive", "Sign Out", "Delete Account"]),
                                                  ("warnings", warnings, ["Use This iPhone for Recap", "New Code Needed", ArchiveRuntime.text(status: warnings.status), "Dismiss Account Notices"])] {
                    try await capture(NavigationStack {
                        AccountBackupForm(account: account.model, backup: backup)
                            .navigationTitle("Account & Backup").navigationBarTitleDisplayMode(.inline)
                    }.environment(\.dynamicTypeSize, type), name: "account-\(state)-\(pose)-\(typeName)",
                        size: size, sizeClass: sizeClass, required: required, absent: ["Finish Setting Up"])
                }
                try await capture(NavigationStack {
                    AccountBackupForm(account: unfinished.model, backup: clean)
                        .navigationTitle("Account & Backup").navigationBarTitleDisplayMode(.inline)
                }.environment(\.dynamicTypeSize, type), name: "account-setup-\(pose)-\(typeName)",
                    size: size, sizeClass: sizeClass, required: ["Finish Setting Up", "Save your recovery code", "Check Again"], absent: [])
                for (state, f, required) in [("off", off, ["Use Recap in Claude", "Changes from Claude"]),
                                            ("uploading", active, ["Shared", "Include Audio", "Sharing Recap", "Cancel Upload"]),
                                            ("paused", paused, ["Shared", "Upload Paused", "Resume Upload"]),
                                            ("writer", refused, ["Use This iPhone for Claude", "Try Again"])] {
                    try await capture(NavigationStack {
                        RecapInClaudeForm(uploader: f.uploader, feed: nil, claimWriter: { false })
                            .navigationTitle("Recap in Claude").navigationBarTitleDisplayMode(.inline)
                    }.environment(\.dynamicTypeSize, type), name: "claude-\(state)-\(pose)-\(typeName)",
                        size: size, sizeClass: sizeClass, required: required, absent: [])
                }
            }
        }
    }

    @MainActor private func capture<V: View>(_ view: V, name: String, size: CGSize,
        sizeClass: UserInterfaceSizeClass, required: [String], absent: [String]) async throws {
        LiveAccessibility.enable()
        let animations = UIView.areAnimationsEnabled
        UIView.setAnimationsEnabled(false)
        defer { UIView.setAnimationsEnabled(animations) }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("SOE-shots")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.traitOverrides.horizontalSizeClass = sizeClass == .regular ? .regular : .compact
        window.overrideUserInterfaceStyle = .light
        let host = UIHostingController(rootView: view.environment(\.horizontalSizeClass, sizeClass)
            .environment(\.colorScheme, .light).frame(width: size.width, height: size.height))
        host.safeAreaRegions = []
        let container = UIViewController(); window.rootViewController = container
        container.addChild(host); container.view.addSubview(host.view); host.didMove(toParent: container)
        host.view.frame = CGRect(origin: .zero, size: size)
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        func scrolls(_ view: UIView) -> [UIScrollView] {
            (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap(scrolls)
        }
        func navigationBottom(_ view: UIView) -> CGFloat {
            if let bar = view as? UINavigationBar { return bar.convert(bar.bounds, to: host.view).maxY }
            return view.subviews.map(navigationBottom).max() ?? 0
        }
        var labels: [String] = []
        var reachable = Set<String>()
        for step in 0..<24 {
            host.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(step == 0 ? 350 : 120))
            let nodes = LiveAccessibility.elements(in: host.view)
            let top = navigationBottom(host.view)
            labels += nodes.map(\.label)
            for label in required {
                if nodes.contains(where: { $0.label.contains(label) && $0.object.accessibilityFrame.minY >= top
                    && $0.object.accessibilityFrame.maxY <= size.height }) { reachable.insert(label) }
            }
            // Composited capture includes the system navigation bar's material.
            // Keep a layer capture too: SwiftUI can omit reused text from drawHierarchy.
            let image = UIGraphicsImageRenderer(size: size).image { _ in
                host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
            }
            try XCTUnwrap(image.pngData()).write(to: root.appendingPathComponent("\(name)-\(step).png"))
            let layers = UIGraphicsImageRenderer(size: size).image { context in host.view.layer.render(in: context.cgContext) }
            try XCTUnwrap(layers.pngData()).write(to: root.appendingPathComponent("\(name)-\(step)-layer.png"))
            let tree: [[String: Any]] = nodes.map {
                let frame = $0.object.accessibilityFrame
                return ["label": $0.label, "button": $0.isButton,
                        "frame": [frame.minX, frame.minY, frame.width, frame.height]]
            }
            try JSONSerialization.data(withJSONObject: LiveAccessibility.jsonSafe(tree), options: [.prettyPrinted, .sortedKeys])
                .write(to: root.appendingPathComponent("\(name)-\(step).json"))
            var moved = false
            for scroll in scrolls(host.view) {
                let bottom = max(-scroll.adjustedContentInset.top, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
                // Align a tall, partially visible AX5 row before moving past it.
                // Fixed page jumps can skip the narrow position where the whole row fits.
                let partial = nodes.first { node in
                    required.contains { !reachable.contains($0) && node.label.contains($0) }
                        && node.object.accessibilityFrame.height <= size.height - 100
                        && node.object.accessibilityFrame.maxY > size.height
                }
                let distance = partial.map { $0.object.accessibilityFrame.maxY - size.height + 16 }
                    ?? scroll.bounds.height * 0.55
                let next = min(bottom, scroll.contentOffset.y + distance)
                if next > scroll.contentOffset.y + 1 { scroll.setContentOffset(CGPoint(x: 0, y: next), animated: false); moved = true }
            }
            if !moved { break }
        }
        for label in required { XCTAssertTrue(reachable.contains(label), "\(name): unreachable \(label); saw \(labels)") }
        for label in absent { XCTAssertFalse(labels.contains { $0.contains(label) }, "\(name): unexpected \(label)") }
    }
}
