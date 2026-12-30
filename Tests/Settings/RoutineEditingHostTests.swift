import SwiftUI
import XCTest
@testable import Recap

/// Folding or unfolding the Duo rebuilds Settings' detail column. A routine editor sheet presented from a view in that
/// column closed with it and took the routine, its steps and any agent address or key typed in it. The editor is now
/// presented through `RoutineEditingHost` from a view that stays put.
@MainActor final class RoutineEditingHostTests: XCTestCase {
    private final class Layout: ObservableObject { @Published var generation = 0 }

    /// Stands in for Settings: the detail is built again whenever `generation` changes, the host's sheet is outside it.
    private struct Harness: View {
        @ObservedObject var layout: Layout
        let host: RoutineEditingHost
        var body: some View {
            NavigationStack { Text("Routines").id(layout.generation) }.modifier(RoutineEditingSheet(host: host))
        }
    }
    private struct Probe: View {
        @Environment(\.routineEditingHost) private var host
        let seen: (Bool) -> Void
        var body: some View { Text("probe").onAppear { seen(host != nil) } }
    }

    private func presented(from root: UIViewController) -> UIViewController? {
        var found: UIViewController?
        func walk(_ controller: UIViewController) {
            if let shown = controller.presentedViewController { found = shown; walk(shown) }
            controller.children.forEach(walk)
        }
        walk(root)
        return found
    }

    func testEditorSheetSurvivesTheDetailBeingRebuilt() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "RoutineEditingHostTests-\(UUID().uuidString)"))
        let store = RecordingRuleStore(defaults: defaults)
        let host = RoutineEditingHost(), layout = Layout()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene); window.frame = CGRect(x: 0, y: 0, width: 466, height: 678)
        let controller = UIHostingController(rootView: Harness(layout: layout, host: host))
        window.rootViewController = controller; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        try await Task.sleep(for: .milliseconds(300))

        let draft = RoutineDraft.blank()
        host.present(RoutineEditRequest(draft: draft, store: store, calendarSource: nil, locationAuthorization: .shared))
        try await Task.sleep(for: .milliseconds(900))
        let sheet = try XCTUnwrap(presented(from: controller), "The editor sheet did not open")

        layout.generation += 1
        try await Task.sleep(for: .milliseconds(900))
        XCTAssertTrue(presented(from: controller) === sheet, "The same editor must still be on screen after the detail was rebuilt")
        XCTAssertEqual(host.request?.id, draft.id)
    }

    func testScreensBelowTheHostFindIt() async throws {
        let host = RoutineEditingHost()
        var seen: Bool?
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene); window.frame = CGRect(x: 0, y: 0, width: 466, height: 678)
        window.rootViewController = UIHostingController(rootView: Probe { seen = $0 }.modifier(RoutineEditingSheet(host: host)))
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(seen, true)
    }
}
