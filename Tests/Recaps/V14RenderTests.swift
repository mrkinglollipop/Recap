import XCTest
import SwiftUI
import UIKit
@testable import Recap

@MainActor final class V14RenderTests: XCTestCase {
    func testPlainStatesAndWarningsKeepTechnicalTextInDiagnostics() throws {
        var model = PendantPauseUIReviewTests.fixture("recording")
        XCTAssertEqual(model.title, "Recording")
        model.state = "Connection stopped after 5 failures"; model.connected = false
        model.warning = "CBErrorDomain code 6: private transport detail"
        XCTAssertEqual(model.title, "Not Connected")
        XCTAssertFalse(try XCTUnwrap(model.warningText).contains("CBErrorDomain"))
        XCTAssertEqual(model.warning, "CBErrorDomain code 6: private transport detail")
        model.pause = .pausedUntilResumed
        XCTAssertEqual(model.title, "Paused", "A user pause survives disconnection")
        XCTAssertEqual(model.mainButtonTitle, "Resume Now")
        model.pauseOutcome = CapturePauseOutcome(text: "Resume failed · still paused: SQLite error 13", whilePaused: true)
        XCTAssertEqual(model.visibleOutcome, "Recording is still paused because Resume could not be saved.")
        model.firmwareState = .uploading(0.42)
        XCTAssertEqual(model.title, "Updating", "Firmware maintenance takes precedence over a user pause")
        model.firmwareState = .idle; model.pause = nil; model.paired = false
        XCTAssertEqual(model.title, "Pair Your Pendant")
        XCTAssertEqual(model.mainButtonTitle, "Pair Pendant")
    }

    func testPendantAndDiagnosticsMatrix() async throws {
        let clock = ManualScheduler(), transport = ScriptedTransport(), persistence = MemoryPersistence()
        clock.now = UInt64(Date().timeIntervalSince1970 * 1000)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "V14.Render"))
        defer { defaults.removePersistentDomain(forName: "V14.Render") }
        let session = CaptureSession(transport: transport, persistence: persistence, scheduler: clock, preferences: defaults)
        session.start(); transport.emit(.power(true))
        let device = UUID(); session.select(device); transport.emit(.connected(device))
        transport.emit(.characteristics([OmiGATT.audioData], primary: true)); transport.emit(.subscribed(OmiGATT.audioData))
        transport.emit(.value(OmiGATT.battery, Data([82])))
        transport.emit(.value(OmiGATT.firmware, Data("3.0.20".utf8)))
        transport.emit(.value(OmiGATT.codec, Data([21])))
        let transcripts = TranscriptsModel()
        transcripts.chunks = [TranscriptChunk(id: 1, segmentID: 1, start: Double(clock.now) / 1000,
            end: Double(clock.now) / 1000 + 30, text: "Cedar boards for the deck. The stairs will be five feet wide.", audioPath: "fixture")]
        for (pose, size, sizeClass) in [("folded", CGSize(width: 466, height: 678), UIUserInterfaceSizeClass.compact),
                                        ("unfolded", CGSize(width: 951, height: 669), .regular),
                                        ("17promax", CGSize(width: 440, height: 956), .compact)] {
            for (typeName, type) in [("default", DynamicTypeSize.large), ("AX5", .accessibility5)] {
                for (mode, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
                    let suffix = "\(pose)-\(typeName)-\(mode)"
                    for state in ["recording", "paused-time", "not-connected", "unpaired", "updating", "warning"] {
                        var model = PendantPauseUIReviewTests.fixture(["unpaired", "updating", "warning"].contains(state) ? "recording" : state)
                        if state == "unpaired" { model.paired = false; model.connected = false; model.pause = nil; model.battery = nil; model.lastPacket = nil }
                        if state == "updating" { model.firmwareState = .uploading(0.42) }
                        if state == "warning" { model.warning = "Transport raw error 0xDEADBEEF" }
                        let required = [model.title, model.detail, "Pendant Settings"] + (state == "updating" ? ["Installing Update", "Cancel"] : model.mainButtonTitle.map { [$0] } ?? ["15 min", "Until I resume"])
                        try await capture(NavigationStack { PendantStatus(model: model).navigationTitle("Pendant").navigationBarTitleDisplayMode(.inline) },
                            name: "pendant-\(state)-\(suffix)", size: size, sizeClass: sizeClass, type: type, scheme: scheme,
                            required: required, forbidden: ["0xDEADBEEF", "Firmware Update", "Not paired"])
                    }
                    try await capture(NavigationStack { CaptureDashboard(session: session, pair: {}, forget: {}).navigationTitle("Capture").navigationBarTitleDisplayMode(.inline) },
                        name: "capture-\(suffix)", size: size, sizeClass: sizeClass, type: type, scheme: scheme,
                        required: ["Pendant", "Microphone", "Today", "Audio Format", "Recorded", "Technical Details", "Pair Pendant"],
                        forbidden: ["Pair Omi", "LIVE CAPTURE", "near-full-scale", "ring records"])
                    try await capture(NavigationStack { TranscriptsView(model: transcripts).navigationBarTitleDisplayMode(.inline) }.environment(\.askScreenHandoff, true),
                        name: "transcripts-\(suffix)", size: size, sizeClass: sizeClass, type: type, scheme: scheme,
                        required: ["Transcripts", "Catch Up Now", "Cedar boards", "Play Audio", "Export Data for Support"], forbidden: [])
                }
            }
        }
    }

    private func capture<V: View>(_ view: V, name: String, size: CGSize, sizeClass: UIUserInterfaceSizeClass,
        type: DynamicTypeSize, scheme: ColorScheme, required: [String], forbidden: [String]) async throws {
        LiveAccessibility.enable()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene); window.frame = CGRect(origin: .zero, size: size)
        window.traitOverrides.horizontalSizeClass = sizeClass
        window.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
        let root = view.environment(\.dynamicTypeSize, type).environment(\.colorScheme, scheme)
            .environment(\.horizontalSizeClass, sizeClass == .regular ? .regular : .compact)
            .environment(\.locale, Locale(identifier: "en_US")).environment(\.pendantIconMotionDisabled, true)
            .preferredColorScheme(scheme).frame(width: size.width, height: size.height)
        let host = UIHostingController(rootView: root); host.safeAreaRegions = []
        let container = UIViewController(); window.rootViewController = container
        container.addChild(host); container.view.addSubview(host.view); host.didMove(toParent: container)
        window.makeKeyAndVisible(); host.view.frame = window.bounds
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        host.view.layoutIfNeeded(); try await Task.sleep(for: .milliseconds(220))
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("V14-shots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var labels: [String] = []
        func save(_ suffix: String) throws {
            host.view.frame = CGRect(origin: .zero, size: size); host.view.layoutIfNeeded()
            let nodes = LiveAccessibility.elements(in: host.view)
            labels += nodes.map(\.label)
            for node in nodes where node.isButton && !node.object.accessibilityFrame.isEmpty {
                let frame = node.object.accessibilityFrame
                // Only inspect controls visible in the current viewport, excluding native navigation chrome.
                let action = ["Resume Now", "Try Again", "Pair Pendant", "Cancel", "Sync Now", "Pendant Settings", "Catch Up Now", "Export Data for Support"].contains(node.label)
                    || ["15 min", "1 hour", "4 hours"].contains { node.label.hasPrefix($0) } || node.label == "Until I resume" || node.label == "Until…"
                if action && frame.minY >= 50 && frame.maxY <= size.height {
                    XCTAssertGreaterThanOrEqual(frame.height, 43, "\(name): \(node)")
                }
            }
            var drawn = false
            let image = UIGraphicsImageRenderer(size: size).image { _ in
                drawn = host.view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true)
            }
            XCTAssertTrue(drawn)
            try XCTUnwrap(image.pngData()).write(to: folder.appendingPathComponent(name + suffix + ".png"))
            let tree: [[String: Any]] = nodes.map {
                let frame = $0.object.accessibilityFrame
                return ["label": $0.label, "value": $0.object.accessibilityValue ?? "", "button": $0.isButton,
                        "x": frame.minX, "y": frame.minY, "width": frame.width, "height": frame.height]
            }
            try JSONSerialization.data(withJSONObject: LiveAccessibility.jsonSafe(tree), options: [.prettyPrinted, .sortedKeys])
                .write(to: folder.appendingPathComponent(name + suffix + ".json"))
        }
        try save("")
        func scrollViews(_ view: UIView) -> [UIScrollView] {
            (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap { scrollViews($0) }
        }
        for step in 1...20 {
            var moved = false
            for scroll in scrollViews(host.view) {
                let bottom = max(-scroll.adjustedContentInset.top, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
                let next = min(bottom, scroll.contentOffset.y + scroll.bounds.height * 0.65)
                if next > scroll.contentOffset.y + 1 { moved = true; scroll.setContentOffset(CGPoint(x: 0, y: next), animated: false) }
            }
            if !moved { break }
            try await Task.sleep(for: .milliseconds(100)); try save("-scroll\(step)")
        }
        for word in required { XCTAssertTrue(labels.contains { $0.localizedCaseInsensitiveContains(word) }, "\(name) missing \(word): \(labels)") }
        for word in forbidden { XCTAssertFalse(labels.contains { $0.contains(word) }, "\(name) includes \(word)") }
    }
}
