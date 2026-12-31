import SwiftUI
import UIKit

/// Every first-level Settings link selects the same detail root. Nested pages stay in that root's stack.
enum SettingsPage: Hashable {
    case accountBackup, pendant, recordingRules, sources, ai, transcription, spending, recapInClaude, family, followUps, templates, imports, notifications, privacy, about
    case improve, firmware, devices, passkeys, recoveryCode, deleteAccount, hostedUsage
}

/// A page requested from outside (Siri). The counter makes a repeat request of the same page count as new.
struct SettingsTarget: Equatable {
    let page: SettingsPage?
    let request: Int
}

private struct SettingsSelectionEnabledKey: EnvironmentKey {
    static let defaultValue = false
}
extension EnvironmentValues {
    var settingsSelectionEnabled: Bool {
        get { self[SettingsSelectionEnabledKey.self] }
        set { self[SettingsSelectionEnabledKey.self] = newValue }
    }
}

/// Sections also render independently (previews/tests and the pendant's Firmware row).
/// Inside Settings, value links update its List selection instead of pushing above the detail root.
struct SettingsPageLink<Destination: View, Label: View>: View {
    let page: SettingsPage
    @ViewBuilder let destination: () -> Destination
    @ViewBuilder let label: () -> Label
    @Environment(\.settingsSelectionEnabled) private var usesSelection
    init(_ page: SettingsPage, @ViewBuilder destination: @escaping () -> Destination, @ViewBuilder label: @escaping () -> Label) {
        self.page = page; self.destination = destination; self.label = label
    }
    var body: some View {
        if usesSelection { NavigationLink(value: page, label: label) }
        else { NavigationLink(destination: destination, label: label) }
    }
}

/// Apply to destination lists too, since the shell does not own their text fields. Besides Return, dragging
/// the list or tapping outside a text field dismisses the keyboard. Tapping works even in a sheet over a sheet,
/// where a floating Done bar is unreliable (audit P5).
struct SettingsKeyboardDismissal: ViewModifier {
    func body(content: Content) -> some View {
        content.scrollDismissesKeyboard(.interactively)
            .background(KeyboardTapOutside().frame(width: 0, height: 0).accessibilityHidden(true))
    }
}

/// While its screen is up, a tap anywhere in the window outside a text field ends editing. The tap is only watched,
/// never taken: the button or row under the finger still gets it, and a tap inside a text field (moving the caret,
/// selecting) is left alone.
private struct KeyboardTapOutside: UIViewRepresentable {
    func makeUIView(context: Context) -> Watcher { Watcher() }
    func updateUIView(_ uiView: Watcher, context: Context) {}
    static func dismantleUIView(_ uiView: Watcher, coordinator: ()) { uiView.detach() }

    final class Watcher: UIView, UIGestureRecognizerDelegate {
        private lazy var tap: UITapGestureRecognizer = {
            let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
            tap.cancelsTouchesInView = false
            tap.delaysTouchesEnded = false
            tap.delegate = self
            return tap
        }()
        private weak var host: UIWindow?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window !== host else { return }
            detach()
            host = window
            window?.addGestureRecognizer(tap)
        }
        func detach() { host?.removeGestureRecognizer(tap); host = nil }
        /// The first responder may sit in another presentation's hierarchy than this view (a sheet over the
        /// unfolded split view), so resign it wherever it is, as Done does.
        @objc private func tapped() { ProviderSettingsView.hideKeyboard() }
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            var view = touch.view
            while let current = view {
                if current is UITextField || current is UITextView { return false }
                view = current.superview
            }
            return true
        }
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }
}
