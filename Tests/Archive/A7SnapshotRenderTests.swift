import XCTest
import SwiftUI
import UIKit
@testable import Recap

final class A7SnapshotRenderTests: XCTestCase {
    @MainActor func testBackupControlsFoldedUnfoldedAndLargestText() async throws {
        LiveAccessibility.enable()
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("A7-shots")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        var captures: [UIImage] = []
        for (pose,size) in [("folded",CGSize(width:466,height:678)),("unfolded",CGSize(width:951,height:669))] {
            for (name,type) in [("default",DynamicTypeSize.large),("AX5",.accessibility5)] {
                for warning in [false,true] {
                    let old = scene.windows.first { $0.isKeyWindow }
                    let window = UIWindow(windowScene: scene); window.frame = CGRect(origin:.zero,size:size)
                    let view = NavigationStack {
                        Form { Section("Account") {
                            SnapshotBackupControls(lastSnapshot: warning ? Int64(Date().timeIntervalSince1970*1000)-4*SnapshotBackup.day : nil,
                                size: warning ? 425*1024*1024 : 0, usage: warning ? SnapshotBackup.budget*9/10 : 0, backUp: {})
                        } }.navigationTitle("Settings")
                    }.environment(\.dynamicTypeSize,type).environment(\.colorScheme,.dark)
                    let host = UIHostingController(rootView:view.frame(width:size.width,height:size.height)); host.safeAreaRegions = []
                    window.rootViewController = host; window.overrideUserInterfaceStyle = .dark; window.makeKeyAndVisible()
                    defer { window.isHidden = true; window.rootViewController = nil; old?.makeKey() }
                    host.view.frame = CGRect(origin:.zero,size:size); host.view.layoutIfNeeded()
                    try await Task.sleep(for:.milliseconds(100))
                    let nodes = LiveAccessibility.elements(in:host.view)
                    // AX5 may put the action below the viewport; inspect after scrolling as well.
                    let image = UIGraphicsImageRenderer(size:size).image { _ in host.view.drawHierarchy(in:host.view.bounds,afterScreenUpdates:true) }
                    let label = "\(pose)-\(name)-\(warning ? "warning" : "empty")"
                    try XCTUnwrap(image.pngData()).write(to:directory.appendingPathComponent(label+".png")); captures.append(image)
                    // Use the same live accessibility shape as A4's hosted captures.
                    try JSONSerialization.data(withJSONObject:nodes.map { ["label":$0.label] },options:[.prettyPrinted,.sortedKeys]).write(to:directory.appendingPathComponent(label+".json"))
                    func scrolls(_ view:UIView)->[UIScrollView] { (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap(scrolls) }
                    for scroll in scrolls(host.view) where scroll.contentSize.height > scroll.bounds.height {
                        scroll.setContentOffset(CGPoint(x:0,y:max(0,scroll.contentSize.height-scroll.bounds.height+scroll.adjustedContentInset.bottom)),animated:false)
                    }
                    try await Task.sleep(for:.milliseconds(100))
                    XCTAssertTrue(LiveAccessibility.elements(in:host.view).contains { $0.label == "Back up now" })
                    if warning && type == .accessibility5 {
                        let bottom = UIGraphicsImageRenderer(size:size).image { _ in host.view.drawHierarchy(in:host.view.bounds,afterScreenUpdates:true) }
                        try XCTUnwrap(bottom.pngData()).write(to:directory.appendingPathComponent(label+"-bottom.png")); captures.append(bottom)
                    }
                }
            }
        }
        let width:CGFloat = 400, height:CGFloat = 600
        let sheet = UIGraphicsImageRenderer(size:CGSize(width:width*5,height:height*2)).image { _ in
            for (index,image) in captures.enumerated() {
                let scale = min(width/image.size.width,height/image.size.height)
                image.draw(in:CGRect(x:CGFloat(index%5)*width,y:CGFloat(index/5)*height,width:image.size.width*scale,height:image.size.height*scale))
            }
        }
        try XCTUnwrap(sheet.pngData()).write(to:directory.appendingPathComponent("contact.png"))
    }
}
