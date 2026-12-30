import SwiftUI
import UIKit

/// UIKit side of ToggleOnlySplitView. At regular width the sidebar is toggle-only: no display-mode
/// gestures, and whenever the scene is active and the split is expanded, the columns are put back
/// to the saved choice if anything else moved them. This holds even when the system changes the
/// split without writing the SwiftUI binding (an app-switcher snapshot or a scene resize while
/// the app was away). Compact navigation keeps the system's gestures and back behavior.
struct RecapSplitViewInteraction: UIViewControllerRepresentable {
    let regular: Bool
    var shown = true

    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.regular = regular
        controller.shown = shown
        controller.configureSplitView()
    }

    final class Controller: UIViewController {
        var regular = false
        var shown = true
        private var observers: [NSObjectProtocol] = []
        private var pending = false

        override func loadView() {
            view = UIView()
            view.isUserInteractionEnabled = false
        }
        override func viewDidLoad() {
            super.viewDidLoad()
            // Returning to the app: re-check once the scene is active and has laid out.
            for name in [UIScene.didActivateNotification, UIScene.willEnterForegroundNotification] {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                    MainActor.assumeIsolated {
                        guard let self, note.object as AnyObject? === self.view.window?.windowScene else { return }
                        self.scheduleCheck(after: 0.35)
                    }
                })
            }
        }
        deinit { observers.forEach(NotificationCenter.default.removeObserver) }
        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            configureSplitView()
        }
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            configureSplitView()
        }
        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            configureSplitView()
        }
        override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
            super.traitCollectionDidChange(previousTraitCollection)
            scheduleCheck(after: 0.35)
        }
        func configureSplitView() {
            guard let split = splitViewController else { return }
            split.presentsWithGesture = !regular
            // Match NavigationSplitView's declared minimum when UIKit pins its columns.
            if regular { split.minimumPrimaryColumnWidth = 320 }
            scheduleCheck(after: 0)
        }
        /// Never corrects inside a layout or SwiftUI update pass: the split's delegate writes back
        /// into SwiftUI, which must happen outside its own update.
        private func scheduleCheck(after delay: TimeInterval) {
            if delay == 0 {
                guard !pending else { return }
                pending = true
                DispatchQueue.main.async { [weak self] in self?.pending = false; self?.correct() }
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.correct() }
            }
        }
        private func correct() {
            guard let split = splitViewController else { return }
            // Mid-rotation or mid-resize: look again once it has finished.
            if split.transitionCoordinator != nil { return scheduleCheck(after: 0.35) }
            let active = view.window?.windowScene?.activationState == .foregroundActive
            switch SplitPresentation.correction(shown: shown, regular: regular && split.traitCollection.horizontalSizeClass == .regular,
                                                active: active, collapsed: split.isCollapsed, mode: split.displayMode) {
            case .showPrimary?: split.show(.primary)
            case .hidePrimary?: split.hide(.primary)
            case nil: break
            }
        }
    }
}
