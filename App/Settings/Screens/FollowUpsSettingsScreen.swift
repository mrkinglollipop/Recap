import SwiftUI

struct FollowUpsSettingsScreen: View {
    @ObservedObject var preferences: AccountSettings = .standard
    @State private var choosingList = false
    // Reminders requires a list before it can send. Keep that choice selected while its picker is open.
    @State private var selectingReminders = false
    private var listID: String { preferences.string(forKey: RemindersPreferences.listID) ?? "" }
    private var enabled: Bool { !listID.isEmpty || selectingReminders }
    var body: some View {
        List { RecapRows {
            Section {
                choice("None", selected: !enabled) {
                    preferences.set("", forKey: RemindersPreferences.listID)
                    preferences.set("None", forKey: RemindersPreferences.listTitle)
                    selectingReminders = false
                }
                choice("Reminders", selected: enabled) {
                    if listID.isEmpty { selectingReminders = true; choosingList = true }
                }
            } header: { Text("Send Commitments To") } footer: {
                // Explain the handoff before a Reminders list is chosen, not only after.
                if !enabled { Text("Send the commitments you pick to Reminders.") }
            }.headerProminence(.increased)
            if enabled {
                Section {
                    Button { choosingList = true } label: {
                        SettingsDataRow("List", value: listID.isEmpty ? "None" : preferences.string(forKey: RemindersPreferences.listTitle) ?? "None")
                            .foregroundStyle(.primary)
                    }.accessibilityIdentifier("reminders.settings")
                } footer: { Text("You choose what to send, one commitment at a time.") }
            }
        } }.recapGroupedList().listStyle(.insetGrouped).environment(\.defaultMinListRowHeight, 52)
            .navigationTitle("Reminders")
            .sheet(isPresented: $choosingList, onDismiss: { selectingReminders = false }) {
                NavigationStack { RemindersListPicker() }
            }
    }
    private func choice(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title).foregroundStyle(Color.primary)
                Spacer()
                if selected { Image(systemName: "checkmark").accessibilityHidden(true) }
            }.contentShape(Rectangle())
        }.accessibilityAddTraits(selected ? .isSelected : [])
    }
}
