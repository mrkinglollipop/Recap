import SwiftUI
import UniformTypeIdentifiers
import CryptoKit
import BackgroundTasks

@MainActor
final class ImportsModel: ObservableObject {
    enum Screen: String { case getting, check, progress, added, failed, delete, deleteFailed }
    @Published var text: ParsedTranscript?
    @Published var ownerSpeaker: String?
    private var textBytes = 0
    var isText: Bool { text != nil }
    var estimatedText: Bool { text?.timing == .estimated }
    var duration: TimeInterval { text.map { $0.timing == .given ? Double($0.spanMs)/1000 : 0 } ?? probe?.duration ?? 3240 }
    @Published var rows: [OutsideImport] = []
    @Published var ready = false
    @Published var screen: Screen? { didSet { if let screen { lastScreen = screen } } }
    /// The screen the flow last showed. Closing sets `screen` to nil while the sheet is still sliding away,
    /// so the flow keeps showing this until the presentation is gone.
    private(set) var lastScreen: Screen?
    var shownScreen: Screen? { screen ?? lastScreen }
    @Published var probe: OutsideAudioProbe?
    @Published var evidence: ImportTimeEvidence?
    @Published var cleared = false
    @Published var pickerOpen = false
    @Published var space: String?
    @Published var duplicate: OutsideImport?
    @Published var showDuplicate = false
    @Published var doneMilliseconds: Int64 = 0
    @Published var finishing = false
    @Published var continuesInBackground = false
    @Published var incomingNotice: String?
    @Published var failure = "Recap couldn't open that file. Nothing was added."
    @Published var selected: OutsideImport?
    @Published var loadError: String?
    @Published var pickerDraft = Date()
    private weak var transcripts: TranscriptsModel?
    private let suppliedPlacement: OutsideAudioPlacement?
    private let fileAccess: OutsideFileAccess
    private var placement: OutsideAudioPlacement? { suppliedPlacement ?? transcripts?.importPlacement }
    private var session: OutsideFileSession?
    private var hash: String?
    private var door = "picker"
    private var control = ImportControl()
    private let background: ImportBackgroundAssertion
    private var generation = 0
    let sample: Bool
    init(transcripts: TranscriptsModel? = nil, sample: Bool = false, placement: OutsideAudioPlacement? = nil,
         fileAccess: OutsideFileAccess = OutsideFileAccess(), background: ImportBackgroundAssertion? = nil) {
        self.background = background ?? ImportBackgroundAssertion()
        self.transcripts = transcripts; self.sample = sample; suppliedPlacement = placement; self.fileAccess = fileAccess
    }
    var adding: Bool { screen == .getting || screen == .progress }
    var canAdd: Bool { ready && !adding && !(isText && pickerOpen && evidence == nil) && (probe != nil || text != nil) && hash != nil && space == nil && !rows.contains { $0.state == "converting" } }
    func load(recover: Bool = true) async {
        guard !sample, let transcripts else { return }
        loadError = nil
        do {
            if recover { try await transcripts.prepareImports() }
            try await refresh(); ready = true
        } catch { loadError = "Recordings couldn't be loaded."; ready = false }
    }
    private func refresh() async throws {
        guard let placement else { return }
        rows = try await Task.detached { try placement.imports() }.value
    }
    func pick(_ url: URL, cleanup: (() -> Void)? = nil, door: String = "picker") {
        guard screen != .progress else { incomingNotice = OutsideImportError.busy.errorDescription; cleanup?(); return }
        if Self.isTextFile(url) { pickText(url, cleanup: cleanup, door: door); return }
        text = nil
        incomingNotice = nil; self.door = door
        generation += 1; let request = generation
        control.cancel(); session?.close(); control = ImportControl()
        let session = fileAccess.session(url, cleanup: cleanup), control = control
        self.session = session; screen = .getting; probe = nil; hash = nil; evidence = nil; cleared = false; pickerOpen = false; space = nil; duplicate = nil; showDuplicate = false
        Task {
            do {
                let probe = try await Task.detached { try control.check(); return try OutsideAudioReader.probe(session) }.value
                try control.check()
                guard request == generation else { return }
                self.probe = probe; self.evidence = probe.evidence; screen = .check
                let hash = try await Task.detached { try session.hash(cancelled: { (try? control.check()) == nil }) }.value
                try control.check()
                guard request == generation else { return }
                if let placement {
                    let checks = try await Task.detached { (try placement.duplicate(hash: hash), try placement.availableCapacity()) }.value
                    try control.check()
                    guard request == generation else { return }
                    self.duplicate = checks.0; self.space = ImportTimeEvidence.spaceMessage(duration: probe.duration, available: checks.1)
                    if checks.0 != nil { showDuplicate = true }
                }
                self.hash = hash
            } catch {
                session.close()
                guard request == generation else { return }
                if case OutsideImportError.cancelled = error { screen = nil }
                else { failure = OutsideImportError.failureText(error); screen = .failed }
            }
        }
    }
    static func isTextFile(_ url: URL) -> Bool { ["txt", "vtt", "srt", "md"].contains(url.pathExtension.lowercased()) }
    static var contentTypes: [UTType] {
        [.audiovisualContent, .plainText, .markdown] + ["vtt", "srt"].compactMap { UTType(filenameExtension: $0) }
    }
    func paste(_ value: String) {
        beginText(door: "paste")
        let request = generation
        Task {
            do {
                let parsed = try await Task.detached { try TranscriptParser.parse(pastedText: value) }.value
                try await acceptText(parsed, data: Data(value.utf8), created: nil, modified: nil, request: request)
            } catch { textFailed(error, request: request) }
        }
    }
    private func beginText(door: String) {
        generation += 1; control.cancel(); control = ImportControl(); session?.close(); session = nil
        self.door = door; text = nil; probe = nil; hash = nil; evidence = nil; cleared = false
        pickerOpen = false; space = nil; duplicate = nil; showDuplicate = false; incomingNotice = nil; finishing = false
        screen = .getting
    }
    private func pickText(_ url: URL, cleanup: (() -> Void)?, door: String) {
        beginText(door: door)
        let request = generation, session = fileAccess.session(url, cleanup: cleanup)
        self.session = session
        Task {
            do {
                let input = try await Task.detached {
                    try session.read {
                        let values = try url.resourceValues(forKeys: [.fileSizeKey, .creationDateKey, .contentModificationDateKey])
                        if let size = values.fileSize, size > ImportTextLimits.fileBytes { throw ImportTextError.fileTooLarge(bytes: size, limit: ImportTextLimits.fileBytes) }
                        let data = try Data(contentsOf: url)
                        return (try TranscriptParser.parse(fileData: data, fileExtension: url.pathExtension), data, values.creationDate, values.contentModificationDate)
                    }
                }.value
                session.close()
                try await acceptText(input.0, data: input.1, created: input.2, modified: input.3, request: request)
            } catch { session.close(); textFailed(error, request: request) }
        }
    }
    private func acceptText(_ parsed: ParsedTranscript, data: Data, created: Date?, modified: Date?, request: Int) async throws {
        guard request == generation else { return }
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let store = placement.map { ImportStore(repository: $0.repository) }
        let checks = try await Task.detached { (try store?.displayName(), try store.flatMap { try OutsideAudioPlacement(repository: $0.repository).duplicate(hash: hash) }) }.value
        guard request == generation else { return }
        text = parsed; textBytes = data.count; self.hash = hash
        ownerSpeaker = SpeakerLabels.preselectedOwner(among: parsed.speakers, displayName: checks.0)
        let duration = parsed.timing == .given ? Double(parsed.spanMs)/1000 : 0
        evidence = ImportTimeEvidence.candidate(metadata: nil, metadataHasTime: false, created: created, modified: modified, duration: duration, now: Date())
        if case let .instant(ms, _) = parsed.frontMatterDate {
            let date = Date(timeIntervalSince1970: Double(ms)/1000)
            if date >= ImportTimeEvidence.earliest && date.addingTimeInterval(duration) <= Date() { evidence = .init(start: date, source: "front_matter") }
        } else if case let .day(year, month, day) = parsed.frontMatterDate {
            // A day without a time opens the system picker for the missing time.
            if let date = Calendar.current.date(from: DateComponents(year: year, month: month, day: day)), date >= ImportTimeEvidence.earliest, date <= Date() {
                evidence = nil; pickerDraft = date; pickerOpen = true
            }
        }
        duplicate = checks.1; showDuplicate = duplicate != nil; screen = .check
    }
    private func textFailed(_ error: Error, request: Int) {
        guard request == generation else { return }
        failure = (error as? ImportTextError)?.message ?? OutsideImportError.failureText(error); screen = .failed
    }
    private func addText(allowDuplicate: Bool) {
        guard canAdd, let text, let placement, let hash else { return }
        if duplicate != nil && !allowDuplicate { showDuplicate = true; return }
        let ownerSpeaker = ownerSpeaker, evidence = evidence, door = door, bytes = textBytes, control = control
        let confirmed = evidence?.start ?? Date().addingTimeInterval(-duration)
        screen = .progress
        Task {
            // Give the system progress screen and its Cancel action a turn before starting the transaction.
            await Task.yield()
            do {
                let row = try await Task.detached(priority: .userInitiated) {
                    try ImportStore(repository: placement.repository).commitText(text, ownerSpeaker: ownerSpeaker, confirmedTime: confirmed, door: door,
                        contentHash: hash, bytes: bytes, timeSource: evidence?.source ?? "now", timeKnown: evidence != nil,
                        allowDuplicate: allowDuplicate, control: control)
                }.value
                selected = row; screen = .added; transcripts?.catchUp(); transcripts?.reloadRecaps()
            } catch {
                if case OutsideImportError.cancelled = error { screen = nil }
                else { failure = (error as? ImportTextError)?.message ?? OutsideImportError.failureText(error); screen = .failed }
            }
            try? await refresh()
        }
    }
    func rejectIncomingFile() {
        guard screen != .progress else { incomingNotice = OutsideImportError.busy.errorDescription; return }
        close(); failure = "Recap couldn't open that file. Nothing was added."; screen = .failed
    }
    func togglePicker() {
        if !pickerOpen {
            pickerDraft = evidence?.start ?? max(ImportTimeEvidence.earliest, Date().addingTimeInterval(-duration))
            // The date and time the picker shows on opening are the chosen ones; a prefilled day that opened the
            // picker by itself still waits for the owner to change or confirm it.
            if evidence == nil { chooseTime(pickerDraft) }
        }
        pickerOpen.toggle()
    }
    func chooseTime(_ date: Date) { pickerDraft = date; evidence = ImportTimeEvidence(start: date, source: "owner") }
    func clearTime() { evidence = nil; cleared = true; pickerOpen = false }
    func cancel() {
        if control.finishing { finishing = true; return }
        control.cancel()
        if screen != .progress { generation += 1; session?.close(); session = nil; screen = nil }
    }
    func add(allowDuplicate: Bool = false) {
        if isText { addText(allowDuplicate: allowDuplicate); return }
        if sample { screen = .progress; return }
        guard canAdd, let placement, let session, let probe, let hash else { return }
        if duplicate != nil && !allowDuplicate { showDuplicate = true; return }
        let evidence = evidence, control = control, door = door
        screen = .progress; doneMilliseconds = 0; transcripts?.importConverting = true
        Task {
            continuesInBackground = await background.start(control: control, totalMilliseconds: Int64((probe.duration * 1000).rounded()))
            var outcome: ContinuedTaskOutcome = .handedOff
            do {
                let row = try await Task.detached(priority: .userInitiated) {
                    try placement.add(session: session, probe: probe, hash: hash, evidence: evidence, control: control,
                        allowDuplicate: allowDuplicate, door: door) { milliseconds in
                            Task { @MainActor [weak self] in if milliseconds >= 0 { self?.doneMilliseconds = milliseconds }; self?.finishing = control.finishing; self?.background.update(milliseconds: milliseconds); try? await self?.refresh() }
                        }
                }.value
                incomingNotice = nil; selected = row; screen = .added; outcome = control.wasCancelled ? .handedOff : .finished
                transcripts?.catchUp(); transcripts?.reloadRecaps()
            } catch {
                if let placed = error as? PlacedImportNeedsRecovery {
                    do {
                        _ = try await Task.detached { try placement.recover() }.value
                        selected = try await Task.detached { try placement.imports().first { $0.id == placed.id } }.value
                        screen = .added; outcome = selected != nil && !control.wasCancelled ? .finished : .handedOff; transcripts?.catchUp(); transcripts?.reloadRecaps()
                    } catch { failure = "Finishing this recording when Recap next opens."; screen = .failed }
                } else if case OutsideImportError.cancelled = error { screen = nil }
                else { failure = OutsideImportError.failureText(error); screen = .failed; outcome = .failed }
            }
            self.session?.close(); self.session = nil
            transcripts?.importConverting = false
            background.end(outcome)
            continuesInBackground = false
            try? await refresh()
        }
    }
    /// ASKA8 audit: an Ask placement waits here, unprocessed, until the owner starts it.
    func startProcessing(_ row: OutsideImport) {
        guard !sample, let placement else { return }
        Task {
            do {
                try await Task.detached(priority: .userInitiated) { try ImportStore(repository: placement.repository).startProcessing(id: row.id) }.value
                transcripts?.catchUp(); transcripts?.reloadRecaps()
            } catch { loadError = "This import couldn't be started. Try again." }
            try? await refresh()
        }
    }
    func askDelete(_ row: OutsideImport) { selected = row; screen = .delete }
    func delete() {
        guard !sample, let row = selected else { screen = nil; return }
        ready = false; loadError = nil
        Task {
            do { try await transcripts?.deleteImport(id: row.id); try await refresh(); screen = nil }
            catch let error as ImportLaneError { failure = error.message; screen = .deleteFailed }
            catch { failure = ImportLaneError.deleteMessage; screen = .deleteFailed }
            ready = true
        }
    }
    func close() {
        // Only a running conversion survives a close; "Getting the file" cancels like Check does.
        guard screen != .progress else { return }
        generation += 1; control.cancel(); session?.close(); session = nil
        screen = nil; pickerOpen = false; finishing = false; incomingNotice = nil; showDuplicate = false; duplicate = nil
    }
}

struct ImportsView: View {
    @Environment(\.askScreenHandoff) private var askHandoff
    @ObservedObject private var model: ImportsModel
    @ObservedObject private var transcription = TranscriptsModel.shared
    @State private var filePicker = false
    @Environment(\.horizontalSizeClass) private var sizeClass
    private let presentsFlow: Bool
    private let loadsOnAppear: Bool
    init(model: ImportsModel? = nil, presentsFlow: Bool = true, loadsOnAppear: Bool = true) {
        self.model = model ?? TranscriptsModel.shared.importsModel; self.presentsFlow = presentsFlow
        self.loadsOnAppear = loadsOnAppear
    }
    var body: some View {
        ZStack {
            if sizeClass == .regular && presentsFlow {
                ToggleOnlySplitView(preferredCompactColumn: .constant(.sidebar)) {
                    importList
                } detail: {
                    if model.screen != nil { ImportFlowView(model: model) }
                    else { ContentUnavailableView("Select an Import", systemImage: "square.and.arrow.down", description: Text("Add a file or paste a transcript.")).background(Color.recapBackground) }
                }
            } else { importList }
        }
        .modifier(ImportPresentation(model: model, enabled: presentsFlow && sizeClass != .regular))
        .fileImporter(isPresented: $filePicker, allowedContentTypes: ImportsModel.contentTypes, allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls): if let url = urls.first { model.pick(url) }
            case .failure: model.failure = "Recap couldn't open that file. Nothing was added."; model.screen = .failed
            }
        }
        .task { if loadsOnAppear { await model.load(recover: !askHandoff) }
            #if DEBUG
            if model.sample && RecapLaunch.importScreen == "file-picker" { filePicker = true }
            #endif
        }
    }
    private var importList: some View {
            List { RecapRows {
                Section {
                    Button { filePicker = true } label: { Label("Add a File", systemImage: "plus") }
                        .disabled(!model.ready || model.adding)
                    TextImportView(model: model)
                        .disabled(!model.ready || model.adding)
                } footer: { Text(model.adding ? "You can add another when this one finishes." : "Audio, video or text from Files, or paste a transcript.") }
                Section("Imports") {
                    if model.ready && model.rows.isEmpty {
                        ContentUnavailableView("Nothing Imported Yet", systemImage: "square.and.arrow.down", description: Text("Add a file or paste a transcript."))
                    }
                    ForEach(model.rows) { row in
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(row.timeKnown ? row.heading : ImportDateText.day(row.date)).fontWeight(.semibold)
                                Group {
                                    if row.state == "failed" { Label(row.stateLabel, systemImage: "exclamationmark.triangle") }
                                    else { Text(row.state == "converting" ? "Adding · \(model.doneMilliseconds / 60_000) of \(Int((model.probe?.duration ?? Double(row.duration)/1000)/60)) min" : row.localOnly ? "Added from Ask · Not processed yet" : row.detail) }
                                }.font(.footnote).foregroundStyle(.recapQuiet)
                                if row.localOnly && row.state == "ready" {
                                    Button(row.kind == "text" ? "Make recap" : "Transcribe and recap") { model.startProcessing(row) }
                                        .buttonStyle(.bordered).accessibilityIdentifier("imports.start.\(row.id)")
                                }
                                if let value = TranscriptionProgress.combined(transcription.transcriptionProgress.filter { $0.importID == row.id }.map(\.progress)),
                                   transcription.transcriptionProgress.contains(where: { $0.importID == row.id && $0.pending }) {
                                    TranscriptionProgressView(progress: value, isPaused: !transcription.transcriptionIsRunning, audioTime: row.timeKnown ? "Audio from \(row.heading)" : "Recording time unknown", waitingReason: transcription.transcriptionWaitReason,
                                        failureDetails: transcription.transcriptionProgress.failureReasons(importID: row.id))
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading)
                            if row.state != "converting" {
                                Button { model.askDelete(row) } label: { Image(systemName: "trash").frame(width: 44, height: 44) }
                                    .buttonStyle(.plain).accessibilityLabel("Delete this import, \(row.heading)")
                            }
                        }.swipeActions {
                            if row.state != "converting" { Button("Delete", role: .destructive) { model.askDelete(row) } }
                        }
                    }
                }
                if let loadError = model.loadError { Label(loadError, systemImage: "exclamationmark.triangle").foregroundStyle(.recapQuiet) }
            } }.recapGroupedList().listStyle(.insetGrouped)
                .disabled(model.screen != nil)
                .accessibilityHidden(model.screen != nil && sizeClass != .regular)
                .navigationTitle("Imports").navigationBarTitleDisplayMode(.inline)
    }
}

#if DEBUG
extension ImportsModel {
    static func fixture(_ state: String) -> ImportsModel {
        let model = ImportsModel(sample: true)
        let start = Calendar.current.date(from: DateComponents(year: 2026, month: 11, day: state == "check-limits" ? 5 : 3, hour: state == "check-limits" ? 9 : 14, minute: state == "check-limits" ? 0 : 10))!
        model.ready = true; model.hash = "fixture"
        model.probe = OutsideAudioProbe(duration: state == "check-limits" ? 13_200 : 3240, bytes: 0, modified: nil,
            evidence: ImportTimeEvidence(start: start, source: "metadata"))
        model.evidence = model.probe?.evidence
        model.rows = [
            OutsideImport(id: 1, uid: "sample-1", start: Int64(Calendar.current.date(bySettingHour: 11, minute: 20, second: 0, of: Date())!.timeIntervalSince1970*1000), duration: 1_080_000, timeKnown: true, state: "ready", createdAt: 0, hasForgotten: false),
            OutsideImport(id: 2, uid: "sample-2", start: Int64(start.timeIntervalSince1970*1000), duration: 3_240_000, timeKnown: true, state: "ready", createdAt: 0, hasForgotten: state == "delete-forgotten"),
            OutsideImport(id: 3, uid: "sample-3", start: Int64(start.addingTimeInterval(-86400).timeIntervalSince1970*1000), duration: 0, timeKnown: true, state: "failed", createdAt: 0, hasForgotten: false)]
        model.selected = model.rows[1]
        switch state {
        case "check-found", "check-no-date", "check-nodate", "check-picker", "check-time-cleared", "check-limits":
            model.screen = .check
            if state == "check-no-date" || state == "check-nodate" || state == "check-time-cleared" { model.evidence = nil }
            model.cleared = state == "check-time-cleared"; model.pickerOpen = state == "check-picker"
            if model.pickerOpen { model.chooseTime(start) }
            if state == "check-limits" { model.space = "Not enough space: this needs 2.1 GB, and 1.4 GB is free." }
        case "getting": model.screen = .getting
        case "progress", "progress-background", "finishing":
            model.continuesInBackground = state == "progress-background"
            model.screen = .progress; model.doneMilliseconds = 23*60_000; model.finishing = state == "finishing"
            model.rows.removeAll { $0.id == 2 }
            model.rows.insert(OutsideImport(id: 4, uid: "sample-converting", start: Int64(start.timeIntervalSince1970*1000), duration: 3_240_000, timeKnown: true, state: "converting", createdAt: 0, hasForgotten: false), at: 0)
        case "added": model.screen = .added
        case "failed": model.screen = .failed
        case "delete", "delete-forgotten": model.screen = .delete
        default: break
        }
        return model
    }
}
struct ImportSampleRoot: View {
    let state: String
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var sampleColumn = NavigationSplitViewColumn.detail
    @StateObject private var model: ImportsModel
    init(state: String) { self.state = state; _model = StateObject(wrappedValue: .fixture(state)) }
    var body: some View {
        if state == "recaps" || state == "recap-detail" || state == "no-speech" {
            let conversations = Self.conversations(sealed: state == "no-speech")
            if state == "recap-detail" {
                if sizeClass == .regular {
                    ToggleOnlySplitView(preferredCompactColumn: $sampleColumn) {
                        RecapsList(conversations: conversations, updatedAt: nil, playback: nil, sample: true)
                    } detail: { RecapView(conversation: conversations[0], playback: nil) }
                } else { RecapView(conversation: conversations[1],playback: nil) }
            }
            else { RecapsList(conversations: conversations, updatedAt: nil, playback: nil, sample: true) }
        } else {
            ToggleOnlySplitView(preferredCompactColumn: $sampleColumn) {
                List { RecapRows {
                    Section { Label("On-device only", systemImage: "iphone"); Label("Cloud provider", systemImage: "cloud"); Label("API key", systemImage: "key") }
                    Section { Label("Imports", systemImage: "square.and.arrow.down") }
                } }.recapGroupedList().navigationTitle("Settings")
            } detail: { NavigationStack { ImportsView(model: model, presentsFlow: false) } }
            .modifier(ImportPresentation(model: model))
        }
    }
    static func conversations(sealed: Bool = false) -> [RecapConversation] {
        let start: Int64 = 1_794_077_400_000
        return [RecapConversation(id: "import-sample-1", startMilliseconds: start+86400000, endMilliseconds: start+87480000, lines: [], importID: 1, allSealed: sealed, timeKnown: false),
            RecapConversation(id: "import-sample-2", startMilliseconds: start, endMilliseconds: start+3240000,
                lines: [TranscriptChunk(id: 1,segmentID: 1,start: Double(start)/1000,end: Double(start)/1000+20,text: "Garden plots open on March 1. We can pick up the forms from the library on Saturday.",audioPath: "",importID: 2)],importID: 2)]
    }
}
#endif

/// One system task per Add. Continued tasks may register after launch (BGTaskScheduler.h).
/// A unique identifier prevents duplicate registration, and late callbacks cannot own a newer import.
@MainActor final class ImportBackgroundAssertion: ImportBackgroundAsserting {
    static let permittedIdentifier = RecapIdentity.id("import.*")
    struct Handle {
        let progress: Progress
        let expiration: (@escaping @Sendable () -> Void) -> Void
        let subtitle: (String) -> Void
        let complete: (Bool) -> Void
        init(task: BGContinuedProcessingTask) {
            progress = task.progress
            expiration = { task.expirationHandler = $0 }
            subtitle = { task.updateTitle("Adding a recording", subtitle: $0) }
            complete = { task.setTaskCompleted(success: $0) }
        }
        init(progress: Progress, expiration: @escaping (@escaping @Sendable () -> Void) -> Void,
             subtitle: @escaping (String) -> Void, complete: @escaping (Bool) -> Void) {
            self.progress = progress; self.expiration = expiration; self.subtitle = subtitle; self.complete = complete
        }
    }
    typealias Launch = @MainActor (Handle) -> Void
    private final class Run {
        let id = RecapIdentity.id("import.") + UUID().uuidString
        let control: ImportControl
        let total: Int64
        var done: Int64 = 0
        let expiry = ImportControl()
        var outcome: ContinuedTaskOutcome = .handedOff
        var handle: Handle?
        init(control: ImportControl, total: Int64) { self.control = control; self.total = max(1, total) }
    }
    private var run: Run?
    private let register: (String, @escaping Launch) -> Bool
    private let submit: (BGContinuedProcessingTaskRequest) async throws -> Void
    private let cancelRequest: (String) -> Void
    init(register: @escaping (String, @escaping Launch) -> Bool = { identifier, launch in
        BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { task in
            guard let task = task as? BGContinuedProcessingTask else { task.setTaskCompleted(success: false); return }
            MainActor.assumeIsolated { launch(Handle(task: task)) }
        }
    }, submit: @escaping (BGContinuedProcessingTaskRequest) async throws -> Void = { request in
        // iOS 27's asynchronous submission reports errors the old synchronous API could miss.
        try await Task.detached { try await BGTaskScheduler.shared.submitTaskRequest(request) }.value
    }, cancel: @escaping (String) -> Void = { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: $0) }) {
        self.register = register; self.submit = submit; cancelRequest = cancel
    }
    func start(control: ImportControl, totalMilliseconds: Int64) async -> Bool {
        end(.handedOff)
        let current = Run(control: control, total: totalMilliseconds); run = current
        guard register(current.id, { [weak self] handle in
            guard let self, self.run === current else { handle.complete(current.outcome != .failed && !current.expiry.wasCancelled); return }
            current.handle = handle
            handle.progress.totalUnitCount = current.total
            handle.progress.completedUnitCount = current.done
            handle.subtitle(Self.minutes(current))
            // The thread-safe token stops decode immediately; completion waits for the saved prefix.
            handle.expiration {
                control.cancel()
                current.expiry.cancel()
            }
        }) else { run = nil; return false }
        let request = BGContinuedProcessingTaskRequest(identifier: current.id, title: "Adding a recording", subtitle: "0 of \(totalMilliseconds / 60_000) min")
        // Imports start now. If unavailable, foreground work still runs and the screen says to stay open.
        request.strategy = .fail
        do { try await submit(request); return run === current && !control.wasCancelled }
        catch {
            if run === current { end(.handedOff) }
            return false
        }
    }
    func update(milliseconds: Int64) {
        guard let run else { return }
        // Reserve the last unit for the durable commit, even when probe/decode durations differ.
        if milliseconds >= 0 { run.done = max(run.done, min(milliseconds, run.total - 1)) }
        run.handle?.progress.completedUnitCount = run.done
        run.handle?.subtitle(milliseconds < 0 ? "Finishing" : Self.minutes(run))
    }
    private static func minutes(_ run: Run) -> String {
        "\(run.done / 60_000) of \(run.total / 60_000) min"
    }
    func end(_ outcome: ContinuedTaskOutcome) {
        guard let current = run else { return }
        run = nil; current.outcome = outcome
        if outcome == .finished && !current.control.wasCancelled && !current.expiry.wasCancelled { current.handle?.progress.completedUnitCount = current.total }
        current.handle?.complete(outcome != .failed && !current.expiry.wasCancelled)
        cancelRequest(current.id)
    }
}

/// System presentation on both widths; the model and conversion survive closing Settings.
struct ImportPresentation: ViewModifier {
    private enum SheetPhase { case hidden, presented, dismissingForLayout }
    @ObservedObject var model: ImportsModel
    var enabled = true
    var showsListUnfolded = false
    @State private var sheetPresented = false
    @State private var sheetPhase = SheetPhase.hidden
    @State private var wantsSheet = false
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.dynamicTypeSize) private var typeSize
    private var showsSplit: Bool { enabled && showsListUnfolded && sizeClass == .regular && model.screen != nil }
    private var shouldPresentSheet: Bool { enabled && !showsSplit && model.screen != nil }
    func body(content: Content) -> some View {
        content.accessibilityElement(children: .contain)
            .opacity(showsSplit ? 0 : 1)
            .accessibilityHidden(showsSplit)
            .overlay {
                if showsSplit {
                    ImportsView(model: model, loadsOnAppear: false)
                        .environment(\.horizontalSizeClass, .regular)
                        .background(Color(uiColor: .recapGroupedBackground))
                }
            }
            .sheet(isPresented: $sheetPresented, onDismiss: sheetDidDismiss) {
                flow.interactiveDismissDisabled(model.adding)
            }
            .onChange(of: shouldPresentSheet, initial: true) { _, presented in
                requestSheet(presented)
            }
    }
    private func requestSheet(_ presented: Bool) {
        wantsSheet = presented
        switch sheetPhase {
        case .hidden:
            if presented { sheetPhase = .presented; sheetPresented = true }
        case .presented:
            if !presented { sheetPhase = .dismissingForLayout; sheetPresented = false }
        case .dismissingForLayout:
            // A quick fold-back waits for the outgoing sheet's completion before presenting again.
            break
        }
    }
    private func sheetDidDismiss() {
        let leftFlow = sheetPhase == .presented
        sheetPhase = .hidden
        if leftFlow { model.close() }
        if wantsSheet && model.screen != nil { sheetPhase = .presented; sheetPresented = true }
    }
    @ViewBuilder private var flow: some View {
        if sizeClass == .regular {
            if model.shownScreen == .check || typeSize.isAccessibilitySize {
                ImportFlowView(model: model).presentationSizing(.form)
            } else {
                ImportFlowView(model: model)
                    .frame(idealWidth: 480)
                    .fixedSize(horizontal: true, vertical: true)
                    .presentationSizing(.fitted)
            }
        } else {
            ImportFlowView(model: model)
                .presentationDetents(model.shownScreen == .check || typeSize.isAccessibilitySize ? [.large] : [.medium, .large])
                .presentationDragIndicator(.visible)
        }
    }
}
