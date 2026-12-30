import Foundation
import UIKit
import CoreLocation

/// MAP1: keeps the stops, places and conversation links fresh, and names each new place once through
/// Apple Maps: the business there, else its street address (LOC6). Coordinates go only to Apple (R36), never to Claude.
@MainActor
final class PlacesService: ObservableObject {
    /// The app's one service, over the app database; nil when storage cannot open (the test host).
    static let shared: PlacesService? = {
        guard case .success(let storage) = RecapStorage.shared else { return nil }
        return PlacesService(database: storage.database)
    }()

    /// Bumped after every refresh, rename or deletion that changed something, so open pages read again.
    @Published private(set) var revision = 0
    private let database: RecapDatabase
    private let name: @MainActor (Double, Double) async -> PlaceNameAnswer?
    private let canName: @MainActor () -> Bool
    private var observers: [NSObjectProtocol] = []
    private var running: Task<Void, Never>?
    private var again = false
    /// Set when a conversation was hidden, shown again, merged, split or forgotten. The day's rows count only
    /// the conversations the day counts, so they read again even when no stop or place link moved.
    private var conversationsMoved = false

    init(database: RecapDatabase, settings: AccountSettings = .standard,
         name: (@MainActor (Double, Double) async -> PlaceNameAnswer?)? = nil,
         // Apple's geocoder throttles background apps: name places only in the foreground.
         canName isForeground: @escaping @MainActor () -> Bool = { UIApplication.shared.applicationState == .active }) {
        let mayName: @MainActor () -> Bool = { isForeground() && !settings.bool(forKey: "processing.onDeviceOnly") }
        self.database = database; canName = mayName
        self.name = name ?? { latitude, longitude in
            await PlaceBusinessLookup.name(latitude: latitude, longitude: longitude, canContinue: mayName)
        }
    }

    /// Refresh on new place evidence, new conversations and every return to the foreground.
    func start() {
        guard observers.isEmpty else { return }
        for notification in [BoundaryPlaceEvidence.didChange, UIApplication.didBecomeActiveNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: notification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { _ = self?.refresh() }
            })
        }
        observers.append(NotificationCenter.default.addObserver(forName: ProviderSettings.didChange, object: nil, queue: .main) { [weak self] note in
            guard note.userInfo?["change"] as? String == "onDeviceOnly" else { return }
            MainActor.assumeIsolated {
                guard let self, self.canName() else { return }
                self.refresh()
            }
        })
        // Every conversation edit (Not a conversation, Separate, Combine, undo) posts didDrain; a Forget posts its own.
        for notification in [TranscriptsModel.didDrain, ProcessingForget.didCommit] {
            observers.append(NotificationCenter.default.addObserver(forName: notification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { _ = self?.conversationsChanged() }
            })
        }
        refresh()
    }

    /// Conversations changed: refresh, and tell open pages to read again whatever the refresh finds.
    @discardableResult
    func conversationsChanged() -> Task<Void, Never> {
        conversationsMoved = true
        return refresh()
    }

    /// Coalesces: a request while one runs runs once more afterwards.
    @discardableResult
    func refresh() -> Task<Void, Never> {
        if let running { again = true; return running }
        let task = Task { [weak self] in
            guard let self else { return }
            repeat {
                self.again = false
                await self.run()
            } while self.again
            self.running = nil
        }
        running = task
        return task
    }

    private func run() async {
        let database = database
        let now = BoundaryPlaceEvidence.milliseconds(Date())
        let moved = conversationsMoved
        conversationsMoved = false
        let changed = (try? await Task.detached(priority: .utility) {
            try database.queue.write { try PlaceStore.refresh($0, now: now) }
        }.value) ?? false
        var named = false
        if canName() {
            let unnamed = (try? await Task.detached(priority: .utility) { try database.queue.read { try PlaceStore.unnamed($0) } }.value) ?? []
            for place in unnamed {
                guard canName(), let answer = await name(place.latitude, place.longitude) else { break }
                try? await Task.detached(priority: .utility) {
                    try database.queue.write { db in
                        switch answer {
                        case .found(let found): try PlaceStore.setMapName(db, place: place.id, name: found)
                        case PlaceNameAnswer.none: try PlaceStore.setMapName(db, place: place.id, name: nil)
                        case .failed: try PlaceStore.lookupFailed(db, place: place.id)
                        }
                    }
                }.value
                if case .found = answer { named = true }
            }
        }
        if changed || named || moved { announce() }
    }

    private func announce() {
        revision += 1
        NotificationCenter.default.post(name: PlaceStore.didChange, object: nil)
    }

    // MARK: Settings

    func saved() async -> [PlaceStore.Saved] {
        let database = database
        return (try? await Task.detached { try database.queue.read { try PlaceStore.saved($0) } }.value) ?? []
    }
    func rename(_ place: Int64, to name: String) async throws {
        let database = database
        try await Task.detached { try database.queue.write { try PlaceStore.rename($0, place: place, to: name) } }.value
        announce()
    }
    func delete(_ place: Int64) async throws {
        let database = database
        try await Task.detached { try database.queue.write { try PlaceStore.delete($0, place: place) } }.value
        announce()
    }
    func forgetAll() async throws {
        let database = database
        try await Task.detached { try database.queue.write { try PlaceStore.forgetAll($0) } }.value
        announce()
    }

    // MARK: Pages

    func day(_ day: String, timeZone: TimeZone = .current) async -> [PlaceStore.DayStop] {
        let database = database
        let now = BoundaryPlaceEvidence.milliseconds(Date())
        return (try? await Task.detached(priority: .userInitiated) {
            try database.queue.read { try PlaceStore.day($0, day: day, now: now, timeZone: timeZone) }
        }.value) ?? []
    }
    func conversation(_ id: Int64) async -> PlaceStore.ConversationPlace? {
        let database = database
        let now = BoundaryPlaceEvidence.milliseconds(Date())
        return (try? await Task.detached(priority: .userInitiated) {
            try database.queue.read { try PlaceStore.conversation($0, id: id, now: now) }
        }.value)
    }
    /// CTX2: the one stop a conversation spent part of its time at, when no stop covers most of it.
    func partialVisit(_ id: Int64) async -> PlaceStore.ConversationPlace? {
        let database = database
        let now = BoundaryPlaceEvidence.milliseconds(Date())
        return (try? await Task.detached(priority: .userInitiated) {
            try database.queue.read { try PlaceStore.partialVisit($0, id: id, now: now) }
        }.value)
    }
}
