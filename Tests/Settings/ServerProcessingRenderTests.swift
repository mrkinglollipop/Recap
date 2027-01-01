import XCTest
import SwiftUI
import UIKit
import GRDB
@testable import Recap

/// Cloud stage 1 (track 1.7): Transcription's "Where Recap Does Its Work" row and its three choices, rendered folded and
/// unfolded at the default and the largest text size, with what VoiceOver reads (mockup PR 406).
final class ServerProcessingRenderTests: XCTestCase {
    private func presence(_ state: ServerProcessingPresence.State, mode: ServerProcessingMode = .serverOnly, available: Bool? = true,
                          waiting: Int = 0, held: Int = 0) -> ServerProcessingPresence {
        ServerProcessingPresence(choice: nil, mode: mode, available: available, state: state, waiting: waiting, held: held)
    }

    /// The first-recap fallback can add a row to Transcription. The destination still exposes the
    /// same three processing choices, and the selected route is an account setting.
    @MainActor func testProcessingChoicesStayOrderedAndSaveTheActivatedMode() async throws {
        let settings = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        let model = ServerProcessingSettings(settings: settings, read: {
            let choice = ServerProcessingMode.choice(settings.string(forKey: ServerProcessingMode.settingKey))
            let mode = choice ?? .serverOnly
            return (true, ServerProcessingPresence(choice: choice, mode: mode, available: true,
                                                  state: mode.usesServer ? .server : .iphone, waiting: 0))
        }, usage: { nil }, kick: {})
        let modes: [ServerProcessingMode] = [.serverFallback, .serverOnly, .iphone]
        // Find rows by their VoiceOver labels, as in the poses test. On the iOS 27.3 simulator SwiftUI can render these
        // rows without reporting their accessibilityIdentifier.
        let titles = modes.map(ServerProcessingWording.title)
        let screen = NavigationStack { ServerProcessingChoiceScreen(model: model) }.environment(\.dynamicTypeSize, .large)
        try await LiveAccessibility.host(screen, size: CGSize(width: 466, height: 678)) { view in
            var rows: [LiveAccessibility.Node] = []
            for _ in 0..<40 {
                rows = LiveAccessibility.elements(in: view).filter { titles.contains($0.label) }
                if rows.count == titles.count { break }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            XCTAssertEqual(rows.map(\.label), titles, "\(LiveAccessibility.elements(in: view))")
            XCTAssertTrue(rows.allSatisfy(\.isButton))
            XCTAssertEqual(rows.filter(\.isSelected).map(\.label), [ServerProcessingWording.title(.serverOnly)])
            XCTAssertNil(settings.string(forKey: ServerProcessingMode.settingKey), "The default is not a saved choice")

            for (title, mode) in zip(titles, modes) {
                let row = try XCTUnwrap(LiveAccessibility.revealed(in: view) { $0.label == title })
                XCTAssertTrue(LiveAccessibility.activate(row))
                XCTAssertEqual(settings.string(forKey: ServerProcessingMode.settingKey), mode.rawValue)
                XCTAssertEqual(model.presence.choice, mode)
            }
        }
    }

    /// The privacy sentence follows the selected route: only a server mode says the Recap server transcribes, and only
    /// a route without Cloud on this iPhone says no AI company sees the recordings.
    @MainActor func testThePrivacySentenceMatchesTheSelectedRoute() {
        let say = { (mode: ServerProcessingMode, cloud: Bool) in
            ServerProcessingWording.privacy(self.presence(.server, mode: mode), cloudOnPhone: cloud, recaps: "Recaps.")
        }
        XCTAssertFalse(say(.iphone, true).contains("Recap server"))
        XCTAssertFalse(say(.iphone, true).contains("No AI company"))
        XCTAssertTrue(say(.iphone, true).contains("OpenRouter"))
        XCTAssertFalse(say(.iphone, false).contains("Recap server"))
        XCTAssertTrue(say(.iphone, false).contains("No AI company"))
        XCTAssertTrue(say(.serverFallback, true).contains("OpenRouter"))
        XCTAssertTrue(say(.serverFallback, false).contains("No AI company"))
        for cloud in [true, false] {
            XCTAssertTrue(say(.serverOnly, cloud).contains("No AI company"), "Server only never sends a recording to Cloud")
        }
        // A server mode before the server has been ready here: this iPhone does the work, with Cloud if chosen.
        for mode in [ServerProcessingMode.serverOnly, .serverFallback] {
            let early = ServerProcessingWording.privacy(presence(.unavailable, mode: mode, available: false), cloudOnPhone: true, recaps: "Recaps.")
            XCTAssertTrue(early.contains("OpenRouter"))
            XCTAssertFalse(early.contains("No AI company"))
            XCTAssertFalse(early.contains("Recap server"))
        }
    }

    /// Server only's wait says how to get out of it wherever it shows (Transcription's line, Home, the choice screen), in
    /// the held notice's plain words: whatever keeps the server from answering, another option transcribes on this iPhone.
    func testServerOnlysWaitSaysHowToGetOut() throws {
        let exit = "choose another option in Where Recap Does Its Work to transcribe them on this iPhone"
        XCTAssertEqual(ServerProcessingWording.waitExit, exit)
        for available in [true, false] {
            let waiting = presence(.waiting, available: available, waiting: 2)
            let now = try XCTUnwrap(ServerProcessingWording.now(waiting))
            XCTAssertTrue(now.text.contains("Recordings are safe on this iPhone"))
            XCTAssertTrue(now.text.contains(exit), now.text)
            XCTAssertTrue(try XCTUnwrap(ServerProcessingWording.homeNotice(waiting)).contains(exit), "Home shows the way out too")
        }
        let refused = try XCTUnwrap(ServerProcessingWording.unavailableNotice(presence(.waiting, available: false, waiting: 2)))
        XCTAssertTrue(refused.contains(exit), refused)
        // Not waiting: no way out to give.
        XCTAssertNil(ServerProcessingWording.unavailableNotice(presence(.server)))
        XCTAssertFalse(try XCTUnwrap(ServerProcessingWording.unavailableNotice(presence(.unavailable, mode: .serverFallback, available: false))).contains(exit))
        XCTAssertFalse(try XCTUnwrap(ServerProcessingWording.now(presence(.server))).text.contains(exit))
    }

    /// Recaps are written by the First Recap model from the text unless On-Device Only is on: the privacy sentence says
    /// "on this iPhone" only then, in every route, and keeps "No AI company sees your recordings" where it was true.
    @MainActor func testThePrivacySentenceSaysWhereRecapsAreReallyWritten() throws {
        let cloudModel = ServerProcessingWording.recaps(onDeviceOnly: false, model: "claude-opus-5-5")
        let onDevice = ServerProcessingWording.recaps(onDeviceOnly: true, model: "claude-opus-5-5")
        XCTAssertEqual(cloudModel, "Recaps are written by \(AIModels.fullTitle(model: "claude-opus-5-5")) from the text.")
        XCTAssertFalse(cloudModel.contains("this iPhone"))
        XCTAssertEqual(onDevice, "Recaps are written on this iPhone.")
        for mode in ServerProcessingMode.allCases {
            for state in [ServerProcessingPresence.State.server, .waiting, .fallingBack, .unavailable, .iphone] {
                let off = ServerProcessingWording.privacy(presence(state, mode: mode), cloudOnPhone: false, recaps: cloudModel)
                XCTAssertTrue(off.hasSuffix(cloudModel), "\(mode) \(state): \(off)")
                XCTAssertFalse(off.contains("written on this iPhone"), "\(mode) \(state): On-Device Only is off")
                XCTAssertTrue(off.contains("No AI company sees your recordings"), "\(mode) \(state): no Cloud, so no AI company hears audio")
                let on = ServerProcessingWording.privacy(presence(state, mode: mode), cloudOnPhone: false, recaps: onDevice)
                XCTAssertTrue(on.hasSuffix("Recaps are written on this iPhone."), "\(mode) \(state)")
            }
        }
        // The live reading follows the account's own On-Device Only switch and First Recap model.
        let settings = try AccountSettings(database: RecapDatabase(path: ":memory:"))
        XCTAssertFalse(ServerProcessingWording.recaps(settings).contains("this iPhone"))
        try OwnModelSelection(defaults: settings, items: FakeArchiveSecItems())
            .activate(endpoint: OwnModelEndpoint("desk.local:1234"), model: .init(id: "fixture"), key: nil)
        XCTAssertEqual(ServerProcessingWording.recaps(settings), "Your first recap is written on your computer using text, not audio.")
        settings.set(true, forKey: "processing.onDeviceOnly")
        XCTAssertEqual(ServerProcessingWording.recaps(settings), "Recaps are written on this iPhone.")
    }

    @MainActor func testTranscriptionAndTheChoiceInBothPosesAndTypeSizes() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("SRV-shots")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for (pose, size, sizeClass) in [("folded", CGSize(width: 466, height: 678), UserInterfaceSizeClass.compact),
                                      ("unfolded", CGSize(width: 951, height: 669), .regular)] {
            for (typeName, type) in [("default", DynamicTypeSize.large), ("AX5", .accessibility5)] {
                let transcriber = TranscriberSettings(defaults: try AccountSettings(database: RecapDatabase(path: ":memory:")), keys: FakeProviderKeys())
                let provider = ProviderSettings(defaults: try AccountSettings(database: RecapDatabase(path: ":memory:")), keys: FakeProviderKeys())

                let pilot = Box<ServerFirstRecapPilot.Admission>(.off)
                let database = try RecapDatabase(path: ":memory:", firstRecapAdmission: { pilot.value })
                let defaults = try AccountSettings(database: database)
                XCTAssertTrue(defaults.set(ServerProcessingMode.serverOnly.rawValue, forKey: ServerProcessingMode.settingKey))
                let ready = ServerProcessingSettings.fixture(presence(.server), readFirstRecapsEnabled: {
                    (try? database.queue.read { try ServerFirstRecapPolicy.dispatchEnabled($0) }) == true
                })
                let screen = NavigationStack {
                    TranscriptionSettingsScreen(transcriber: transcriber, provider: provider, server: ready, namesCount: 3, prepare: false)
                }.environment(\.horizontalSizeClass, sizeClass).environment(\.dynamicTypeSize, type)
                let fallback = "Write on this iPhone if the server can't"
                for enabled in [false, true] {
                    pilot.value = enabled ? .on : .off
                    ready.refresh()
                    let nodes = try await capture(screen, root: root, name: "\(pose)-\(typeName)-transcription-\(enabled)", size: size,
                                                  required: ["Using Recap server", "Where Recap Does Its Work", ServerProcessingWording.title(.serverOnly),
                                                             "When This iPhone Does the Work", "If Cloud fails, use this iPhone"])
                    XCTAssertEqual(nodes.contains { $0.label == fallback }, enabled)
                    let row = try XCTUnwrap(nodes.first { $0.label == "Where Recap Does Its Work" }, "the row is one VoiceOver element")
                    XCTAssertEqual(row.object.accessibilityValue, ServerProcessingWording.title(.serverOnly))
                }

                let choice = NavigationStack { ServerProcessingChoiceScreen(model: ready) }
                    .environment(\.horizontalSizeClass, sizeClass).environment(\.dynamicTypeSize, type)
                let choices = try await capture(choice, root: root, name: "\(pose)-\(typeName)-choice", size: size,
                                                required: ServerProcessingMode.allCases.map(ServerProcessingWording.title) + ["Audio on Your Server", "6.4 GB"])
                for mode in ServerProcessingMode.allCases {
                    let element = try XCTUnwrap(choices.first { $0.label == ServerProcessingWording.title(mode) }, "\(mode) is one element")
                    XCTAssertEqual(element.object.accessibilityTraits.contains(.selected), mode == .serverOnly, "\(mode): selected trait")
                    XCTAssertEqual(element.object.accessibilityHint, ServerProcessingWording.detail(mode))
                }

                // STT-3: On-Device Only on over a chosen Server only. This iPhone only is ticked and the notice says why.
                let overridden = ServerProcessingSettings.fixture(ServerProcessingPresence(choice: .serverOnly, mode: .iphone, available: true,
                                                                                         state: .iphone, waiting: 0))
                let onDevice = NavigationStack { ServerProcessingChoiceScreen(model: overridden) }
                    .environment(\.horizontalSizeClass, sizeClass).environment(\.dynamicTypeSize, type)
                let shown = try await capture(onDevice, root: root, name: "\(pose)-\(typeName)-choice-on-device-only", size: size,
                                              required: ["On-Device Only is on"], attach: true)
                XCTAssertFalse(shown.contains { $0.label.contains("nothing is uploaded") })
                for mode in ServerProcessingMode.allCases {
                    let element = try XCTUnwrap(shown.first { $0.label == ServerProcessingWording.title(mode) }, "\(mode) is one element")
                    XCTAssertEqual(element.object.accessibilityTraits.contains(.selected), mode == .iphone, "\(mode): selected trait")
                }

                // Server only while the server cannot be reached: the screen says the recordings wait, and why.
                let down = ServerProcessingSettings.fixture(presence(.waiting, waiting: 3, held: 1))
                let waiting = NavigationStack {
                    TranscriptionSettingsScreen(transcriber: transcriber, provider: provider, server: down, namesCount: 3, prepare: false)
                }.environment(\.horizontalSizeClass, sizeClass).environment(\.dynamicTypeSize, type)
                _ = try await capture(waiting, root: root, name: "\(pose)-\(typeName)-waiting", size: size,
                                      required: ["Waiting for Recap server · 3 recordings", "Recordings are safe on this iPhone",
                                                 "choose another option in Where Recap Does Its Work to transcribe them on this iPhone",
                                                 "The server couldn’t transcribe 1 recording"])

                // No server: today's screen, with no server wording at all.
                let none = NavigationStack {
                    TranscriptionSettingsScreen(transcriber: transcriber, provider: provider, namesCount: 3, prepare: false)
                }.environment(\.horizontalSizeClass, sizeClass).environment(\.dynamicTypeSize, type)
                let today = try await capture(none, root: root, name: "\(pose)-\(typeName)-no-server", size: size, required: ["Cloud", "On iPhone"])
                XCTAssertFalse(today.contains { $0.label.contains("Recap server") || $0.label.contains("Where Recap") }, "no server wording")
            }
        }
    }

    @MainActor private func capture<V: View>(_ view: V, root: URL, name: String, size: CGSize,
                                             required: [String], attach: Bool = false) async throws -> [LiveAccessibility.Node] {
        LiveAccessibility.enable()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene); window.frame = CGRect(origin: .zero, size: size)
        window.traitOverrides.horizontalSizeClass = size.width > 500 ? .regular : .compact
        let host = UIHostingController(rootView: view.frame(width: size.width, height: size.height))
        host.safeAreaRegions = []
        let container = UIViewController(); window.rootViewController = container
        container.addChild(host); container.view.addSubview(host.view); host.didMove(toParent: container)
        host.view.autoresizingMask = []
        host.view.frame = CGRect(origin: .zero, size: size)
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        try await Task.sleep(for: .milliseconds(500))
        host.view.frame = CGRect(origin: .zero, size: size)
        host.view.layoutIfNeeded()
        let rendered = host.view!
        func scrolls(_ view: UIView) -> [UIScrollView] { (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap(scrolls) }
        var seen: [LiveAccessibility.Node] = []
        for page in 0..<16 {
            rendered.layoutIfNeeded()
            seen += LiveAccessibility.elements(in: rendered)
            let image = UIGraphicsImageRenderer(size: size).image { _ in
                XCTAssertTrue(rendered.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true))
            }
            try XCTUnwrap(image.pngData()).write(to: root.appendingPathComponent("\(name)-\(page).png"))
            if attach {  // kept in the result bundle, so an Xcode Cloud run brings the shot back (`xcode-cloud.yml attachments`)
                let attachment = XCTAttachment(image: image)
                attachment.name = "verify-srv-\(name)-\(page)"; attachment.lifetime = .keepAlways
                add(attachment)
            }
            guard let scroll = scrolls(rendered).max(by: { $0.contentSize.height < $1.contentSize.height }) else { break }
            let bottom = max(-scroll.adjustedContentInset.top, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
            if scroll.contentOffset.y >= bottom - 1 { break }
            scroll.setContentOffset(CGPoint(x: 0, y: min(bottom, scroll.contentOffset.y + size.height * 0.55)), animated: false)
            try await Task.sleep(for: .milliseconds(250))
        }
        let visited = seen.map { $0.label + " " + ($0.object.accessibilityValue ?? "") }
        for label in required { XCTAssertTrue(visited.contains { $0.contains(label) }, "\(name): missing \(label)") }
        return seen
    }
}
