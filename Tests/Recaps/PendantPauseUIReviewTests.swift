import XCTest
import SwiftUI
import UIKit
@testable import Recap

/// Slice L1 review evidence: the Pendant sheet rendered from value fixtures, written to build/l1-ui.
/// Native renders are review evidence, not a replacement for the device/VoiceOver acceptance pass.
final class PendantPauseUIReviewTests: XCTestCase {
    /// Copied from ImportUIReviewTests.capture; only the folder differs.
    @MainActor private func capture<V: View>(_ view: V, name: String, size: CGSize, type: DynamicTypeSize = .large) async throws {
        let root = view.environment(\.dynamicTypeSize, type).environment(\.locale, Locale(identifier: "en_US"))
            .environment(\.colorScheme, .dark).preferredColorScheme(.dark).frame(width: size.width, height: size.height)
        let host = UIHostingController(rootView: root)
        host.safeAreaRegions = []
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene); window.frame = CGRect(origin: .zero, size: size)
        let container = UIViewController()
        window.overrideUserInterfaceStyle = .dark
        window.rootViewController = container
        container.addChild(host); container.view.addSubview(host.view); host.didMove(toParent: container)
        host.view.autoresizingMask = []
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        host.view.frame = window.bounds; host.view.setNeedsLayout(); host.view.layoutIfNeeded()
        try await Task.sleep(nanoseconds: 300_000_000)
        host.view.frame = CGRect(origin: .zero, size: size); host.view.layoutIfNeeded()
        let renderer = UIGraphicsImageRenderer(size: size)
        var drawn = false
        let image = renderer.image { _ in drawn = host.view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true) }
        XCTAssertTrue(drawn, "The native view must render before its image is review evidence")
        let rootURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let folder = rootURL.appendingPathComponent("build/l1-ui")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + ".png"))
    }
    /// The value-driven status inside a navigation stack, as `PendantSheet` presents it. The sheet's Close
    /// button is left out: outside a real sheet this harness floats it into the content (unchanged chrome).
    private func sheet(_ model: PendantStatusModel) -> some View {
        NavigationStack {
            PendantStatus(model: model).background(Color(uiColor: .systemGroupedBackground))
                .navigationTitle("Pendant").navigationBarTitleDisplayMode(.inline)
        }
    }
    /// 2:52 PM local today, so "Until 3:40 PM" reads as the mock's wording (R127 L1 (4): wording, not numbers).
    private static func today(_ hour: Int, _ minute: Int) -> UInt64 {
        let date = Calendar.current.date(bySettingHour: hour, minute: minute, second: 0, of: Date())!
        return UInt64(date.timeIntervalSince1970 * 1000)
    }
    static func fixture(_ state: String) -> PendantStatusModel {
        let now = today(14, 52)
        let twoMinutesAgo = UInt64(Date().timeIntervalSince1970 * 1000) - 120_000
        var model = PendantStatusModel(state: "Capturing", connected: true, battery: 82, lastPacket: twoMinutesAgo,
                                       storageStatus: "Up to date", warning: nil, pause: .recording, pauseLength: .oneHour, pauseOutcome: nil, now: now)
        switch state {
        case "recording": break
        case "paused-time": model.pause = .pausedUntil(today(15, 40)); model.lastPacket = today(13, 40)
        case "paused-resume": model.pause = .pausedUntilResumed; model.pauseLength = .untilResume; model.lastPacket = today(13, 40)
        case "paused-disconnected":
            model.pause = .pausedUntil(today(15, 40)); model.lastPacket = today(13, 40)
            model.connected = false; model.battery = nil; model.state = "Waiting for Omi"
        case "not-connected":
            model.connected = false; model.battery = nil; model.state = "Waiting for Omi"
        default: XCTFail(state)
        }
        return model
    }
    @MainActor func testRenderPauseStatesFoldedAndAtAccessibility5() async throws {
        for state in ["recording", "paused-time", "paused-resume", "paused-disconnected", "not-connected"] {
            try await capture(sheet(Self.fixture(state)), name: "09-\(state)-folded", size: CGSize(width: 466, height: 678))
            try await capture(sheet(Self.fixture(state)), name: "09-\(state)-ax5", size: CGSize(width: 466, height: 678), type: .accessibility5)
        }
        // Unfolded: the full 951 x 669 canvas, and the right pane alone (the mock's sheet spans about 540 pt of it).
        try await capture(sheet(Self.fixture("paused-time")), name: "09-paused-time-unfolded-951", size: CGSize(width: 951, height: 669))
        try await capture(sheet(Self.fixture("paused-time")), name: "09-paused-time-unfolded-pane-540", size: CGSize(width: 540, height: 669))
    }
}
