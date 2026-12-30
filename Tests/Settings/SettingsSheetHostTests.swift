import SwiftUI
import XCTest
@testable import Recap

/// Folding or unfolding the Duo rebuilds Settings' detail column. A sheet a page in it presented (a pasted key, a
/// spending amount, a new template) closed with the page. Those sheets now go through `SettingsSheetHost`, presented
/// from a view that stays put.
@MainActor final class SettingsSheetHostTests: XCTestCase {
    private final class Layout: ObservableObject { @Published var generation = 0 }
    private final class Opened { var count = 0 }

    /// Stands in for Settings: the page is built again whenever `generation` changes, the host's sheet is outside it.
    private struct Harness: View {
        @ObservedObject var layout: Layout
        let host: SettingsSheetHost
        let page: (Int) -> Page
        var body: some View {
            NavigationStack { page(layout.generation).id(layout.generation) }.modifier(SettingsSheetPresentation(host: host))
        }
    }
    private struct Page: View {
        @State private var open: Bool
        let opened: Opened
        init(open: Bool, opened: Opened) { _open = State(initialValue: open); self.opened = opened }
        var body: some View {
            Text("Page").hostedSheet(isPresented: $open) { Text("Key sheet").onAppear { opened.count += 1 } }
                .onAppear { if !open { open = true } }
        }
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

    func testHostedSheetSurvivesThePageBeingRebuilt() async throws {
        let host = SettingsSheetHost(), layout = Layout(), opened = Opened()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene); window.frame = CGRect(x: 0, y: 0, width: 466, height: 678)
        let controller = UIHostingController(rootView: Harness(layout: layout, host: host) { _ in Page(open: false, opened: opened) })
        window.rootViewController = controller; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        try await Task.sleep(for: .milliseconds(1200))
        let sheet = try XCTUnwrap(presented(from: controller), "The sheet did not open")
        XCTAssertNotNil(host.item)

        layout.generation += 1
        try await Task.sleep(for: .milliseconds(900))
        XCTAssertTrue(presented(from: controller) === sheet, "The same sheet must still be on screen after the page was rebuilt")
        XCTAssertNotNil(host.item)
    }

    func testAPageWithNoHostPresentsItsOwnSheet() async throws {
        let opened = Opened()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene); window.frame = CGRect(x: 0, y: 0, width: 466, height: 678)
        let controller = UIHostingController(rootView: Page(open: false, opened: opened))
        window.rootViewController = controller; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        try await Task.sleep(for: .milliseconds(1200))
        XCTAssertNotNil(presented(from: controller), "Without a host the page must still open its sheet")
    }

    func testOneSheetAtATime() {
        let host = SettingsSheetHost()
        XCTAssertNotNil(host.present(AnyView(Text("a")), onDismiss: {}))
        XCTAssertNil(host.present(AnyView(Text("b")), onDismiss: {}))
    }
}
