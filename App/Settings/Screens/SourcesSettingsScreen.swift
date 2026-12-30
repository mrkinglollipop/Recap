import SwiftUI
import UIKit

/// Settings › Sources: one list of switches for what Recap may read. Each source has its own binding and
/// permission prompt; a blocked source's link sits under its own switch.
struct SourcesSettingsScreen: View {
    private let settings: AccountSettings
    private let calendarAccess: CalendarAccess?
    private let contactsAccess: ContactsAccess?
    private let photosAccess: PhotosAccess?
    private let healthAccess: HealthSleepAccess?
    private let motion: BoundaryMotionSource
    private let places: BoundaryPlaceSource?

    init(settings: AccountSettings = .standard, calendarAccess: CalendarAccess? = nil, contactsAccess: ContactsAccess? = nil,
         photosAccess: PhotosAccess? = nil, healthAccess: HealthSleepAccess? = nil, motion: BoundaryMotionSource = .shared,
         places: BoundaryPlaceSource? = CaptureRuntime.shared.boundaryPlaces) {
        self.settings = settings; self.calendarAccess = calendarAccess; self.contactsAccess = contactsAccess
        self.photosAccess = photosAccess; self.healthAccess = healthAccess; self.motion = motion; self.places = places
    }

    var body: some View {
        List { RecapRows {
            Section {
                CalendarSettingsSection(access: calendarAccess, settings: settings)
                ContactsSettingsSection(access: contactsAccess, settings: settings)
                PhotosSettingsSection(access: photosAccess, settings: settings)
                RememberPlacesSection(source: places)
                BoundaryMotionSettingsSection(motion: motion)
                HealthSleepSettingsSection(access: healthAccess, settings: settings)
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Recap reads only what you turn on.")
                    Text("Photos taken during a conversation are sent to your AI provider.")
                }
            }
        } }.recapGroupedList()
        .listStyle(.insetGrouped).environment(\.defaultMinListRowHeight, 52)
        .navigationTitle("Sources")
    }
}

/// A source switch's label. When iOS blocks the source, "Not Allowed" sits in the row as its value (the switch is
/// disabled and a note under it links to iOS Settings), the one pattern for every permission-backed source.
struct SourceSwitchLabel: View {
    let title: String
    let systemImage: String?
    let blocked: Bool
    @Environment(\.dynamicTypeSize) private var typeSize
    init(_ title: String, systemImage: String? = nil, blocked: Bool) {
        self.title = title; self.systemImage = systemImage; self.blocked = blocked
    }
    var body: some View {
        if let systemImage {
            Label { words } icon: { Image(systemName: systemImage).accessibilityHidden(true) }
        } else {
            words
        }
    }
    @ViewBuilder private var words: some View {
        if blocked {
            let layout = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 8))
            layout {
                Text(title)
                if !typeSize.isAccessibilitySize { Spacer(minLength: 8) }
                Text("Not Allowed").foregroundStyle(.secondary)
            }
        } else {
            Text(title)
        }
    }
}

/// Root › Recording › Sources, with how many sources are on. It reads the same stored switches and iOS permission
/// states the sections read, so the count matches what the screen shows.
struct SettingsSourcesRow: View {
    @ObservedObject var preferences: AccountSettings
    @ObservedObject var motion: BoundaryMotionSource
    var selected: Bool
    /// iOS permissions live outside the app, so coming back to it redraws the row.
    @State private var refresh = 0
    /// Places is the one source kept in standard defaults: the row follows only its own key, not every defaults write.
    @State private var placesOptedIn = BoundaryPlaceSource.optedInSince() != nil
    private static let calendar: CalendarAccess = CalendarEventsSource()

    var body: some View {
        let value = state.text
        SettingsRootLink(page: .sources, title: "Sources", value: value, selected: selected) {
            SettingsSummaryRow(title: "Sources", glyph: .symbol("tray.2"), value: value)
        }
        .accessibilityIdentifier("settings.sources")
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            placesOptedIn = BoundaryPlaceSource.optedInSince() != nil; refresh += 1
        }
        .onReceive(BoundaryPlaceSource.optInMayHaveChanged) { _ in
            DispatchQueue.main.async {
                let optedIn = BoundaryPlaceSource.optedInSince() != nil
                if optedIn != placesOptedIn { placesOptedIn = optedIn }
            }
        }
    }

    private var state: SettingsSourcesState {
        _ = refresh // read so a bump redraws the row
        let health = HealthSleepSource.shared
        return SettingsSourcesState.make(
            calendarEnabled: preferences.bool(forKey: CalendarSync.enabledKey), calendarAccess: Self.calendar.state,
            contactsEnabled: preferences.bool(forKey: ContactsPreferences.enabledKey), contactsAccess: ContactsSource.shared.state,
            photosShown: preferences.bool(forKey: PhotoPreferences.showKey), photosAccess: PhotosSource.shared.state,
            placesOptedIn: placesOptedIn, motionEnabled: motion.enabled,
            sleepEnabled: preferences.bool(forKey: SleepPreferences.enabledKey), healthAvailable: health.isAvailable)
    }
}
