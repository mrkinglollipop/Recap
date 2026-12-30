import SwiftUI

/// The system owns clipboard access. No clipboard contents are inspected before the owner's Paste tap.
struct TextImportView: View {
    @ObservedObject var model: ImportsModel
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            PasteButton(payloadType: String.self) { values in
                if let value = values.first { model.paste(value) }
            }.buttonBorderShape(.capsule).controlSize(.large)
            Text("Copy the text first").font(.footnote).foregroundStyle(.recapQuiet)
        }
    }
}

struct ImportSpeakerChoice: View {
    @ObservedObject var model: ImportsModel
    var body: some View {
        if let speakers = model.text?.speakers, !speakers.isEmpty {
            Section("Which one is you?") {
                Picker("Which one is you?", selection: $model.ownerSpeaker) {
                    ForEach(speakers, id: \.self) { name in Text(name).tag(Optional(name)) }
                    Text("None of These").tag(String?.none)
                }.pickerStyle(.inline).labelsHidden()
            }
        }
    }
}
