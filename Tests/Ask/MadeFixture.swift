import XCTest
import GRDB
@testable import Recap

/// Shared fixture for the F3 tests: a temporary storage root and temporary directory, a real
/// `RecapDatabase`, and made items written through `AskStore.addMadeItem`. Times are UTC, the locale en_US.
final class MadeFixture {
    let root: URL
    let temporary: URL
    let database: RecapDatabase
    let store: AskStore
    private var uidCount = 0
    private let base: URL

    static let t1: Int64 = 1_793_718_900_000   // 2026-11-03 15:15:00 UTC
    static let t2: Int64 = 1_793_783_100_000   // 2026-11-04 09:05:00 UTC
    static let t3: Int64 = 1_793_904_000_000   // 2026-11-05 18:40:00 UTC (a time-unknown import)

    init(onDisk: Bool = false, onStatement: ((String) -> Void)? = nil) throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("madefixture-" + UUID().uuidString, isDirectory: true)
        root = base.appendingPathComponent("root", isDirectory: true)
        temporary = base.appendingPathComponent("tmp", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        database = try RecapDatabase(path: onDisk ? root.appendingPathComponent("recap.sqlite").path : ":memory:", onStatement: onStatement)
        var count = 0
        store = AskStore(database: database, now: { 5_000 }, makeUID: { count += 1; return "item-\(count)" })
        try seed()
    }
    deinit { try? database.queue.close(); try? FileManager.default.removeItem(at: base) }

    /// Two ordinary conversations with summary titles, and a time-unknown import with its lane conversation.
    private func seed() throws {
        try database.queue.write { db in
            try db.execute(sql: """
                INSERT INTO segment(id,start_time,uid) VALUES(1,1793718900,'seg-one'),(2,1793783100,'seg-two');
                INSERT INTO run(id,job_id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at)
                  VALUES(1,NULL,'extract','x',1,'apple_fm','fm',1,1,'device',0);
                INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(1,\(Self.t1 - 60_000),\(Self.t1 + 1_200_000),'2026-11-03','closed');
                INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(2,\(Self.t2 - 60_000),\(Self.t2 + 600_000),'2026-11-04','closed');
                INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation','1','{"title":"Deck planning","gist":"secret gist"}',1,1);
                INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation','2','{"title":"Footings review","gist":"x"}',1,1);
                """)
            // IM3 did not change outside_import's columns: these are the ones the `imports` migration made.
            try db.execute(sql: """
                INSERT INTO outside_import(id,uid,kind,door,recorded_at,time_source,time_known,state,created_at)
                  VALUES(1,'import-one','text','paste',\(Self.t3),'now',0,'ready',\(Self.t3));
                INSERT INTO segment(id,start_time,uid,import_id) VALUES(3,1793904000,'seg-three',1);
                INSERT INTO conversation(id,start_time,end_time,day,state,import_id) VALUES(3,\(Self.t3 - 60_000),\(Self.t3 + 60_000),'2026-11-05','closed',1);
                INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation','3','{"title":"Pasted site notes","gist":"x"}',1,1);
                """)
        }
    }

    /// The three anchors of the golden document: a1 in conversation 1, a2 in conversation 2, a3 in the import.
    var threeAnchors: [AskStore.Anchor] {
        [.init(segmentID: 1, startTime: Self.t1, endTime: Self.t1 + 5_000, quote: "QUOTE-ONE-MUST-NOT-APPEAR"),
         .init(segmentID: 2, startTime: Self.t2, endTime: Self.t2 + 5_000, quote: "QUOTE-TWO-MUST-NOT-APPEAR"),
         .init(segmentID: 3, startTime: Self.t3, endTime: Self.t3 + 5_000, quote: "QUOTE-THREE-MUST-NOT-APPEAR")]
    }
    /// Twelve anchors in conversation 1, one minute apart, so `a10` follows `a9`.
    var twelveAnchors: [AskStore.Anchor] {
        (0..<12).map { .init(segmentID: 1, startTime: Self.t1 + Int64($0) * 60_000, endTime: Self.t1 + Int64($0) * 60_000 + 1_000, quote: "q\($0)") }
    }

    @discardableResult
    func add(_ kind: AskStore.MadeKind, title: String = "Deck plan", spec: String, anchors: [AskStore.Anchor]? = nil) throws -> String {
        let anchors = anchors ?? [threeAnchors[0]]
        return try database.queue.write { db in
            let ids = try store.beginExchange(db, threadID: nil, question: "Make it", scope: .everything, scopeLabel: "")
            try store.finishExchange(db, exchangeID: ids.exchangeID, exchangeUID: ids.exchangeUID, answer: "ok", sources: [], engine: "cloud")
            return try store.addMadeItem(db, exchangeID: ids.exchangeID, exchangeUID: ids.exchangeUID, kind: kind, title: title, spec: spec, specVersion: 1, sources: anchors)
        }
    }

    static let simpleDocument = #"{"blocks":[{"sources":["a1"],"style":"paragraph","text":"Hello [a1]"}],"sources":["a1"]}"#
    static let simpleSheet = #"{"columns":[{"name":"Item","type":"text"},{"name":"Count","type":"number"}],"rows":[{"cells":[{"key":"","result":"","text":"Deck"},{"key":"Dan","result":"r1","text":"4"}],"sources":["a1"]}],"sources":["a1"]}"#
    static let simpleChart = #"{"series":[{"name":"Mentions","points":[{"key":"2026-11-03","result":"r1","x":"Nov 3","y":4},{"key":"2026-11-04","result":"r1","x":"Nov 4","y":7}]}],"sources":["a1"],"type":"bar","x_label":"Day","y_label":"Mentions"}"#
    static let simpleDiagram = #"{"lines":["flowchart LR","  A[Deck] --> B[Footings]"],"sources":["a1"]}"#

    /// A `MadeFiles` over this fixture. The default renderers fail, so a test that never draws a chart or a
    /// diagram cannot reach a web view by accident.
    func files(renderers: MadeRenderers? = nil, versions: MadeRendererVersions = .current, writer: MadeFileWriter? = nil,
               hook: @escaping (MadeFiles.Step) async -> Void = { _ in }) -> MadeFiles {
        let failing = MadeRenderers(chart: { _, _, _ in throw MadeFileError.couldNotMake }, diagram: { _, _, _ in throw MadeFileError.couldNotMake })
        return MadeFiles(root: root, temporaryDirectory: temporary, database: database, renderers: renderers ?? failing,
                         labeler: labeler, versions: versions, writer: writer ?? MadeFiles.defaultWriter, hook: hook)
    }
    var labeler: SourceLabeler {
        SourceLabeler(database: database, locale: Locale(identifier: "en_US"), timeZone: TimeZone(identifier: "UTC")!)
    }

    func folder(_ uid: String) -> URL { root.appendingPathComponent("made/\(uid)", isDirectory: true) }
    func names(_ uid: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder(uid).path)) ?? []).sorted()
    }
    func item(_ uid: String) throws -> AskStore.MadeItem { try XCTUnwrap(store.madeItem(uid: uid)) }
    func expectedName(_ uid: String, _ format: MadeFormat, version: Int = 1) throws -> String {
        let item = try item(uid)
        return MadeFiles.fileName(title: item.title, spec: item.spec, format: format, version: version)
    }
    func sweep(versions: MadeRendererVersions = .current) -> Bool {
        MadeSweep.sweep(root: root, temporaryDirectory: temporary, database: database, versions: versions)
    }
}

/// A one-shot gate a hook can wait on.
actor MadeGate {
    private var open = false
    private var reached = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var reachers: [CheckedContinuation<Void, Never>] = []
    func hold() async {
        reached = true
        for waiter in reachers { waiter.resume() }
        reachers = []
        if open { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func waitUntilReached() async {
        if reached { return }
        await withCheckedContinuation { reachers.append($0) }
    }
    func release() { open = true; for waiter in waiters { waiter.resume() }; waiters = [] }
}
