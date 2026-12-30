import SwiftUI

struct NotificationsSettingsScreen: View {
    @ObservedObject var eveningRecap: EveningRecap = .shared
    @Environment(\.scenePhase) private var phase
    var body: some View {
        List { RecapRows {
            Section {
                Toggle("Evening Recap", isOn: Binding(get: { eveningRecap.isOn }, set: { value in
                    Task { await eveningRecap.setEnabled(value) }
                })).disabled(eveningRecap.changing)
            } footer: {
                VStack(alignment: .leading, spacing: 8) {
                    Text("One notification around 9 PM, even if your recap is still being put together.")
                    if eveningRecap.authorization == .denied {
                        Link("Allow Notifications in iOS Settings", destination: URL(string: UIApplication.openNotificationSettingsURLString)!)
                    } else if let message = eveningRecap.message { Text(message) }
                }
            }
            // The Lock Screen Card belongs here because it is a notification surface.
            LockScreenCardSection()
        } }.recapGroupedList().listStyle(.insetGrouped).environment(\.defaultMinListRowHeight, 52)
            .navigationTitle("Notifications")
            .task { await eveningRecap.refresh() }
            .onChange(of: phase) { _, value in if value == .active { Task { await eveningRecap.refresh() } } }
    }
}
