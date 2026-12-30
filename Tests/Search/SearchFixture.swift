import XCTest
import GRDB
@testable import Recap

/// A database, a store, a builder that closes every conversation at once (coverage nil, `now` far in the
/// future) and helpers to write chunks in REAL seconds the way transcription does. Copies the shape of the
/// builder tests' private fixture.
final class SearchFixture {
    /// A real epoch magnitude in milliseconds, so REAL seconds and rounding behave as they do on a phone.
    static let base: Int64 = 1_780_000_000_000
    let database: RecapDatabase
    let store: ProcessingStore
    let builder: ConversationBuilder
    var search: KeywordSearch { KeywordSearch(database: database) }

    init(database: RecapDatabase? = nil) throws {
        let opened = try database ?? RecapDatabase(path: ":memory:")
        self.database = opened
        store = ProcessingStore(database: opened, calendar: { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(secondsFromGMT: 0)!; return c }(),
                                now: { 9_000_000_000_000 }, makeUID: { UUID().uuidString.lowercased() })
        builder = ConversationBuilder(store: store, coverage: { _ in nil }, now: { 9_000_000_000_000 },
                                      settings: { ConversationBuilder.JobSettings(provider: "xai", model: "grok-4.7", effort: "low") })
    }
    /// Milliseconds at `seconds` after the base.
    static func t(_ seconds: Double) -> Int64 { base + Int64((seconds * 1000).rounded()) }
    func t(_ seconds: Double) -> Int64 { Self.t(seconds) }

    @discardableResult
    func chunk(_ text: String, _ start: Int64, _ end: Int64? = nil, segment: Int64 = 1, announce: Bool = true) throws -> Int64 {
        let end = end ?? start + 5_000
        return try database.queue.write { db in try insertChunk(db, text, start, end, segment: segment, announce: announce) }
    }
    @discardableResult
    func insertChunk(_ db: Database, _ text: String, _ start: Int64, _ end: Int64, segment: Int64, announce: Bool, importID: Int64? = nil) throws -> Int64 {
        try db.execute(sql: "INSERT OR IGNORE INTO segment(id,start_time,uid,import_id) VALUES(?,?,?,?)",
                       arguments: [segment, 0.0, String(format: "00000000-0000-0000-0000-%012ld", Int(segment)), importID])
        try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(?,?,?,?,'fixture')",
                       arguments: [segment, Double(start) / 1000, Double(end) / 1000, text])
        let id = db.lastInsertedRowID
        if announce {
            try db.execute(sql: "INSERT INTO transcript_change(segment_id,kind,start_time,end_time,words_changed,created_at) VALUES(?,'added',?,?,1,?)", arguments: [segment, start, end, start])
        }
        return id
    }
    @discardableResult
    func importLane(uid: String, state: String = "ready", recordedAt: Int64, duration: Int64 = 0, timeKnown: Bool = true) throws -> Int64 {
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO outside_import(uid,kind,door,recorded_at,time_source,time_known,duration_ms,state,created_at) VALUES(?, 'audio','picker',?,'metadata',?,?,?,0)",
                           arguments: [uid, recordedAt, timeKnown ? 1 : 0, duration, state])
            return db.lastInsertedRowID
        }
    }
    func importChunk(_ text: String, _ start: Int64, _ end: Int64? = nil, importID: Int64, segment: Int64) throws {
        try database.queue.write { db in _ = try insertChunk(db, text, start, end ?? start + 5_000, segment: segment, announce: false, importID: importID) }
    }
    func drain() throws { try builder.drain() }
    func summary(_ conversation: Int64, body: String) throws {
        try database.queue.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(1,'extract','x',0,'xai','fixture',1,1,'cloud',1)")
            try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation',?,?,0,1)", arguments: [String(conversation), body])
        }
    }
    func place(_ conversation: Int64, name: String?) throws {
        try database.queue.write { db in
            try db.execute(sql: "INSERT INTO place(name,lat,lon,created_at) VALUES(?,0,0,0)", arguments: [name])
            try db.execute(sql: "UPDATE conversation SET place_id=? WHERE id=?", arguments: [db.lastInsertedRowID, conversation])
        }
    }
    func conversationIDs() throws -> [Int64] {
        try database.queue.read { try Int64.fetchAll($0, sql: "SELECT id FROM conversation WHERE state!='merged' ORDER BY start_time,id") }
    }
}

/// Thread-safe call log for the model's `run` seam.
final class CallLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func add(_ item: String) { lock.lock(); items.append(item); lock.unlock() }
    var values: [String] { lock.lock(); defer { lock.unlock() }; return items }
}

/// Seeded generator, so a fuzz failure replays.
struct SeededRandom {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &+ 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
    mutating func below(_ n: Int) -> Int { Int(next() % UInt64(n)) }
}
