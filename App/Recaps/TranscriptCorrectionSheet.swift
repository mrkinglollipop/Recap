import SwiftUI

struct TranscriptCorrectionSheet: View {
    let line: TranscriptChunk
    /// Confirmed display text for this line: an imported heading strips its prefix; a recording keeps its words.
    let displayText: String?
    let conversation: Int64
    let database: RecapDatabase
    let speaker: String?
    let time: String?
    let play: () -> Void
    let saved: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var replacement: String
    @State private var original: String
    @State private var allMatches = false
    @State private var matchCount = 1
    @State private var error: String?

    init(line: TranscriptChunk, selectedWords: String? = nil, displayText: String? = nil, conversation: Int64, database: RecapDatabase, speaker: String?, time: String?,
         play: @escaping () -> Void, saved: @escaping () -> Void) {
        self.line = line; self.displayText = displayText; self.conversation = conversation; self.database = database
        self.speaker = speaker; self.time = time; self.play = play; self.saved = saved
        let words = selectedWords ?? Self.spokenText(line.text)
        _original = State(initialValue: words)
        _replacement = State(initialValue: words)
    }

    static func spokenText(_ text: String) -> String {
        SpeakerLabels.splitLabel(text)?.rest ?? text
    }

    var body: some View {
        NavigationStack {
            Form { RecapRows {
                Section {
                    HStack {
                        VStack(alignment: .leading) {
                            if let speaker { Text(speaker).font(.headline) }
                            if let time { Text(time).font(.caption).foregroundStyle(.secondary) }
                        }
                        Spacer()
                        Button("Play", systemImage: "play.fill", action: play)
                    }
                    Text(displayText ?? line.text).textSelection(.enabled)
                }
                Section {
                    TextField("Words to replace", text: $original, axis: .vertical)
                        .textInputAutocapitalization(.never)
                } header: { Text("Words to replace") }
                Section("Replace \"\(original)\" with") {
                    TextField("Correction", text: $replacement, axis: .vertical)
                        .textInputAutocapitalization(.never)
                }
                if matchCount > 1 {
                    Section("Scope") {
                        Picker("Scope", selection: $allMatches) {
                            Text("This line only").tag(false)
                            Text("All \(matchCount) in this conversation").tag(true)
                        }.pickerStyle(.inline).labelsHidden()
                        Text("The audio is not changed.").font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if let error { Text(error).foregroundStyle(.red) }
            } }.recapGroupedList()
            .navigationTitle("Correct")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark", role: .cancel) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save", systemImage: "checkmark", role: .confirm, action: save).disabled(replacement == original || original.isEmpty || replacement.isEmpty) }
            }
            .task(id: original) {
                matchCount = (try? database.queue.read {
                    try TranscriptCorrections.matchCount($0, conversation: conversation, words: original)
                }) ?? 1
                allMatches = matchCount > 1
            }
        }.presentationDetents([.medium, .large])
    }

    private func save() {
        do {
            try database.queue.write { db in
                try TranscriptCorrections.apply(db, conversation: conversation, chunkID: line.id,
                                                oldWords: original, newWords: replacement,
                                                scope: allMatches ? .conversation : .line,
                                                now: Int64(Date().timeIntervalSince1970 * 1000))
            }
            saved(); dismiss()
        } catch { self.error = "Couldn’t save this correction." }
    }
}
