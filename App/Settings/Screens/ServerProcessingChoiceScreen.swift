import SwiftUI

/// Where Recap Does Its Work: the three choices (approved mockup, PR 406, `docs/design/cloud-processing/`), the
/// privacy sentence, and how much audio the server keeps for this account (contract 7.5).
struct ServerProcessingChoiceScreen: View {
    @ObservedObject var model: ServerProcessingSettings
    /// Cloud (OpenRouter) is this iPhone's transcriber and On-Device Only is off: the privacy sentence says so in fallback.
    var cloudOnPhone = false
    /// Where recaps are written (`ServerProcessingWording.recaps`): on this iPhone only with On-Device Only on.
    var recaps = ServerProcessingWording.recaps(AccountSettings.standard)
    var body: some View {
        Form { RecapRows {
            Section {
                ForEach(ServerProcessingWording.order, id: \.self) { mode in row(mode) }
            } footer: {
                Text(ServerProcessingWording.privacy(model.presence, cloudOnPhone: cloudOnPhone, recaps: recaps))
            }
            if let notice = ServerProcessingWording.unavailableNotice(model.presence) {
                Section {
                    Text(notice)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("where.unavailable")
                }
            }
            Section {
                LabeledContent("Audio on Your Server", value: model.audioBytes.map(Self.size) ?? "Not Available")
                    .accessibilityIdentifier("where.audioSize")
            } footer: {
                Text("Encrypted. Deleting a recording here deletes it there too.")
            }
        } }.recapGroupedList()
        .navigationTitle("Where Recap Does Its Work")
        .navigationBarTitleDisplayMode(.inline)
        .task { await model.loadAudioSize() }
        .task { await model.watch() }
    }

    static func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

    private func row(_ mode: ServerProcessingMode) -> some View {
        let selected = model.presence.mode == mode
        return Button { model.choose(mode) } label: {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(ServerProcessingWording.title(mode)).foregroundStyle(.primary)
                    Text(ServerProcessingWording.detail(mode)).font(.subheadline).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                if selected { Image(systemName: "checkmark").foregroundStyle(.tint).accessibilityHidden(true) }
            }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(ServerProcessingWording.title(mode))
        .accessibilityHint(ServerProcessingWording.detail(mode))
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        // children: .ignore makes a new element, which does not carry the Button's action on iOS 27.3;
        // without this a VoiceOver double tap on a choice did nothing.
        .accessibilityAction { model.choose(mode) }
        .accessibilityIdentifier("where." + mode.rawValue)
    }
}
