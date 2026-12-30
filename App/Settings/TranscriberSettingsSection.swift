import SwiftUI

struct TranscriberSettingsSection: View {
    @ObservedObject var transcriber: TranscriberSettings = .shared
    @ObservedObject var provider: ProviderSettings = .shared
    private var selectedModelTitle: String { transcriber.models.first { $0.id == transcriber.model }?.pickerTitle ?? transcriber.model }
    var body: some View {
        Section {
            Picker("Transcriber", selection: $transcriber.choice) {
                Text("Parakeet").tag(TranscriberSettings.Choice.parakeet)
                Text("Apple").tag(TranscriberSettings.Choice.apple)
                Text("Cloud").tag(TranscriberSettings.Choice.cloud)
            }.pickerStyle(.inline).labelsHidden().accessibilityIdentifier("transcriber.choice")
            if transcriber.choice == .parakeet {
                ForEach(ParakeetModel.allCases) { model in
                    modelRow(model)
                }
            }
            if transcriber.choice == .cloud {
                Menu {
                    Picker("Transcription model", selection: Binding(get: { transcriber.model }, set: { transcriber.selectModel($0) })) {
                        ForEach(transcriber.models) { Text($0.pickerTitle).tag($0.id) }
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Transcription model").foregroundStyle(.primary)
                        Text(selectedModelTitle).font(.subheadline).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.accessibilityLabel("Transcription model").accessibilityValue(selectedModelTitle)
                    .accessibilityIdentifier("transcriber.model")
                Button(transcriber.loading ? "Loading models…" : "Load transcription models") {
                    Task { await transcriber.loadModels() }
                }.disabled(transcriber.loading || provider.onDeviceOnly)
                if provider.onDeviceOnly { Text("Turn off On-device only to use Cloud.").font(.footnote) }
            }
        } header: { Text("Transcriber") } footer: {
            if transcriber.choice == .cloud {
                Text("Cloud uses Wi-Fi or cellular. If unavailable, Recap transcribes on this iPhone. " + transcriber.status)
            } else if transcriber.status != "Transcribes on this iPhone." {
                Text(transcriber.status)
            }
        }.task {
            if let storage = try? RecapStorage.shared.get() { transcriber.configureModels(root: storage.root.appendingPathComponent("models")) }
            transcriber.refreshDownloads()
        }
    }
    private func modelRow(_ model: ParakeetModel) -> some View {
        let state = transcriber.downloads[model] ?? .notDownloaded
        let record = transcriber.progress[model]
        return VStack(alignment: .leading, spacing: 8) {
            Button { Task { await transcriber.selectPhoneModel(model) } } label: {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: transcriber.phoneModel == model ? "checkmark.circle.fill" : "circle")
                    VStack(alignment: .leading, spacing: 4) {
                        Text(model.title).foregroundStyle(.primary)
                        Text(model.size + " · " + model.purpose).font(.subheadline).foregroundStyle(.secondary)
                        Text(state.rawValue).font(.caption).foregroundStyle(.secondary)
                    }.fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain)
                .accessibilityIdentifier("transcriber.phoneModel." + model.rawValue)
                .accessibilityAddTraits(transcriber.phoneModel == model ? [.isSelected] : [])
            if state == .downloading {
                ProgressView(value: record?.fraction ?? 0)
                    .accessibilityLabel(model.title + " download")
                HStack {
                    Text(progressLabel(record)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button { transcriber.cancelDownload(model) } label: {
                        Text("Cancel").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                    }.accessibilityLabel("Cancel " + model.title + " download")
                }
            } else if state != .downloaded {
                Button { Task { await transcriber.requestDownload(model) } } label: {
                    Text(state == .partial ? "Resume download" : "Download")
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
                }.accessibilityLabel("Download " + model.title)
            } else if transcriber.phoneModel != model {
                Button(role: .destructive) { transcriber.removeModel(model) } label: {
                    Text("Delete").frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
                }.accessibilityLabel("Delete " + model.title + " download")
            }
        }.buttonStyle(.borderless).padding(.vertical, 4)
    }
    private func progressLabel(_ record: ModelDownloadStore.Record?) -> String {
        guard let record, record.size > 0 else { return "0% · Preparing download…" }
        let received = ByteCountFormatter.string(fromByteCount: record.received, countStyle: .file)
        let total = ByteCountFormatter.string(fromByteCount: record.size, countStyle: .file)
        return "\(Int(record.fraction * 100))% · \(received) of \(total)"
    }

}
