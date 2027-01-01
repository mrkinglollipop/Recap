import SwiftUI
import Combine
import GRDB

/// Settings › Transcription › Where Recap Does Its Work (cloud stage 1, track 1.7; PR 406).
/// The default is Server only. Write `processing.where` only when the owner picks a row, so an unset
/// preference stays missing (`ServerProcessingMode.choice`).
@MainActor final class ServerProcessingSettings: ObservableObject {
    nonisolated static let defaultPresence = ServerProcessingPresence(choice: nil, mode: .iphone, available: nil, state: .iphone, waiting: 0)

    private struct Snapshot {
        let hasServer: Bool
        let presence: ServerProcessingPresence
        let firstRecapsEnabled: Bool
    }

    private static weak var liveShared: ServerProcessingSettings?
    static let shared: ServerProcessingSettings = {
        let sessionChanges = AccountCoordinator.shared?.$session
            .map { $0?.accountID }
            .removeDuplicates()
            .dropFirst()
            .eraseToAnyPublisher()
        let model = ServerProcessingSettings(sessionChanges: sessionChanges)
        model.syncRoutePresence = true
        liveShared = model
        return model
    }()

    /// True on an account with a Recap server (signed in, a build with the server). Without one, no server wording shows.
    @Published private(set) var hasServer: Bool
    @Published private(set) var presence: ServerProcessingPresence
    @Published private(set) var firstRecapsEnabled: Bool
    @Published private(set) var writeOnPhoneIfServerCant: Bool
    /// The account's kept audio on the server (contract 7.5); nil until read, or when it cannot be.
    @Published private(set) var audioBytes: Int64?
    private let settings: AccountSettings
    private let read: () -> (hasServer: Bool, presence: ServerProcessingPresence)
    private let readFirstRecapsEnabled: () -> Bool
    private let usage: () async -> Int64?
    private let kick: () -> Void
    private var syncRoutePresence = false
    private var generation = 0
    private var accountGeneration = 0
    private var refreshTask: Task<Bool, Never>?
    private var cancelWork: (() -> Void)?
    private var cancellables: Set<AnyCancellable> = []

    init(settings: AccountSettings = .standard,
         read: @escaping () -> (hasServer: Bool, presence: ServerProcessingPresence) = ServerProcessingSettings.liveRead,
         readFirstRecapsEnabled: @escaping () -> Bool = ServerProcessingSettings.liveFirstRecapsEnabled,
         usage: @escaping () async -> Int64? = ServerProcessingSettings.liveUsage,
         kick: @escaping () -> Void = ServerProcessingSettings.wake,
         sessionChanges: AnyPublisher<String?, Never>? = nil,
         notifications: NotificationCenter = .default) {
        self.settings = settings; self.read = read; self.usage = usage; self.kick = kick
        self.readFirstRecapsEnabled = readFirstRecapsEnabled
        hasServer = false
        presence = Self.defaultPresence
        firstRecapsEnabled = false
        writeOnPhoneIfServerCant = settings.bool(forKey: ServerFirstRecapPolicy.fallbackKey)
        observe(sessionChanges: sessionChanges, notifications: notifications)
        refresh()
    }

    private init(fixturePresence: ServerProcessingPresence, audioBytes: Int64?,
                 readFirstRecapsEnabled: @escaping () -> Bool) {
        self.settings = .standard
        self.read = { (true, fixturePresence) }
        self.readFirstRecapsEnabled = readFirstRecapsEnabled
        self.usage = { audioBytes }
        self.kick = {}
        hasServer = true
        presence = fixturePresence
        firstRecapsEnabled = readFirstRecapsEnabled()
        writeOnPhoneIfServerCant = settings.bool(forKey: ServerFirstRecapPolicy.fallbackKey)
        self.audioBytes = audioBytes
    }

    deinit {
        refreshTask?.cancel()
        cancelWork?()
    }

    private func observe(sessionChanges: AnyPublisher<String?, Never>?, notifications: NotificationCenter) {
        sessionChanges?.sink { [weak self] accountID in
            self?.handleAccountChange(accountID: accountID)
        }.store(in: &cancellables)
        notifications.publisher(for: ProviderSettings.didChange).sink { [weak self] note in
            let change = note.userInfo?["change"] as? String
            guard change == "onDeviceOnly" else { return }
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.handleSettingsChange() }
            } else {
                Task { @MainActor [weak self] in self?.handleSettingsChange() }
            }
        }.store(in: &cancellables)
    }

    /// The mode in force may have changed (Where Recap Does Its Work, or On-Device Only, which wins over it): a round
    /// now takes the server's work back or sends it, and open server recaps are looked at again.
    nonisolated static func wake() {
        ServerProcessingEngine.current?.kick()
        Task { await ProcessingRuntime.serverRecapPushWake() }
        Task { @MainActor in ServerProcessingSettings.liveShared?.handleSettingsChange() }
    }

    /// A fixed state for render tests and the screen tour: an account with a ready server.
    static func fixture(_ presence: ServerProcessingPresence, audioBytes: Int64? = 6_400_000_000,
                        readFirstRecapsEnabled: @escaping () -> Bool = { false }) -> ServerProcessingSettings {
        ServerProcessingSettings(fixturePresence: presence, audioBytes: audioBytes,
                                 readFirstRecapsEnabled: readFirstRecapsEnabled)
    }
    nonisolated static func liveFirstRecapsEnabled() -> Bool {
        #if DEBUG
        if RecapLaunch.sampleServerProcessing != nil { return RecapLaunch.sampleFirstRecaps }
        #endif
        guard let database = try? RecapStorage.shared.get().database else { return false }
        return (try? database.queue.read { try ServerFirstRecapPolicy.dispatchEnabled($0) }) == true
    }

    nonisolated static func liveRead() -> (hasServer: Bool, presence: ServerProcessingPresence) {
        #if DEBUG
        if let sample = RecapLaunch.sampleServerProcessing { return (true, sample) }
        #endif
        let session = AccountConfiguration.enabled ? (try? AccountConfiguration.ordinarySession()) : nil
        guard let session, let database = try? RecapStorage.shared.get().database else {
            return (false, defaultPresence)
        }
        return (true, ServerProcessingEngine.presence(database: database, account: session.accountID))
    }
    nonisolated static func liveUsage() async -> Int64? {
        #if DEBUG
        if RecapLaunch.sampleServerProcessing != nil { return 6_400_000_000 }
        #endif
        guard AccountConfiguration.enabled, let session = try? AccountConfiguration.ordinarySession() else { return nil }
        return try? await ServerProcessingClient(token: session.token).usage().audio?.bytes
    }

    func refresh() {
        invalidateInFlightRefresh()
        let token = generation
        refreshTask = Task { @MainActor [weak self] in
            await self?.runRefresh(token: token, clearTask: true) ?? false
        }
    }

    /// Awaits a fresh off-main-thread read of server presence and first-recap eligibility.
    /// Returns true when this call applied a snapshot, false when cancelled or superseded.
    @discardableResult func refreshNow() async -> Bool {
        guard !Task.isCancelled else { return false }
        invalidateInFlightRefresh()
        let token = generation
        return await runRefresh(token: token, clearTask: false)
    }

    func waitForRefreshForTesting() async {
        _ = await refreshTask?.value
    }

    private func invalidateInFlightRefresh() {
        generation += 1
        refreshTask?.cancel()
        refreshTask = nil
        cancelWork?()
        cancelWork = nil
    }

    private func handleAccountChange(accountID: String?) {
        accountGeneration += 1
        invalidateInFlightRefresh()
        apply(hasServer: false, presence: Self.defaultPresence, firstRecapsEnabled: false)
        if audioBytes != nil { audioBytes = nil }
        if syncRoutePresence {
            TranscriberRuntime.handleServerPresenceAccountChange(signedIn: accountID != nil)
        }
        if accountID != nil {
            refresh()
        }
    }

    private func handleSettingsChange() {
        invalidateInFlightRefresh()
        refresh()
    }

    private func runRefresh(token: Int, clearTask: Bool) async -> Bool {
        guard !Task.isCancelled, token == generation else { return false }
        let accountToken = accountGeneration
        let read = self.read
        let readFirstRecapsEnabled = self.readFirstRecapsEnabled
        let work = Task.detached(priority: .userInitiated) { () -> Snapshot? in
            guard !Task.isCancelled else { return nil }
            let now = read()
            guard !Task.isCancelled else { return nil }
            let enabled = now.hasServer && readFirstRecapsEnabled()
            guard !Task.isCancelled else { return nil }
            return Snapshot(hasServer: now.hasServer, presence: now.presence, firstRecapsEnabled: enabled)
        }
        cancelWork = { work.cancel() }
        let snapshot = await withTaskCancellationHandler(operation: {
            await work.value
        }, onCancel: {
            work.cancel()
        })
        if token == generation {
            cancelWork = nil
            if clearTask { refreshTask = nil }
        }
        guard !Task.isCancelled, token == generation, accountToken == accountGeneration, let snapshot else { return false }
        apply(hasServer: snapshot.hasServer, presence: snapshot.presence, firstRecapsEnabled: snapshot.firstRecapsEnabled)
        if !snapshot.hasServer, audioBytes != nil { audioBytes = nil }
        return true
    }

    private func apply(hasServer: Bool, presence: ServerProcessingPresence, firstRecapsEnabled: Bool) {
        if hasServer != self.hasServer { self.hasServer = hasServer }
        if presence != self.presence { self.presence = presence }
        if firstRecapsEnabled != self.firstRecapsEnabled { self.firstRecapsEnabled = firstRecapsEnabled }
        if syncRoutePresence {
            TranscriberRuntime.updateCachedServerPresence(presence)
        }
    }

    /// While a screen showing the server's state is open: read it again every few seconds, so an outage, a recording
    /// that comes back or one that is held shows without leaving the screen. Ends when the screen's task is cancelled.
    func watch(every seconds: Double = 5) async {
        while !Task.isCancelled {
            await refreshNow()
            guard !Task.isCancelled else { return }
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
        }
    }

    /// Refreshes server state once and keeps polling while this account has a server, stopping quietly when signed out.
    /// If a concurrent `refresh()` supersedes an unapplied read while `hasServer` is still false, awaits the replacement
    /// refresh before deciding whether to stop.
    func watchWhenSignedIn(every seconds: Double = 5) async {
        while !Task.isCancelled {
            var applied = await refreshNow()
            guard !Task.isCancelled else { return }
            while !applied, let replacement = refreshTask {
                applied = await withTaskCancellationHandler {
                    await replacement.value
                } onCancel: {
                    replacement.cancel()
                }
                guard !Task.isCancelled else { return }
            }
            if !applied { continue }
            guard hasServer else { return }
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
        }
    }
    func loadAudioSize() async {
        guard !Task.isCancelled else { return }
        let accountToken = accountGeneration
        let bytes = await usage()
        guard !Task.isCancelled, accountToken == accountGeneration else { return }
        if bytes != audioBytes { audioBytes = bytes }
    }
    /// The owner's choice. Written as given, This iPhone only included, and never rewritten by the default.
    func choose(_ mode: ServerProcessingMode) {
        // With On-Device Only on, This iPhone only is ticked over a kept server choice (STT-3): tapping that ticked row
        // changes nothing, since writing `iphone` here would lose the choice for when the switch goes off.
        if mode == .iphone, presence.mode == .iphone, presence.choice?.usesServer == true { return }
        guard settings.set(mode.rawValue, forKey: ServerProcessingMode.settingKey) else { return }
        if mode.usesServer { ProviderSettings.cloudSetupSaved(settings) }
        presence.choice = mode
        presence.mode = mode
        if mode == .iphone {
            presence.state = .iphone
            if firstRecapsEnabled { firstRecapsEnabled = false }
        }
        if syncRoutePresence {
            TranscriberRuntime.updateCachedServerPresence(presence)
        }
        kick()
        refresh()
    }

    func setWriteOnPhoneIfServerCant(_ enabled: Bool) {
        guard enabled != writeOnPhoneIfServerCant,
              settings.set(enabled, forKey: ServerFirstRecapPolicy.fallbackKey) else { return }
        writeOnPhoneIfServerCant = enabled
        kick()
    }
}

/// The words for the setting and the states it leads to. "Recap server" everywhere, so it never reads as Cloud, the
/// paid transcriber that only runs when this iPhone does the work.
enum ServerProcessingWording {
    static let order: [ServerProcessingMode] = [.serverFallback, .serverOnly, .iphone]
    static let defaultMode: ServerProcessingMode = .serverOnly
    static func title(_ mode: ServerProcessingMode) -> String {
        switch mode {
        case .serverFallback: return "Recap Server"
        case .serverOnly: return "Recap Server Only"
        case .iphone: return "This iPhone"
        }
    }
    static func detail(_ mode: ServerProcessingMode) -> String {
        let text: String
        switch mode {
        case .serverFallback: text = "Saves battery. This iPhone takes over if the server is down."
        case .serverOnly: text = "Saves the most battery. Recordings wait if the server is down."
        case .iphone: text = "No server. Uses more battery."
        }
        return mode == defaultMode ? "Default · " + text : text
    }
    /// The Transcription row's value: the choice in force.
    static func rowValue(_ presence: ServerProcessingPresence) -> String { title(presence.mode) }
    /// True while the server does the work: not This iPhone only, not fallen back to this iPhone, not unavailable.
    static func serverWorks(_ presence: ServerProcessingPresence) -> Bool { presence.state == .server || presence.state == .waiting }
    /// The privacy sentence for the mode in force. `cloudOnPhone`: Cloud (OpenRouter, paid) is this iPhone's transcriber
    /// and On-Device Only is off, so whatever this iPhone transcribes (This iPhone only, or a fallback takeover) goes to
    /// an AI company. `recaps`: where recaps are written (`recaps(onDeviceOnly:model:)`), which no route here changes.
    static func privacy(_ presence: ServerProcessingPresence, cloudOnPhone: Bool, recaps: String) -> String {
        // This iPhone does the work: chosen, or a server mode before the server has been ready here.
        if presence.mode == .iphone || presence.state == .iphone || presence.state == .unavailable {
            return cloudOnPhone
                ? "This iPhone sends your recordings to OpenRouter, with Cloud, to transcribe them. " + recaps
                : "No AI company sees your recordings. This iPhone transcribes them. " + recaps
        }
        if presence.mode == .serverFallback && cloudOnPhone {
            return "Your Recap server transcribes your recordings. When this iPhone takes over, Cloud sends them to OpenRouter. " + recaps
        }
        return "No AI company sees your recordings. Your Recap server transcribes them. " + recaps
    }
    /// Where recaps are written: on this iPhone with On-Device Only on; otherwise the First Recap model writes them from
    /// the text (never the audio), whichever side transcribed it.
    static func recaps(onDeviceOnly: Bool, model: String) -> String {
        onDeviceOnly ? "Recaps are written on this iPhone." : "Recaps are written by \(AIModels.fullTitle(model: model)) from the text."
    }
    /// The live route for `recaps(onDeviceOnly:model:)`.
    static func recaps(_ settings: AccountSettings, keys: ProviderKeyStoring = KeyStore()) -> String {
        let onDeviceOnly = settings.bool(forKey: "processing.onDeviceOnly")
        if !onDeviceOnly, OwnModelSelection(defaults: settings).id != nil {
            return "Your first recap is written on your computer using text, not audio."
        }
        return recaps(onDeviceOnly: onDeviceOnly, model: AIPreferences.firstRecapModel(settings, keys: keys))
    }
    /// How to get out of Server only's wait: the same words wherever the wait shows (Transcription, Home, this screen).
    static let waitExit = "choose another option in Where Recap Does Its Work to transcribe them on this iPhone"
    /// The choice screen's note while the server answers that it does not process for this app; nil otherwise.
    static func unavailableNotice(_ presence: ServerProcessingPresence) -> String? {
        // A server mode chosen but This iPhone only in force: only On-Device Only does that (`ServerProcessingMode.resolved`).
        if presence.choice?.usesServer == true, presence.mode == .iphone {
            return "On-Device Only is on. Turn it off in Privacy to transcribe on your Recap server."
        }
        guard presence.available == false else { return nil }
        return presence.mode == .serverOnly && presence.state == .waiting
            ? "Your Recap server isn’t transcribing right now. Recordings wait safely on this iPhone until it is, or " + waitExit + "."
            : "Your Recap server isn’t transcribing yet. Until it is, this iPhone does the work."
    }

    /// Transcription's Now line in a server mode; nil leaves today's line (This iPhone only).
    struct Now: Equatable { let text: String; let attention: Bool; let server: Bool }
    static func now(_ presence: ServerProcessingPresence) -> Now? {
        let held = presence.held > 0 ? " " + heldNotice(presence.held) : ""
        switch presence.state {
        case .iphone: return nil
        case .server:
            return Now(text: "Using Recap server" + (held.isEmpty ? "" : "." + held), attention: !held.isEmpty, server: true)
        case .waiting:
            return Now(text: RecapConversation.waitingForServerNote + count(presence.waiting) + ". Recordings are safe on this iPhone until it answers, or "
                       + waitExit + "." + held,
                       attention: true, server: true)
        case .fallingBack: return Now(text: "Recap server can’t be reached. Using this iPhone for now", attention: true, server: false)
        case .unavailable: return Now(text: "Recap server isn’t transcribing yet. Using this iPhone", attention: true, server: false)
        }
    }
    /// Home's wait reason for recordings the server holds (`TranscriptsView`); nil when nothing waits on the server.
    static func homeNotice(_ presence: ServerProcessingPresence) -> String? {
        guard presence.waiting > 0 || presence.held > 0 else { return nil }
        switch presence.state {
        case .waiting:
            return RecapConversation.waitingForServerNote + ". Recordings are safe on this iPhone and go to the server when it answers, or " + waitExit + "."
        case .server:
            return presence.held > 0 ? heldNotice(presence.held) : "On Recap server."
        case .fallingBack: return "Recap server can’t be reached. Using this iPhone for now."
        case .iphone, .unavailable: return nil
        }
    }
    static func heldNotice(_ count: Int) -> String {
        count == 1
            ? "The server couldn’t transcribe 1 recording. It’s kept on this iPhone; to transcribe it here, choose another option in Where Recap Does Its Work."
            : "The server couldn’t transcribe \(count) recordings. They’re kept on this iPhone; to transcribe them here, choose another option in Where Recap Does Its Work."
    }
    private static func count(_ waiting: Int) -> String {
        waiting <= 0 ? "" : waiting == 1 ? " · 1 recording" : " · \(waiting) recordings"
    }
}
