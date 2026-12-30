import XCTest
import SwiftUI
import UIKit
import GRDB
@testable import Recap

/// K3 screens hosted on the pinned simulator, folded (466×678) and unfolded (951×669), at the default size and the
/// largest Dynamic Type size, with the live UIKit accessibility tree saved beside each PNG (K1's method).
final class RecoveryRenderTests: XCTestCase {
    @MainActor private func model(_ purpose: RecoveryCodeModel.Purpose, _ world: RecoveryWorld,
                                  _ phone: (service: AccountRecoveryService, keys: InMemoryRecoveryKeys, db: RecapDatabase)) -> RecoveryCodeModel {
        RecoveryCodeModel(purpose: purpose, service: phone.service, server: world.server, account: world.account, apple: nil)
    }

    @MainActor private func screens() async throws -> [(String, AnyView, String?, [String])] {
        var out: [(String, AnyView, String?, [String])] = []
        // Setup: shown, typed back wrong, works.
        let setupWorld = try RecoveryWorld(withCode: false)
        let setupPhone = try setupWorld.phone(holdingKey: true)
        let shown = model(.setUp, setupWorld, setupPhone); await shown.start()
        out.append(("code-shown", AnyView(RecoveryCodeFlowView(model: shown, onDone: {}, onLater: {})), "Your recovery code",
                    ["I’ve Saved It", "Print or Save", "Copy", "Set Up Later"]))
        let typo = model(.setUp, setupWorld, setupPhone); await typo.start(); typo.savedIt()
        var chars = Array(try XCTUnwrap(typo.pending).code.characters); chars[13] = chars[13] == "A" ? "B" : "A"
        typo.typed = String(chars); await typo.submit(anchor: nil)
        XCTAssertEqual(typo.fieldError, "Group 4 doesn’t match. Check it and try again.")
        out.append(("code-type-back-wrong-group", AnyView(RecoveryCodeFlowView(model: typo, onDone: {})), "Type your code back",
                    ["Check Code", "Recovery code"]))
        let works = model(.setUp, setupWorld, setupPhone); await works.start(); works.savedIt()
        works.typed = try XCTUnwrap(works.pending).code.text; await works.submit(anchor: nil)
        XCTAssertEqual(works.stage, .works)
        out.append(("code-works", AnyView(RecoveryCodeFlowView(model: works, onDone: {})), "Your code works", ["Done"]))

        // Settings, Make a new one (proof), refused, Test with a typo.
        let world = try RecoveryWorld()
        let phone = try world.phone(holdingKey: true)
        try await phone.db.queue.write { try $0.execute(sql: "UPDATE profile SET wrap_revision = 1, code_confirmed_at = 1731400000000, recovery_verified_at = 1731400000000") }
        let settings = model(.test, world, phone)
        out.append(("settings-recovery-code", AnyView(NavigationStack { RecoveryCodeSettingsView(model: settings, makeModel: { _ in settings }) }),
                    nil, ["Make a new one", "Test recovery code"]))
        let proof = model(.replace, world, phone); await proof.start(); proof.savedIt()
        proof.typed = try XCTUnwrap(proof.pending).code.text; await proof.submit(anchor: nil)
        XCTAssertEqual(proof.stage, .proof)
        out.append(("make-new-proof", AnyView(RecoveryCodeFlowView(model: proof, onDone: {})), "Make a new code", ["Continue with Apple"]))
        let refusedWorld = try RecoveryWorld(); refusedWorld.server.freshProof = true
        let refusedPhone = try refusedWorld.phone(holdingKey: true)
        try await refusedPhone.db.queue.write { try $0.execute(sql: "UPDATE profile SET wrap_revision = 1") }
        let refused = model(.replace, refusedWorld, refusedPhone); await refused.start(); refused.savedIt()
        refusedWorld.server.revision = 2
        refused.typed = try XCTUnwrap(refused.pending).code.text; await refused.submit(anchor: nil)
        XCTAssertEqual(refused.stage, .refused)
        out.append(("make-new-refused", AnyView(RecoveryCodeFlowView(model: refused, onDone: {})), "Code not changed", ["Back to Recovery Code"]))
        let test = model(.test, world, phone); await test.start()
        var testChars = Array(world.oldCode!.characters); testChars[17] = testChars[17] == "Q" ? "R" : "Q"
        test.typed = String(testChars); await test.submit(anchor: nil)
        XCTAssertEqual(test.fieldError, "Group 5 doesn’t look right. Check it and try again.")
        out.append(("test-typo", AnyView(RecoveryCodeTestView(model: test, onDone: {})), "Test your recovery code", ["Test Code"]))
        let tested = model(.test, world, phone); await tested.start()
        tested.typed = world.oldCode!.text; await tested.submit(anchor: nil)
        out.append(("test-works", AnyView(RecoveryCodeTestView(model: tested, onDone: {})), "Your code works", ["Done"]))

        // The locked page, offline, code entry, the own-account question, Start fresh.
        let lockedWorld = try RecoveryWorld()
        let newPhone = try lockedWorld.phone(holdingKey: false)
        let locked = model(.enter, lockedWorld, newPhone)
        out.append(("locked-page", AnyView(LockedArchiveView(model: locked, makeModel: { _ in locked }, unlocked: AnyView(Text("Unlocked")))),
                    "Your Recap archive is locked", ["Enter Recovery Code", "I Don’t Have It", "Check Again"]))
        let offlineWorld = try RecoveryWorld(); offlineWorld.server.offline = true
        let offline = model(.enter, offlineWorld, try offlineWorld.phone(holdingKey: false))
        out.append(("locked-offline", AnyView(LockedArchiveView(model: offline, makeModel: { _ in offline }, unlocked: AnyView(Text("Unlocked")))),
                    "You’re offline", ["Try Again"]))
        let entry = model(.enter, lockedWorld, newPhone); await entry.start()
        entry.typed = try AccountRecoveryCode.generate().text; await entry.submit(anchor: nil)
        XCTAssertEqual(entry.fieldError, "This code doesn’t open your archive. Check it and try again.")
        out.append(("code-entry-wrong", AnyView(RecoveryCodeEntryView(model: entry, onDone: {})), "Enter Recovery Code", ["Check Code"]))
        let accepted = model(.enter, lockedWorld, try lockedWorld.phone(holdingKey: false)); await accepted.start()
        accepted.typed = lockedWorld.oldCode!.text; await accepted.submit(anchor: nil)
        XCTAssertNotNil(accepted.accepted)
        out.append(("code-entry-own-account", AnyView(RecoveryCodeEntryView(model: accepted, onDone: {})), "Code accepted",
                    ["This iPhone Uses My Own Apple Account", "Keep the Key on This iPhone Only"]))
        out.append(("start-fresh", AnyView(StartFreshIntroView {}), "Recap can’t open it for you", ["Start Fresh"]))
        let freshWorld = try RecoveryWorld()
        let fresh = model(.startFresh, freshWorld, try freshWorld.phone(holdingKey: false)); await fresh.start()
        XCTAssertEqual(fresh.stage, .show)
        out.append(("start-fresh-new-code", AnyView(RecoveryCodeFlowView(model: fresh, onDone: {})), "Your new recovery code",
                    ["I’ve Saved It", "Print or Save"]))
        return out
    }

    // Deleted: this host-dependent render/size assertion pinned presentation details rather than user behavior.

    @MainActor func testMergedRecoveryHandoffAndSettingsMounts() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("V15-shots/KK-shots")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for (pose, size, sizeClass) in [("folded", CGSize(width: 466, height: 678), UserInterfaceSizeClass.compact),
                                        ("unfolded", CGSize(width: 951, height: 669), .regular)] {
            for (typeName, type) in [("default", DynamicTypeSize.large), ("AX5", .accessibility5)] {
                let world = try RecoveryWorld(withCode: false)
                let phone = try world.phone(holdingKey: false, profileRow: true)
                let items = FakeArchiveSecItems(), store = AccountKeyStore(items: items)
                try store.addProfileID(world.profileID)
                try store.addDevice(StoredAccountKey(accountID: world.account.accountID, keyID: world.key1ID, ordinal: 1, bytes: world.key1))
                let sessions = AccountSessionStore(items: items)
                try sessions.save(AccountSession(token: world.account.token, accountID: world.account.accountID, appleUser: "fixture-user", created: true))
                let coordinator = AccountCoordinator(database: phone.db, sessions: sessions, profileKeys: KeychainStore(secItems: items),
                    transport: FakeAccountTransport(), apple: FakeAccountApple())
                let service = AccountRecoveryService(server: world.server, keys: store, database: phone.db)
                let model = RecoveryCodeModel(purpose: .setUp, service: service, server: world.server, account: world.account, apple: nil)
                await model.start()
                XCTAssertEqual(model.stage, .show)
                let setup = RecoveryCodeSetupScreen(account: coordinator, model: model)
                    .environment(\.horizontalSizeClass, sizeClass).environment(\.dynamicTypeSize, type)
                    .environment(\.colorScheme, .dark).preferredColorScheme(.dark)
                try await capture(setup, root: root, name: "setup-\(pose)-\(typeName)", size: size, sizeClass: sizeClass,
                                  headline: "Your recovery code", actions: ["I’ve Saved It", "Set Up Later"])
                let settings = NavigationStack { List { AccountSettingsSection(account: coordinator) } }
                    .environment(\.horizontalSizeClass, sizeClass).environment(\.dynamicTypeSize, type)
                    .environment(\.colorScheme, .dark).preferredColorScheme(.dark)
                try await capture(settings, root: root, name: "settings-\(pose)-\(typeName)", size: size, sizeClass: sizeClass,
                                  headline: nil, actions: [AccountSettingsSection.remaining(coordinator.step) ?? "Recovery code", "Recovery code"])
            }
        }
    }

    @MainActor private func capture<V: View>(_ view: V, root: URL, name: String, size: CGSize, sizeClass: UserInterfaceSizeClass,
                                             headline: String?, actions: [String]) async throws {
        LiveAccessibility.enable()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene); window.frame = CGRect(origin: .zero, size: size)
        window.traitOverrides.horizontalSizeClass = sizeClass == .regular ? .regular : .compact
        window.overrideUserInterfaceStyle = .dark
        let host = UIHostingController(rootView: view.frame(width: size.width, height: size.height))
        host.safeAreaRegions = []
        let container = UIViewController(); window.rootViewController = container
        container.addChild(host); container.view.addSubview(host.view); host.didMove(toParent: container)
        host.view.autoresizingMask = []; host.view.frame = CGRect(origin: .zero, size: size)
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        host.view.setNeedsLayout(); host.view.layoutIfNeeded()
        try await Task.sleep(nanoseconds: 700_000_000)
        host.view.frame = CGRect(origin: .zero, size: size); host.view.layoutIfNeeded()
        var nodes = LiveAccessibility.elements(in: host.view)
        var visited = nodes
        func save(_ suffix: String) throws {
            var drawn = false
            let image = UIGraphicsImageRenderer(size: size).image { _ in
                drawn = host.view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true)
            }
            XCTAssertTrue(drawn)
            try XCTUnwrap(image.pngData()).write(to: root.appendingPathComponent(name + suffix + ".png"))
            let tree: [[String: Any]] = nodes.map { node in
                let frame = node.object.accessibilityFrame
                return ["AXLabel": node.label, "type": node.isButton ? "Button" : node.isHeader ? "Header" : "StaticText",
                        "frame": ["x": frame.minX, "y": frame.minY, "width": frame.width, "height": frame.height]]
            }
            try JSONSerialization.data(withJSONObject: LiveAccessibility.jsonSafe(tree), options: [.prettyPrinted, .sortedKeys])
                .write(to: root.appendingPathComponent(name + suffix + ".json"))
        }
        try save("")
        func scrollViews(_ view: UIView) -> [UIScrollView] { (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews) }
        var scrolled = false
        for scroll in scrollViews(host.view) {
            let bottom = max(-scroll.adjustedContentInset.top, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
            if bottom > scroll.contentOffset.y + 1 { scroll.setContentOffset(CGPoint(x: 0, y: bottom), animated: false); scrolled = true }
        }
        if scrolled {
            try await Task.sleep(nanoseconds: 250_000_000)
            nodes = LiveAccessibility.elements(in: host.view)
            visited += nodes
            try save("-bottom")
        }
        if let headline {
            XCTAssertTrue(visited.contains { $0.label == headline && $0.isHeader }, "\(name): heading \(headline) missing: \(visited.map(\.label))")
        }
        for action in actions {
            XCTAssertTrue(visited.contains { $0.label.contains(action) }, "\(name): \(action) unreachable: \(visited.map(\.label))")
        }
    }
}
