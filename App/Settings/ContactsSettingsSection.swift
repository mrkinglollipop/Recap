import SwiftUI
import UIKit

/// CTXI1: "Use Contacts" (Settings › Sources), beside "Use Calendar" and built the same way. Off until the owner
/// turns it on; turning it on asks for contacts access once (iOS shows its prompt only while access
/// is undecided). Limited access counts as granted. Denied, the switch stays off and the footer links
/// to iOS Settings instead of asking again.
struct ContactsSettingsSection: View {
    @ObservedObject private var settings: AccountSettings
    @State private var state: CalendarAccessState
    @State private var asking = false
    private let access: ContactsAccess
    private let onChange: () -> Void

    init(access: ContactsAccess? = nil, settings: AccountSettings = .standard, onChange: (() -> Void)? = nil) {
        let access = access ?? ContactsSource.shared
        self.access = access
        self.settings = settings
        // On: link people and publish the contacts. Off: empty what processing reads.
        self.onChange = onChange ?? { ContactsSource.shared.refresh() }
        _state = State(initialValue: access.state)
    }

    private var enabled: Bool {
        get { settings.bool(forKey: ContactsPreferences.enabledKey) }
        nonmutating set { settings.set(newValue, forKey: ContactsPreferences.enabledKey) }
    }

    private var isOn: Bool { enabled && state == .granted }

    var body: some View {
        Group {
            Toggle(isOn: Binding(get: { isOn }, set: { value in
                guard value else { enabled = false; onChange(); return }
                if state == .granted { enabled = true; onChange(); return }
                guard state == .notDetermined else { return }
                asking = true
                Task { @MainActor in
                    let granted = await access.request()
                    state = granted ? .granted : access.state == .granted ? .granted : .denied
                    enabled = granted
                    asking = false
                    onChange()
                }
            })) { SourceSwitchLabel("Use Contacts", systemImage: "person.crop.circle", blocked: state == .denied) }
            .disabled(asking || state == .denied)
            .accessibilityLabel("Use Contacts")
            .accessibilityHint(Text(state == .denied ? "Not Allowed" : ""))
            .accessibilityIdentifier("contacts.useForPeople")
            if state == .denied {
                // One inline link, so it wraps left-aligned with the sentence at large type.
                Text("Recap can’t read your contacts. [Allow Access in Settings](app-settings:)").font(.footnote).foregroundStyle(.secondary)
            }
        }
        .onAppear { refreshAccess() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            refreshAccess()
        }
    }

    private func refreshAccess() {
        guard state != access.state else { return }
        state = access.state
        onChange()
    }
}
