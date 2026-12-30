import SwiftUI
import UIKit

/// PROMAX1: where the system tab bar sits decides where a screen's Search field and Ask spark go.
/// On iPhone Duo the tab bar stands upright in the side bar, beside the bottom toolbar's items, so they
/// stay in the bottom toolbar. On a regular iPhone held upright the tab bar runs along the bottom and
/// takes the bottom toolbar's row: the items sat under it, and tapping Ask opened the Files tab.
enum TabBarPlacement {
    /// The tab bar lies across the lower edge (wider than tall, in the lower half of the window).
    static func runsAlongBottom(tabBar: CGRect, hidden: Bool, window: CGRect) -> Bool {
        guard !hidden, tabBar.width > 0, tabBar.height > 0 else { return false }
        return tabBar.width > tabBar.height && tabBar.midY > window.midY
    }

    /// While a list is selecting, its Merge/Delete-style actions live in the bottom toolbar. On a compact-width screen the
    /// tab bar runs along the bottom and would be drawn over them, so it steps aside until selection ends. Regular width
    /// (Duo unfolded) keeps its side tab control, which does not cover the bottom toolbar.
    static func hidesForSelection(selecting: Bool, compactWidth: Bool) -> Bool {
        selecting && compactWidth
    }
}

extension View {
    /// Hides the tab bar for the duration of a selection mode (see `TabBarPlacement.hidesForSelection`), restoring it after.
    func hidesTabBarWhileSelecting(_ selecting: Bool) -> some View {
        modifier(HidesTabBarWhileSelecting(selecting: selecting))
    }
}

private struct HidesTabBarWhileSelecting: ViewModifier {
    let selecting: Bool
    @Environment(\.horizontalSizeClass) private var sizeClass
    func body(content: Content) -> some View {
        content.toolbarVisibility(
            TabBarPlacement.hidesForSelection(selecting: selecting, compactWidth: sizeClass == .compact) ? .hidden : .automatic,
            for: .tabBar)
    }
}

extension EnvironmentValues {
    /// PROMAX1: true when the tab bar runs along the bottom of a compact-width screen. Search and Ask then sit
    /// in safe-area rows clear of it instead of in the bottom toolbar. False outside the tab view.
    var controlsAboveTabBar: Bool {
        get { self[ControlsAboveTabBarKey.self] }
        set { self[ControlsAboveTabBarKey.self] = newValue }
    }
}

private struct ControlsAboveTabBarKey: EnvironmentKey {
    static let defaultValue = false
}

/// Reads the window's tab bar after each layout pass and reports whether it runs along the bottom.
/// Hosted as a background of the tab view; it draws nothing and takes no touches.
struct TabBarPlacementReader: UIViewControllerRepresentable {
    @Binding var runsAlongBottom: Bool

    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ controller: Controller, context: Context) {
        let binding = $runsAlongBottom
        controller.report = { value in if binding.wrappedValue != value { binding.wrappedValue = value } }
        controller.scheduleCheck()
    }

    final class Controller: UIViewController {
        var report: ((Bool) -> Void)?
        private var pending = false

        override func loadView() {
            view = UIView()
            view.isUserInteractionEnabled = false
        }
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            scheduleCheck()
        }
        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            scheduleCheck()
        }
        /// Rotating, folding and unfolding resize this view, so a new layout pass checks again.
        /// Measured on the next turn of the run loop: the tab bar lays out after this view, and the report writes
        /// SwiftUI state, which must not happen inside its own update.
        func scheduleCheck() {
            guard !pending else { return }
            pending = true
            DispatchQueue.main.async { [weak self] in self?.pending = false; self?.check() }
        }
        private func check() {
            guard let window = view.window, let tabs = Self.tabBarController(in: window.rootViewController) else { return }
            let bar = tabs.tabBar
            let frame = bar.convert(bar.bounds, to: window)
            report?(TabBarPlacement.runsAlongBottom(tabBar: frame, hidden: bar.isHidden || bar.alpha == 0, window: window.bounds))
        }
        private static func tabBarController(in controller: UIViewController?) -> UITabBarController? {
            guard let controller else { return nil }
            if let tabs = controller as? UITabBarController { return tabs }
            for child in controller.children {
                if let tabs = tabBarController(in: child) { return tabs }
            }
            return nil
        }
    }
}
