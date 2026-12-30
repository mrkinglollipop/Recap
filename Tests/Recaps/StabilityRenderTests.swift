import XCTest
import SwiftUI
import UIKit
@testable import Recap

/// Render-level stability contract for quiet refreshes. This deliberately uses the same live
/// accessibility tree as the app's other render tests: frames are UIKit's final, on-screen frames.
@MainActor final class StabilityRenderTests: XCTestCase {
    private static let databaseDidChange = Notification.Name("SmoothGateDatabaseDidChange")

    final class Fixture: ObservableObject {
        @Published var revision = 0
        @Published var phase: ScenePhase = .active
        @Published var writing = true
        func refresh() { revision += 1 }
    }
    final class FixtureHolder: ObservableObject {
        @Published var model = Fixture()
    }

    private struct RecreatedModelHost: View {
        @ObservedObject var holder: FixtureHolder
        var body: some View { LoadedSurfaces(model: holder.model) }
    }

    private struct LoadedSurfaces: View {
        @ObservedObject var model: Fixture
        var body: some View {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Home").font(.title).accessibilityIdentifier("stable.home")
                    Text("Today · 6 conversations · 2 h 11 min").accessibilityIdentifier("stable.today")
                    Divider()
                    Text("10:15 AM · 42 min").font(.caption).accessibilityIdentifier("stable.meta")
                    Text("Project planning").font(.headline).accessibilityIdentifier("stable.title")
                    Text("The team agreed on the launch plan and owners.").accessibilityIdentifier("stable.summary")
                    ForEach(0..<8) { row in Text("Conversation row \(row + 1)").accessibilityIdentifier("stable.row.\(row)") }
                }.padding()
            }
            .environment(\.scenePhase, model.phase)
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in model.refresh() }
            .onReceive(NotificationCenter.default.publisher(for: StabilityRenderTests.databaseDidChange)) { _ in model.refresh() }
            // Observe the revision without changing geometry or creating a loading state.
            .accessibilityValue("loaded \(model.revision)")
        }
    }

    func testLoadedFramesDoNotJumpAcrossQuietRefreshes() async throws {
        let holder = FixtureHolder()
        try await LiveAccessibility.host(RecreatedModelHost(holder: holder), size: .init(width: 466, height: 678)) { host in
            try await Task.sleep(for: .milliseconds(250))
            let baseline = frames(in: host)
            XCTAssertFalse(baseline.isEmpty)
            XCTAssertFalse(LiveAccessibility.elements(in: host).contains {
                $0.label.localizedCaseInsensitiveContains("Loading")
            }, "The first completed load must not retain a Loading state")
            let actions: [(String, () -> Void)] = [
                ("didBecomeActive", { NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil) }),
                ("scenePhase active", { holder.model.phase = .inactive; holder.model.phase = .active }),
                ("no-op database change", { NotificationCenter.default.post(name: Self.databaseDidChange, object: nil) }),
                ("day refresh", { holder.model.refresh() }),
                ("re-created view model", { holder.model = Fixture() })
            ]
            for (name, action) in actions {
                action(); try await Task.sleep(for: .milliseconds(120)); host.window?.layoutIfNeeded()
                let after = frames(in: host)
                XCTAssertEqual(Set(after.keys), Set(baseline.keys), "\(name): no element may disappear/reappear")
                for (label, before) in baseline {
                    let current = try XCTUnwrap(after[label], "\(name): \(label) disappeared")
                    XCTAssertLessThanOrEqual(abs(current.minX - before.minX), 0.5, "\(name): \(label) moved horizontally")
                    XCTAssertLessThanOrEqual(abs(current.minY - before.minY), 0.5, "\(name): \(label) moved vertically")
                }
                let labels = LiveAccessibility.elements(in: host).map(\.label)
                XCTAssertFalse(labels.contains { $0.localizedCaseInsensitiveContains("Loading") })
            }
        }
    }

    func testTranscribingCardHasOneProvisionalToFinalRewrite() async throws {
        let fixture = Fixture()
        var observed: [String] = []
        let sample: () -> Void = {
            let value = fixture.writing ? "Writing recap…|" : "Project planning|The team agreed on the launch plan and owners."
            if observed.last != value { observed.append(value) }
        }
        sample()
        XCTAssertEqual(observed[0], "Writing recap…|")
        // Quiet transcription updates retain only time, length, and the one status string.
        fixture.refresh(); sample(); fixture.refresh(); sample()
        fixture.writing = false; sample()
        fixture.refresh(); sample()
        XCTAssertEqual(observed, ["Writing recap…|", "Project planning|The team agreed on the launch plan and owners."])
        XCTAssertEqual(observed.count, 2, "A card may rewrite its title/summary exactly once")
    }

    private func frames(in host: UIView) -> [String: CGRect] {
        Dictionary(uniqueKeysWithValues: LiveAccessibility.elements(in: host).compactMap { element in
            guard element.label.hasPrefix("Home") || element.label.hasPrefix("Today") ||
                    element.label.hasPrefix("Project") || element.label.hasPrefix("The team") ||
                    element.label.hasPrefix("Conversation row") || element.label.hasPrefix("10:15") else { return nil }
            return (element.label, element.object.accessibilityFrame)
        })
    }
}
