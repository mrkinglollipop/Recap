import SwiftUI

/// Conversation ending, stage 0: the owner's switches for the shadow log and its sound check
/// (Settings > About > Diagnostics). Neither changes any conversation.
struct ConversationEndingDiagnosticsScreen: View {
    @State private var mode = ConversationEndingSettings.shared.mode
    @State private var clips = ConversationEndingSettings.shared.clips
    var body: some View {
        Form { RecapRows {
            Section {
                Picker("Shadow log", selection: $mode) {
                    Text("Off").tag(BoundaryObservation.Mode.off)
                    Text("Shadow").tag(BoundaryObservation.Mode.shadow)
                    Text("On").tag(BoundaryObservation.Mode.on)
                }
            } footer: {
                Text("While Recap is open, notes what each minute sounds like and where a smarter conversation ending would act; "
                     + "On works like Shadow for now. In every mode, a conversation ends when you move to another place, "
                     + "and one past 3 hours is split at a pause. Off also deletes the notes kept so far.")
            }
            Section {
                Picker("Sound check", selection: $clips) {
                    Text("Off").tag(BoundaryObservation.Clips.off)
                    Text("While open").tag(BoundaryObservation.Clips.foreground)
                }
            } footer: {
                Text("Listens to six seconds of a minute to tell music or TV from talk. Uses a little battery.")
            }
        } }.recapGroupedList()
        .navigationTitle("Conversation Ending")
        .onChange(of: mode) { _, value in
            ConversationEndingSettings.shared.set(mode: value)
            // Off keeps nothing: every minute label and shadow log line goes now. A pass already under way sees
            // the switch (or the clear) inside its write and writes nothing; back on, passes rebuild from scratch.
            if value == .off, let storage = try? RecapStorage.shared.get() {
                let database = storage.database
                Task.detached(priority: .utility) {
                    try? BoundaryShadow.clear(database: database, now: Int64((Date().timeIntervalSince1970 * 1000).rounded()))
                }
            }
        }
        .onChange(of: clips) { _, value in ConversationEndingSettings.shared.set(clips: value) }
    }
}
