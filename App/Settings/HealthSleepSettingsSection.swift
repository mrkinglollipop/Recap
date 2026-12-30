import SwiftUI

/// CTXI3: "Use Sleep" under Health (Settings › Sources), under the contacts and photo switches and built the same way. Off until the
/// owner turns it on; turning it on asks Health for read access to sleep once (Health shows its sheet only while
/// the choice is undecided). Health never says whether read access was denied, so the switch stays on either way
/// and nothing else is said about it. Hidden where Health doesn't exist (an iPad).
struct HealthSleepSettingsSection: View {
    @ObservedObject private var settings: AccountSettings
    @State private var asking = false
    private let access: HealthSleepAccess

    init(access: HealthSleepAccess? = nil, settings: AccountSettings = .standard) {
        self.access = access ?? HealthSleepSource.shared
        self.settings = settings
    }

    private var enabled: Bool {
        get { settings.bool(forKey: SleepPreferences.enabledKey) }
        nonmutating set { settings.set(newValue, forKey: SleepPreferences.enabledKey) }
    }

    var body: some View {
        if access.isAvailable {
            Toggle(isOn: Binding(get: { enabled }, set: { value in
                guard value else { enabled = false; return }
                asking = true
                Task { @MainActor in
                    enabled = await access.request()
                    asking = false
                }
            })) { SourceSwitchLabel("Use Sleep", systemImage: "bed.double", blocked: false) }
            .disabled(asking)
            .accessibilityIdentifier("health.useSleep")
        }
    }
}
