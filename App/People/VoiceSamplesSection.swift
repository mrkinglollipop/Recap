import SwiftUI

struct VoiceSamplesSection: View {
    let personID: Int64
    let name: String
    let store: SpeakerStore?
    var revision = 0
    var onChange: (() async -> Void)? = nil
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var samples: [EnrolledVoiceSample] = []
    @State private var deleting: EnrolledVoiceSample?
    @State private var error: String?
    @StateObject private var player = EnrollmentPlayer()
    var body: some View {
            Section("Voice samples") {
                if samples.isEmpty { Text("No recorded samples yet.").foregroundStyle(.secondary) }
                ForEach(samples) { sample in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(Date(timeIntervalSince1970: Double(sample.createdAt) / 1000), format: .dateTime.month().day().year().hour().minute())
                        Text("\(Int(sample.seconds)) seconds · Confirmed sample").font(.footnote).foregroundStyle(.secondary)
                        let actions = typeSize.isAccessibilitySize
                            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                            : AnyLayout(HStackLayout(spacing: 12))
                        actions {
                            Button { play(sample) } label: { Label("Play", systemImage: "play.fill") }.buttonStyle(.borderless).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                .accessibilityLabel("Play voice sample from \(Date(timeIntervalSince1970: Double(sample.createdAt) / 1000).formatted(date: .abbreviated, time: .shortened))")
                            if !typeSize.isAccessibilitySize { Spacer() }
                            Button("Delete", role: .destructive) { deleting = sample }.buttonStyle(.borderless).frame(minHeight: 44)
                        }
                    }
                }
            }
            .alert("Delete voice sample?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
                Button("Delete", role: .destructive) { if let deleting { remove(deleting) }; deleting = nil }
                Button("Cancel", role: .cancel) { deleting = nil }
            } message: { Text("This recording is removed from \(name)’s voice. Recap rebuilds their voice from the remaining samples.") }
            .alert("Voice sample", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) { Button("OK") { error = nil } } message: { Text(error ?? "") }
            .onDisappear { player.stop() }
            .task(id: revision) { player.stop(); await reload() }
    }
    private func reload() async {
        guard let store else { return }
        let id = personID
        do { samples = try await RecapSpeakers.background { try store.enrolledSamples(personID: id) } }
        catch { self.error = error.localizedDescription }
    }
    private func play(_ sample: EnrolledVoiceSample) {
        guard let store else { return }
        do { if let pcm = try store.enrollmentAudio(id: sample.id, personID: personID) { try player.play(pcm) } }
        catch { self.error = error.localizedDescription }
    }
    private func remove(_ sample: EnrolledVoiceSample) {
        player.stop()
        guard let store else { return }
        let person = personID, id = sample.id
        Task {
            do { try await RecapSpeakers.background { try store.deleteEnrollment(id: id, personID: person) }; await reload(); await onChange?() }
            catch { self.error = error.localizedDescription }
        }
    }
}

struct AddPersonWithSample: View {
    let add: (String, Bool) -> Void
    @State private var name = ""
    @State private var sample = false
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            Form { RecapRows {
                TextField("Name", text: $name).textInputAutocapitalization(.words)
                Toggle("Add a voice sample (optional)", isOn: $sample)
            } }.recapGroupedList().navigationTitle("New person").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark", role: .cancel) { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) { Button("Add", systemImage: "checkmark", role: .confirm) { add(name, sample) }.disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) }
                }
        }
    }
}
