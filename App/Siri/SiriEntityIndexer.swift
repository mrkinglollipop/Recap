import AppIntents
import CoreSpotlight
import CryptoKit
import Foundation
import GRDB
import OSLog
import UIKit

protocol SiriEntityIndex: Sendable {
    func index<E: IndexedEntity>(_ entities: [E]) async throws
    func delete<E: IndexedEntity>(_ identifiers: [E.ID], ofType: E.Type) async throws
    /// Every item this app put in Spotlight, of every type.
    func deleteAll() async throws
}
struct SpotlightEntityIndex: SiriEntityIndex {
    func index<E: IndexedEntity>(_ entities: [E]) async throws {
        try await CSSearchableIndex.default().indexAppEntities(entities)
    }
    func delete<E: IndexedEntity>(_ identifiers: [E.ID], ofType: E.Type) async throws {
        try await CSSearchableIndex.default().deleteAppEntities(identifiedBy: identifiers, ofType: E.self)
    }
    func deleteAll() async throws {
        try await CSSearchableIndex.default().deleteAllSearchableItems()
    }
}

/// BAT2: every value an entity puts in Spotlight, so a pass can tell an unchanged entity and skip it.
protocol SiriIndexedContent {
    var indexedContent: [String] { get }
}

/// A single serialized worker, including across suspension in Spotlight. Commits during an upload
/// request another pass; they never race an older snapshot's deletion against a newer upload.
actor SiriEntityIndexer {
    private let store: SiriEntityStore
    private let index: any SiriEntityIndex
    private let defaults: UserDefaults?
    private let debounce: Duration
    private let updateShortcuts: @Sendable () -> Void
    private let center: NotificationCenter
    private var observer: SiriIndexObserver?
    /// Day entities carry "Today" and "Yesterday" in their indexed title: midnight and a zone change re-index them.
    private var clockObservers: [NSObjectProtocol] = []
    private var worker: Task<Void, Never>?
    private var revision = 0
    /// Set by account deletion: nothing is indexed again in this process.
    private var stopped = false
    private var known: [String: [String]]
    /// BAT2: what was last indexed, per entity type and ID (a digest of `SiriIndexedContent`). A pass sends Spotlight
    /// only new or changed entities. This avoids reindexing the whole library as the pendant's open recap changes.
    /// BAT4: keep the digest on disk beside the database (`sentURL`) so it follows Spotlight across app updates.
    /// Keep it out of backups: a restored phone has an empty Spotlight index and sends everything once.
    private var sent: [String: [String: String]] = [:]
    private let sentURL: URL?
    private static let manifestKey = "siri.indexedEntityIDs"
    private(set) var lastError: String?
    /// Battery: off screen, a re-index of every entity runs at most this often (zero: no limit). Recap coming on screen
    /// ends the wait at the next check. Commits land every few seconds while the pendant records.
    private let offScreenInterval: Duration
    /// Smoothness: a full re-index runs at most this often, even on screen (zero: no limit).
    /// During catch-up, frequent commits can trigger overlapping demand for expensive whole-library reads.
    /// Spotlight can be a minute behind.
    private let onScreenInterval: Duration
    private let onScreen: @Sendable () async -> Bool
    private var lastRefresh: ContinuousClock.Instant?
    /// True while the worker waits out the off-screen interval; account deletion cancels that wait.
    private var holding = false
    static let offScreenCheck: Duration = .seconds(30)

    init(database: RecapDatabase, index: any SiriEntityIndex = SpotlightEntityIndex(), defaults: UserDefaults? = nil, debounce: Duration = .milliseconds(300), center: NotificationCenter = .default, updateShortcuts: @escaping @Sendable () -> Void = { RecapShortcuts.updateAppShortcutParameters() },
         offScreenInterval: Duration = .zero, onScreenInterval: Duration = .zero,
         onScreen: (@Sendable () async -> Bool)? = nil, now: Date = Date()) {
        store = SiriEntityStore(database: database); self.index = index; self.defaults = defaults; self.debounce = debounce; self.center = center; self.updateShortcuts = updateShortcuts
        self.offScreenInterval = offScreenInterval; self.onScreenInterval = onScreenInterval
        self.onScreen = onScreen ?? { await MainActor.run { UIApplication.shared.applicationState == .active } }
        known = defaults?.dictionary(forKey: Self.manifestKey) as? [String: [String]] ?? [:]
        sentURL = database.filePath.map { URL(fileURLWithPath: $0 + "-siri-sent.json") }
        let file = database.filePath.flatMap(Self.fileIdentity)
        databaseFile = file
        // Only for this very database file on this phone (Bugbot on #964): a phone set up from another (Quick Start) or a
        // restored database is a new file there, and its Spotlight starts empty, so everything is sent once.
        let url = database.filePath.map { URL(fileURLWithPath: $0 + "-siri-sent.json") }
        let saved = url.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode(SentFile.self, from: $0) }
        // Locals only: `self` cannot be captured before `fullSendAt` is set.
        let reusable = saved.flatMap { $0.databaseFile == file && file != nil ? $0 : nil }
        // Self-heal (release review #965 L2): iOS can drop the app's Spotlight index (low storage, an index reset) and nothing
        // asks Recap to re-send it, so unchanged entities would stay missing. At most once a week a launch sends everything
        // again. A file saved before this rule has no date and counts from now, so the update itself costs no extra send.
        let since = reusable.map { $0.fullSendAt ?? now }
        if let reusable, let since, now.timeIntervalSince(since) < Self.fullSendEvery {
            sent = reusable.entities; fullSendAt = since
        } else {
            sent = [:]; fullSendAt = now
        }
        // The file is saved only when a digest changes, so an undated one would never get its date (Bugbot on #971).
        anchorUnsaved = reusable != nil && reusable?.fullSendAt == nil
    }
    private var anchorUnsaved: Bool
    static let fullSendEvery: TimeInterval = 7 * 24 * 60 * 60
    /// When the saved digests started from an empty set (every entity sent).
    private let fullSendAt: Date
    private struct SentFile: Codable { var databaseFile: String?; var entities: [String: [String: String]]; var fullSendAt: Date? }
    private let databaseFile: String?
    /// The file's inode and creation time: a copied or recreated database is a different file.
    private static func fileIdentity(_ path: String) -> String? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value,
              let created = attributes[.creationDate] as? Date else { return nil }
        return "\(inode)@\(created.timeIntervalSince1970)"
    }
    /// One entity's indexed values, hashed: the file holds no titles or names.
    static func digest(_ content: [String]) -> String {
        SHA256.hash(data: Data(content.joined(separator: "\u{1F}").utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }
    private func saveSent() {
        guard let sentURL, databaseFile != nil, let data = try? JSONEncoder().encode(SentFile(databaseFile: databaseFile, entities: sent, fullSendAt: fullSendAt)) else { return }
        do {
            try data.write(to: sentURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            var file = sentURL, values = URLResourceValues()
            values.isExcludedFromBackup = true
            try file.setResourceValues(values)
        } catch {
            // Not saved: the next launch sends everything once, as before.
            try? FileManager.default.removeItem(at: sentURL)
        }
    }
    func start() {
        guard observer == nil else { return }
        if anchorUnsaved { anchorUnsaved = false; saveSent() }
        let observer = SiriIndexObserver { [weak self] in Task { await self?.requestRefresh() } }
        self.observer = observer
        store.database.queue.add(transactionObserver: observer, extent: .observerLifetime)
        for name in [UIApplication.significantTimeChangeNotification, Notification.Name.NSSystemTimeZoneDidChange] {
            clockObservers.append(center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                Task { await self?.requestRefresh() }
            })
        }
        requestRefresh()
    }
    deinit { for observer in clockObservers { center.removeObserver(observer) } }
    func requestRefresh() {
        guard !stopped else { return }
        revision += 1
        guard worker == nil else { return }
        worker = Task { await self.run() }
    }
    func waitUntilIdle() async { await worker?.value }
    /// Account deletion: stop indexing, let an in-flight pass finish, then empty Spotlight. The erase also
    /// deletes the ID manifest, so after it no later pass could know which items to remove.
    func stopAndClear() async throws {
        stopped = true
        if let observer { store.database.queue.remove(transactionObserver: observer); self.observer = nil }
        for observer in clockObservers { center.removeObserver(observer) }
        clockObservers = []
        // A pass waiting off screen has not started: end the wait now. A pass already indexing finishes.
        if holding { worker?.cancel() }
        await worker?.value
        try await Self.clear(index)
        known = [:]; sent = [:]
        defaults?.removeObject(forKey: Self.manifestKey)
        if let sentURL { try? FileManager.default.removeItem(at: sentURL) }
    }
    static func clear(_ index: any SiriEntityIndex) async throws { try await index.deleteAll() }
    private func run() async {
        while true {
            let before = revision
            try? await Task.sleep(for: debounce)
            if before != revision { continue }
            await holdOffScreen()
            if stopped { worker = nil; return }
            // Commits during the hold are covered by this pass, so compare against the revision it starts from.
            let start = revision
            // A pass that failed covers nothing, so commits during the hold still ask for another pass.
            var covered = start
            do {
                try await refresh()
                lastError = nil
            } catch {
                covered = before
                lastError = error.localizedDescription
                Logger(subsystem: RecapIdentity.logSubsystem, category: "SiriIndex").error("Entity index refresh failed: \(error.localizedDescription, privacy: .public)")
            }
            if covered == revision { worker = nil; return }
        }
    }
    /// Waits until the interval for where Recap is now (`offScreenInterval` off screen, `onScreenInterval` on screen)
    /// has passed since the last re-index. Coming on screen shortens the wait to the on-screen interval at the next check.
    private func holdOffScreen() async {
        guard offScreenInterval > .zero || onScreenInterval > .zero, let last = lastRefresh else { return }
        holding = true
        defer { holding = false }
        while !stopped, !Task.isCancelled {
            let due = last + (await onScreen() ? onScreenInterval : offScreenInterval)
            let now = ContinuousClock.now
            guard now < due else { return }
            do { try await Task.sleep(for: min(Self.offScreenCheck, due - now)) } catch { return }
        }
    }
    private func refresh() async throws {
        lastRefresh = .now
        HeatActivity.mark("siri_index", started: true)
        defer { HeatActivity.mark("siri_index", started: false) }
        try await replace(HeatActivity.measure("siri_read") { try store.conversations() }, key: "conversation")
        try await replace(HeatActivity.measure("siri_read") { try store.people() }, key: "person")
        try await replace(HeatActivity.measure("siri_read") { try store.topics() }, key: "topic")
        try await replace(HeatActivity.measure("siri_read") { try store.days() }, key: "day")
        try await replace(HeatActivity.measure("siri_read") { try store.followUps() }, key: "followUp")
        // run is observed too, so cloud, batch, local and replay processing all update suggestions.
        updateShortcuts()
    }
    private func replace<E: IndexedEntity & SiriIndexedContent>(_ entities: [E], key: String) async throws {
        let (ids, removed) = HeatActivity.measure("siri_diff") {
            let ids = entities.map { $0.id.entityIdentifierString }
            let removed = (known[key] ?? []).filter { !ids.contains($0) }.compactMap { E.ID.entityIdentifier(for: $0) }
            return (ids, removed)
        }
        if !removed.isEmpty { try await index.delete(removed, ofType: E.self) }
        // Record successful additions before the await: a later failed upload may have partially
        // indexed entities. The next refresh (or launch) still knows which IDs need removal.
        known[key] = Array(Set((known[key] ?? []) + ids))
        defaults?.set(known, forKey: Self.manifestKey)
        let last = sent[key] ?? [:]
        let digests = entities.map { ($0.id.entityIdentifierString, Self.digest($0.indexedContent)) }
        let changed = zip(entities, digests).filter { last[$1.0] != $1.1 }.map { $0.0 }
        if !changed.isEmpty { try await index.index(changed) }
        let next = Dictionary(digests, uniquingKeysWith: { _, new in new })
        if next != last { sent[key] = next; saveSent() }
        known[key] = ids
        defaults?.set(known, forKey: Self.manifestKey)
    }
}

private final class SiriIndexObserver: TransactionObserver {
    private var changed = false
    private let commit: () -> Void
    private static let tables: Set<String> = ["conversation", "person", "thread", "item", "summary", "place", "conversation_person", "conversation_thread", "run"]
    init(commit: @escaping () -> Void) { self.commit = commit }
    func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool { Self.tables.contains(eventKind.tableName) }
    func databaseDidChange(with event: DatabaseEvent) { changed = true }
    func databaseDidCommit(_ db: Database) {
        guard changed else { return }
        changed = false
        commit()
    }
    func databaseDidRollback(_ db: Database) { changed = false }
}

@MainActor
enum SiriRuntime {
    private static var indexer: SiriEntityIndexer?
    static func start() {
        guard indexer == nil, NormalLaunch.allowed,
              ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil,
              let storage = try? RecapStorage.shared.get() else { return }
        let indexer = SiriEntityIndexer(database: storage.database, defaults: .standard, offScreenInterval: .seconds(600), onScreenInterval: .seconds(60))
        self.indexer = indexer
        Task { await indexer.start() }
    }
    /// Account deletion: no recap title, gist or name may stay searchable on the Home Screen. Clears Spotlight
    /// even when the indexer never started this launch.
    static func clearForAccountDeletion() async {
        let indexer = self.indexer
        do {
            if let indexer { try await indexer.stopAndClear() } else { try await SiriEntityIndexer.clear(SpotlightEntityIndex()) }
        } catch {
            Logger(subsystem: RecapIdentity.logSubsystem, category: "SiriIndex").error("Spotlight clear failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}
