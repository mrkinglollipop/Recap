import Foundation
import CryptoKit
import GRDB

/// Appended registry entries use ASK-R's persisted receipt and the same confirmation card.
enum AskLocalAction: String, CaseIterable {
    case createFile = "save_file", renameFile = "rename_file", deleteFile = "delete_file", placeImport = "place_import"
    var button: String { switch self { case .createFile: return "Create file"; case .renameFile: return "Rename"; case .deleteFile: return "Delete file"; case .placeImport: return "Add locally" } }
    var icon: String { self == .placeImport ? "square.and.arrow.down" : "doc" }
    var definition: ProviderToolDefinition {
        let fields: [String], description: String
        switch self {
        case .createFile:
            fields = ["title", "kind", "content", "filename", "encoding"]
            description = "Propose a local file: document (markdown), sheet (CSV), chart (JSON), diagram (Mermaid), file (bytes). encoding text or base64; filename required for file. Nothing is created until Create file is tapped. No export or send."
        case .renameFile:
            fields = ["file_uid", "title"]; description = "Propose renaming a generated local file. Read the file first. Nothing changes until Rename is tapped."
        case .deleteFile:
            fields = ["file_uid"]; description = "Propose deleting a generated local file. Bytes and spec are retained for 24-hour undo. Nothing changes until Delete file is tapped."
        case .placeImport:
            fields = ["attachment_id", "time", "duplicate"]
            description = "Propose local placement of an owner-selected attached audio/transcript file or pasted transcript. attachment_id must be an attachment uid from this thread, never a path or model-generated text. time is local YYYY-MM-DD'T'HH:mm or unknown; for untimed text it is the end, otherwise the start. duplicate is refuse or add_again; use add_again only when the owner explicitly requests another copy. No transcription or cloud processing. Nothing imports until Add locally is tapped."
        }
        return .init(name: rawValue, description: description, parameters: .object([
            "type": .string("object"), "properties": .object(Dictionary(uniqueKeysWithValues: fields.map { ($0, .object(["type": .string("string")])) })),
            "required": .array(fields.map(ProviderJSON.string)), "additionalProperties": .bool(false)]))
    }
}

struct AskLocalPlan: Codable {
    struct File: Codable {
        var kind: String, title: String, spec: String, format: String, filename: String
        var bytes: Data?
        var sources: [AskStore.Anchor]
    }
    var before: String
    var after: String
    var file: File?
    var fileUID: String?
    var fingerprint: String?
    var priorTitle: String?
    var priorRenamedAt: Int64?
    var attachmentID: String?
    var attachmentHash: String?
    var attachmentName: String?
    var attachmentMIME: String?
    var importUID: String?
    var importKind: String?
    var confirmedTime: Int64?
    var timeKnown = true
    var duplicate = false
    var plannedAt: Int64
    var undoUntil: Int64?
    var encoded: String { get throws { String(decoding: try JSONEncoder().encode(self), as: UTF8.self) } }
    static func decode(_ action: AskAction) throws -> Self { try JSONDecoder().decode(Self.self, from: Data(action.target.utf8)) }
}

struct AskLocalActions {
    let database: RecapDatabase
    var repository: TranscriptRepository? = nil
    var temporaryRoot: URL = FileManager.default.temporaryDirectory
    var timeZone: TimeZone = .autoupdatingCurrent
    var now: () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
    static let undoMilliseconds: Int64 = 86_400_000
    private static let gate = NSRecursiveLock()
    private static var active: Set<String> = []
    static func migrate(_ db: Database) throws {
        // Append to ASK-R's table rather than changing its shipped migration or other slices' entries.
        let sql = try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE name='ask_action' AND type='table'")!
        let body = String(sql[sql.firstIndex(of: "(")!...]).replacingOccurrences(of: "'combine_conversations'", with: "'combine_conversations','save_file','rename_file','delete_file','place_import'")
        try db.execute(sql: "CREATE TABLE aska8_action " + body)
        try db.execute(sql: "INSERT INTO aska8_action SELECT * FROM ask_action; DROP TABLE ask_action; ALTER TABLE aska8_action RENAME TO ask_action; CREATE INDEX ask_action_exchange ON ask_action(exchange_id)")
        for (suffix, action) in [("i", "INSERT"), ("u", "UPDATE"), ("d", "DELETE")] {
            try db.execute(sql: "CREATE TRIGGER ask_action_seq_\(suffix) AFTER \(action) ON ask_action BEGIN UPDATE change_seq SET value=value+1 WHERE id=1; END")
        }
        try db.execute(sql: "ALTER TABLE made_item ADD COLUMN retained_until INTEGER; ALTER TABLE outside_import ADD COLUMN local_only INTEGER NOT NULL DEFAULT 0 CHECK(local_only IN (0,1))")
    }
    static func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    private func selected(_ db: Database, id: String, exchangeID: Int64) throws -> AskAttachment {
        guard let row = try Row.fetchOne(db, sql: "SELECT a.* FROM ask_attachment a JOIN ask_exchange e ON e.id=a.exchange_id WHERE a.uid=? AND e.thread_id=(SELECT thread_id FROM ask_exchange WHERE id=?)", arguments: [id, exchangeID]) else { throw AskRecapError.reason("Select an import file or paste a transcript in Ask first.") }
        return .init(id: row["uid"], name: row["name"], mimeType: row["mime_type"], bytes: row["bytes"])
    }
    private func text(_ attachment: AskAttachment) throws -> ParsedTranscript? {
        let ext = URL(fileURLWithPath: attachment.name).pathExtension.lowercased()
        guard attachment.mimeType.lowercased().hasPrefix("text/") || ["txt", "md", "vtt", "srt"].contains(ext) else { return nil }
        if attachment.name == "Pasted transcript.txt" {
            guard let value = String(data: attachment.bytes, encoding: .utf8) else { throw AskStore.StoreError.invalidInput }
            return try TranscriptParser.parse(pastedText: value, timeZone: timeZone)
        }
        return try TranscriptParser.parse(fileData: attachment.bytes, fileExtension: ext, timeZone: timeZone)
    }
    private func withSession<T>(_ attachment: AskAttachment, _ body: (OutsideFileSession) throws -> T) throws -> T {
        let folder = temporaryRoot.appendingPathComponent("aska8-input").appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let name = URL(fileURLWithPath: attachment.name).lastPathComponent
        guard !name.isEmpty, name != ".", name != ".." else { throw AskStore.StoreError.invalidInput }
        let url = folder.appendingPathComponent(name)
        try attachment.bytes.write(to: url, options: .atomic)
        try OutsideAudioPlacement.protect(url)
        let session = OutsideFileAccess().session(url)
        defer { session.close() }
        return try body(session)
    }
    func proposeFile(_ file: AskLocalPlan.File, exchangeID: Int64, exchangeUID: String, inputs: [AskContextInput] = []) throws -> String {
        var file = file
        file.title = String(file.title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(AskStore.titleLimit))
        guard let kind = AskStore.MadeKind(rawValue: file.kind), !file.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw AskStore.StoreError.invalidInput }
        if kind == .file {
            guard file.bytes != nil, !file.filename.isEmpty, file.filename == URL(fileURLWithPath: file.filename).lastPathComponent, ![".", ".."].contains(file.filename) else { throw AskStore.StoreError.invalidInput }
        } else { _ = try MadeSpec.decode(kind: kind, spec: file.spec, specVersion: 2) }
        return try database.queue.write { db in
            let plan = AskLocalPlan(before: "No file", after: "Create “\(file.title)” · \(file.format.uppercased()) · \(file.bytes?.count ?? file.spec.utf8.count) bytes · Local only", file: file, plannedAt: now())
            let uid = try insert(db, kind: .createFile, title: file.title, plan: plan, exchangeID: exchangeID, exchangeUID: exchangeUID)
            try AskService.persistContextInputs(db, exchangeID: exchangeID, inputs: inputs)
            return uid
        }
    }
    func propose(_ kind: AskLocalAction, arguments: [String: String], exchangeID: Int64, exchangeUID: String) throws -> String {
        if kind == .placeImport {
            let attachment = try database.queue.read { try selected($0, id: arguments["attachment_id"] ?? "", exchangeID: exchangeID) }
            guard ["refuse", "add_again"].contains(arguments["duplicate"] ?? "") else { throw AskStore.StoreError.invalidInput }
            let parsed = try text(attachment), at = now(), known = arguments["time"] != "unknown"
            let confirmed: Int64
            if known {
                guard let date = AskActionStore.date(arguments["time"] ?? "", timeZone: timeZone) else { throw AskActionError.badArguments }
                confirmed = Int64(date.timeIntervalSince1970 * 1000)
            } else { confirmed = at - (parsed?.timing == .given ? parsed!.spanMs : 0) }
            var plan = AskLocalPlan(before: "Not in Imports", after: "", attachmentID: attachment.id, attachmentHash: Self.hash(attachment.bytes), attachmentName: attachment.name, attachmentMIME: attachment.mimeType,
                importUID: UUID().uuidString.lowercased(), importKind: parsed == nil ? "audio" : "text", confirmedTime: confirmed, timeKnown: known, duplicate: arguments["duplicate"] == "add_again", plannedAt: at)
            let duration: Int64
            if let parsed { duration = parsed.timing == .given ? parsed.spanMs : 0 }
            else { duration = try withSession(attachment) { Int64(try OutsideAudioReader.probe($0, now: Date(timeIntervalSince1970: Double(at)/1000)).duration * 1000) } }
            guard confirmed >= Int64(ImportTimeEvidence.earliest.timeIntervalSince1970 * 1000), !known || confirmed + duration <= at else { throw OutsideImportError.future }
            let timing = known ? Date(timeIntervalSince1970: Double(confirmed)/1000).formatted(date: .abbreviated, time: .shortened) + (parsed?.timing == .estimated ? " (text ends here)" : " (starts here)") : "Time unknown"
            plan.after = "Add \(attachment.name) · \(attachment.bytes.count) bytes · \(timing)" + (plan.duplicate ? " · Add another copy" : " · Refuse duplicates") + " · Local only; nothing is transcribed or recapped until you start it in Imports"
            return try database.queue.write { db in
                _ = try selected(db, id: attachment.id, exchangeID: exchangeID)
                let copies = try Int.fetchOne(db, sql: "SELECT count(*) FROM outside_import WHERE content_hash=? AND state IN ('converting','ready')", arguments: [plan.attachmentHash]) ?? 0
                if !plan.duplicate, copies > 0 { throw AskRecapError.reason("This input is already imported. Ask to add another copy only if you want one.") }
                if copies > 0 { plan.before = "\(copies) matching import(s) already in Imports" }
                return try insert(db, kind: kind, title: attachment.name, plan: plan, exchangeID: exchangeID, exchangeUID: exchangeUID)
            }
        }
        guard kind == .renameFile || kind == .deleteFile else { throw AskStore.StoreError.invalidInput }
        return try database.queue.write { db in
            let uid = arguments["file_uid"] ?? "", store = AskStore(database: database)
            guard let item = try store.madeItem(db, uid: uid) else { throw AskStore.StoreError.notFound }
            let title = (arguments["title"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if kind == .renameFile { guard !title.isEmpty, title.count <= AskStore.titleLimit, title != item.title else { throw AskStore.StoreError.invalidInput } }
            let plan = AskLocalPlan(before: item.title + " · " + item.format.uppercased(), after: kind == .renameFile ? "Rename to “\(title)” · Same contents" : "Remove from Files · Bytes kept for 24-hour undo", fileUID: uid, fingerprint: try store.fileFingerprint(db, uid: uid), priorTitle: item.title, priorRenamedAt: item.renamedAt, attachmentName: kind == .renameFile ? title : nil, plannedAt: now())
            return try insert(db, kind: kind, title: item.title, plan: plan, exchangeID: exchangeID, exchangeUID: exchangeUID)
        }
    }
    private func insert(_ db: Database, kind: AskLocalAction, title: String, plan: AskLocalPlan, exchangeID: Int64, exchangeUID: String) throws -> String {
        guard try Bool.fetchOne(db, sql: "SELECT 1 FROM ask_exchange WHERE id=? AND uid=? AND state='asking'", arguments: [exchangeID, exchangeUID]) == true else { throw AskStore.StoreError.notFound }
        let uid = UUID().uuidString.lowercased()
        try db.execute(sql: "INSERT INTO ask_action(uid,exchange_id,kind,title,target,detail) VALUES(?,?,?,?,?,?)", arguments: [uid, exchangeID, kind.rawValue, title, try plan.encoded, "Before: \(plan.before)\nAfter: \(plan.after)"])
        return uid
    }
    private func save(_ db: Database, _ uid: String, plan: AskLocalPlan, state: String, detail: String) throws {
        try db.execute(sql: "UPDATE ask_action SET target=?,state=?,detail=? WHERE uid=?", arguments: [try plan.encoded, state, detail, uid])
    }
    func apply(uid: String, control: ImportControl = ImportControl()) throws {
        Self.gate.lock(); defer { Self.gate.unlock() }
        Self.active.insert(uid); defer { Self.active.remove(uid) }
        var importWork: (AskAction, AskLocalPlan, AskAttachment)?
        try database.queue.write { db in
            guard let action = try AskAction.fetchOne(db, sql: "SELECT * FROM ask_action WHERE uid=? AND state='proposed'", arguments: [uid]), let kind = AskLocalAction(rawValue: action.kind) else { return }
            var plan = try AskLocalPlan.decode(action)
            try control.check()
            let store = AskStore(database: database)
            plan.undoUntil = now() + Self.undoMilliseconds
            if kind == .placeImport {
                guard repository != nil else { throw AskRecapError.reason("Imports storage is unavailable.") }
                let attachment = try selected(db, id: plan.attachmentID ?? "", exchangeID: action.exchangeID)
                guard Self.hash(attachment.bytes) == plan.attachmentHash, attachment.name == plan.attachmentName, attachment.mimeType == plan.attachmentMIME else { throw AskRecapError.reason("The selected input changed. Select it and ask again.") }
                if !plan.duplicate, try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM outside_import WHERE content_hash=? AND state IN ('converting','ready'))", arguments: [plan.attachmentHash]) == true { throw AskRecapError.reason("This input was imported after the plan. Nothing added.") }
                try save(db, uid, plan: plan, state: "running", detail: "Adding locally")
                importWork = (action, plan, attachment); return
            }
            if kind == .createFile {
                guard let file = plan.file, let madeKind = AskStore.MadeKind(rawValue: file.kind) else { throw AskStore.StoreError.invalidInput }
                for source in file.sources {
                    guard source.startTime < Int64.max else { throw AskStore.StoreError.invalidInput }
                    let sourceEnd = max(source.endTime, source.startTime + 1)
                    guard try Bool.fetchOne(db, sql: """
                        SELECT EXISTS(SELECT 1 FROM segment WHERE id=?)
                          AND NOT EXISTS(SELECT 1 FROM forgotten_range
                            WHERE segment_id=? AND start_time<? AND ?<end_time)
                        """, arguments: [source.segmentID, source.segmentID, sourceEnd, source.startTime]) == true else {
                        throw AskRecapError.reason("A cited part of this file was forgotten. Ask to create it again from the remaining transcript.")
                    }
                }
                plan.fileUID = try store.addMadeItem(db, exchangeID: action.exchangeID, exchangeUID: try String.fetchOne(db, sql: "SELECT uid FROM ask_exchange WHERE id=?", arguments: [action.exchangeID])!, kind: madeKind, title: file.title, spec: file.spec, specVersion: 2, sources: file.sources, format: file.format, filename: file.filename, content: file.bytes)
                // The confirmed file can outlive an interrupted or cleared exchange.
                // Keep its recorded inputs on the file as well as the original citations.
                try db.execute(sql: """
                    INSERT INTO made_item_input(made_item_id,start_time,end_time,segment_id,person_id,topic_id)
                    SELECT m.id,i.start_time,i.end_time,i.segment_id,i.person_id,i.topic_id
                    FROM made_item m JOIN ask_exchange_input i ON i.exchange_id=m.exchange_id
                    JOIN ask_exchange e ON e.id=m.exchange_id
                    WHERE m.uid=? AND e.hosted=0 AND i.kind='context'
                    """, arguments: [plan.fileUID])
                plan.file = nil
            } else {
                guard let fileUID = plan.fileUID, try store.fileFingerprint(db, uid: fileUID) == plan.fingerprint else { throw AskRecapError.reason("This file changed or vanished. Nothing changed; ask again.") }
                if kind == .renameFile { _ = try store.rename(db, uid: fileUID, title: plan.attachmentName!) }
                else { try store.retainFile(db, uid: fileUID, until: plan.undoUntil!) }
            }
            plan.fingerprint = try store.fileFingerprint(db, uid: plan.fileUID!)
            try save(db, uid, plan: plan, state: "added", detail: "Before: \(plan.before)\nAfter: \(plan.after)\nDone · Undo available for 24 hours")
        }
        guard let (action, original, attachment) = importWork, let repository else { return }
        var plan = original
        do {
            let date = Date(timeIntervalSince1970: Double(plan.plannedAt)/1000)
            if let parsed = try text(attachment) {
                _ = try ImportStore(repository: repository, now: { date }).commitText(parsed, confirmedTime: Date(timeIntervalSince1970: Double(plan.confirmedTime!)/1000), door: attachment.name == "Pasted transcript.txt" ? "paste" : "picker", contentHash: plan.attachmentHash!, bytes: attachment.bytes.count, timeKnown: plan.timeKnown, allowDuplicate: plan.duplicate, control: control, placementUID: plan.importUID, localOnly: true)
            } else {
                try withSession(attachment) { session in
                    let probe = try OutsideAudioReader.probe(session, now: date)
                    _ = try OutsideAudioPlacement(repository: repository, temporaryRoot: temporaryRoot, now: { date }).add(session: session, probe: probe, hash: plan.attachmentHash!, evidence: plan.timeKnown ? .init(start: Date(timeIntervalSince1970: Double(plan.confirmedTime!)/1000), source: "owner") : nil, control: control, allowDuplicate: plan.duplicate, placementUID: plan.importUID, localOnly: true)
                }
            }
            try database.queue.write { db in
                plan.fingerprint = try ImportStore(repository: repository).placementFingerprint(db, uid: plan.importUID!)
                try save(db, uid, plan: plan, state: "added", detail: "Before: \(plan.before)\nAfter: \(plan.after)\nAdded locally · Undo available for 24 hours")
            }
        } catch {
            // Audio's rename is a durable boundary. Recovery completes it; never offer a second apply.
            if error is PlacedImportNeedsRecovery { return }
            try database.queue.write { try save($0, action.uid, plan: plan, state: "failed", detail: error.localizedDescription) }
            throw error
        }
    }
    func canUndo(_ action: AskAction) -> Bool {
        action.state == "added" && ((try? AskLocalPlan.decode(action).undoUntil) ?? 0) > now()
    }
    func undo(uid: String) throws {
        Self.gate.lock(); defer { Self.gate.unlock() }
        guard let action = try AskActionStore(database: database).action(uid: uid), action.state == "added" else { return }
        guard canUndo(action) else { throw AskRecapError.reason("The 24-hour undo window has expired.") }
        let plan = try AskLocalPlan.decode(action)
        if action.kind == AskLocalAction.placeImport.rawValue {
            guard let repository, let importUID = plan.importUID else { throw AskStore.StoreError.notFound }
            try ImportStore(repository: repository).undoPlacement(uid: importUID, fingerprint: plan.fingerprint, temporaryRoot: temporaryRoot) { db in
                try save(db, uid, plan: plan, state: "undone", detail: "Undone · Selected source bytes kept")
            }
        } else {
            try database.queue.write { db in
                let store = AskStore(database: database)
                guard let fileUID = plan.fileUID, try store.fileFingerprint(db, uid: fileUID) == plan.fingerprint else { throw AskRecapError.reason("This file changed or vanished since the action. Undo refused; your newer changes were kept.") }
                switch AskLocalAction(rawValue: action.kind) {
                case .createFile: try store.retainFile(db, uid: fileUID, until: now() + Self.undoMilliseconds)
                case .renameFile: try store.restoreFileName(db, uid: fileUID, title: plan.priorTitle!, renamedAt: plan.priorRenamedAt)
                case .deleteFile: try store.restoreRetainedFile(db, uid: fileUID)
                default: return
                }
                try save(db, uid, plan: plan, state: "undone", detail: "Undone · Prior file state restored")
            }
        }
    }
    /// Launch recovery is called once, before this coordinator can apply. It resolves claimed import
    /// receipts using the domain placement's existing crash recovery, never repeats a placement.
    func recoverImports() throws {
        Self.gate.lock(); defer { Self.gate.unlock() }
        guard let repository else { return }
        guard try database.queue.read({ try Bool.fetchOne($0, sql: "SELECT EXISTS(SELECT 1 FROM ask_action WHERE kind='place_import' AND state='running')") }) == true else { return }
        _ = try OutsideAudioPlacement(repository: repository, temporaryRoot: temporaryRoot).recover()
        try database.queue.write { db in
            for action in try AskAction.fetchAll(db, sql: "SELECT * FROM ask_action WHERE kind='place_import' AND state='running'") where !Self.active.contains(action.uid) {
                var plan = try AskLocalPlan.decode(action)
                let state = try String.fetchOne(db, sql: "SELECT state FROM outside_import WHERE uid=?", arguments: [plan.importUID])
                if state == "ready" {
                    plan.fingerprint = try ImportStore(repository: repository).placementFingerprint(db, uid: plan.importUID!)
                    try save(db, action.uid, plan: plan, state: "added", detail: "Before: \(plan.before)\nAfter: \(plan.after)\nAdded locally · Recovered after relaunch")
                } else if state == "converting" { continue }
                else { try save(db, action.uid, plan: plan, state: "failed", detail: "Import interrupted. Nothing was added; select the input and ask again.") }
            }
        }
    }
    func expireFiles() throws { try AskStore(database: database).expireRetainedFiles(at: now()) }
}
