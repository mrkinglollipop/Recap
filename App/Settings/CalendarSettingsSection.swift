import SwiftUI
import UIKit

/// CALB1: "Use Calendar" (Settings › Sources since the Settings redo, part 2). Off until the owner turns it on; turning it on asks for calendar access
/// once (iOS shows its prompt only while access is undecided). Denied (None, or "Add Events Only"), the switch stays
/// off, the footer says why, and turning it on opens Recap's page in iOS Settings instead of asking again.
struct CalendarSettingsSection: View {
    @ObservedObject private var settings: AccountSettings
    @State private var state: CalendarAccessState
    @State private var asking = false
    private let access: CalendarAccess
    private let onChange: () -> Void
    private let openSettings: () -> Void

    init(access: CalendarAccess? = nil, settings: AccountSettings = .standard, onChange: (() -> Void)? = nil,
         openSettings: (() -> Void)? = nil) {
        // SET2: one shared EventKit source, like Contacts' `ContactsSource.shared`. A fresh `EKEventStore` on every
        // re-render (each settings write re-renders this section) was the one thing only the calendar switch did.
        let access = access ?? UpcomingCalendar.source
        self.access = access
        self.settings = settings
        self.onChange = onChange ?? { CalendarSync.shared.invalidate() }
        self.openSettings = openSettings ?? {
            guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
            UIApplication.shared.open(url)
        }
        _state = State(initialValue: access.state)
    }

    private var enabled: Bool {
        get { settings.bool(forKey: CalendarSync.enabledKey) }
        nonmutating set { settings.set(newValue, forKey: CalendarSync.enabledKey) }
    }

    private var isOn: Bool { enabled && state == .granted }

    var body: some View {
        Group {
            Toggle(isOn: Binding(get: { isOn }, set: { value in
                guard value else { enabled = false; onChange(); return }
                if state == .granted { enabled = true; onChange(); return }
                // NAME2: if access is denied or limited to adding events, the switch opens Recap's page in iOS Settings.
                // iOS does not repeat the permission request.
                guard state == .notDetermined else { openSettings(); return }
                asking = true
                Task { @MainActor in
                    let granted = await access.request()
                    state = granted ? .granted : access.state == .granted ? .granted : .denied
                    enabled = state == .granted
                    asking = false
                    onChange()
                }
            })) { SourceSwitchLabel("Use Calendar", systemImage: "calendar", blocked: state == .denied) }
            .disabled(asking)
            .accessibilityLabel("Use Calendar")
            .accessibilityHint(Text(state == .denied ? "Not Allowed" : ""))
            .accessibilityIdentifier("calendar.useForConversations")
            if state == .denied {
                // One inline link, so it wraps left-aligned with the sentence at large type.
                Text("Recap needs Full Access to your calendar. [Allow Full Access in Settings](app-settings:)").font(.footnote).foregroundStyle(.secondary)
            }
        }
        .onAppear { refreshAccess() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            refreshAccess()
        }
    }

    private func refreshAccess() {
        guard state != access.state else { return }
        // SET2: an answer can't go back to undecided; a stale read right after the prompt closes must not undo it.
        if state != .notDetermined, access.state == .notDetermined { return }
        state = access.state
        onChange()
    }
}
