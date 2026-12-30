import XCTest
import SwiftUI
import UIKit
import Security
@testable import Recap

final class AccountKeyRenderTests: XCTestCase {
    @MainActor func testKeyPanelsFoldedUnfoldedDefaultAndLargestType() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("V15-shots/K2A-shots")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for (pose,size,sizeClass) in [("folded",CGSize(width:466,height:678),UserInterfaceSizeClass.compact),("unfolded",CGSize(width:951,height:669),.regular)] {
            for (typeName,type) in [("default",DynamicTypeSize.large),("AX5",.accessibility5)] {
                for panel in ["making","connection","keychain","waiting","bad-key","ready"] {
                    let store = RecordingAccountKeys(), server = MemoryAccountKeyServer()
                    let adoption = AccountKeyAdoption(store:store,transport:server)
                    let session = AccountSession(token:"fixture",accountID:"fixture-account",appleUser:"fixture",created:true)
                    let profile = String(repeating:"a",count:32)
                    if panel == "connection" { server.error = URLError(.notConnectedToInternet) }
                    if panel == "keychain" { store.items.statuses["copyMatching"] = [errSecInteractionNotAllowed] }
                    if panel == "waiting" || panel == "bad-key" {
                        let id = String(repeating:"b",count:32)
                        server.rows = [.init(keyId:id,ordinal:1,registeredAt:1,anchored:true,superseded:false)]
                        if panel == "bad-key" {
                            try store.addSynced(.init(accountID:session.accountID,keyID:id,ordinal:1,bytes:Data(repeating:9,count:32)))
                            server.meta[ArchiveProfileRecord.objectKey] = ArchiveProfileRecord(masterKey:try ArchiveMasterKey(keyData:Data(repeating:8,count:32),profileID:profile)).encoded
                        }
                    }
                    if panel != "making" { await adoption.arrive(session:session,profileID:profile) }
                    let headline = panel == "keychain" ? "Recap couldn’t save your key" : panel == "ready" ? "Your key is ready" : "Making your key"
                    let action = ["connection","keychain"].contains(panel) ? "Try Again" : ["waiting","bad-key"].contains(panel) ? "Check Again" : "Set Up Later"
                    let view = ScrollView {
                        VStack(alignment:.leading,spacing:24) {
                            if panel == "ready" {
                                Text("Your key is ready").font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                                Text("Next: your recovery code. Recovery code setup will be available in a later update. Nothing is backed up yet.")
                            } else { AccountKeySetupView(adoption:adoption,retry:{}) }
                            Button("Set Up Later") {}.buttonStyle(.bordered)
                        }.frame(maxWidth:480).frame(maxWidth:.infinity).padding(24)
                    }.controlSize(.large).environment(\.dynamicTypeSize,type).environment(\.colorScheme,.dark).preferredColorScheme(.dark)
                    try await capture(view,root:root,name:"\(panel)-\(pose)-\(typeName)",size:size,sizeClass:sizeClass,headline:headline,action:action)
                }
            }
        }
    }
    @MainActor private func capture<V: View>(_ view: V, root: URL, name: String, size: CGSize,
        sizeClass: UserInterfaceSizeClass, headline: String, action: String) async throws {
        LiveAccessibility.enable()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene); window.frame = CGRect(origin:.zero,size:size)
        window.traitOverrides.horizontalSizeClass = sizeClass == .regular ? .regular : .compact
        window.overrideUserInterfaceStyle = .dark
        let host = UIHostingController(rootView: view.frame(width:size.width,height:size.height))
        host.safeAreaRegions = []
        let container = UIViewController(); window.rootViewController = container
        container.addChild(host); container.view.addSubview(host.view); host.didMove(toParent: container)
        host.view.autoresizingMask = []; host.view.frame = CGRect(origin:.zero,size:size)
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        host.view.setNeedsLayout(); host.view.layoutIfNeeded()
        try await Task.sleep(nanoseconds:500_000_000)
        host.view.frame = CGRect(origin:.zero,size:size); host.view.layoutIfNeeded()
        var nodes = LiveAccessibility.elements(in: host.view)
        XCTAssertTrue(nodes.contains { $0.label == headline && $0.isHeader }, "\(name): heading missing: \(nodes)")
        XCTAssertTrue(nodes.contains { $0.label.contains(action) && $0.isButton }, "\(name): action missing: \(nodes)")
        var visitedNodes = nodes
        if name.hasPrefix("name-color") { XCTAssertTrue(nodes.contains { $0.label == "Name" }) }
        func save(_ suffix: String) throws {
            var drawn = false
            let image = UIGraphicsImageRenderer(size:size).image { _ in
                drawn = host.view.drawHierarchy(in:CGRect(origin:.zero,size:size),afterScreenUpdates:true)
            }
            XCTAssertTrue(drawn)
            try XCTUnwrap(image.pngData()).write(to:root.appendingPathComponent(name+suffix+".png"))
            let tree: [[String:Any]] = nodes.map { node in
                let frame = node.object.accessibilityFrame
                return ["AXLabel":node.label, "type":node.isButton ? "Button" : node.isHeader ? "Header" : "StaticText",
                        "frame":["x":frame.minX,"y":frame.minY,"width":frame.width,"height":frame.height]]
            }
            try JSONSerialization.data(withJSONObject: LiveAccessibility.jsonSafe(tree), options:[.prettyPrinted,.sortedKeys]).write(to:root.appendingPathComponent(name+suffix+".json"))
        }
        try save("")
        // Save the bottom of long AX5 forms too: a screenshot of only the title is not proof of reachable controls.
        func scrollViews(_ view: UIView) -> [UIScrollView] {
            (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
        }
        let scrolls = scrollViews(host.view)
        var scrolled = false
        for scroll in scrolls {
            let bottom = max(-scroll.adjustedContentInset.top,scroll.contentSize.height-scroll.bounds.height+scroll.adjustedContentInset.bottom)
            if bottom > scroll.contentOffset.y+1 { scroll.setContentOffset(CGPoint(x:0,y:bottom),animated:false); scrolled = true }
        }
        if scrolled {
            try await Task.sleep(nanoseconds:200_000_000)
            nodes = LiveAccessibility.elements(in:host.view)
            visitedNodes += nodes
            try save("-bottom")
        }
        if name.hasPrefix("name-color") {
            let colours = Set(visitedNodes.filter { ["Cyan","Blue","Purple","Pink","Orange","Green"].contains($0.label) && $0.isButton }.map(\.label))
            XCTAssertEqual(colours, ["Cyan","Blue","Purple","Pink","Orange","Green"], "All six colors must be reachable, including after scrolling at AX5")
        }
    }
}
