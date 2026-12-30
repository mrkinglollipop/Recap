import SwiftUI

/// SHR1: choose who in the family sees this recap, and whether the transcript and audio go with it.
/// The recap is always shared. The transcript and audio carry everyone who spoke, so they start off.
struct ShareWithFamilySheet: View {
    let conversation: RecapConversation
    @ObservedObject var model: RecapSharingModel
    @Environment(\.dismiss) private var dismiss
    @State private var chosen: Set<String> = []
    @State private var transcript = false
    @State private var audio = false
    @State private var saving = false
    @State private var failure: String?
    @State private var prepared = false

    private var existing: OutgoingShare? { model.share(for: conversation) }
    /// Audio reaches family from this iPhone's Recap in Claude copy, so it needs that copy.
    private var audioAvailable: Bool {
        guard let uploader = MirrorUploader.shared else { return false }
        return uploader.enabled && uploader.includeAudio && conversation.hasStoredAudio
    }

    var body: some View {
        NavigationStack {
            Form { RecapRows {
                if !model.loaded && model.members.isEmpty {
                    Section { HStack { Spacer(); ProgressView(); Spacer() } }
                } else if model.members.isEmpty {
                    Section {
                        ContentUnavailableView {
                            Label("No Family Yet", systemImage: "person.2")
                        } description: {
                            Text("Invite someone who uses Recap, then share recaps with them here.")
                        } actions: {
                            NavigationLink("Invite Family") { FamilySettingsScreen(model: model) }
                        }
                    }
                } else {
                    Section("Share With") {
                        ForEach(model.members) { member in
                            Toggle(member.name, isOn: Binding(
                                get: { chosen.contains(member.id) },
                                set: { if $0 { chosen.insert(member.id) } else { chosen.remove(member.id) } }))
                        }
                    }
                    Section {
                        Toggle("Include Transcript", isOn: $transcript)
                        if audioAvailable || existing?.audio == true { Toggle("Include Audio", isOn: $audio) }
                    } footer: {
                        Text("The recap is always shared. The transcript and audio include everyone who spoke. Voices you’ve tagged stay on this iPhone.")
                    }
                    if existing != nil {
                        Section {
                            Button("Stop Sharing", role: .destructive) { save([]) }
                                .disabled(saving)
                                .accessibilityIdentifier("share.family.stop")
                        }
                    }
                }
            } }.recapGroupedList()
            .navigationTitle("Share with Family")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark", role: .cancel) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if saving { ProgressView() } else {
                        Button(existing == nil ? "Share" : "Done", systemImage: "checkmark", role: .confirm) { save(Array(chosen).sorted()) }
                            .disabled(chosen.isEmpty && existing == nil)
                            .accessibilityIdentifier("share.family.confirm")
                    }
                }
            }
            .interactiveDismissDisabled(saving)
            .alert("Couldn’t Share", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(failure ?? "") }
            .task {
                if !model.loaded { await model.refresh() }
                prepare()
            }
        }
    }

    private func prepare() {
        guard !prepared else { return }
        prepared = true
        if let existing {
            chosen = Set(existing.members); transcript = existing.transcript; audio = existing.audio
        } else if model.members.count == 1, let only = model.members.first {
            chosen = [only.id]
        }
    }

    private func save(_ members: [String]) {
        saving = true
        Task {
            defer { saving = false }
            do {
                try await model.setShare(conversation, members: members, transcript: transcript, audio: audio && !members.isEmpty)
                dismiss()
            } catch SharingError.rejected where model.yourName.trimmingCharacters(in: .whitespaces).isEmpty {
                failure = "Add your name in Settings › Family first."
            } catch {
                failure = "Check your connection and try again."
            }
        }
    }
}
