import Foundation
import GRDB
import XCTest
@testable import Recap

final class OwnModelRunMigrationTests: XCTestCase {
    private static let cutoff = "pendant-rest-tail"
    private static let expectedRunTables: Set<String> = [
        "conversation", "person", "thread", "item",
        "conversation_person", "conversation_thread", "summary"
    ]
    private static let expectedCustodyIndexes: Set<String> = [
        "segment_custody_legacy_uid", "custody_pending_journal_forget",
        "server_forget_outbox_by_segment", "hosted_audio_copy_by_segment",
        "hosted_audio_forget_by_segment"
    ]

    private struct RunReference: Equatable {
        let table: String
        let column: String
        let to: String?
        let onUpdate: String
        let onDelete: String
        let match: String
    }

    private struct ColumnSnapshot: Equatable {
        let cid: Int
        let name: String
        let type: String
        let notNull: Int
        let defaultValue: String?
        let pk: Int
    }

    private struct SchemaSnapshot {
        let tableSQL: [String: String]
        let columns: [String: [ColumnSnapshot]]
        let foreignKeys: [String: [[DatabaseValue]]]
        let indexes: [String: String]
        let triggers: [String: String]
    }

    private struct DataSnapshot {
        let columns: [String: [String]]
        let rows: [String: [[DatabaseValue]]]
        let migrationIDs: [String]
    }

    private func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("own-model-run-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    func testUpgradeKeepsExistingRunAndRecapAndCanRecordOwnModelRuns() throws {
        let root = try temporaryRoot()
        let path = root.appendingPathComponent("fixture.sqlite").path
        let old = try RecapDatabase(path: path, stopAfter: Self.cutoff)
        try old.queue.write { db in
            try db.execute(sql: """
                INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at)
                VALUES(1,'extract','1',1,'anthropic','fixture',1,1,'cloud',1);
                INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation','1','{}',1,1);
                """)
        }
        try old.queue.close()
        let current = try RecapDatabase(path: path)
        try current.queue.write { db in
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT provider FROM summary JOIN run ON run.id=summary.run_id"), "anthropic")
            try db.execute(sql: """
                INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at)
                VALUES(2,'extract','2',1,'own_model','own-model:fixture',1,1,'cloud',2);
                """)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM run WHERE provider='own_model'"), 1)
            XCTAssertTrue(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").isEmpty)
        }
    }

    /// Build 20262206.17 archived source 7d68edaefcc794f3c05bafe5dce3f4ef5feef623,
    /// whose last registered migration is pendant-rest-tail. Fill run and every table
    /// with a foreign key to run, then prove the rebuild through all later migrations.
    func testBuild17FilledLibraryMigrationPreservesRunAndEveryReference() throws {
        let root = try temporaryRoot()
        let path = root.appendingPathComponent("build17.sqlite").path
        var preSchema: SchemaSnapshot?
        var preData: DataSnapshot?
        let old = try RecapDatabase(path: path, stopAfter: Self.cutoff)
        try old.queue.write { db in
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid DESC LIMIT 1"), Self.cutoff)
            try seedLibrary(db, conversations: 6, linesPerConversation: 6)
            let refs = try runReferences(db)
            XCTAssertEqual(Set(refs.keys), Self.expectedRunTables)
            let info = try tableColumnInfo(db)
            for (table, references) in refs {
                XCTAssertEqual(Set(references.map(\.column)), table == "item" ? ["run_id", "last_seen_run_id"] : ["run_id"], table)
                XCTAssertTrue(references.allSatisfy { $0.onDelete == "NO ACTION" }, "Unexpected run delete action on \(table)")
                for reference in references {
                    let nonnull = try Int.fetchOne(db, sql: "SELECT count(*) FROM \(table) WHERE \(reference.column) IS NOT NULL")!
                    XCTAssertGreaterThan(nonnull, 0, "\(table).\(reference.column) needs a non-null reference")
                    let notNull = (info[table]?.first { $0.name == reference.column }?.notNull ?? false)
                    let nulls = try Int.fetchOne(db, sql: "SELECT count(*) FROM \(table) WHERE \(reference.column) IS NULL")!
                    if notNull { XCTAssertEqual(nulls, 0, table) } else { XCTAssertGreaterThan(nulls, 0, "\(table).\(reference.column) needs a null case") }
                }
            }
            preSchema = try schemaSnapshot(db)
            preData = try dataSnapshot(db)
        }
        try old.queue.close()

        let upgraded = try RecapDatabase(path: path)
        var afterFirstSchema: SchemaSnapshot?
        var afterFirstData: DataSnapshot?
        try upgraded.queue.write { db in
            let postSchema = try schemaSnapshot(db)
            let postData = try dataSnapshot(db)
            let schema = try XCTUnwrap(preSchema)
            XCTAssertEqual(Set(postSchema.tableSQL.keys), Set(schema.tableSQL.keys))
            XCTAssertEqual(Set(postSchema.indexes.keys).subtracting(schema.indexes.keys), Self.expectedCustodyIndexes)
            XCTAssertEqual(Set(schema.indexes.keys).subtracting(postSchema.indexes.keys), [])
            for (name, sql) in schema.indexes { XCTAssertEqual(postSchema.indexes[name], sql, name) }
            XCTAssertEqual(postSchema.triggers, schema.triggers)
            for (table, sql) in schema.tableSQL {
                switch table {
                case "run":
                    XCTAssertEqual(normalizedRunSQL(postSchema.tableSQL[table]!, ownModel: true), normalizedRunSQL(sql, ownModel: false))
                    XCTAssertEqual(postSchema.columns[table], schema.columns[table])
                case "ask_exchange":
                    let before = try XCTUnwrap(schema.columns[table])
                    let after = try XCTUnwrap(postSchema.columns[table])
                    XCTAssertEqual(Array(after.prefix(before.count)), before)
                    let added = Array(after.dropFirst(before.count))
                    XCTAssertEqual(added.map(\.name), ["hosted", "own_model_selection"])
                    XCTAssertEqual(added.map(\.type), ["INTEGER", "TEXT"])
                    XCTAssertEqual(added.map(\.notNull), [1, 0])
                    XCTAssertEqual(added.map(\.defaultValue), ["0", nil])
                    XCTAssertEqual(added.map(\.pk), [0, 0])
                case "segment":
                    let before = try XCTUnwrap(schema.columns[table])
                    let after = try XCTUnwrap(postSchema.columns[table])
                    XCTAssertEqual(Array(after.prefix(before.count)), before)
                    let added = Array(after.dropFirst(before.count))
                    XCTAssertEqual(added.map(\.name), ["custody_legacy_uid"])
                    XCTAssertEqual(added.map(\.type), ["TEXT"])
                    XCTAssertEqual(added.map(\.notNull), [0])
                    XCTAssertEqual(added.map(\.defaultValue), [nil])
                    XCTAssertEqual(added.map(\.pk), [0])
                default:
                    XCTAssertEqual(postSchema.tableSQL[table], sql, table)
                    XCTAssertEqual(postSchema.columns[table], schema.columns[table], table)
                }
            }
            for table in schema.foreignKeys.keys {
                XCTAssertEqual(postSchema.foreignKeys[table], schema.foreignKeys[table], "foreign keys changed on \(table)")
            }
            XCTAssertTrue(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").isEmpty)
            let before = try XCTUnwrap(preData)
            XCTAssertEqual(postData.migrationIDs.prefix(before.migrationIDs.count).map { $0 }, before.migrationIDs)
            XCTAssertGreaterThan(postData.migrationIDs.count, before.migrationIDs.count)
            XCTAssertNil(try String.fetchOne(db, sql: "SELECT provider FROM run WHERE provider='own_model'"), "no existing rows become own_model")
            for (table, columns) in before.columns {
                XCTAssertEqual(try dumpRows(db, table, columns: columns), before.rows[table], "rows changed in \(table)")
            }
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM run WHERE provider IN ('xai','openrouter','anthropic','apple_fm','qwen_mlx','journal','openai','google')"), 8)
            try db.execute(sql: "INSERT INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(999,'extract','synthetic',0,'own_model','own-model:synthetic',1,1,'device',1)")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM run WHERE provider='own_model'"), 1)
            afterFirstSchema = try schemaSnapshot(db)
            afterFirstData = try dataSnapshot(db)
        }
        try upgraded.queue.close()

        var secondStatements: [String] = []
        let reopened = try RecapDatabase(path: path, onStatement: { secondStatements.append($0) })
        try reopened.queue.read { db in
            let secondSchema = try schemaSnapshot(db)
            let firstSchema = try XCTUnwrap(afterFirstSchema)
            XCTAssertEqual(secondSchema.tableSQL, firstSchema.tableSQL)
            XCTAssertEqual(secondSchema.columns, firstSchema.columns)
            XCTAssertEqual(secondSchema.foreignKeys, firstSchema.foreignKeys)
            XCTAssertEqual(secondSchema.indexes, firstSchema.indexes)
            XCTAssertEqual(secondSchema.triggers, firstSchema.triggers)
            let secondData = try dataSnapshot(db)
            let firstData = try XCTUnwrap(afterFirstData)
            XCTAssertEqual(secondData.migrationIDs, firstData.migrationIDs)
            for (table, columns) in firstData.columns {
                XCTAssertEqual(try dumpRows(db, table, columns: columns), firstData.rows[table], table)
            }
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM run"), 9)
            XCTAssertTrue(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").isEmpty)
        }
        XCTAssertEqual(secondStatements.filter { $0.uppercased().contains("INSERT INTO grdb_migrations") }.count, 0)
        try reopened.queue.close()
    }

    /// A .17 library with an unrelated legacy orphan (audio_offload with no segment) must
    /// upgrade without losing rows or links, keep the orphan, and open unchanged a second time.
    func testBuild17UpgradeToleratesUnrelatedLegacyOrphanAndKeepsRowsAndLinks() throws {
        let root = try temporaryRoot()
        let path = root.appendingPathComponent("build17-orphan.sqlite").path
        let old = try RecapDatabase(path: path, stopAfter: Self.cutoff)
        let expected = try old.queue.write { db in
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid DESC LIMIT 1"), Self.cutoff)
            try seedLibrary(db, conversations: 4, linesPerConversation: 2)
            return try dataSnapshot(db)
        }
        try old.queue.close()

        var configuration = Configuration()
        configuration.foreignKeysEnabled = false
        let damaged = try DatabaseQueue(path: path, configuration: configuration)
        try damaged.write { db in
            try db.execute(sql: "INSERT INTO audio_offload(segment_id,audio_path,sha256,freed_at) VALUES(99999,'legacy-missing','',0)")
        }
        try damaged.close()
        try assertDamagedUpgrade(path, expected: expected)
    }

    /// A real ArchiveRestore of a .17 snapshot carrying the same legacy orphan migrates the
    /// staged copy before cutover, keeps every linked run row, and leaves the orphan in place.
    @MainActor
    func testBuild17ArchiveRestoreWithLegacyOrphanMigratesBeforeCutover() async throws {
        let f = try ArchiveRestoreTests.Fixture()
        defer { f.close() }
        let root = try temporaryRoot()
        let build17 = root.appendingPathComponent("build17-restore-source.sqlite").path
        let snapshot = root.appendingPathComponent("build17-restore-snapshot.sqlite")
        let old = try RecapDatabase(path: build17, stopAfter: Self.cutoff)
        let before = try old.ownModelSyncWrite { db -> DataSnapshot in
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid DESC LIMIT 1"), Self.cutoff)
            try seedLibrary(db, conversations: 4, linesPerConversation: 2)
            try db.execute(sql: """
                INSERT INTO profile(id,uid,display_name,color,created_at,account_id,account_key_id,account_key_check,key_id,audio_store,archive_state_a4,writer_lost_at)
                VALUES(1,?,'Mark','Cyan',0,'account',?,?,?,'icloud','old-phone-state',9)
                """, arguments: [f.master.profileID, f.key.keyID, f.master.keyCheck, f.key.ordinal])
            return try dataSnapshot(db)
        }
        var configuration = Configuration()
        configuration.foreignKeysEnabled = false
        let damaged = try DatabaseQueue(path: build17, configuration: configuration)
        try damaged.ownModelSyncWrite { db in
            try db.execute(sql: "INSERT INTO audio_offload(segment_id,audio_path,sha256,freed_at) VALUES(99999,'legacy-missing','',0)")
        }
        try damaged.close()
        // The real backup writes a standalone SQLite file, not a WAL-mode copy that
        // would need sidecars when Restore first checks it on a read-only connection.
        try old.backup(to: snapshot)
        try old.queue.close()

        let compressed = snapshot.appendingPathExtension("lzfse")
        try ArchiveFiles.compress(snapshot, to: compressed)
        let name = "db/2026/11/20261112T000000Z-snapshot-schedule-a7.rcdb"
        f.remote.objects[name] = try ArchiveCrypto.seal(Data(contentsOf: compressed), objectKey: name, masterKey: f.master)

        await f.restore()
        guard f.driver.phase == .readyToReopen, FileManager.default.fileExists(atPath: f.driver.staged.path) else {
            return XCTFail("restore did not stage the snapshot: \(f.driver.failure ?? "unknown failure")")
        }
        XCTAssertEqual(try f.live.ownModelSyncRead { try Int.fetchOne($0, sql: "SELECT count(*) FROM profile") }, 0,
                       "the snapshot must finish migrating while staged, before cutover")

        var inspection = Configuration(); inspection.readonly = true
        let staged = try DatabaseQueue(path: f.driver.staged.path, configuration: inspection)
        try staged.ownModelSyncRead { db in try assertRestoredRunGraph(db, expected: before) }
        try staged.close()

        try f.live.queue.close()
        XCTAssertTrue(try ArchiveRestoreCutover.apply(root: f.root, session: f.session, now: 1_800_000_000_000))
        let restored = try RecapDatabase(path: f.root.appendingPathComponent("recap.sqlite").path)
        defer { try? restored.queue.close() }
        try restored.ownModelSyncRead { db in try assertRestoredRunGraph(db, expected: before) }
    }

    /// The scoped check used by own-model-run-provider tolerates violations that already existed
    /// before its rebuild, but rejects any violation that appeared during it.
    func testOwnModelMigrationRejectsNewForeignKeyViolationsButToleratesExistingOnes() throws {
        let root = try temporaryRoot()
        let path = root.appendingPathComponent("violations.sqlite").path
        var configuration = Configuration()
        configuration.foreignKeysEnabled = false
        let db = try DatabaseQueue(path: path, configuration: configuration)
        try db.write { db in
            try db.execute(sql: """
                CREATE TABLE parent(id INTEGER PRIMARY KEY);
                CREATE TABLE child(id INTEGER PRIMARY KEY, parent_id INTEGER REFERENCES parent(id));
                INSERT INTO parent(id) VALUES(1);
                INSERT INTO child(id,parent_id) VALUES(1,999);
                """)
            let existing = try RecapDatabase.foreignKeyViolations(db)
            XCTAssertEqual(existing.count, 1)
            XCTAssertNoThrow(try RecapDatabase.checkNoNewForeignKeyViolations(db, since: existing))
            try db.execute(sql: "INSERT INTO child(id,parent_id) VALUES(2,1000)")
            XCTAssertThrowsError(try RecapDatabase.checkNoNewForeignKeyViolations(db, since: existing)) { error in
                guard let error = error as? DatabaseError else { return XCTFail("Expected DatabaseError, got \(error)") }
                XCTAssertEqual(error.resultCode, .SQLITE_CONSTRAINT)
                XCTAssertTrue(String(describing: error).contains("child -> parent"), String(describing: error))
            }
        }
        try db.close()
    }

    private func assertDamagedUpgrade(_ path: String, expected: DataSnapshot) throws {
        var afterFirstSchema: SchemaSnapshot?
        var afterFirstData: DataSnapshot?
        let upgraded = try RecapDatabase(path: path)
        try upgraded.queue.read { db in
            try assertRestoredRunGraph(db, expected: expected)
            afterFirstSchema = try schemaSnapshot(db)
            afterFirstData = try dataSnapshot(db)
        }
        try upgraded.queue.close()

        var secondStatements: [String] = []
        let reopened = try RecapDatabase(path: path, onStatement: { secondStatements.append($0) })
        try reopened.queue.read { db in
            let secondSchema = try schemaSnapshot(db)
            let firstSchema = try XCTUnwrap(afterFirstSchema)
            XCTAssertEqual(secondSchema.tableSQL, firstSchema.tableSQL)
            XCTAssertEqual(secondSchema.columns, firstSchema.columns)
            XCTAssertEqual(secondSchema.foreignKeys, firstSchema.foreignKeys)
            XCTAssertEqual(secondSchema.indexes, firstSchema.indexes)
            XCTAssertEqual(secondSchema.triggers, firstSchema.triggers)
            let secondData = try dataSnapshot(db)
            let firstData = try XCTUnwrap(afterFirstData)
            XCTAssertEqual(secondData.migrationIDs, firstData.migrationIDs)
            for (table, columns) in firstData.columns {
                XCTAssertEqual(try dumpRows(db, table, columns: columns), firstData.rows[table], table)
            }
            let violations = try Row.fetchAll(db, sql: "PRAGMA foreign_key_check")
            XCTAssertEqual(violations.count, 1)
            let violation = try XCTUnwrap(violations.first)
            XCTAssertEqual(violation["table"] as String, "audio_offload")
            XCTAssertEqual(try Int.fetchAll(db, sql: "SELECT segment_id FROM audio_offload"), [99999])
        }
        XCTAssertEqual(secondStatements.filter { $0.uppercased().contains("INSERT INTO grdb_migrations") }.count, 0)
        try reopened.queue.close()
    }

    private func assertRestoredRunGraph(_ db: Database, expected: DataSnapshot) throws {
        let schema = try schemaSnapshot(db)
        XCTAssertTrue(schema.tableSQL["run"]?.contains("'own_model'") == true)
        let after = try dataSnapshot(db)
        for table in Self.expectedRunTables.union(["run"]) {
            let columns = try XCTUnwrap(expected.columns[table])
            XCTAssertEqual(after.columns[table], columns, table)
            XCTAssertEqual(try dumpRows(db, table, columns: columns), expected.rows[table], "restore changed \(table)")
        }
        let violations = try Row.fetchAll(db, sql: "PRAGMA foreign_key_check")
        XCTAssertEqual(violations.count, 1)
        let violation = try XCTUnwrap(violations.first)
        XCTAssertEqual(violation["table"] as String, "audio_offload")
        XCTAssertEqual(violation["parent"] as String, "segment")
        XCTAssertEqual(try Int.fetchAll(db, sql: "SELECT segment_id FROM audio_offload"), [99999])
    }

    /// One-time large synthetic proof. Fixture creation is timed separately from the
    /// first migration open so the migration cost is visible on its own.
    func testBuild17LargeSyntheticLibraryMigrationOpenTiming() throws {
        let root = try temporaryRoot()
        let path = root.appendingPathComponent("build17-large.sqlite").path
        let setupStart = Date()
        let old = try RecapDatabase(path: path, stopAfter: Self.cutoff)
        try old.queue.write { db in
            try seedLibrary(db, conversations: 3_000, linesPerConversation: 100)
        }
        let setupSeconds = Date().timeIntervalSince(setupStart)
        let countsBefore = try old.queue.read { try tableCounts($0) }
        try old.queue.close()
        let beforeSize = (try FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value ?? 0

        let openStart = Date()
        let upgraded = try RecapDatabase(path: path)
        let openSeconds = Date().timeIntervalSince(openStart)
        let countsAfter = try upgraded.queue.read { db in
            XCTAssertTrue(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").isEmpty)
            let schema = try schemaSnapshot(db)
            XCTAssertTrue(schema.tableSQL["run"]?.contains("'own_model'") == true)
            return try tableCounts(db)
        }
        XCTAssertEqual(countsAfter, countsBefore, "Large library row counts changed")
        let proof = "MIGRATION_PROOF build=20262206.17 source=7d68edaefcc794f3c05bafe5dce3f4ef5feef623 cutoff=\(Self.cutoff) conversations=3000 lines=300000 setup_s=\(String(format: "%.3f", setupSeconds)) first_open_s=\(String(format: "%.3f", openSeconds)) db_bytes=\(beforeSize)"
        print(proof)
        NSLog("%@", proof)
        try upgraded.queue.close()

        var secondStatements: [String] = []
        let secondStart = Date()
        let reopened = try RecapDatabase(path: path, onStatement: { secondStatements.append($0) })
        let secondSeconds = Date().timeIntervalSince(secondStart)
        try reopened.queue.read { db in
            let countsSecond = try tableCounts(db)
            XCTAssertEqual(countsSecond, countsBefore, "Second open changed row counts")
            let schema = try schemaSnapshot(db)
            XCTAssertTrue(schema.tableSQL["run"]?.contains("'own_model'") == true)
            XCTAssertTrue(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").isEmpty)
        }
        let secondProof = "MIGRATION_PROOF second_open_s=\(String(format: "%.3f", secondSeconds)) migration_statements=\(secondStatements.filter { $0.uppercased().contains("INSERT INTO grdb_migrations") }.count)"
        print(secondProof)
        NSLog("%@", secondProof)
        XCTAssertEqual(secondStatements.filter { $0.uppercased().contains("INSERT INTO grdb_migrations") }.count, 0)
        try reopened.queue.close()
    }

    private struct ColumnInfo {
        let name: String
        let notNull: Bool
    }

    private func runReferences(_ db: Database) throws -> [String: [RunReference]] {
        let tables = try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' AND name<>'grdb_migrations' AND name NOT LIKE 'transcript_fts%' ORDER BY name")
        var result: [String: [RunReference]] = [:]
        for table in tables {
            let rows = try Row.fetchAll(db, sql: "PRAGMA foreign_key_list(\(table))")
            let references = rows.compactMap { row -> RunReference? in
                guard (row["table"] as String?) == "run" else { return nil }
                return RunReference(table: table, column: row["from"] as String, to: row["to"] as String?,
                                    onUpdate: row["on_update"] as String, onDelete: row["on_delete"] as String, match: row["match"] as String)
            }
            if !references.isEmpty { result[table] = references }
        }
        return result
    }

    private func tableColumnInfo(_ db: Database) throws -> [String: [ColumnInfo]] {
        let tables = try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' AND name<>'grdb_migrations' AND name NOT LIKE 'transcript_fts%'")
        var result: [String: [ColumnInfo]] = [:]
        for table in tables {
            let rows = try Row.fetchAll(db, sql: "PRAGMA table_info(\(table))")
            result[table] = rows.map { ColumnInfo(name: $0["name"] as String, notNull: ($0["notnull"] as Int) == 1) }
        }
        return result
    }

    private func schemaSnapshot(_ db: Database) throws -> SchemaSnapshot {
        let tables = try Row.fetchAll(db, sql: "SELECT name,sql FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' AND name<>'grdb_migrations' AND name NOT LIKE 'transcript_fts%' ORDER BY name")
        var tableSQL: [String: String] = [:], columns: [String: [ColumnSnapshot]] = [:], foreignKeys: [String: [[DatabaseValue]]] = [:]
        for row in tables {
            let name: String = row["name"]
            tableSQL[name] = row["sql"]
            columns[name] = try Row.fetchAll(db, sql: "PRAGMA table_info(\(name))").map { info in
                ColumnSnapshot(cid: info["cid"] as Int, name: info["name"] as String, type: info["type"] as String,
                               notNull: info["notnull"] as Int, defaultValue: info["dflt_value"] as String?, pk: info["pk"] as Int)
            }
            foreignKeys[name] = try Row.fetchAll(db, sql: "PRAGMA foreign_key_list(\(name))").map { fk in
                ["id", "seq", "table", "from", "to", "on_update", "on_delete", "match"].map { fk[$0] as DatabaseValue }
            }
        }
        let indexes = try Row.fetchAll(db, sql: "SELECT name,sql FROM sqlite_master WHERE type='index' AND sql IS NOT NULL ORDER BY name")
        let triggers = try Row.fetchAll(db, sql: "SELECT name,sql FROM sqlite_master WHERE type='trigger' ORDER BY name")
        return SchemaSnapshot(tableSQL: tableSQL, columns: columns, foreignKeys: foreignKeys,
                              indexes: Dictionary(uniqueKeysWithValues: indexes.map { ($0["name"] as String, $0["sql"] as String) }),
                              triggers: Dictionary(uniqueKeysWithValues: triggers.map { ($0["name"] as String, $0["sql"] as String) }))
    }

    private func dataSnapshot(_ db: Database) throws -> DataSnapshot {
        let tables = try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' AND name<>'grdb_migrations' AND name NOT LIKE 'transcript_fts%' ORDER BY name")
        var columns: [String: [String]] = [:], rows: [String: [[DatabaseValue]]] = [:]
        for table in tables {
            let names = try db.columns(in: table).map(\.name)
            columns[table] = names
            rows[table] = try dumpRows(db, table, columns: names)
        }
        let migrations = try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid")
        return DataSnapshot(columns: columns, rows: rows, migrationIDs: migrations)
    }

    private func dumpRows(_ db: Database, _ table: String, columns: [String]) throws -> [[DatabaseValue]] {
        let rows = try Row.fetchAll(db, sql: "SELECT \(columns.joined(separator: ",")) FROM \(table) ORDER BY rowid")
        return rows.map { row in columns.map { row[$0] } }
    }

    private func tableCounts(_ db: Database) throws -> [String: Int] {
        let tables = try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' AND name<>'grdb_migrations' AND name NOT LIKE 'transcript_fts%' ORDER BY name")
        var result: [String: Int] = [:]
        for table in tables { result[table] = try Int.fetchOne(db, sql: "SELECT count(*) FROM \(table)")! }
        return result
    }

    private func normalizedRunSQL(_ sql: String, ownModel: Bool) -> String {
        var value = sql
        if value.hasPrefix("CREATE TABLE \"run\"") { value = "CREATE TABLE run" + String(value.dropFirst("CREATE TABLE \"run\"".count)) }
        if ownModel { value = value.replacingOccurrences(of: "'google','own_model'", with: "'google'") }
        return value
    }

    private func seedLibrary(_ db: Database, conversations: Int, linesPerConversation: Int) throws {
        let providers = ["xai", "openrouter", "anthropic", "apple_fm", "qwen_mlx", "journal", "openai", "google"]
        let kinds = ["extract", "day", "week", "journal_replay"]
        let origins = ["cloud", "device", "journal"]
        try db.execute(sql: "INSERT INTO job(id,job_key,generation,kind,target,input_rev,reason,route,provider,model,effort,prompt_version,schema_version,created_at,updated_at) VALUES(1,'synthetic-job','synthetic-generation','extract','1',0,'new','live','anthropic','fixture','medium',1,1,1,1)")
        for (index, provider) in providers.enumerated() {
            let id = index + 1
            try db.execute(sql: "INSERT INTO run(id,job_id,kind,target,input_rev,provider,model,prompt_version,schema_version,effort,origin,via_batch,applied,finished_at) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
                           arguments: [id, id == 1 ? 1 : nil, kinds[index % kinds.count], "synthetic-\(id)", index, provider, "synthetic-model-\(id)", index + 1, index + 2, index % 2 == 0 ? "medium" : "", origins[index % origins.count], index % 2, index % 3 == 0 ? 0 : 1, 1_000 + id])
        }
        let personRuns: [Int?] = [1, 2, nil, 8]
        let threadRuns: [Int?] = [3, 4, nil, 8]
        for index in 0..<4 {
            let id = 101 + index
            try db.execute(sql: "INSERT INTO person(id,name,aliases,is_self,owner_named,run_id,last_seen) VALUES(?,?,?,?,?,?,?)",
                           arguments: [id, "Synthetic Person \(id)", "[\"alias-\(id)\"]", index == 0 ? 1 : 0, index == 0 ? 1 : 0, personRuns[index], index % 2 == 0 ? nil : 50 + id])
            try db.execute(sql: "INSERT INTO thread(id,title,owner_named,run_id,last_seen) VALUES(?,?,?,?,?)",
                           arguments: [id, "Synthetic Thread \(id)", index == 0 ? 1 : 0, threadRuns[index], index % 2 == 0 ? 60 + id : nil])
        }
        for id in 1...conversations {
            let run: Int? = id % 5 == 0 ? nil : ((id - 1) % providers.count) + 1
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state,run_id) VALUES(?,?,?,?,?,?)",
                           arguments: [id, Int64(id) * 10_000, Int64(id) * 10_000 + 5_000, "2026-01-01", "closed", run])
            try db.execute(sql: "INSERT INTO segment(id,start_time,end_time) VALUES(?,?,?)",
                           arguments: [id, Double(id), Double(id) + 5.0])
        }
        try db.execute(sql: "INSERT INTO conversation_person(conversation_id,person_id,run_id,owner_added) SELECT id,101 + ((id - 1) % 4),1 + ((id - 1) % 8),CASE WHEN id % 2 = 0 THEN 1 ELSE 0 END FROM conversation")
        try db.execute(sql: "INSERT INTO conversation_thread(conversation_id,thread_id,run_id) SELECT id,101 + ((id + 2) % 4),1 + ((id + 3) % 8) FROM conversation")
        try db.execute(sql: """
            INSERT INTO item(uid,conversation_id,run_id,kind,text,evidence,direction,person_id,thread_id,due_date,confidence,owner_state,owner_at,last_seen_run_id)
            SELECT 'synthetic-item-' || c.id || '-' || x.n, c.id, 1 + ((c.id - 1 + x.n) % 8),
                   CASE x.n WHEN 0 THEN 'fact' ELSE 'promise' END, 'Synthetic item ' || c.id || '-' || x.n,
                   'Synthetic evidence ' || c.id || '-' || x.n, CASE x.n WHEN 0 THEN 'none' ELSE 'i_owe' END,
                   CASE WHEN c.id % 2 = 0 THEN NULL ELSE 101 + ((c.id - 1) % 4) END,
                   CASE WHEN c.id % 3 = 0 THEN NULL ELSE 101 + ((c.id - 1) % 4) END,
                   CASE x.n WHEN 0 THEN '' ELSE '2026-01-02' END, 'high',
                   CASE WHEN x.n = 0 THEN 'none' ELSE 'confirmed' END,
                   CASE WHEN x.n = 0 THEN NULL ELSE 1_700_000_000_000 END,
                   CASE WHEN c.id % 4 = 0 THEN NULL ELSE 1 + ((c.id + x.n + 1) % 8) END
            FROM conversation c JOIN (SELECT 0 n UNION ALL SELECT 1) x
            """)
        try db.execute(sql: """
            INSERT INTO summary(id,scope,scope_key,body,input_rev,run_id)
            SELECT id, 'conversation', CAST(id AS TEXT), '{"title":"Synthetic ' || id || '","gist":"Synthetic gist ' || id || '"}', id, 1 + ((id - 1) % 8)
            FROM conversation
            UNION ALL
            SELECT 100000, 'day', '2026-01-01', '{"title":"Synthetic day","gist":"Synthetic day gist"}', 0, 7
            UNION ALL
            SELECT 100001, 'week', '2026-W01', '{"title":"Synthetic week","gist":"Synthetic week gist"}', 0, 8
            """)
        let digits = "SELECT 0 n UNION ALL SELECT 1 UNION ALL SELECT 2 UNION ALL SELECT 3 UNION ALL SELECT 4 UNION ALL SELECT 5 UNION ALL SELECT 6 UNION ALL SELECT 7 UNION ALL SELECT 8 UNION ALL SELECT 9"
        let maxLines = conversations * linesPerConversation
        try db.execute(sql: """
            WITH d AS (\(digits)),
            nums AS (
              SELECT 1 + a.n + 10*b.n + 100*c.n + 1000*d.n + 10000*e.n + 100000*f.n AS n
              FROM d a, d b, d c, d d, d e, d f
              WHERE 1 + a.n + 10*b.n + 100*c.n + 1000*d.n + 10000*e.n + 100000*f.n <= \(maxLines)
            )
            INSERT INTO transcript_chunk(id,segment_id,start_time,end_time,text,engine,created_at)
            SELECT n, ((n - 1) / \(linesPerConversation)) + 1,
                   CAST((n - 1) / \(linesPerConversation) AS REAL) + 0.1,
                   CAST((n - 1) / \(linesPerConversation) AS REAL) + 0.5,
                   'Synthetic line ' || n, 'Apple', 1.0
            FROM nums
            """)
    }
}

private extension RecapDatabase {
    func ownModelSyncRead<T>(_ body: (Database) throws -> T) throws -> T { try queue.read(body) }
    func ownModelSyncWrite<T>(_ body: (Database) throws -> T) throws -> T { try queue.write(body) }
}

private extension DatabaseQueue {
    func ownModelSyncRead<T>(_ body: (Database) throws -> T) throws -> T { try read(body) }
    func ownModelSyncWrite<T>(_ body: (Database) throws -> T) throws -> T { try write(body) }
}
