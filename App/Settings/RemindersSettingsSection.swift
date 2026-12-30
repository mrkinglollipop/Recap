import SwiftUI

/// Kept separate from provider settings so other Settings rows merge independently.
struct RemindersSettingsSection: View {
    @AccountSetting(RemindersPreferences.listTitle) private var title = "None"
    @AccountSetting(RemindersPreferences.listID) private var listID = ""
    @State private var showing = false
    var body: some View {
        Section {
            Button { showing = true } label: {
                LabeledContent("Reminders", value: listID.isEmpty ? "None" : title)
                    .foregroundStyle(.primary)
            }.accessibilityLabel("Reminders")
                .accessibilityValue(listID.isEmpty ? "None" : title)
                .accessibilityIdentifier("reminders.settings")
        }.sheet(isPresented: $showing) {
            NavigationStack { RemindersListPicker() }
        }
    }
}

struct RemindersListPicker: View {
    @AccountSetting(RemindersPreferences.listID) private var listID = ""
    @AccountSetting(RemindersPreferences.listTitle) private var title = "None"
    @Environment(\.dismiss) private var dismiss
    @State private var lists: [ReminderList] = []
    @State private var loading = true
    @State private var message: String?
    let phone: any RemindersDestinationStore
    init(phone: (any RemindersDestinationStore)? = nil) { self.phone = phone ?? EventKitPhoneActionStore() }
    var body: some View {
        List { RecapRows {
            choice(ReminderList(id: "", title: "None"))
            ForEach(lists) { choice($0) }
            if !listID.isEmpty && !loading && !lists.contains(where: { $0.id == listID }) {
                Text("Choose an available list.").foregroundStyle(.secondary)
            }
            if loading { ProgressView("Loading lists") }
            if let message { Text(message).foregroundStyle(.secondary) }
        } }.recapGroupedList().navigationTitle("Reminders")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark", role: .cancel) { dismiss() }
                }
            }
            .task {
                defer { loading = false }
                do {
                    guard try await phone.requestReminders() else {
                        message = "Allow Reminders in iPhone Settings."; return
                    }
                    try Task.checkCancellation()
                    lists = phone.reminderLists()
                    if lists.isEmpty { message = "No writable lists in Reminders." }
                } catch is CancellationError { }
                catch { message = "Couldn’t load Reminders lists." }
            }
    }
    private func choice(_ list: ReminderList) -> some View {
        Button {
            listID = list.id; title = list.title; dismiss()
        } label: {
            HStack {
                Text(list.title).foregroundStyle(.primary)
                Spacer()
                if list.id == listID { Image(systemName: "checkmark").accessibilityHidden(true) }
            }.frame(minHeight: 44).contentShape(Rectangle())
        }.accessibilityAddTraits(list.id == listID ? .isSelected : [])
            .accessibilityIdentifier("reminders.list.\(list.id)")
    }
}
