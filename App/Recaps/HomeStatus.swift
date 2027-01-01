import SwiftUI
import FoundationModels

enum HomeStatusRefreshPolicy {
    /// Keep notices current at idle without retaining the expensive five-second cadence.
    static func interval(transcriptionBusy: Bool) -> TimeInterval { transcriptionBusy ? 5 : 60 }
}

/// Why no first recap can be written on this iPhone right now, in the words shown under the conversation.
/// Display only: both nil whenever a key, account or server might write it, and the queue is unchanged.
struct RecapWait: Equatable {
    static let gettingReady = "Waiting for Apple’s model"

    /// For a conversation recent enough for this iPhone to write.
    var recent: String?
    /// For one that ended before the on-device writer's 48 hours.
    var older: String?

    func reason(endMilliseconds: Int64, now: Int64) -> String? {
        endMilliseconds >= now - LocalExtractorRunner.recencyWindow ? recent : older
    }

    static func current(database: RecapDatabase, root: URL, defaults: AccountSettings = .standard, keys: KeyStore = KeyStore(),
                        items: any ArchiveSecItemAccess = SystemArchiveSecItems(),
                        apple: SystemLanguageModel.Availability = SystemLanguageModel.default.availability) -> RecapWait {
        guard (try? keys.allAIKeysAbsent()) == true,
              (try? AccountSessionStore(items: items).read() == nil && RecapServerChoiceStore(items: items).read() == nil) == true
        else { return RecapWait() }
        let onDeviceOnly = defaults.bool(forKey: ServerProcessingMode.onDeviceOnlyKey)
        if !onDeviceOnly, OwnModelSelection(defaults: defaults, items: items).id != nil { return RecapWait() }
        let needsKey = HomeStatusWording.missingKey(AIPreferences.firstRecapVendor(defaults))
        // The device writer takes older ones too where Recap set the switch, or is about to; not where the owner did.
        let byHand = onDeviceOnly && !ProviderSettings.isAutomatic(defaults)
        if onDeviceOnly && apple == .available { return RecapWait(older: byHand ? needsKey : nil) }
        // A newcomer whose switch is still to be turned on is waiting for the model too.
        if apple == .available || apple == .unavailable(.modelNotReady),
           onDeviceOnly || ProviderSettings.newcomerDefaultApplies(database: database, root: root, defaults: defaults, keys: keys, items: items) {
            return RecapWait(recent: gettingReady, older: byHand ? needsKey : gettingReady)
        }
        return RecapWait(recent: needsKey, older: needsKey)
    }
}

/// Empty Home's direct start: import without a pendant, and the line on what recaps need before one can be written.
enum HomeEmptyStart {
    static let importTitle = "Import Recording or Transcript…"
    static let noPendantNeed = "No pendant needed."
    static let recapHelp = "For recaps, turn on Apple Intelligence on a supported iPhone or add your own AI key."
    static let aiSettings = "AI Settings"
    static let importIdentifier = "recaps.imports.empty"
    static let aiSettingsIdentifier = "recaps.aiSettings"

    /// Shown only while Apple's model is neither ready nor still downloading, no AI key is saved and no signed-in
    /// server may write recaps instead.
    nonisolated static func showsRecapHelp(apple: SystemLanguageModel.Availability, keysAbsent: Bool, signedIn: Bool) -> Bool {
        let waitingForApple = apple == .available || apple == .unavailable(.modelNotReady)
        return !waitingForApple && keysAbsent && !signedIn
    }

    /// A saved server address without a sign-in cannot write recaps, so only a signed-in session counts as a server.
    nonisolated static func showsRecapHelp(apple: SystemLanguageModel.Availability, keys: KeyStore = KeyStore(),
        items: any ArchiveSecItemAccess = SystemArchiveSecItems(), defaults: AccountSettings = .standard) throws -> Bool {
        if !defaults.bool(forKey: ServerProcessingMode.onDeviceOnlyKey),
           OwnModelSelection(defaults: defaults, items: items).id != nil { return false }
        let signedIn = try AccountSessionStore(items: items).read() != nil
        return showsRecapHelp(apple: apple, keysAbsent: try keys.allAIKeysAbsent(), signedIn: signedIn)
    }

    /// Reads the true state for an unsigned phone with no key and no Apple model ready or downloading.
    nonisolated static func readShowsRecapHelp() async -> Bool {
        #if DEBUG
        // UI-test fixture for a phone where Apple's model is not ready, so the empty-Home AI Settings link is shown.
        if ProcessInfo.processInfo.arguments.contains("-RecapTourNoAppleModel") {
            return (try? showsRecapHelp(apple: .unavailable(.deviceNotEligible))) ?? false
        }
        #endif
        do {
            return try await PriorityWork.run(.utility) {
                let apple = SystemLanguageModel.default.availability
                guard apple != .available, apple != .unavailable(.modelNotReady) else { return false }
                return try showsRecapHelp(apple: apple)
            }
        } catch { return false }
    }
}

enum HomeStatusWording {
    static func missingKey(_ provider: ProcessingProvider) -> String {
        "Recaps wait for your \(provider.title) key. Add it in Settings"
    }

    static func isMissingKeyGuidance(_ text: String) -> Bool {
        ProcessingProvider.allCases.contains { missingKey($0) == text }
    }

    static func transcription(status: String, busy: Bool, seconds: TimeInterval?) -> String? {
        let chargingPause = status.localizedCaseInsensitiveContains("pendant charging")
            || status.localizedCaseInsensitiveContains("paused while charging")
        if chargingPause { return "Paused while charging" }
        if status.hasPrefix("Paused") { return "Paused. Open Recap to resume" }
        if busy {
            guard let seconds else { return "Transcribing new audio…" }
            guard seconds > 0 else { return nil }
            let minutes = max(1, Int(ceil(seconds / 60)))
            return "Transcribing \(minutes) min of new audio"
        }
        if !status.isEmpty && status != "Caught up" { return status }
        return nil
    }

    static func processing(defaults: AccountSettings = .standard) -> String? {
        guard !defaults.bool(forKey: "processing.onDeviceOnly") else { return nil }
        // Improve is an owner's separate action; its pause does not stop new recaps.
        let model = AIPreferences.firstRecapModel(defaults)
        let provider = AIModels.vendor(of: model, defaults: defaults) ?? .anthropic
        let pauses = ProcessingPauseStore(defaults: defaults)
        guard let error = pauses.pause(provider: provider, model: model) else { return nil }
        switch error {
        // A device without a key gets setup instructions, not a rejection. The notice clears when a key
        // arrives from iCloud Keychain or is added.
        case .authentication where pauses.pausedForMissingKey(provider):
            return missingKey(provider)
        case .authentication: return "Recaps paused. Check your key in Settings"
        case .credits: return "Recaps paused. Add \(provider.title) credits"
        case .modelUnavailable: return "Recaps paused. Choose another model in Settings"
        case .dataCollectionDenied: return "Recaps paused. Choose another model in Settings"
        default: return nil
        }
    }
}

/// Reads only the files catch-up would pick. Count actual 20 ms frames rather than wall-clock
/// gaps; keep the count until a file changes, so an overnight backlog is not scanned every tick.
actor HomeAudioBacklog {
    private struct Count { let size: UInt64; let modified: Date; let frames: Int }
    private var counts: [URL: Count] = [:]
    func seconds(repository: TranscriptRepository) throws -> TimeInterval {
        let cost = HeatActivity.begin(); defer { HeatActivity.end("home_backlog", cost, scheduleFlush: false) }
        let segments = try repository.segments()
        let urls = Set(segments.map { $0.1 })
        counts = counts.filter { urls.contains($0.key) }
        var remaining = 0
        for (_, url, progress, _) in segments {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
            let modified = attributes[.modificationDate] as? Date ?? .distantPast
            let frames: Int
            if let cached = counts[url], cached.size == size, cached.modified == modified { frames = cached.frames }
            else {
                let reader = try CaptureFileReader(url: url, tolerateTruncatedFinalRecord: true)
                var count = 0
                while try reader.next() != nil { count += 1 }
                frames = count
                counts[url] = Count(size: size, modified: modified, frames: count)
            }
            remaining += max(0, frames - progress)
        }
        return Double(remaining) * 0.02
    }
}

@MainActor
final class HomeStatusModel: ObservableObject {
    @Published private(set) var seconds: TimeInterval?
    @Published private(set) var processingPause: String?
    @Published private(set) var pendantProblem: String?
    @Published private(set) var accountNotice: String?
    @Published private(set) var needsRecapHelp = false
    private let backlog = HomeAudioBacklog()
    private let readProcessing: @Sendable () async -> String?
    private let readRecapHelp: @Sendable () async -> Bool
    private var refreshGeneration = 0
    private var repository: TranscriptRepository?

    init(readProcessing: @escaping @Sendable () async -> String? = { await HomeStatusModel.readProcessingPause() },
         readRecapHelp: @escaping @Sendable () async -> Bool = { await HomeEmptyStart.readShowsRecapHelp() }) {
        self.readProcessing = readProcessing
        self.readRecapHelp = readRecapHelp
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil,
              let storage = try? RecapStorage.shared.get() else { return }
        repository = try? TranscriptRepository(database: storage.database, root: storage.root, rewriteAfterCommit: false)
    }

    nonisolated static func readProcessingPause(defaults: AccountSettings = .standard) async -> String? {
        do {
            return try await PriorityWork.run(.utility) {
                let cost = HeatActivity.begin()
                defer { HeatActivity.end("home_status_processing", cost, scheduleFlush: false) }
                return HomeStatusWording.processing(defaults: defaults)
            }
        } catch {
            return nil
        }
    }

    func refresh() async {
        guard !Task.isCancelled else { return }
        refreshGeneration += 1
        let generation = refreshGeneration
        let cost = HeatActivity.begin()
        if let session = CaptureRuntime.shared.session {
            pendantProblem = HomeStatusNotice.pendant(paired: session.device != nil)
        }
        if let account = AccountCoordinator.shared {
            if account.recordingWithoutSetup && account.step != .ready {
                accountNotice = account.session == nil ? "Recap is signed out. Sign in to keep backing up." : "Not set up yet. Recording works. No backups yet."
            } else if let devices = account.devices, let deletion = devices.deletion,
                      let banner = devices.text.deletionBanner(deletion) { accountNotice = banner.title }
            else if let devices = account.devices, let event = devices.events.first { accountNotice = devices.text.banner(for: event).title }
            else { accountNotice = account.credentialWarning }
        }
        HeatActivity.end("home_status", cost, scheduleFlush: false)
        let pause = await readProcessing()
        guard !Task.isCancelled, generation == refreshGeneration else { return }
        processingPause = pause
        let recapHelp = await readRecapHelp()
        guard !Task.isCancelled, generation == refreshGeneration else { return }
        needsRecapHelp = recapHelp
        if let repository {
            let value = try? await backlog.seconds(repository: repository)
            guard !Task.isCancelled, generation == refreshGeneration else { return }
            seconds = value
        }
    }
}

struct HomePairingPrompt: View {
    var pair: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Pair your pendant to start recording.").font(.subheadline).foregroundStyle(.recapQuiet)
            Button(action: pair) {
                Text("Pair pendant").multilineTextAlignment(.center).frame(minHeight: 44)
            }.buttonStyle(.bordered)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 18).padding(.vertical, 8)
    }
}

struct LiveHomePairingPrompt: View {
    var pair: () -> Void
    var body: some View {
        if let session = CaptureRuntime.shared.session { SessionHomePairingPrompt(session: session, pair: pair) }
    }
}
private struct SessionHomePairingPrompt: View {
    @ObservedObject var session: CaptureSession
    var pair: () -> Void
    var body: some View {
        if session.device == nil { HomePairingPrompt(pair: pair) }
    }
}
