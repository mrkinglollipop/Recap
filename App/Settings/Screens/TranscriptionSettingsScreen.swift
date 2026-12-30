import SwiftUI
import GRDB

struct TranscriptionSettingsScreen: View {
    @Environment(\.askScreenHandoff) private var askHandoff
    @ObservedObject private var transcriber: TranscriberSettings
    @ObservedObject private var provider: ProviderSettings
    /// Cloud stage 1: where the work is done. On an account without a Recap server nothing about it shows.
    @ObservedObject private var server: ServerProcessingSettings
    @State private var namesCount: Int?
    private let prepare: Bool
    private let serverWatchInterval: Double

    init() { self.init(transcriber: .shared, provider: .shared, server: .shared) }
    init(transcriber: TranscriberSettings, provider: ProviderSettings, server: ServerProcessingSettings? = nil,
         namesCount: Int? = nil, prepare: Bool = true, serverWatchInterval: Double = 5) {
        self.transcriber = transcriber; self.provider = provider
        self.server = server ?? ServerProcessingSettings(read: { (false, ServerProcessingPresence(choice: nil, mode: .iphone, available: nil, state: .iphone, waiting: 0)) },
                                                         usage: { nil }, kick: {})
        self._namesCount = State(initialValue: namesCount); self.prepare = prepare
        self.serverWatchInterval = serverWatchInterval
    }
    /// The server's Now line, in a server mode on an account with a server; nil shows the transcriber's line as today.
    private var serverNow: ServerProcessingWording.Now? { server.hasServer ? ServerProcessingWording.now(server.presence) : nil }

    /// CTX1: what transcribes new audio right now, as the transcriber itself decided it.
    private var route: TranscriberRoute {
        #if DEBUG
        if RecapLaunch.sampleCloudFailure {
            var fixture = TranscriberRoute.resolve(choice: .cloud, onDeviceOnly: false, hasNetwork: true, hasKey: true,
                parakeetCached: false, appleFallback: true, cloudFailure: .outOfCredit, cloudFailureStatus: 402,
                model: transcriber.model, modelName: TranscriberRoute.modelName(transcriber.model, catalog: transcriber.models))
            fixture.presentCloudBlocker(fallback: true)
            return fixture
        }
        #endif
        return transcriber.activeRoute ?? TranscriberRuntime.route(settings: transcriber, provider: provider)
    }
    var body: some View {
        Form { RecapRows {
            Section {
                if let now = serverNow {
                    Label {
                        Text(now.text).foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
                            // P11: at the largest sizes "OpenRouter" split mid-name in the folded row.
                            .wholeWords(now.text, style: .body)
                    } icon: {
                        Image(systemName: now.server ? "server.rack" : "iphone")
                            .foregroundStyle(now.attention ? Color.orange : Color.accentColor)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("transcription.active")
                } else {
                    Label {
                        Text(route.line).foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
                            .wholeWords(route.line, style: .body)
                    } icon: {
                        Image(systemName: { if case .cloud = route.engine { return "cloud" }; return "iphone" }())
                            .foregroundStyle(route.reason == nil ? Color.accentColor : Color.orange)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("transcription.active")
                }
            } header: { Text("Now") }
            if server.hasServer {
                Section {
                    NavigationLink {
                        ServerProcessingChoiceScreen(model: server, cloudOnPhone: transcriber.choice == .cloud && !provider.onDeviceOnly,
                                                     recaps: ServerProcessingWording.recaps(provider.defaults))
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Where Recap Does Its Work").foregroundStyle(.primary)
                            Text(ServerProcessingWording.rowValue(server.presence)).font(.subheadline).foregroundStyle(.secondary)
                        }.frame(minHeight: 40, alignment: .leading)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Where Recap Does Its Work")
                    .accessibilityValue(ServerProcessingWording.rowValue(server.presence))
                    .accessibilityHint("Chooses whether your Recap server or this iPhone transcribes recordings")
                    .accessibilityAddTraits(.isButton)
                    .accessibilityIdentifier("transcription.where")
                    if server.firstRecapsEnabled {
                        Toggle("Write on this iPhone if the server can't",
                               isOn: Binding(get: { server.writeOnPhoneIfServerCant }, set: server.setWriteOnPhoneIfServerCant))
                            .accessibilityIdentifier("transcription.firstRecapPhoneFallback")
                    }
                } footer: {
                    Text("Turning recordings into text and telling voices apart. " + ServerProcessingWording.recaps(provider.defaults))
                }
            }
            Section {
                choiceRow("Cloud", detail: "Most accurate", selected: transcriber.choice == .cloud) {
                    transcriber.choice = .cloud
                }.disabled(provider.manualOnDeviceOnly)
                // Cloud's own setting sits directly under it.
                NavigationLink {
                    CloudTranscriptionModelPicker(transcriber: transcriber, provider: provider)
                } label: {
                    LabeledContent("Cloud Model", value: TranscriberRoute.modelName(transcriber.model, catalog: transcriber.models))
                        .padding(.leading, 16)
                }.disabled(provider.onDeviceOnly)
                    .accessibilityIdentifier("transcription.cloudModel")
                Toggle("Skip silence", isOn: $transcriber.skipSilence)
                    .padding(.leading, 16)
                    .accessibilityIdentifier("transcription.skipSilence")
                Toggle("If Cloud fails, use this iPhone", isOn: $transcriber.cloudPhoneFallback)
                    .padding(.leading, 16)
                    .accessibilityIdentifier("transcription.cloudPhoneFallback")
            } header: {
                // With a Recap server, these are the choices for when this iPhone does the work (mockup PR 406).
                if server.hasServer { Text("When This iPhone Does the Work") }
            } footer: {
                Text("Only stretches with speech are sent.")
            }
            Section {
                choiceRow("On iPhone", detail: "Private, works offline", selected: transcriber.choice != .cloud) {
                    transcriber.selectOnPhone()
                }
            } footer: {
                if provider.onDeviceOnly { Text("Turn off On-device only to use Cloud.") }
            }
            Section {
                ForEach(ParakeetModel.allCases) { model in modelRow(model) }
                choiceRow("Apple", detail: "Built in", selected: transcriber.appleFallback) {
                    transcriber.selectApple()
                }
            } header: { Text("On iPhone") } footer: { Text("Used only when On iPhone is selected.") }
            Section {
                LabeledContent("Names from People", value: namesCount.map { $0.formatted() } ?? "Unavailable")
            }
        } }.recapGroupedList()
        .navigationTitle("Transcription")
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .onReceive(NotificationCenter.default.publisher(for: ProviderSettings.didChange)) { _ in
            transcriber.refreshDefaultChoice(keys: provider.keys)
        }
        // The route's words depend on whether Server only holds new recordings (`TranscriberRoute.serverWaits`).
        .onChange(of: server.presence) { TranscriberRuntime.refreshRoute(settings: transcriber) }
        // The server's state (an outage, a held recording) updates while this page stays open.
        .task {
            await server.watchWhenSignedIn(every: serverWatchInterval)
        }
        .task {
            guard !askHandoff else { return }
            transcriber.refreshDefaultChoice(keys: provider.keys)
            guard prepare else { return }
            if let storage = try? RecapStorage.shared.get() {
                transcriber.configureModels(root: storage.root.appendingPathComponent("models"))
                namesCount = try? Self.peopleNameCount(storage.database)
            }
            transcriber.refreshDownloads()
            TranscriberRuntime.refreshRoute(settings: transcriber)
            // Load the catalog now, so the Cloud Model picker is never empty when opened.
            if !provider.onDeviceOnly && transcriber.models.isEmpty { await transcriber.loadModels(keys: provider.keys) }
        }
    }

    static func peopleNameCount(_ database: RecapDatabase) throws -> Int {
        try database.queue.read { db in
            var names = Set<String>()
            for row in try Row.fetchAll(db, sql: "SELECT name, aliases FROM person") {
                let name: String = row["name"], aliases: String = row["aliases"]
                for value in [name] + ((try? JSONDecoder().decode([String].self, from: Data(aliases.utf8))) ?? []) {
                    let value = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if !value.isEmpty { names.insert(value) }
                }
            }
            return names.count
        }
    }

    private func choiceRow(_ title: String, detail: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).foregroundStyle(.primary)
                    Text(detail).font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                if selected { Image(systemName: "checkmark").foregroundStyle(.tint).accessibilityHidden(true) }
            }.frame(maxWidth: .infinity, minHeight: 40, alignment: .leading).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func modelRow(_ model: ParakeetModel) -> some View {
        let state = transcriber.downloads[model] ?? .notDownloaded
        let record = transcriber.progress[model]
        let selected = !transcriber.appleFallback && transcriber.phoneModel == model
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                choiceRow(model.title, detail: state == .downloading && !TranscriberWiFi.shared.isAvailable ? "Waiting for Wi-Fi" : detail(model, state: state), selected: selected) {
                    if transcriber.choice == .apple { transcriber.choice = .parakeet }
                    Task { await transcriber.selectPhoneModel(model) }
                }
                if state != .downloaded && state != .downloading {
                    Button { Task { await transcriber.requestDownload(model) } } label: {
                        Image(systemName: "arrow.down.circle").frame(minWidth: 44, minHeight: 44)
                    }.buttonStyle(.borderless).accessibilityLabel("Download " + model.title)
                }
            }
            if state == .downloading {
                VStack(alignment: .leading, spacing: 3) {
                        ProgressView(value: record?.fraction ?? 0).accessibilityLabel(model.title + " download")
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(Self.progressLabel(record)).monospacedDigit()
                                if TranscriberWiFi.shared.isAvailable, let seconds = transcriber.remaining[model] {
                                    Text("About \(max(1, Int(ceil(seconds / 60)))) min remaining")
                                }
                            }.font(.caption).foregroundStyle(.secondary)
                            Spacer(minLength: 4)
                            Button { transcriber.cancelDownload(model) } label: {
                                Image(systemName: "stop.circle").frame(minWidth: 44, minHeight: 44)
                            }.buttonStyle(.borderless).accessibilityLabel("Stop " + model.title + " Download")
                        }
                    }
            }
        }
        .swipeActions {
            if !selected && transcriber.hasDownload(model) && state != .downloading {
                Button("Delete", role: .destructive) { transcriber.removeModel(model) }
            }
        }
    }

    private func detail(_ model: ParakeetModel, state: TranscriberSettings.DownloadState) -> String {
        if state == .waiting || state == .failed || state == .partial { return state.rawValue }
        let purpose = model == .standard ? "Everyday" : model == .ultra ? "Higher accuracy" : "No filler words"
        return purpose + " · " + model.size
    }
    static func progressLabel(_ record: ModelDownloadStore.Record?) -> String {
        guard let record, record.size > 0 else { return "Preparing Download…" }
        return "\(Int(record.fraction * 100))% · \(Int((Double(record.received) / 1_000_000).rounded())) of \(Int((Double(record.size) / 1_000_000).rounded())) MB"
    }
}

/// Uses STC1's filtered catalog and per-hour pricing; no second fetching implementation.
struct CloudTranscriptionModelPicker: View {
    @ObservedObject var transcriber: TranscriberSettings
    @ObservedObject var provider: ProviderSettings
    var load: (() async -> Void)? = nil
    @State private var query = ""
    @Environment(\.dismiss) private var dismiss
    private var matchingModels: [CloudTranscriberModel] {
        transcriber.models.filter { model in
            query.split(whereSeparator: \.isWhitespace).allSatisfy { term in
                model.name.localizedStandardContains(String(term)) || model.id.localizedStandardContains(String(term))
            }
        }
    }
    var body: some View {
        List { RecapRows {
            ForEach(matchingModels) { model in
                Button {
                    transcriber.selectModel(model.id); dismiss()
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(model.name).foregroundStyle(.primary)
                            Text(model.hourlyPrice ?? "Price Unavailable").font(.subheadline).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        if model.id == transcriber.model { Image(systemName: "checkmark").foregroundStyle(.tint).accessibilityHidden(true) }
                    }
                }.accessibilityAddTraits(model.id == transcriber.model ? .isSelected : [])
            }
            if provider.onDeviceOnly { Text("Turn off On-device only to use Cloud.") }
            else if transcriber.loading { ProgressView("Loading Models…") }
            else if transcriber.models.isEmpty {
                Text(transcriber.status).foregroundStyle(.secondary)
                Button("Try Again") { Task { await reload() } }
            } else if !query.isEmpty && matchingModels.isEmpty {
                Text("No Matches").foregroundStyle(.secondary)
            }
        } }.recapGroupedList()
        .navigationTitle("Cloud Model").navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search Models")
        .scrollDismissesKeyboard(.interactively)
        .toolbar { ToolbarItemGroup(placement: .keyboard) {
            Spacer(); Button("Done", systemImage: "keyboard.chevron.compact.down") { ProviderSettingsView.hideKeyboard() }
        } }
        .task { if !provider.onDeviceOnly { await reload() } }
    }
    private func reload() async {
        if let load { await load() } else { await transcriber.loadModels(keys: provider.keys) }
    }
}
