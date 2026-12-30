import Foundation
import GRDB

/// WR1: cache the library voice clusters `assignPendingClusters` reads for the diarization pass. A full read
/// fetches up to 32 voiceprints per cluster and scans every turn of clusters marked "Mixed voices".
///
/// The cache is loaded once, then follows every write to `speaker_turn`, whoever makes it (a batch, a tag, a merge, a
/// Forget, an Undo): it watches the table's row changes as a transaction observer and, the next time it is read, reads
/// again only the clusters the changed turns were in or are in now. A cluster's state depends only on its own turns, so
/// the result is exactly what a full read would return, bit for bit (`SpeakerStore.clusterPart` sums a centroid in the
/// full read's order). It starts over with a full read when a write happened on another connection
/// (`PRAGMA data_version`), when changes were made outside SQLite's row hooks (`Database.notifyChanges`, a Restore),
/// after a rolled-back transaction it was read in, and when so many turns changed that one full read is cheaper.
///
/// It is used only where it is active: `SpeakerStore.commit(segmentID:...)`, the diarization pass's batch write, sets
/// it for the length of its transaction. Every other caller reads the database as before.
final class VoiceClusterCache: TransactionObserver {
    /// More changed turns than this and one full read is cheaper than reading their clusters one by one.
    static let fullReadAbove = 2_000

    /// The cache `assignPendingClusters` reads on this thread, while a pass's commit runs.
    static var active: VoiceClusterCache? {
        get { Thread.current.threadDictionary[key] as? VoiceClusterCache }
        set { Thread.current.threadDictionary[key] = newValue }
    }
    private static let key = "recap.wr1.voiceClusters"
    /// Runs `body` with `self` as the active cache on this thread.
    func activate<T>(_ body: () throws -> T) rethrows -> T {
        let previous = Self.active
        Self.active = self
        defer { Self.active = previous }
        return try body()
    }

    /// The clusters as `SpeakerStore.loadClusters` reads them, as of the last `sync`.
    private(set) var clusters: [Int64: SpeakerStore.ClusterState] = [:]
    /// The clusters marked "Mixed voices" as a whole (`SpeakerStore.wholeMixedClusters`), as of the last `sync`.
    private(set) var wholeMixed = Set<Int64>()
    /// How many times `sync` read everything, and how many single clusters it read since (tests and the report).
    private(set) var fullReads = 0
    private(set) var clusterReads = 0

    private var loaded = false
    private var dataVersion = 0
    /// Each cluster's turns its state comes from (its newest 32 voice prints and every named turn), and the reverse.
    private var members: [Int64: Set<Int64>] = [:]
    private var clusterOf: [Int64: Int64] = [:]
    /// The turns that mark a cluster "Mixed voices" as a whole, and the reverse.
    private var markers: [Int64: Set<Int64>] = [:]
    private var markerOf: [Int64: Int64] = [:]
    /// Turns changed in committed transactions since the last `sync`, and in the transaction under way.
    private var changed = Set<Int64>()
    private var pending = Set<Int64>()
    /// `sync` ran in the transaction under way: if it rolls back, what it read may be gone.
    private var readInTransaction = false

    /// Brings the cache up to date with the database as `db` sees it now, inside the caller's transaction.
    func sync(_ db: Database) throws {
        if db.isInsideTransaction { readInTransaction = true }
        let version = try Int.fetchOne(db, sql: "PRAGMA data_version") ?? 0
        let turns = changed.union(pending)
        changed = []; pending = []
        if !loaded || version != dataVersion || turns.count > Self.fullReadAbove {
            try readAll(db)
        } else if !turns.isEmpty {
            var affected = Set<Int64>()
            for turn in turns {
                if let cluster = clusterOf[turn] { affected.insert(cluster) }
                if let cluster = markerOf[turn] { affected.insert(cluster) }
            }
            let ids = Array(turns)
            for start in stride(from: 0, to: ids.count, by: 500) {
                let chunk = Array(ids[start..<min(start + 500, ids.count)])
                let now = try Int64.fetchAll(db, sql: """
                    SELECT voice_cluster FROM speaker_turn WHERE voice_cluster IS NOT NULL AND id IN (\(chunk.map { _ in "?" }.joined(separator: ",")))
                    """, arguments: StatementArguments(chunk))
                affected.formUnion(now)
            }
            for cluster in affected.sorted() { try read(db, cluster: cluster) }
        }
        dataVersion = version
    }

    private func readAll(_ db: Database) throws {
        let parts = try SpeakerStore.clusterParts(db)
        clusters = parts.states
        members = parts.members
        clusterOf = [:]
        for (cluster, turns) in members { for turn in turns { clusterOf[turn] = cluster } }
        markers = [:]; markerOf = [:]
        for row in try Row.fetchAll(db, sql: "SELECT id,voice_cluster FROM speaker_turn WHERE \(Self.markerCondition)") {
            let turn: Int64 = row["id"], cluster: Int64 = row["voice_cluster"]
            markers[cluster, default: []].insert(turn)
            markerOf[turn] = cluster
        }
        wholeMixed = Set(markers.keys)
        loaded = true
        fullReads += 1
    }

    /// One cluster read again: whether it is marked mixed as a whole, then its state.
    private func read(_ db: Database, cluster: Int64) throws {
        for turn in markers.removeValue(forKey: cluster) ?? [] where markerOf[turn] == cluster { markerOf[turn] = nil }
        let marked = try Set(Int64.fetchAll(db, sql: "SELECT id FROM speaker_turn WHERE voice_cluster=? AND \(Self.markerCondition)", arguments: [cluster]))
        if marked.isEmpty { wholeMixed.remove(cluster) } else {
            wholeMixed.insert(cluster)
            markers[cluster] = marked
            for turn in marked { markerOf[turn] = cluster }
        }
        for turn in members.removeValue(forKey: cluster) ?? [] where clusterOf[turn] == cluster { clusterOf[turn] = nil }
        if let part = try SpeakerStore.clusterPart(db, cluster: cluster, wholeMixed: !marked.isEmpty) {
            clusters[cluster] = part.state
            members[cluster] = part.members
            for turn in part.members { clusterOf[turn] = cluster }
        } else {
            clusters[cluster] = nil
        }
        clusterReads += 1
    }
    /// `SpeakerStore.wholeMixedClustersSQL`'s condition, for one turn.
    private static let markerCondition = """
        mixed_clip=1 AND voice_cluster IS NOT NULL AND mixed_original IS NOT NULL AND instr(mixed_original, CAST('"wholeCluster":true' AS BLOB))>0
        """

    private func forget() {
        loaded = false
        clusters = [:]; members = [:]; clusterOf = [:]; markers = [:]; markerOf = [:]; wholeMixed = []
        changed = []; pending = []
    }

    // MARK: TransactionObserver

    /// Every statement that can change `speaker_turn`, also while nothing is loaded: GRDB decides from this whether a
    /// table-wide DELETE must run row by row so that it is seen.
    func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool { eventKind.tableName == "speaker_turn" }
    func databaseDidChange(with event: DatabaseEvent) {
        guard loaded else { return }
        pending.insert(event.rowID)
    }
    /// A change SQLite's row hooks did not report (`Database.notifyChanges`, as a Restore into this database does).
    func databaseDidChange() { forget() }
    func databaseDidCommit(_ db: Database) {
        changed.formUnion(pending)
        pending = []
        readInTransaction = false
        if changed.count > Self.fullReadAbove { forget() }
    }
    func databaseDidRollback(_ db: Database) {
        if readInTransaction { forget() } else { changed.formUnion(pending); pending = [] }
        readInTransaction = false
    }
}
