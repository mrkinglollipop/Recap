import XCTest
import SwiftUI
import UIKit
@testable import Recap

final class ClaudeFeedRenderTests: XCTestCase {
    @MainActor func testActivityAndRecapFoldedUnfoldedDefaultAndLargestType() async throws {
        let f = try ClaudeFeedTests.Fixture()
        await f.start([ClaudeFeedTests.item(1,"save_to_recap")])
        let received = await f.client.refresh(); XCTAssertTrue(received)
        let card = try XCTUnwrap(f.local.repository.recapConversations().first)
        let uploader = MirrorUploader(database:f.local.storage.database,http:ControlledMirrorHTTP(),readPriority:.userInitiated,defaults:UserDefaults(suiteName:"mcp7-render-"+UUID().uuidString)!)
        await uploader.bind(f.session); uploader.setEnabled(true)
        defer { uploader.stop() }
        let asks = AskCoordinator(database:f.local.storage.database,service:nil,choices:AskModelSettings(keys:FakeKeys()))
        let root = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("MCP7-shots")
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        for (pose,size,sizeClass) in [("folded",CGSize(width:466,height:678),UserInterfaceSizeClass.compact),("unfolded",CGSize(width:951,height:669),.regular)] {
            for (typeName,type) in [("default",DynamicTypeSize.large),("AX5",.accessibility5)] {
                try await capture(Form { MirrorSettingsSection(uploader:uploader,feed:f.client) }
                    .environment(\.dynamicTypeSize,type).environment(\.colorScheme,.dark).preferredColorScheme(.dark),
                    root:root,name:"activity-\(pose)-\(typeName)",size:size,sizeClass:sizeClass,headline:"Recap in Claude",action:"Undo Garden planning")
                try await capture(RecapView(conversation:card,playback:nil)
                    .environment(\.askCoordinator,asks).environment(\.dynamicTypeSize,type).environment(\.colorScheme,.dark).preferredColorScheme(.dark),
                    root:root,name:"recap-\(pose)-\(typeName)",size:size,sizeClass:sizeClass,headline:"From Claude",action:"")
            }
        }
    }
    @MainActor func testNativeUndoControlDeletesAddition() async throws {
        let f = try ClaudeFeedTests.Fixture()
        await f.start([ClaudeFeedTests.item(1,"save_to_recap")])
        let result = await f.client.refresh(); XCTAssertTrue(result)
        try await LiveAccessibility.host(Form { ClaudeActivityList(feed:f.client) },size:CGSize(width:466,height:678)) { view in
            try await Task.sleep(for:.milliseconds(400))
            let undo = try XCTUnwrap(LiveAccessibility.elements(in:view).first { $0.label == "Undo Garden planning" && $0.isButton })
            XCTAssertGreaterThanOrEqual(undo.object.accessibilityFrame.width,44)
            XCTAssertGreaterThanOrEqual(undo.object.accessibilityFrame.height,44)
            XCTAssertTrue(undo.object.accessibilityActivate())
            for _ in 0..<100 {
                if f.client.activity.first?.undone == true { break }
                try await Task.sleep(for:.milliseconds(20))
            }
            XCTAssertEqual(try f.count("outside_import"),0)
            XCTAssertTrue(LiveAccessibility.elements(in:view).contains { $0.label == "Removed · by Claude" })
        }
    }
    @MainActor func testMCP4EditAndDeleteActivityFoldedAndUnfolded() async throws {
        let f = try ClaudeEditsTests.Fixture(); try await f.seed()
        f.wire.items = [ClaudeFeedTests.item(2,"save_to_recap",title:"Old meeting")]
        let second = await f.client.refresh(); XCTAssertTrue(second)
        let deleteID = try f.scalar("SELECT MAX(id) FROM conversation")
        var edit = f.payload(); edit.changes = ["title":.string("Revised garden plan")]
        let changed = await f.deliver("update_recap",edit); XCTAssertTrue(changed)
        var deletion = f.payload(); deletion.conversation_id = String(deleteID)
        let deleted = await f.deliver("delete_conversation",deletion,id:20); XCTAssertTrue(deleted)
        let root = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("MCP4P-shots")
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        for (pose,size,sizeClass) in [("folded",CGSize(width:466,height:678),UserInterfaceSizeClass.compact),("unfolded",CGSize(width:951,height:669),.regular)] {
            for (name,type) in [("default",DynamicTypeSize.large),("AX5",.accessibility5)] {
                try await capture(Form { ClaudeActivityList(feed:f.client) }
                    .environment(\.dynamicTypeSize,type).preferredColorScheme(.dark),root:root,name:"activity-\(pose)-\(name)",size:size,sizeClass:sizeClass,headline:"Claude activity",action:"Undo Updated recap")
            }
        }
        XCTAssertTrue(f.client.activity.contains { $0.kind == "delete_conversation" && $0.undoReason != nil })
        XCTAssertTrue(f.client.activity.contains { $0.kind == "update_recap" && !$0.undone })
    }

    @MainActor private func capture<V: View>(_ view: V, root: URL, name: String, size: CGSize,
        sizeClass: UserInterfaceSizeClass, headline: String, action: String) async throws {
        LiveAccessibility.enable()
        let animations = UIView.areAnimationsEnabled
        UIView.setAnimationsEnabled(false)
        defer { UIView.setAnimationsEnabled(animations) }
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
        XCTAssertTrue(nodes.contains { $0.label == headline }, "\(name): heading missing: \(nodes)")

        var visitedNodes = nodes

        func save(_ suffix: String) throws {
            // Capture backing layers: drawHierarchy can omit reused SwiftUI text between hosts.
            let image = UIGraphicsImageRenderer(size:size).image { context in
                host.view.layer.render(in: context.cgContext)
            }
            try XCTUnwrap(image.pngData()).write(to:root.appendingPathComponent(name+suffix+".png"))
            let tree: [[String:Any]] = nodes.map { node in
                let frame = node.object.accessibilityFrame
                return ["AXLabel":node.label, "AXValue":node.object.accessibilityValue ?? "", "type":node.isButton ? "Button" : node.isHeader ? "Header" : "StaticText",
                        "frame":["x":frame.minX,"y":frame.minY,"width":frame.width,"height":frame.height]]
            }
            let bounds = host.view.bounds
            let nativeRoot: [[String:Any]] = [["type":"Application","AXLabel":"Native host","frame":["x":0,"y":0,"width":bounds.width,"height":bounds.height],"children":tree]]
            try JSONSerialization.data(withJSONObject: LiveAccessibility.jsonSafe(nativeRoot), options:[.prettyPrinted,.sortedKeys]).write(to:root.appendingPathComponent(name+suffix+".json"))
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
        if !action.isEmpty { XCTAssertTrue(visitedNodes.contains { $0.label.contains(action) && $0.isButton }, "Action not reachable: \(name)") }

    }
}
