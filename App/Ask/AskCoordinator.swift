import SwiftUI
import GRDB
import Network
import UniformTypeIdentifiers

/// One foreground question at a time; presentation and drafts survive progress updates.
@MainActor final class AskCoordinator: ObservableObject {
    /// An applied Ask action changed People or Topics; their tabs keep their own model and reload on this.
    nonisolated static let peopleTopicsChanged = Notification.Name("RecapAskChangedPeopleOrTopics")
    @Published var presented = false
    @Published private(set) var presenter: UUID?
    @Published var draft = ""
    @Published private(set) var attachments: [AskAttachment] = []
    @Published private(set) var dictating = false
    /// The recording has stopped and the chosen service is turning it into text.
    @Published private(set) var dictationTranscribing = false
    private let dictation: any AskDictation
    private var dictationTask: Task<Void, Never>?
    private var dictationID: UUID?
    private var volatileText = ""
    var dictationAvailable: Bool { dictation.available }
    @Published private(set) var scope: AskStore.Scope = .everything
    @Published private(set) var hint = ""
    private var contextHint = ""
    /// #56: exact builder rows of a folded ongoing conversation, for Your Own Model's grounded scope.
    @Published private(set) var conversationIDs: [Int64] = []
    @Published private(set) var threads: [AskStore.Thread] = []
    /// Audit F4: tappable first questions on the empty sheet (`AskStarters`).
    @Published private(set) var starters: [String] = []
    @Published private(set) var exchanges: [AskStore.Exchange] = []
    @Published private(set) var actions: [AskAction] = []
    @Published private(set) var addingActionUIDs: Set<String> = []
    @Published var screenAction: AskAction?
    let phoneActions: any PhoneActionStore
    private let captureActions: AskCaptureActions?
    private let recapActions: AskRecapActions?
    private let localSettingsActions: AskLocalSettingsActions?
    private let localActions: AskLocalActions?
    @Published private(set) var files: [AskStore.MadeItem] = []
    @Published private(set) var threadID: Int64?
    @Published private(set) var running = false
    @Published private(set) var progress = AskToolLoop.Progress(phrase: "Thinking", costMicroUSD: 0, hasUnknownCost: false)
    @Published private(set) var message: String?
    /// Set when a hosted Ask question pauses on a limit or the test server's pause, using the existing usage notice.
    @Published private(set) var hostedNotice: HostedCloudUsageNotice?
    @Published var diagramPreview: AskStore.MadeItem?
    @Published var preview: URL?
    struct SourcePreview: Identifiable { let id: String; let title: String; let content: String }
    @Published var sourcePreview: SourcePreview?
    @Published private(set) var activity: [String: [AskActivity.Step]] = [:]
    private var activeExchangeUID: String?
    private var activityURL: URL? { madeFiles?.root.appendingPathComponent("ask-activity.json") }
    private var fileTask: Task<Void, Never>?
    private(set) var task: Task<Void, Never>?
    let database: RecapDatabase?
    lazy var peopleTopics = PeopleTopicsModel(database: database)
    let choices: AskModelSettings
    let madeFiles: MadeFiles?
    private let service: AskService?
    private let playback: (any DayMomentPlayback)?
    private var playTask: Task<Void, Never>?
    private var presentationSequence = 0
    init(database: RecapDatabase?, service: AskService?, choices: AskModelSettings, madeFiles: MadeFiles? = nil, playback: (any DayMomentPlayback)? = nil, dictation: (any AskDictation)? = nil, phoneActions: (any PhoneActionStore)? = nil, recapActions: AskRecapActions? = nil, localSettingsActions: AskLocalSettingsActions? = nil, captureActions: AskCaptureActions? = nil) {
        self.localSettingsActions = localSettingsActions ?? database.map { AskLocalSettingsActions(database: $0) }
        self.captureActions = captureActions ?? database.map { AskCaptureActions(database: $0) }
        self.phoneActions = phoneActions ?? EventKitPhoneActionStore()
        self.recapActions = recapActions ?? database.map { AskRecapActions(database: $0, defaults: service?.defaults ?? .standard, keys: service?.keys ?? KeyStore(), onDeviceOnly: { service?.isOnDeviceOnly() ?? AccountSettings.standard.bool(forKey: "processing.onDeviceOnly") }) }
        self.localActions = database.map { db in
            let repository = madeFiles.flatMap { try? TranscriptRepository(database: db, root: $0.root, rewriteAfterCommit: false) }
            return AskLocalActions(database: db, repository: repository, temporaryRoot: madeFiles?.temporaryDirectory ?? FileManager.default.temporaryDirectory)
        }
        self.database = database; self.service = service; self.choices = choices; self.madeFiles = madeFiles; self.playback = playback; self.dictation = dictation ?? UnavailableAskDictation()
        if let activityURL, let data = try? Data(contentsOf: activityURL), let saved = try? JSONDecoder().decode([String: [AskActivity.Step]].self, from: data) { activity = saved }
        do { try localActions?.recoverImports() } catch { message = error.localizedDescription }
        reload()
    }
    static func live() -> AskCoordinator {
        let choices = AskModelSettings.shared
        guard let storage = try? RecapStorage.shared.get() else { return AskCoordinator(database: nil, service: nil, choices: choices) }
        let service = liveService(storage: storage)
        return AskCoordinator(database: storage.database, service: service, choices: choices, madeFiles: MadeFiles(storage: storage), playback: TranscriptsModel.shared.playback, dictation: CloudAskDictation(), captureActions: CaptureRuntime.shared.session.map { $0.askCaptureActions(database: storage.database) })
    }
    /// Shared by the sheet and Siri; opening a scene is not required to construct the service.
    static func liveService(storage: RecapStorage) -> AskService {
        let network = AskNetwork()
        let semanticSearch = AskSemanticSearch {
            guard let session = AccountCoordinator.shared?.ordinarySession,
                  let generation = MirrorUploader.shared?.askSearchConsent(for: session) else { return nil }
            return .init(session: session, consentGeneration: generation)
        }
        return AskService(database: storage.database, asks: AskStore(database: storage.database), http: URLSessionAskHTTP(), keys: KeyStore(),
            isOnDeviceOnly: { AccountSettings.standard.bool(forKey: "processing.onDeviceOnly") }, isOffline: { network.offline },
            semanticSearch: semanticSearch, hosted: HostedAskRoute.live())
    }
    var canReceiveSiriQuestion: Bool { service != nil && !running }
    /// Adopt the existing exchange and task; never submit (and bill) the handed-off question twice.
    func resumeSiriQuestion(_ run: SiriQuestionRun) {
        guard canReceiveSiriQuestion else { return }
        open()
        threadID = run.exchange.threadID; activeExchangeUID = run.exchange.uid
        draft = ""; message = nil; running = true; progress = run.progress
        task = run.task
        run.onProgress = { [weak self] value in self?.showProgress(value) }
        showProgress(run.progress)
        // ASK-2 made progress reloads asynchronous; the handed-off thread must be on screen at once.
        reload()
        Task { [weak self] in
            await run.task.value
            guard let self else { return }
            self.running = false; self.message = run.failure; self.reload(); self.task = nil
        }
    }
    func open(scope: AskStore.Scope = .everything, hint: String = "", contextHint: String? = nil, presenter: UUID? = nil,
              conversationIDs: [Int64] = []) {
        if !running { stopClip(); self.scope = scope; self.hint = hint; self.contextHint = contextHint ?? hint; self.conversationIDs = conversationIDs; threadID = nil; exchanges = []; message = nil; hostedNotice = nil; presentationSequence += 1 }
        self.presenter = presenter; presented = true
    }
    func clearHint() { scope = .everything; hint = ""; contextHint = ""; conversationIDs = [] }
    func recent() { guard !running else { return }; stopClip(); threadID = nil; exchanges = []; message = nil; hostedNotice = nil; reload() }
    func select(_ thread: AskStore.Thread) { guard !running else { return }; stopClip(); threadID = thread.id; stopDictation(); draft = ""; attachments = []; message = nil; hostedNotice = nil; reload() }
    func reload() {
        presentationSequence += 1
        guard let database else { return }
        do {
            let store = AskStore(database: database)
            try localActions?.expireFiles()
            threads = try store.threads(limit: Int.max); files = try store.madeItems()
            try recapActions?.refresh()
            actions = try threadID.map { try AskActionStore(database: database).actions(threadID: $0) } ?? []
            exchanges = try threadID.map { try store.exchanges(threadID: $0) } ?? []
        } catch { message = "Could not load questions." }
    }
    func reloadAfterForget() {
        let previous = exchanges
        let previousFiles = files
        reload()
        let redacted = exchanges.filter { row in
            row.isForgetNotice && previous.contains { $0.id == row.id && $0.answer != row.answer }
        }
        if redacted.contains(where: { $0.uid == activeExchangeUID }) { task?.cancel() }
        guard !redacted.isEmpty || previousFiles.contains(where: { prior in !files.contains { $0.uid == prior.uid } }) else { return }
        stopClip()
        sourcePreview = nil
        fileTask?.cancel()
        diagramPreview = nil
        preview = nil
    }
    /// Refresh read-heavy presentation away from the main actor. A later edit/selection wins.
    func reloadForPresentation() async {
        guard let database else { return }
        presentationSequence += 1
        let request = presentationSequence, selectedThread = threadID
        let local = localActions, recaps = recapActions
        do {
            let value = try await Task.detached(priority: .userInitiated) {
                let store = AskStore(database: database)
                try local?.expireFiles()
                let threads = try store.threads(limit: Int.max), files = try store.madeItems()
                try recaps?.refresh()
                let actions = try selectedThread.map { try AskActionStore(database: database).actions(threadID: $0) } ?? []
                let exchanges = try selectedThread.map { try store.exchanges(threadID: $0) } ?? []
                let starters = (try? database.queue.read { try AskStarters.questions($0, now: .now, timeZone: .current) }) ?? []
                return (threads, files, actions, exchanges, starters)
            }.value
            guard !Task.isCancelled, request == presentationSequence, selectedThread == threadID else { return }
            if threads != value.0 { threads = value.0 }
            if files != value.1 { files = value.1 }
            actions = value.2
            if exchanges != value.3 { exchanges = value.3 }
            if starters != value.4 { starters = value.4 }
        } catch {
            guard !Task.isCancelled, request == presentationSequence else { return }
            message = "Could not load questions."
        }
    }
    func actions(for exchange: AskStore.Exchange) -> [AskAction] { actions.filter { $0.exchangeID == exchange.id } }
    func cancelAction(_ action: AskAction) {
        guard let database, !addingActionUIDs.contains(action.uid) else { return }
        do { try AskActionStore(database: database).finish(uid: action.uid, state: "cancelled"); reload() }
        catch { message = "Could not cancel this action." }
    }
    var kickProcessing: () -> Void = { ProcessingRuntime.shared()?.kick() }
    func undoAction(_ action: AskAction) {
        guard AskScreenRoute.resolve(action) == nil else { return }
        guard !addingActionUIDs.contains(action.uid) else { return }
        if action.kind == "reminder" || action.kind == "event" {
            guard let database else { return }
            addingActionUIDs.insert(action.uid)
            Task { @MainActor in
                defer { addingActionUIDs.remove(action.uid); reload() }
                do { try AskActionStore(database: database).undoExternal(action, phone: phoneActions) }
                catch { message = error.localizedDescription }
            }
            return
        }
        do {
            if AskLocalAction(rawValue: action.kind) != nil { try localActions?.undo(uid: action.uid) }
            else if action.kind == AskLocalSettingsAction.name {
                let wasLocal = localSettingsActions?.isOnDeviceOnly() ?? true
                try localSettingsActions?.undo(uid: action.uid)
                localPreferencesChanged(wasOnDeviceOnly: wasLocal)
            } else if AskCaptureAction(rawValue: action.kind) != nil { try captureActions?.undo(uid: action.uid); captureChanged(action) }
            else if AskRecapAction(rawValue: action.kind)?.peopleAction != nil, let recapActions {
                // db1-audit: a voice Undo rescans the voice history like Apply does; keep it off the main actor too.
                addingActionUIDs.insert(action.uid)
                Task {
                    defer { addingActionUIDs.remove(action.uid); reload() }
                    do {
                        try await Task.detached(priority: .userInitiated) { try recapActions.undo(uid: action.uid) }.value
                        conversationsChanged(kick: true)
                    } catch { message = error.localizedDescription }
                }
                return
            }
            else { try recapActions?.undo(uid: action.uid); conversationsChanged(kick: AskRecapAction(rawValue: action.kind).map { !$0.isTopic && $0 != .deletePerson && $0 != .saveTemplate } ?? true) }
            reload()
        }
        catch { message = error.localizedDescription }
    }
    /// Same after-commit wake as the owner's own Separate/Combine (TranscriptsModel.editConversation):
    /// the Recaps list and Day view reload, then the queue runs.
    /// ASKA5: topic actions change no conversation, so they never kick processing (local only).
    /// ASKA9: deleting a person queues nothing either.
    private func conversationsChanged(kick: Bool = true) {
        TranscriptsModel.shared.reloadRecaps()
        NotificationCenter.default.post(name: TranscriptsModel.didDrain, object: nil)
        if kick { kickProcessing() }
    }
    private func captureChanged(_ action: AskAction) {
        if let kind = AskCaptureAction(rawValue: action.kind), kind == .bookmark || kind == .unbookmark {
            TranscriptsModel.shared.reloadRecaps()
        }
    }
    func resultIDs(_ action: AskAction) -> [Int64] { recapActions?.results(action) ?? [] }
    func actionConversation(_ id: Int64) async throws -> RecapConversation? {
        guard let database else { return nil }
        let root = madeFiles?.root ?? FileManager.default.temporaryDirectory
        return try await Task.detached(priority: .userInitiated) {
            let repository = try TranscriptRepository(database: database, root: root, rewriteAfterCommit: false)
            let importID = try database.queue.read { try Int64.fetchOne($0, sql: "SELECT import_id FROM conversation WHERE id=? AND state!='merged'", arguments: [id]) }
            return try repository.recapConversations().first { card in
                if let importID { return card.importID == importID }
                return card.conversationID == id
            }
        }.value
    }
    /// Turning On-device only on must stop cloud work already in flight, as the Settings switch does
    /// (ProcessingRuntime/OpenRouterTranscriber/cheaper-route test/Ask all cancel on this notice).
    /// Only the on direction announces: off would sweep and send, and apply/undo sends nothing.
    var announceOnDeviceOnly: @MainActor () -> Void = {
        NotificationCenter.default.post(name: ProviderSettings.didChange, object: nil, userInfo: ["change": "onDeviceOnly"])
    }
    /// Evening recap needs notification permission; Ask never prompts, so the owner allows it in Settings.
    var eveningNotificationsAllowed: @MainActor () async -> Bool = {
        await EveningRecap.shared.refresh()
        return EveningRecap.allowed(EveningRecap.shared.authorization)
    }
    private func localPreferencesChanged(wasOnDeviceOnly: Bool) {
        choices.reloadLocalPreferences()
        // Refresh in-memory consumers without their network/processing notifications.
        if service?.defaults === AccountSettings.standard {
            ProviderSettings.shared.reloadLocalPreferences()
            TranscriberSettings.shared.reloadLocalPreferences()
            ModelFavorites.shared.reloadLocalPreferences()
            OpenRouterBalance.shared.reloadLocalPreferences()
            EveningRecap.shared.reloadLocalPreferences()
            AccountSettings.standard.objectWillChange.send()
        }
        if !wasOnDeviceOnly, localSettingsActions?.isOnDeviceOnly() == true {
            announceOnDeviceOnly()
            // On-Device Only wins over Where Recap Does Its Work (STT-3): a round now takes the server's work back.
            // Only this direction: off would send, and apply/undo sends nothing (the engine's own rounds resume it).
            if service?.defaults === AccountSettings.standard { ServerProcessingSettings.wake() }
        }
    }
    func canUndoLocalAction(_ action: AskAction) -> Bool { localActions?.canUndo(action) ?? false }
    func addAction(_ action: AskAction) async {
        if AskLocalAction(rawValue: action.kind) != nil {
            guard let localActions, !addingActionUIDs.contains(action.uid) else { return }
            addingActionUIDs.insert(action.uid)
            defer { addingActionUIDs.remove(action.uid); reload() }
            do { try await Task.detached(priority: .userInitiated) { try localActions.apply(uid: action.uid) }.value }
            catch { message = error.localizedDescription }
            return
        }
        if action.kind == AskLocalSettingsAction.name {
            guard let localSettingsActions, !addingActionUIDs.contains(action.uid) else { return }
            addingActionUIDs.insert(action.uid)
            defer { addingActionUIDs.remove(action.uid); reload() }
            if AskLocalSettingsActions.turnsOnEveningRecap(action), await !eveningNotificationsAllowed() {
                message = "Evening recap needs notifications. Turn it on in Settings › Notifications to allow them."
                return
            }
            let wasLocal = localSettingsActions.isOnDeviceOnly()
            do { try localSettingsActions.apply(uid: action.uid); localPreferencesChanged(wasOnDeviceOnly: wasLocal) }
            catch { message = error.localizedDescription }
            return
        }
        if AskCaptureAction(rawValue: action.kind) != nil {
            guard !addingActionUIDs.contains(action.uid) else { return }
            addingActionUIDs.insert(action.uid)
            defer { addingActionUIDs.remove(action.uid); reload() }
            do { try captureActions?.apply(uid: action.uid); captureChanged(action) }
            catch { message = error.localizedDescription }
            return
        }
        if AskRecapAction(rawValue: action.kind) != nil && AskScreenRoute.resolve(action) == nil {
            guard AskRecapAction(rawValue: action.kind)?.deletionRoute == nil else { return }
            guard !addingActionUIDs.contains(action.uid) else { return }
            addingActionUIDs.insert(action.uid)
            defer { addingActionUIDs.remove(action.uid); reload() }
            do {
                if AskRecapAction(rawValue: action.kind)?.peopleAction != nil, let recapActions {
                    try await Task.detached(priority: .userInitiated) { try recapActions.apply(uid: action.uid) }.value
                } else { try recapActions?.apply(uid: action.uid) }
                if let kind = AskRecapAction(rawValue: action.kind), kind.peopleAction != nil || kind.isTopic || kind == .deletePerson {
                    NotificationCenter.default.post(name: Self.peopleTopicsChanged, object: nil)
                }
                conversationsChanged(kick: AskRecapAction(rawValue: action.kind).map { !$0.isTopic && $0 != .deletePerson && $0 != .saveTemplate } ?? true) }
            catch { message = error.localizedDescription }
            return
        }
        guard let database, !addingActionUIDs.contains(action.uid) else { return }
        do {
            if let current = try AskScreenRouteStore(database: database).open(uid: action.uid) {
                if AskScreenRoute.resolve(current) == .files {
                    presented = false
                    SiriOpening.shared.open(.screen(.files))
                } else { screenAction = current }
            }
            reload()
        } catch { message = "Could not open this action." }
    }
    func submit(_ question: String? = nil) {
        stopDictation()
        let text = (question ?? draft).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !running, !text.isEmpty else { return }
        guard let service else { message = "Storage is unavailable."; return }
        do {
            let begun = try service.start(question: text, scope: scope, label: hint, threadID: threadID, attachments: attachments,
                                           conversationIDs: conversationIDs)
            activeExchangeUID = begun.uid
            threadID = begun.threadID; draft = ""; attachments = []; message = nil; hostedNotice = nil; running = true
            progress = .init(phrase: "Thinking", costMicroUSD: 0, hasUnknownCost: false); reload()
            let selectedScope = scope, selectedContextHint = contextHint, model = choices.model, snapshot = choices.snapshot
            task = Task { [weak self] in
                let result = await service.run(begun, question: text, scope: selectedScope, model: model, snapshot: snapshot, screenHint: selectedContextHint) { [weak self] value in
                    await self?.showProgress(value)
                }
                guard let self else { return }
                // The run-end reload expires files and refreshes recap actions on the main actor; a coalesced
                // refresh still running off it would do the same at once, so it finishes first.
                await self.endProgressReloads()
                self.running = false
                switch result {
                case .failed(let error): self.message = error.errorDescription
                case .ownModelFailed: break // The failed personal exchange shows its saved explanation and next action.
                case .hostedFailed(let failure): self.hostedNotice = failure.notice
                default: break
                }
                self.reload(); self.task = nil
            }
        } catch { message = "Could not start this question." }
    }
    /// ASK-2: streaming reports progress about 15 times a second. Each report used to run `reload()` on the main actor:
    /// two writes, then every thread, made item, action and exchange (with attachment bytes). Now a report swaps in only
    /// the streamed answer, and the full refresh runs off the main actor at most once per this interval (one more after
    /// the last report). The run's end still reloads everything.
    static var progressReloadInterval: Duration = .seconds(1)
    private var progressReload: Task<Void, Never>?
    private var progressReloadPending = false
    private func showProgress(_ value: AskToolLoop.Progress) {
        progress = value
        if let uid = activeExchangeUID {
            let changed = activity[uid] != value.steps
            activity[uid] = value.steps
            if changed, let activityURL, let data = try? JSONEncoder().encode(activity) { try? data.write(to: activityURL, options: .atomic) }
            showStreamedAnswer(uid: uid)
        }
        scheduleProgressReload()
    }
    private func showStreamedAnswer(uid: String) {
        guard let database, let index = exchanges.firstIndex(where: { $0.uid == uid }),
              let streamed = try? AskStore(database: database).streamedAnswer(uid: uid) else { return }
        let current = exchanges[index]
        if current.answer != streamed.answer || current.sources != streamed.sources {
            exchanges[index] = current.streamed(answer: streamed.answer, sources: streamed.sources)
        }
    }
    private func scheduleProgressReload() {
        progressReloadPending = true
        guard progressReload == nil else { return }
        progressReload = Task { [weak self] in
            while let model = self, model.progressReloadPending {
                model.progressReloadPending = false
                await model.reloadForPresentation()
                // The full read started before the latest tick; keep the newest streamed text on screen.
                if model.running, let uid = model.activeExchangeUID { model.showStreamedAnswer(uid: uid) }
                try? await Task.sleep(for: Self.progressReloadInterval)
            }
            self?.progressReload = nil
        }
    }
    /// Stops the coalesced refresh and waits out a read already under way, so nothing else reads or expires after it.
    private func endProgressReloads() async {
        progressReloadPending = false
        guard let running = progressReload else { return }
        running.cancel()
        await running.value
    }
    func steps(for exchange: AskStore.Exchange) -> [AskActivity.Step] { activity[exchange.uid] ?? [] }
    func cancel() { stopDictation(); task?.cancel() }
    func addAttachment(_ attachment: AskAttachment) { attachments.append(attachment) }
    func removeAttachment(_ id: String) { attachments.removeAll { $0.id == id } }
    func attachmentError() { message = "Could not open this file." }
    func openAttachment(_ attachment: AskAttachment) {
        do {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ask-attachments").appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let name = URL(fileURLWithPath: attachment.name).lastPathComponent
            var filename = name.isEmpty || name == "." || name == ".." ? "Photo" : name
            if URL(fileURLWithPath: filename).pathExtension.isEmpty, let ext = UTType(mimeType: attachment.mimeType)?.preferredFilenameExtension { filename += "." + ext }
            let url = directory.appendingPathComponent(filename)
            try attachment.bytes.write(to: url, options: .atomic)
            preview = url
        } catch { attachmentError() }
    }
    func toggleDictation() {
        if dictating { finishDictation(); return }
        guard dictationAvailable, dictationTask == nil else { return }
        let id = UUID(); dictationID = id; dictating = true; volatileText = ""
        dictationTask = Task { [weak self] in
            guard let self else { return }
            do {
                let updates = try await dictation.start()
                for try await update in updates {
                    guard dictationID == id, !Task.isCancelled else { break }
                    if !volatileText.isEmpty, draft.hasSuffix(volatileText) { draft.removeLast(volatileText.count) }
                    if !draft.isEmpty, !draft.hasSuffix(" "), !update.text.isEmpty { draft += " " }
                    draft += update.text
                    volatileText = update.isFinal ? "" : update.text
                }
            } catch {
                if dictationID == id, !Task.isCancelled { message = (error as? LocalizedError)?.errorDescription ?? "Dictation unavailable." }
            }
            await dictation.stop()
            if dictationID == id { dictating = false; dictationTranscribing = false; dictationID = nil; dictationTask = nil; volatileText = "" }
        }
    }
    private func finishDictation() {
        dictating = false; dictationTranscribing = true
        Task { await dictation.stop() }
    }
    func stopDictation() {
        dictationID = nil; dictating = false; dictationTranscribing = false; volatileText = ""
        dictationTask?.cancel()
        // Keep the task until its stream and microphone have stopped, preventing overlapping sessions.
        guard let previous = dictationTask else { return }
        Task { [weak self] in
            guard let self else { return }
            await dictation.stop(); await previous.value
            if dictationID == nil { dictationTask = nil }
        }
    }
    func settleDictation() async { await dictationTask?.value }
    func settle() async { await task?.value }
    var iconPhase: AskIconPhase {
        if running { return progress.isStreaming ? .streaming : .thinking }
        if !draft.isEmpty { return .typing }
        if exchanges.last?.state == "answered" { return .done }
        if exchanges.last?.state == "failed" { return .failed }
        return .idle
    }
    var costText: String {
        let cost = String(format: "$%.4f", Double(progress.costMicroUSD) / 1_000_000)
        return progress.hasUnknownCost ? cost + " + pending" : cost
    }
    func files(for exchange: AskStore.Exchange) -> [AskStore.MadeItem] { files.filter { $0.exchangeID == exchange.id } }
    func renameFile(_ file: AskStore.MadeItem, title: String) throws {
        guard let database else { throw AskStore.StoreError.notFound }
        try AskStore(database: database).rename(uid: file.uid, title: title)
        reload()
    }
    func deleteFile(_ file: AskStore.MadeItem) throws {
        guard let database else { throw AskStore.StoreError.notFound }
        try AskStore(database: database).delete(uid: file.uid)
        diagramPreview = nil; preview = nil; sourcePreview = nil
        reload()
        if let madeFiles {
            MadeSweep.purge(root: madeFiles.root, temporaryDirectory: madeFiles.temporaryDirectory, database: database)
        }
    }
    func sourceConversation(_ source: AskStore.Source) async throws -> RecapConversation? {
        guard let id = source.conversationID else { return nil }
        return try await actionConversation(id)
    }
    func openFile(_ file: AskStore.MadeItem) {
        guard let madeFiles, let format = MadeFormat.formats(for: file.kind).first else { return }
        fileTask = Task {
            do {
                let url = try await madeFiles.file(uid: file.uid, format: format)
                if file.kind == .diagram { diagramPreview = file } else { preview = url }
            }
            catch {
                if file.kind == .file { message = "Could not open this file." }
                else { sourcePreview = .init(id: file.uid, title: file.title, content: file.spec) }
            }
        }
    }
    func settleFile() async { await fileTask?.value }
    /// The answer clip Ask is sounding, if any. Ask owns only what it started: leaving Ask stops it, and nothing else.
    struct Clip: Equatable {
        enum State: Equatable { case loading, playing, paused }
        let source: AskStore.Source
        var state: State
        var label: String { source.citationLabel ?? "Clip" }
    }
    @Published private(set) var clip: Clip?
    /// Changes on every new clip and every stop (not on pause or resume), so an old finish or failure changes nothing.
    private var clipToken = 0
    private var clipGate: (@MainActor () async -> Bool)?
    func play(_ source: AskStore.Source, exchange: AskStore.Exchange) {
        guard let database, let playback else { message = "Recording unavailable."; return }
        // A new clip silences the old one now, not after this clip's check.
        if clip != nil { playback.stop() }
        clipToken += 1
        let mine = clipToken
        clip = Clip(source: source, state: .loading)
        let allowed: @MainActor () async -> Bool = {
            (try? self.sourceExists(database, source: source, exchange: exchange)) == true
        }
        clipGate = allowed
        playTask?.cancel()
        playTask = Task {
            let gate: @MainActor () async -> Bool = { [weak self] in
                guard !Task.isCancelled, self?.clipToken == mine else { return false }
                return await allowed()
            }
            let finished: @MainActor () -> Void = { [weak self] in
                guard let self, self.clipToken == mine else { return }
                self.endClip()
            }
            do {
                guard await gate() else {
                    if clipToken == mine { endClip(); message = "Recording unavailable." }
                    return
                }
                try await playback.play(segment: source.segmentID, start: source.startTime, end: source.endTime, offset: 0, rate: 1, gate: gate, onFinish: finished)
                if clipToken == mine, clip?.state == .loading { clip?.state = .playing }
            } catch is CancellationError {
                if clipToken == mine { endClip() }
            } catch {
                guard clipToken == mine else { return }
                endClip(); message = "Could not play this moment."
            }
        }
    }
    /// Pause keeps the place, so play continues from it. Before sound starts there is nothing to pause, so it stops.
    func toggleClip() {
        guard let clip else { return }
        switch clip.state {
        case .loading: stopClip()
        case .playing: playback?.pause(); self.clip?.state = .paused
        case .paused: resumeClip()
        }
    }
    private func resumeClip() {
        guard let playback, clip?.state == .paused else { return }
        let mine = clipToken, check = clipGate
        playTask?.cancel()
        playTask = Task {
            let allowed = await check?() ?? true
            // No await below: still this clip, then the engine's own gate check and sound in one run.
            guard !Task.isCancelled, clipToken == mine, clip?.state == .paused else { return }
            if allowed, playback.resume() { clip?.state = .playing } else { stopClip() }
        }
    }
    /// Stops Ask's clip. Does nothing when Ask is not sounding one, so a recording playing elsewhere keeps playing.
    func stopClip() {
        guard clip != nil else { return }
        playTask?.cancel()
        endClip()
        playback?.stop()
    }
    private func endClip() {
        clipToken += 1
        clip = nil
        clipGate = nil
    }
    func settlePlayback() async { await playTask?.value }
    private func sourceExists(_ database: RecapDatabase, source: AskStore.Source, exchange: AskStore.Exchange) throws -> Bool {
        try database.queue.read { db in
            guard try !AskStore.awaitingForget(db, exchangeID: exchange.id) else { return false }
            return try Bool.fetchOne(db, sql: """
                SELECT 1 FROM ask_exchange_source s JOIN ask_exchange e ON e.id=s.exchange_id
                WHERE e.id=? AND e.uid=? AND s.ref=? AND s.segment_id=? AND s.start_time=? AND s.end_time=?
                """, arguments: [exchange.id, exchange.uid, source.ref, source.segmentID, source.startTime, source.endTime]) == true
        }
    }
}
private final class AskNetwork: @unchecked Sendable {
    private let monitor = NWPathMonitor(), lock = NSLock()
    private var unavailable = false
    var offline: Bool { lock.lock(); defer { lock.unlock() }; return unavailable }
    init() {
        monitor.pathUpdateHandler = { [weak self] path in guard let self else { return }; self.lock.lock(); self.unavailable = path.status != .satisfied; self.lock.unlock() }
        monitor.start(queue: DispatchQueue(label: "recap.ask.network"))
    }
    deinit { monitor.cancel() }
}
private struct AskEnvironmentKey: EnvironmentKey { static let defaultValue: AskCoordinator? = nil }
extension EnvironmentValues {
    var askCoordinator: AskCoordinator? { get { self[AskEnvironmentKey.self] } set { self[AskEnvironmentKey.self] = newValue } }
}
