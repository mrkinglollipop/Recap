import XCTest
import SwiftUI
import UIKit
@testable import Recap

final class MirrorRenderTests: XCTestCase {
    @MainActor func testSettingsSectionFoldedUnfoldedDefaultAndLargestType() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("MCP3-shots")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let off = try MirrorUploaderTests.Fixture()
        let active = try MirrorUploaderTests.Fixture()
        let paused = try MirrorUploaderTests.Fixture()
        let refused = try MirrorUploaderTests.Fixture()
        defer { for fixture in [off,active,paused,refused] { fixture.uploader.stop() } }
        for fixture in [active,paused,refused] { _ = try fixture.seed(); _ = try fixture.seed(1); _ = try fixture.seed(2) }
        for fixture in [off,active,paused,refused] { await fixture.uploader.bind(fixture.session) }
        active.http.before = { _ in try? await Task.sleep(for:.seconds(120)) }
        paused.http.before = { request in if request.url?.path.hasPrefix("/v1/mirror/conversations/") == true { paused.uploader.cancelBackfill() } }
        refused.http.wire.responses = [(409,"{\"error\":\"not-writer\"}")]
        for fixture in [active,paused,refused] { fixture.uploader.setEnabled(true) }
        for _ in 0..<100 {
            if refused.uploader.message != nil && paused.uploader.completed == 1 { break }
            try await Task.sleep(for:.milliseconds(10))
        }
        XCTAssertNotNil(refused.uploader.message); XCTAssertEqual(paused.uploader.completed,1)
        for (pose,size,sizeClass) in [("folded",CGSize(width:466,height:678),UserInterfaceSizeClass.compact), ("unfolded",CGSize(width:951,height:669),.regular)] {
            for (typeName,type) in [("default",DynamicTypeSize.large),("AX5",.accessibility5)] {
                for (state,fixture,action) in [("off",off,""),("uploading",active,"Cancel upload"),("paused",paused,"Resume upload"),("writer-refused",refused,"Try again")] {
                    try await capture(NavigationStack { Form { MirrorSettingsSection(uploader:fixture.uploader) }.navigationTitle("Settings") }
                        .environment(\.dynamicTypeSize,type).environment(\.colorScheme,.dark).preferredColorScheme(.dark),
                        root:root,name:"mirror-\(state)-\(pose)-\(typeName)",size:size,sizeClass:sizeClass,headline:"Recap in Claude",action:action)
                }
            }
        }
    }
    @MainActor func testServerAndAudioFailuresRemainReadableWithRetryAtLargestType() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("FXB-shots")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let server = try MirrorUploaderTests.Fixture(sleep: { _ in try await Task.sleep(for: .seconds(120)) })
        let audio = try MirrorAudioTests.Fixture()
        defer { server.uploader.stop(); audio.close() }
        _ = try server.seed()
        server.http.response = { _ in (507,"{\"error\":\"disk-low\"}") }
        try Data(repeating: 0, count: 64).write(to: audio.file)
        await server.uploader.bind(server.session); server.uploader.setEnabled(true)
        await audio.start()
        for _ in 0..<500 {
            if server.uploader.message != nil && audio.uploader.message != nil && !server.uploader.busy && !audio.uploader.busy { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        for (name,uploader,message) in [
            ("server",server.uploader,"Recap's server couldn't take this right now. Retrying automatically."),
            ("audio",audio.uploader!,"Couldn't prepare audio for one recap. Other recaps keep uploading.")
        ] {
            XCTAssertEqual(uploader.message, message)
            for (pose,size,sizeClass) in [("folded",CGSize(width:466,height:678),UserInterfaceSizeClass.compact), ("unfolded",CGSize(width:951,height:669),.regular)] {
                for (typeName,type) in [("default",DynamicTypeSize.large),("AX5",.accessibility5)] {
                    try await capture(NavigationStack { Form { MirrorSettingsSection(uploader:uploader) }.navigationTitle("Settings") }
                        .environment(\.dynamicTypeSize,type).environment(\.colorScheme,.dark).preferredColorScheme(.dark),
                        root:root,name:"failure-\(name)-\(pose)-\(typeName)",size:size,sizeClass:sizeClass,headline:"Recap in Claude",action:"Try again",expectedMessage:message)
                }
            }
        }
    }
    @MainActor func testWriterClaimOfferFoldedUnfoldedAndLargestType() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("DEP2-shots")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let f = try MirrorUploaderTests.Fixture(); defer { f.uploader.stop() }
        f.http.wire.responses = [(200, "{\"accountId\":\"fixture-account\",\"writer\":false}")]
        await f.uploader.bind(f.session); await f.uploader.requestEnable()
        for (pose,size,sizeClass) in [("folded",CGSize(width:466,height:678),UserInterfaceSizeClass.compact), ("unfolded",CGSize(width:951,height:669),.regular)] {
            for (typeName,type) in [("default",DynamicTypeSize.large),("AX5",.accessibility5)] {
                try await capture(NavigationStack { Form {
                    MirrorSettingsSection(uploader:f.uploader,claimWriter:{ false },feed:nil)
                }.navigationTitle("Settings") }.environment(\.dynamicTypeSize,type).environment(\.colorScheme,.dark).preferredColorScheme(.dark),
                    root:root,name:"claim-\(pose)-\(typeName)",size:size,sizeClass:sizeClass,headline:"Recap in Claude",action:"Use this iPhone for Claude")
            }
        }
    }
    @MainActor func capture<V: View>(_ view: V, root: URL, name: String, size: CGSize,
        sizeClass: UserInterfaceSizeClass, headline: String, action: String, appearance: UIUserInterfaceStyle = .dark, expectedMessage: String? = nil) async throws {
        LiveAccessibility.enable()
        let animations = UIView.areAnimationsEnabled
        UIView.setAnimationsEnabled(false)
        defer { UIView.setAnimationsEnabled(animations) }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene); window.frame = CGRect(origin:.zero,size:size)
        window.traitOverrides.horizontalSizeClass = sizeClass == .regular ? .regular : .compact
        window.overrideUserInterfaceStyle = appearance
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
        XCTAssertTrue(nodes.contains { $0.label.contains("Use Recap in Claude") }, "Switch missing: \(name)")
        var visitedNodes = nodes

        func save(_ suffix: String) throws {
            // Capture backing layers: drawHierarchy can omit reused SwiftUI text between hosts.
            let image = UIGraphicsImageRenderer(size:size).image { context in
                host.view.layer.render(in: context.cgContext)
            }
            try XCTUnwrap(image.pngData()).write(to:root.appendingPathComponent(name+suffix+".png"))
            if name.hasPrefix("audio-") {
                // UIKit's composited capture includes navigation material; the layer capture
                // remains alongside it because either API can omit reused SwiftUI labels.
                let composited = UIGraphicsImageRenderer(size:size).image { _ in
                    host.view.drawHierarchy(in:host.view.bounds,afterScreenUpdates:true)
                }
                try XCTUnwrap(composited.pngData()).write(to:root.appendingPathComponent(name+suffix+"-hierarchy.png"))
            }
            let tree: [[String:Any]] = nodes.map { node in
                let frame = node.object.accessibilityFrame
                return ["AXLabel":node.label, "AXValue":node.object.accessibilityValue ?? "", "type":node.isButton ? "Button" : node.isHeader ? "Header" : "StaticText",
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
        // Form revises estimated row heights after each jump at AX5. Recalculate until
        // settled so the final screenshot actually includes the bottom, not an estimate.
        for _ in 0..<8 {
            var moved = false
            for scroll in scrolls {
                let bottom = max(-scroll.adjustedContentInset.top,scroll.contentSize.height-scroll.bounds.height+scroll.adjustedContentInset.bottom)
                if bottom > scroll.contentOffset.y+1 { scroll.setContentOffset(CGPoint(x:0,y:bottom),animated:false); moved = true; scrolled = true }
            }
            if !moved { break }
            try await Task.sleep(nanoseconds:100_000_000)
        }
        if scrolled {
            try await Task.sleep(nanoseconds:200_000_000)
            if name.hasPrefix("claim-") {
                // AX5 cells grow as the form realizes them. Recompute the real
                // bottom after layout so the complete claim label is captured.
                for _ in 0..<3 {
                    host.view.layoutIfNeeded()
                    for scroll in scrolls {
                        let bottom = max(-scroll.adjustedContentInset.top,scroll.contentSize.height-scroll.bounds.height+scroll.adjustedContentInset.bottom)
                        scroll.setContentOffset(CGPoint(x:0,y:bottom),animated:false)
                    }
                    try await Task.sleep(nanoseconds:200_000_000)
                }
            }
            nodes = LiveAccessibility.elements(in:host.view)
            visitedNodes += nodes
            try save("-bottom")
        }
        if let expectedMessage { XCTAssertTrue(visitedNodes.contains { $0.label.contains(expectedMessage) }, "Failure message not reachable: \(name)") }
        if name.contains("audio-") { XCTAssertTrue(visitedNodes.contains { $0.label.contains("Include audio") }, "Audio switch not reachable: \(name)") }
        if !action.isEmpty { XCTAssertTrue(visitedNodes.contains { $0.label.contains(action) && $0.isButton }, "Action not reachable: \(name)") }
        if name.hasPrefix("claim-") {
            let button = try XCTUnwrap(nodes.first { $0.label.contains(action) && $0.isButton }, "Claim button missing: \(name)")
            XCTAssertGreaterThanOrEqual(button.object.accessibilityFrame.minY, 0, "Claim button clipped above: \(name)")
            XCTAssertLessThanOrEqual(button.object.accessibilityFrame.maxY, size.height, "Claim button clipped below: \(name)")
        }
        if name.contains("writer-refused") { XCTAssertTrue(visitedNodes.contains { $0.label.contains("Only the writer iPhone can upload.") }, "Writer refusal not reachable") }
    }
}
