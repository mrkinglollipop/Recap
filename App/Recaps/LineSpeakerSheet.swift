import SwiftUI

/// LT1: "Who Said This?" tags one line of a voice set aside as mixed, such as speech and TV in one diarizer voice.
/// The voice as a whole can't be named. Only the tagged line changes; no voice match is learned (`SpeakerStore.tagLine`).
struct LineSpeakerItem: Identifiable {
    let line: TranscriptChunk
    var id: Int64 { line.id }
}

struct LineSpeakerSheet: View {
    let line: TranscriptChunk
    @ObservedObject var model: RecapSpeakers
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var naming = false
    @State private var newName = ""

    private var people: [SpeakerPerson] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty ? model.people : model.people.filter { $0.name.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        NavigationStack {
            List { RecapRows {
                Section {
                    Text(line.text).font(.body).foregroundStyle(.primary)
                } footer: {
                    Text("Names this line only. Recap won’t learn the voice from it.")
                }
                Section("People") {
                    ForEach(people) { person in
                        Button { choose(person) } label: {
                            HStack(spacing: 14) {
                                PersonInitial(person: person)
                                Text(person.name).foregroundStyle(.primary)
                            }.frame(minHeight: 44).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                    Button { newName = ""; naming = true } label: {
                        HStack(spacing: 14) {
                            Image(systemName: "plus").font(.headline).foregroundStyle(Color.accentColor)
                                .frame(width: 36, height: 36).overlay(Circle().strokeBorder(Color.accentColor, lineWidth: 1.5))
                            Text("Add New").foregroundStyle(.primary)
                        }.frame(minHeight: 44)
                    }.buttonStyle(.plain)
                }
            } }.recapGroupedList()
            .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search people")
            .navigationTitle("Who Said This?")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark", role: .cancel) { dismiss() } } }
            .alert("New Person", isPresented: $naming) {
                TextField("Name", text: $newName).textInputAutocapitalization(.words)
                Button("Add") {
                    let name = newName
                    dismiss()
                    Task { await model.tagLine(line, as: nil, newPersonNamed: name) }
                }.disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty)
                Button("Cancel", role: .cancel) {}
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func choose(_ person: SpeakerPerson) {
        dismiss()
        Task { await model.tagLine(line, as: person) }
    }
}
