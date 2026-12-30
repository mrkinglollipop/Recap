import SwiftUI

/// FIXL1: what the recap's Edit opens: a recap line (or the summary at the top) as plain text, with what was said
/// right under it and, when the words being replaced were said there, a switch that fixes them in the transcript too.
/// No AI call. Done saves and closes; Cancel or a swipe down leaves the line as it was.
struct RecapLineEditSheet: View {
    struct Target: Identifiable, Equatable {
        enum Kind: Equatable { case line(uid: String), summary(conversationID: Int64) }
        let kind: Kind
        /// The text as the recap shows it (a line's bold lead-in included, so nothing is lost by saving).
        let text: String
        /// The bold lead-in at the start of `text` (for example, "Note: "), which the stored line does not hold.
        var lead: String? = nil
        /// When the line was said, for its Play button.
        let moment: RecapSummaryContent.Moment?
        var id: String {
            switch kind {
            case .line(let uid): return "line:" + uid
            case .summary(let id): return "summary:\(id)"
            }
        }
        var isSummary: Bool { if case .summary = kind { return true } else { return false } }
    }

    let target: Target
    let play: (RecapSummaryContent.Moment) -> Void
    var fixer: ConversationFixer = .shared

    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var line: RecapLineEdit.Line?
    @State private var fix: RecapLineEdit.TranscriptFix?
    @State private var fixTranscript = true
    @State private var saving = false
    @FocusState private var focused: Bool

    init(target: Target, play: @escaping (RecapSummaryContent.Moment) -> Void) {
        self.target = target; self.play = play
        _text = State(initialValue: target.text)
    }

    private var changed: Bool { RecapLineEdit.cleaned(text).map { $0 != RecapLineEdit.cleaned(target.text) } ?? false }

    var body: some View {
        NavigationStack {
            Form { RecapRows {
                Section {
                    TextField(target.isSummary ? "Summary" : "Line", text: $text, axis: .vertical)
                        .lineLimit(3...12)
                        .focused($focused)
                        .textInputAutocapitalization(.sentences)
                        .accessibilityIdentifier("recap.lineEdit.field")
                } footer: {
                    if !target.isSummary { Text("Recap keeps your wording when it rewrites this recap.") }
                    else { Text("Recap keeps this summary when it rewrites the recap.") }
                }
                if let line, !line.quotes.isEmpty {
                    Section {
                        ForEach(Array(line.quotes.prefix(3).enumerated()), id: \.offset) { index, quote in
                            HStack(alignment: .top, spacing: RecapSpacing.medium) {
                                if index == 0, let moment = target.moment {
                                    Button { play(moment) } label: {
                                        Image(systemName: "play.circle.fill").font(.title2).foregroundStyle(.tint)
                                    }.buttonStyle(.plain).accessibilityLabel("Play from \(RecapSummary.chipTime(moment))")
                                }
                                Text(quote.text).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    } header: {
                        Text(target.moment.map { "What Was Said · \(RecapSummary.chipTime($0))" } ?? "What Was Said")
                    }
                }
                if let fix = fix?.matching(text) {
                    Section {
                        Toggle(isOn: $fixTranscript) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Also Fix the Transcript")
                                Text("“\(fix.oldWords)” → “\(fix.newWords)”").font(.footnote).foregroundStyle(.secondary)
                            }
                        }.accessibilityIdentifier("recap.lineEdit.transcript")
                    } footer: {
                        Text("Changes only that line of the transcript. The audio stays as it is.")
                    }
                }
            } }.recapGroupedList()
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(target.isSummary ? "Edit Summary" : "Edit Line")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark", role: .cancel) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark", role: .confirm, action: save)
                        .disabled(saving || RecapLineEdit.cleaned(text) == nil)
                        .accessibilityIdentifier("recap.lineEdit.done")
                }
            }
            .task {
                focused = true
                if case .line(let uid) = target.kind, let editor = fixer.lineEditor() { line = try? await editor.line(uid) }
            }
            .task(id: text) {
                // Looks for the replaced words in what was said once typing pauses.
                guard let line, let editor = fixer.lineEditor() else { fix = nil; return }
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled else { return }
                let prefix = target.lead ?? ""
                let typed = !prefix.isEmpty && text.hasPrefix(prefix) ? String(text.dropFirst(prefix.count)) : text
                let shown = String(target.text.dropFirst(prefix.count))
                let found = await editor.transcriptFix(line, from: shown, to: typed, replacementText: text)
                guard !Task.isCancelled else { return }
                fix = found
            }
        }
        .presentationDetents([.medium, .large])
        .interactiveDismissDisabled(changed)
    }

    private func save() {
        guard changed else { dismiss(); return }
        saving = true
        let chosen = text, transcript = fixTranscript ? fix?.matching(text) : nil
        Task {
            let saved: Bool
            switch target.kind {
            case .line(let uid): saved = await fixer.editLine(uid, to: chosen, fixing: transcript)
            case .summary(let id): saved = await fixer.editSummary(id, to: chosen)
            }
            saving = false
            if saved { dismiss() }
        }
    }
}
