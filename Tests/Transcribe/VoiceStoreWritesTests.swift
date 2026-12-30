import GRDB
import XCTest
@testable import Recap

/// WR1: only changed automatic samples are written, and diarization reuses library clusters between batches.
/// The result must match a full rebuild, including the same profiles, samples and "Voice N" labels.
final class VoiceStoreWritesTests: XCTestCase {
    private let minute: Int64 = 60_000
    private let hour: Int64 = 3_600_000

    private struct Fixture {
        let database: RecapDatabase
        let store: SpeakerStore
        let path: String
        func person(_ name: String, isSelf: Bool = false) throws -> Int64 {
            try database.queue.write { db in
                try db.execute(sql: "INSERT INTO person(name,owner_named,is_self) VALUES(?,1,?)", arguments: [name, isSelf])
                return db.lastInsertedRowID
            }
        }
        func segment() throws -> Int64 {
            try database.queue.write { db in
                try db.execute(sql: "INSERT INTO segment(start_time,audio_path) VALUES(0,?)", arguments: ["v/1000-\(UUID().uuidString).opuslog"])
                return db.lastInsertedRowID
            }
        }
        /// One batch: each voice speaks two 6 s turns, in order, at `loudness` (the first voice may be louder).
        @discardableResult
        func batch(at start: Int64, _ voices: [[Float]], loudest: Double? = nil, cached: Bool = true) throws -> [Int64] {
            let segment = try segment()
            var turns: [SpeakerStore.NewTurn] = []
            for round in 0..<2 {
                for (index, vector) in voices.enumerated() {
                    let at = start + Int64(round * voices.count + index) * 6_000
                    turns.append(SpeakerStore.NewTurn(start: at, end: at + 6_000, label: "S\(index + 1)", embedding: vector,
                                                      loudness: index == 0 ? (loudest ?? -20) : -20))
                }
            }
            let through = start + Int64(turns.count) * 6_000
            if cached {
                return try store.commit(segmentID: segment, batchStart: start, turns: turns, through: through, expectedForgetRevision: 0)
            }
            return try database.queue.write { db in
                try store.commit(db, segmentID: segment, batchStart: start, turns: turns, through: through, expectedForgetRevision: 0)
            }
        }
        func changeSeq(_ db: Database) throws -> Int64 { try Int64.fetchOne(db, sql: "SELECT value FROM change_seq WHERE id=1") ?? 0 }
    }
    private func makeFixture(tuning: SpeakerStore.Tuning = .init()) throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("db.sqlite").path
        let database = try RecapDatabase(path: path)
        return Fixture(database: database, store: SpeakerStore(database: database, tuning: tuning), path: path)
    }

    /// A voice: axis `axis`, plus a little seeded noise, so two of its turns sit near 0.9 and other voices near 0.
    private struct Voices {
        var state: UInt64
        mutating func next() -> Float {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Float(state >> 40) / Float(1 << 24) * 2 - 1
        }
        mutating func voice(_ axis: Int, blend: Int? = nil, noise: Float = 0.04) -> [Float] {
            var vector = (0..<256).map { _ in noise * next() }
            vector[axis] += blend == nil ? 1 : 0.8
            if let blend { vector[blend] += 0.6 }
            return vector
        }
    }

    // MARK: Automatic samples

    /// Every sample's content, without its row id or time: what a profile is made of.
    private func samples(_ db: Database) throws -> [String] {
        try Row.fetchAll(db, sql: """
            SELECT profile_id,turn_id,kind,hex(embedding) AS vector,weight,enrollment_id FROM voice_sample
            ORDER BY profile_id,kind,turn_id,weight,vector
            """).map { row in
            let turn: Int64? = row["turn_id"], enrollment: String? = row["enrollment_id"]
            return "\(row["profile_id"] as Int64)|\(turn ?? -1)|\(row["kind"] as String)|\(row["vector"] as String)|\(row["weight"] as Double)|\(enrollment ?? "")"
        }
    }
    private func centroids(_ db: Database, _ store: SpeakerStore) throws -> [Int64: [Float]] {
        Dictionary(uniqueKeysWithValues: try store.profiles(db).compactMap { profile in profile.centroid.map { (profile.id, $0) } })
    }

    /// The rebuild as it was before WR1: every match's sample deleted and inserted again, then the old `prune`.
    private func legacyRebuild(_ db: Database, _ store: SpeakerStore) throws {
        let tuning = store.tuning
        for profile in try store.profiles(db) {
            guard let person = profile.personID, profile.centroid != nil else { continue }
            let explicit = try Row.fetchAll(db, sql: SpeakerStore.eligibleSamplesSQL + " AND v.profile_id=? AND v.kind='tagged'", arguments: [profile.id]).count
            let recorded = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM voice_sample WHERE profile_id=? AND turn_id IS NULL AND kind<>'negative')", arguments: [profile.id]) ?? false
            let weight = explicit >= 3 || recorded ? 0.25 : 0.1
            let candidates = try Row.fetchAll(db, sql: """
                SELECT * FROM speaker_turn t WHERE person_id=? AND assignment='auto' AND confidence>=0.75 AND mixed_clip=0 AND training_blocked=0 AND suppressed_profile_id IS NULL
                  AND NOT EXISTS(SELECT 1 FROM voice_rejection r WHERE r.turn_id=t.id AND r.person_id=t.person_id)
                ORDER BY id DESC LIMIT ?
                """, arguments: [person, tuning.maxOwnerSamples]).map(SpeakerStore.Turn.init(row:))
            for turn in candidates { if let vector = turn.embedding {
                try db.execute(sql: "DELETE FROM voice_sample WHERE profile_id=? AND turn_id=? AND kind='owner_auto'", arguments: [profile.id, turn.id])
                try db.execute(sql: "INSERT INTO voice_sample(profile_id,turn_id,kind,embedding,weight,created_at) VALUES(?,?,'owner_auto',?,?,?)",
                               arguments: [profile.id, turn.id, VoiceMath.encode(vector), min(turn.seconds, 10) * weight, store.nowMilliseconds()])
            } }
            try db.execute(sql: """
                DELETE FROM voice_sample WHERE id IN (SELECT id FROM (
                  SELECT v.id, ROW_NUMBER() OVER (PARTITION BY t.segment_id,t.batch_start,t.batch_label ORDER BY (t.mixed_clip=0 AND t.training_blocked=0) DESC, t.end_time-t.start_time DESC, v.id DESC) AS rank
                  FROM voice_sample v JOIN speaker_turn t ON t.id=v.turn_id WHERE v.profile_id=? AND v.kind='tagged' AND v.enrollment_id IS NULL) WHERE rank>?)
                """, arguments: [profile.id, tuning.maxSamplesPerVoice])
            try db.execute(sql: "DELETE FROM voice_sample WHERE profile_id=? AND kind='owner_auto' AND id NOT IN (SELECT id FROM voice_sample WHERE profile_id=? AND kind='owner_auto' ORDER BY id DESC LIMIT ?)",
                           arguments: [profile.id, profile.id, tuning.maxOwnerSamples])
            try db.execute(sql: "DELETE FROM voice_sample WHERE profile_id=? AND kind<>'negative' AND enrollment_id IS NULL AND id NOT IN (SELECT id FROM voice_sample WHERE profile_id=? AND kind<>'negative' AND enrollment_id IS NULL ORDER BY kind='tagged' DESC, id DESC LIMIT ?)",
                           arguments: [profile.id, profile.id, tuning.maxSamples])
            try db.execute(sql: "DELETE FROM voice_sample WHERE profile_id=? AND kind='negative' AND id NOT IN (SELECT id FROM voice_sample WHERE profile_id=? AND kind='negative' ORDER BY id DESC LIMIT ?)",
                           arguments: [profile.id, profile.id, tuning.maxNegatives])
        }
    }

    private struct Writes { var legacy = 0; var new = 0 }
    /// From the database as it is: the old rewrite (rolled back) and the new rebuild (kept) leave the same samples and the
    /// same profiles; a second rebuild then writes nothing. Counts the sample rows each wrote, from `change_seq`.
    private func compareRebuilds(_ f: Fixture, _ writes: inout Writes, _ step: String) throws {
        try f.database.queue.write { db in
            var legacySamples: [String] = [], legacyCentroids: [Int64: [Float]] = [:]
            let start = try f.changeSeq(db)
            try db.inSavepoint {
                try legacyRebuild(db, f.store)
                legacySamples = try samples(db)
                legacyCentroids = try centroids(db, f.store)
                let end = try f.changeSeq(db)
                writes.legacy += Int(end - start)
                return .rollback
            }
            let before = try f.changeSeq(db)
            try f.store.rebuildAutomaticSamples(db)
            let after = try f.changeSeq(db)
            writes.new += Int(after - before)
            let newSamples = try samples(db)
            XCTAssertEqual(newSamples, legacySamples, "\(step): the same samples as the rewrite")
            let newCentroids = try centroids(db, f.store)
            XCTAssertEqual(Set(newCentroids.keys), Set(legacyCentroids.keys), step)
            for (profile, centroid) in newCentroids {
                let legacy = try XCTUnwrap(legacyCentroids[profile])
                XCTAssertEqual(centroid.count, legacy.count, step)
                for (a, b) in zip(centroid, legacy) { XCTAssertEqual(a, b, accuracy: 1e-6, "\(step): profile \(profile)") }
            }
            let changes = db.totalChangesCount
            try f.store.rebuildAutomaticSamples(db)
            XCTAssertEqual(db.totalChangesCount, changes, "\(step): a second rebuild with nothing new writes no row")
            let seq = try f.changeSeq(db)
            XCTAssertEqual(seq, after, "\(step): and bumps no change_seq")
        }
    }

    func testASecondRebuildWithNothingNewWritesNothing() throws {
        let f = try makeFixture()
        var voices = Voices(state: 7)
        let maya = try f.person("Maya"), dana = try f.person("Dana")
        let first = try f.batch(at: 0, [voices.voice(0), voices.voice(1)])
        try f.database.queue.write { db in
            try f.store.tag(db, turnIDs: [first[0], first[2]], as: maya)
            try f.store.tag(db, turnIDs: [first[1], first[3]], as: dana)
        }
        for index in 1...6 { try f.batch(at: Int64(index) * 2 * hour, [voices.voice(0), voices.voice(1)]) }
        let automatic = try f.database.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM voice_sample WHERE kind='owner_auto'") ?? 0 }
        XCTAssertEqual(automatic, 24, "two people, six batches, two automatic matches each a batch")

        try f.database.queue.write { db in
            // What the old rewrite wrote here, rolled back: every automatic sample deleted and inserted again.
            let start = try f.changeSeq(db)
            var legacy: Int64 = 0
            try db.inSavepoint {
                try legacyRebuild(db, f.store)
                legacy = try f.changeSeq(db) - start
                return .rollback
            }
            XCTAssertEqual(legacy, Int64(2 * automatic), "before: 48 sample rows written for nothing new")
            let changes = db.totalChangesCount, seq = try f.changeSeq(db)
            try f.store.rebuildAutomaticSamples(db)
            XCTAssertEqual(db.totalChangesCount, changes, "nothing new: no row written")
            let after = try f.changeSeq(db)
            XCTAssertEqual(after, seq, "and no change_seq bump for sync or the mirror")
        }
        // The kept rows keep their ids and times.
        try f.database.queue.write { db in
            let seq = try f.changeSeq(db)
            let rows = try Row.fetchAll(db, sql: "SELECT id,created_at FROM voice_sample WHERE kind='owner_auto' ORDER BY id")
            try f.store.rebuildAutomaticSamples(db)
            let same = try Row.fetchAll(db, sql: "SELECT id,created_at FROM voice_sample WHERE kind='owner_auto' ORDER BY id")
            XCTAssertEqual(same, rows, "the same rows, ids and times")
            let after = try f.changeSeq(db)
            XCTAssertEqual(after, seq)
        }
    }

    /// The old rewrite and the new rebuild, from the same database, through matches added and dropped, a third
    /// confirmation, a recorded sample, duplicates, and profiles over their limits.
    func testTheRebuildLeavesWhatTheRewriteLeft() throws {
        var tuning = SpeakerStore.Tuning()
        tuning.maxOwnerSamples = 6; tuning.maxSamples = 10; tuning.maxSamplesPerVoice = 2
        let f = try makeFixture(tuning: tuning)
        var voices = Voices(state: 11)
        _ = try f.person("Me", isSelf: true)
        let maya = try f.person("Maya"), dana = try f.person("Dana")
        var writes = Writes()
        // The owner is the loud voice of every batch, so owner learning adds samples on the same commits.
        let first = try f.batch(at: 0, [voices.voice(2), voices.voice(0), voices.voice(1)], loudest: -8)
        try f.database.queue.write { db in
            try f.store.tag(db, turnIDs: [first[1], first[4]], as: maya)
            try f.store.tag(db, turnIDs: [first[2], first[5]], as: dana)
        }
        try compareRebuilds(f, &writes, "after the tags")
        for index in 1...8 {
            try f.batch(at: Int64(index) * 2 * hour, [voices.voice(2), voices.voice(0), voices.voice(1)], loudest: -8)
            try compareRebuilds(f, &writes, "after batch \(index)")
        }
        // Some of Maya's matches fall under the sure line (a rematch moved them): their samples stay, no longer matched.
        try f.database.queue.write { db in
            try db.execute(sql: "UPDATE speaker_turn SET confidence=0.7 WHERE id IN (SELECT id FROM speaker_turn WHERE person_id=? AND assignment='auto' ORDER BY id DESC LIMIT 3)",
                           arguments: [maya])
        }
        try compareRebuilds(f, &writes, "matches dropped")
        try f.database.queue.write { db in
            try db.execute(sql: "UPDATE speaker_turn SET confidence=0.9 WHERE person_id=? AND assignment='auto' AND confidence=0.7", arguments: [maya])
        }
        try compareRebuilds(f, &writes, "matches back")
        // New automatic matches the rebuild has not seen yet.
        try f.database.queue.write { db in
            let segment = try Int64.fetchOne(db, sql: "SELECT MAX(id) FROM segment")!
            for index in 0..<3 {
                let at = 40 * hour + Int64(index) * minute
                try db.execute(sql: """
                    INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,embedding,loudness,person_id,assignment,confidence)
                    VALUES(?,?,?,?,'S9',?,-20,?,'auto',0.95)
                    """, arguments: [segment, at, at + 7_000, 40 * hour, VoiceMath.encode(VoiceMath.normalized(voices.voice(1))!), dana])
            }
        }
        try compareRebuilds(f, &writes, "new matches")
        // A duplicate automatic sample of one turn, at the owner-learning weight.
        try f.database.queue.write { db in
            try db.execute(sql: """
                INSERT INTO voice_sample(profile_id,turn_id,kind,embedding,weight,created_at)
                SELECT profile_id,turn_id,'owner_auto',embedding,weight*5,1 FROM voice_sample WHERE kind='owner_auto' ORDER BY id DESC LIMIT 2
                """)
        }
        try compareRebuilds(f, &writes, "duplicates")
        // More confirmed voices for Maya: the confirmed samples crowd the automatic ones out of `maxSamples`.
        for index in 0..<4 {
            let turns = try f.batch(at: (50 + Int64(index) * 2) * hour, [voices.voice(3), voices.voice(0)])
            try f.database.queue.write { db in try f.store.tag(db, turnIDs: [turns[1], turns[3]], as: maya) }
            try compareRebuilds(f, &writes, "confirmed \(index)")
        }
        // A recorded sample raises Dana's automatic weight.
        try f.database.queue.write { db in
            let profile = try f.store.ensureProfile(db, personID: dana)
            try db.execute(sql: "INSERT INTO voice_sample(profile_id,kind,embedding,weight,created_at,enrollment_id) VALUES(?,'tagged',?,40,1,'wr1-recorded')",
                           arguments: [profile, VoiceMath.encode(VoiceMath.normalized(voices.voice(1))!)])
        }
        try compareRebuilds(f, &writes, "recorded")
        print("WR1 rebuild sample writes on this fixture (\(writes.legacy) before, \(writes.new) after)")
        XCTAssertLessThan(writes.new * 4, writes.legacy, "the rebuild writes a small part of what the rewrite did")
    }

    // MARK: Voice clusters

    private func labels(_ f: Fixture) throws -> [String] {
        try f.database.queue.read { db in
            try Row.fetchAll(db, sql: "SELECT id,voice_cluster,person_id,assignment,mixed_clip FROM speaker_turn ORDER BY id").map { row in
                let cluster: Int64? = row["voice_cluster"], person: Int64? = row["person_id"]
                return "\(row["id"] as Int64):\(cluster ?? -1):\(person ?? -1):\(row["assignment"] as String):\(row["mixed_clip"] as Bool)"
            }
        }
    }
    /// The cache, brought up to date, holds exactly what a full read returns.
    private func assertCacheMatchesAFullRead(_ f: Fixture, _ step: String) throws {
        let cache = f.store.clusterCache()
        try f.database.queue.write { db in
            try cache.sync(db)
            let clusters = try f.store.loadClusters(db), mixed = try f.store.wholeMixedClusters(db)
            XCTAssertEqual(cache.clusters, clusters, "\(step): the cached clusters are a full read's, bit for bit")
            XCTAssertEqual(cache.wholeMixed, mixed, step)
        }
    }

    /// The same batches and edits on two libraries, one committing through the pass's cache and one reading every
    /// cluster each batch: every turn gets the same voice number, name and mixed mark.
    func testCachedClustersLabelLikeAFullReadEveryBatch() throws {
        let cached = try makeFixture(), plain = try makeFixture()
        for f in [cached, plain] {
            let isCached = f.path == cached.path
            var voices = Voices(state: 3)
            let maya = try f.person("Maya")
            var tagged = false, mixed = false
            for index in 0..<24 {
                // Six voices, two or three a batch, some batches close together (shared context), and a blend now and then.
                let pool = [voices.voice(0), voices.voice(1), voices.voice(2), voices.voice(3), voices.voice(4), voices.voice(5, blend: 0)]
                let picked = [pool[index % 6], pool[(index + 2) % 6]] + (index % 3 == 0 ? [pool[(index + 4) % 6]] : [])
                let at = Int64(index) * 2 * hour - (index % 2 == 1 ? 2 * hour - 10 * minute : 0)
                let ids = try f.batch(at: at, picked, cached: isCached)
                if isCached { try assertCacheMatchesAFullRead(f, "batch \(index)") }
                if index == 6 && !tagged {
                    // The owner names voice 0 as Maya: later audio of the voice carries the name, the cluster holds a person.
                    try f.database.queue.write { db in
                        let turn = try Int64.fetchOne(db, sql: "SELECT id FROM speaker_turn WHERE voice_cluster=(SELECT voice_cluster FROM speaker_turn WHERE id=?) ORDER BY id LIMIT 1",
                                                      arguments: [ids[0]])!
                        try f.store.tag(db, turnIDs: [turn], as: maya)
                        try f.store.rematch(db)
                    }
                    tagged = true
                }
                if index == 12 && !mixed {
                    // The owner marks a whole voice "Mixed voices": its later audio joins it and is marked mixed.
                    let cluster = try f.database.queue.read { try Int64.fetchOne($0, sql: "SELECT voice_cluster FROM speaker_turn WHERE id=?", arguments: [ids[1]]) }
                    let whole = try XCTUnwrap(cluster)
                    _ = try f.store.mixedVoices(cluster: whole)
                    mixed = true
                }
                if index == 16 {
                    // A Forget-like delete of an unnamed voice's turns.
                    try f.database.queue.write { db in
                        try db.execute(sql: "DELETE FROM speaker_turn WHERE id IN (SELECT id FROM speaker_turn WHERE person_id IS NULL AND mixed_clip=0 ORDER BY id LIMIT 3)")
                    }
                }
                if index == 20 {
                    // A write on another connection: the cache must not trust what it holds.
                    let other = try DatabaseQueue(path: f.path)
                    try other.write { db in
                        try db.execute(sql: "UPDATE speaker_turn SET voice_cluster=NULL WHERE id IN (SELECT id FROM speaker_turn WHERE person_id IS NULL AND mixed_clip=0 ORDER BY id DESC LIMIT 2)")
                    }
                    try other.close()
                    if isCached { XCTAssertEqual(f.store.clusterCache().fullReads, 1, "one full read for twenty batches and three edits") }
                }
            }
        }
        XCTAssertEqual(try labels(cached), try labels(plain), "the same voice numbers, names and mixed marks with and without the cache")
        let cache = cached.store.clusterCache()
        XCTAssertEqual(cache.fullReads, 2, "read again in full once, after the other connection's write")
        XCTAssertGreaterThan(cache.clusterReads, 0, "between full reads, only changed clusters are read")
        XCTAssertNil(plain.store.clusterCacheIfMade, "the library without the pass's commits never made one")
    }

    /// A transaction that read the cache and then rolled back leaves nothing of its writes in it.
    func testARolledBackTransactionTheCacheReadInIsReadAgain() throws {
        let f = try makeFixture()
        var voices = Voices(state: 5)
        let first = try f.batch(at: 0, [voices.voice(0), voices.voice(1)])
        try f.batch(at: 3 * hour, [voices.voice(0), voices.voice(2)])
        let cache = f.store.clusterCache()
        struct Abort: Error {}
        XCTAssertThrowsError(try f.database.queue.write { db in
            try cache.activate {
                try db.execute(sql: "UPDATE speaker_turn SET voice_cluster=99 WHERE id=?", arguments: [first[0]])
                try cache.sync(db)
                XCTAssertNotNil(cache.clusters[99], "inside the transaction the cache sees its write")
                throw Abort()
            }
        })
        try assertCacheMatchesAFullRead(f, "after the rollback")
        XCTAssertNil(cache.clusters[99])
    }
}
