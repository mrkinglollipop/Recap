import XCTest
import SwiftUI
@testable import Recap

/// On the pinned OS this captures the same timeline as a semantic Label and a custom Button.
/// The two frame attachments distinguish live bar movement from a toolbar's static image extraction.
final class AskIconToolbarTests: XCTestCase {
    @MainActor func testToolbarLabelExtractionComparedWithCustomLiveView() async throws {
        let view = NavigationStack {
            Text("Toolbar animation diagnostic").toolbar {
                ToolbarItem(placement: .bottomBar) {
                    Button {} label: {
                        Label { Text("Label baseline") } icon: { AskMark(phase: .thinking) }
                    }.labelStyle(.iconOnly).accessibilityLabel("Label baseline")
                }
                ToolbarSpacer(.flexible, placement: .bottomBar)
                ToolbarItem(placement: .bottomBar) {
                    Button {} label: { AskMark(phase: .thinking) }
                        .accessibilityLabel("Custom live")
                }
            }
        }.environment(\.scenePhase, .active)
        try await LiveAccessibility.host(view, size: CGSize(width: 466, height: 678)) { host in
            try await Task.sleep(for: .milliseconds(600))
            let window = try XCTUnwrap(host.window)
            let nodes = LiveAccessibility.elements(in: host)
            XCTAssertNotNil(nodes.first { $0.label == "Custom live" })
            XCTAssertNotNil(nodes.first { $0.label == "Label baseline" })
            let first = capture(window)
            try await Task.sleep(for: .milliseconds(300))
            let second = capture(window)
            for (name, image) in [("toolbar-0", first), ("toolbar-300ms", second)] {
                let attachment = XCTAttachment(image: image); attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
            }
            // Fixed ROIs from this 466 × 678 hosted fixture; the custom ROI excludes the glass rim.
            // Normalize cropped CGImages into owned RGBA buffers: a cropped image's dataProvider
            // can still expose the full parent image storage, producing false identical counts.
            let customChanged = changedInkChannelBytes(first, second, in: CGRect(x: 340, y: 610, width: 36, height: 40))
            let baselineChanged = changedInkChannelBytes(first, second, in: CGRect(x: 30, y: 615, width: 120, height: 30))
            print("AI2 toolbar diagnostic: Label title ROI changed ink channel bytes=\(baselineChanged); custom glyph ROI changed ink channel bytes=\(customChanged)")
            XCTAssertGreaterThan(customChanged, 0, "The custom toolbar item must redraw between thinking frames")
        }
    }
    @MainActor private func capture(_ window: UIWindow) -> UIImage {
        UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
    }
    private func changedInkChannelBytes(_ a: UIImage, _ b: UIImage, in rect: CGRect) -> Int {
        let crop = CGRect(x: rect.minX * a.scale, y: rect.minY * a.scale, width: rect.width * a.scale, height: rect.height * a.scale).integral
        guard let ac = a.cgImage?.cropping(to: crop), let bc = b.cgImage?.cropping(to: crop) else { return 0 }
        let ad = rgba(ac), bd = rgba(bc)
        guard ad.count == bd.count else { return 0 }
        var changed = 0
        for i in stride(from: 0, to: ad.count, by: 4) {
            guard ad[i] < 128 || bd[i] < 128 else { continue }
            for channel in 0..<3 where ad[i + channel] != bd[i + channel] { changed += 1 }
        }
        return changed
    }
    private func rgba(_ image: CGImage) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        bytes.withUnsafeMutableBytes { storage in
            let context = CGContext(data: storage.baseAddress, width: image.width, height: image.height,
                                    bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            context?.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return bytes
    }
}
