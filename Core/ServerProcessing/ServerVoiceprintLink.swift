import Foundation
import GRDB

/// Drives track 1.5's `VoiceprintSync` from the engine's rounds (contract 4.1, 7.2): in a server mode it watches the
/// voice tables and calls `noteChange()` after every commit that touches them (the sync debounces a burst into one
/// pass), and passes the server epoch this iPhone last saw from `/v1/me` (`profile.server_epoch`) to `noteEpoch(_:)`.
/// In This iPhone only it watches only while the sync has server-side documents to delete. Switching a server mode on
/// starts a pass at once.
@MainActor final class ServerVoiceprintLink {
    /// Profile, sample (enrollments are samples with an enrollment id), and rejection writes.
    static let tables = ["voice_profile", "voice_sample", "voice_rejection"]
    let sync: VoiceprintSync
    private let database: RecapDatabase
    private let wantsChanges: () -> Bool
    private let noteChange: () -> Void
    /// The voice-table watch; a cancelled one ends, after which it never calls `noteChange()` again.
    private(set) var observation: Task<Void, Never>?

    init(database: RecapDatabase, sync: VoiceprintSync, wantsChanges: (() -> Bool)? = nil,
         noteChange: (() -> Void)? = nil) {
        self.database = database
        self.sync = sync
        self.wantsChanges = wantsChanges ?? { sync.wantsChanges() }
        self.noteChange = noteChange ?? { sync.noteChange() }
    }

    var watching: Bool { observation != nil }

    /// One round's view: the setting and the stored epoch.
    func update(mode: ServerProcessingMode, epoch: String?) {
        sync.retryFailedPass()
        if mode.usesServer {
            if let epoch { sync.noteEpoch(epoch) }
            start()
        } else if wantsChanges() {
            start()
        } else {
            stop()
        }
    }
    func stop() { observation?.cancel(); observation = nil }

    private func start() {
        guard observation == nil else { return }
        let region = AnyDatabaseRegionConvertible { (db: Database) throws -> DatabaseRegion in
            var region = DatabaseRegion()
            for name in Self.tables { try region.formUnion(Table(name).databaseRegion(db)) }
            return region
        }
        // Battery: the observation fetches nothing. Its first value counts as a change, so switching on sends at once.
        let changes = ValueObservation.tracking(regions: [region], fetch: { _ in })
        observation = Task { [weak self, database] in
            do {
                for try await _ in changes.values(in: database.queue) {
                    guard !Task.isCancelled else { return }
                    guard let self else { return }
                    guard self.wantsChanges() else { self.stop(); return }
                    self.noteChange()
                }
            } catch { }
        }
    }

    /// The engine's hook: creates the link the first round it is needed, then updates it every round. That is a server
    /// mode, or This iPhone only while the stored receipt says the server holds documents this phone sent: after a
    /// relaunch in This iPhone only, a profile deleted on the phone must still be deleted there.
    nonisolated static func updater(database: RecapDatabase, session: @escaping () -> AccountSession?,
                                    makeSync: (@MainActor () -> VoiceprintSync)? = nil) -> @MainActor (ServerProcessingMode, String?) -> Void {
        var link: ServerVoiceprintLink?
        var sync: VoiceprintSync?
        return { mode, epoch in
            if link == nil {
                let candidate = sync ?? makeSync?() ?? VoiceprintSync(database: database, session: session)
                sync = candidate
                guard mode.usesServer || candidate.wantsChanges() else { return }
                link = ServerVoiceprintLink(database: database, sync: candidate)
            }
            link?.update(mode: mode, epoch: epoch)
        }
    }
}
