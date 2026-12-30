import ActivityKit
import SwiftUI

/// Settings › Pendant › Lock Screen Card: one switch for the recording card (status plus Pause / Resume).
/// iOS can also turn it off under Settings › Recap › Live Activities; the footer says so then.
struct LockScreenCardSection: View {
    @AppStorage(RecordingActivityController.enabledKey) private var enabled = true
    @State private var systemAllows = ActivityAuthorizationInfo().areActivitiesEnabled

    var body: some View {
        Section {
            Toggle("Lock Screen Card", isOn: $enabled)
        } footer: {
            Text(systemAllows
                 ? "Shows recording status with Pause and Resume."
                 : "Turn on Live Activities in Settings › Recap.")
        }
        .task {
            for await allowed in ActivityAuthorizationInfo().activityEnablementUpdates { systemAllows = allowed }
        }
    }
}
