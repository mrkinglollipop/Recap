import Foundation
import GRDB

/// New MCP4 kinds register a handler here; delivery, receipts and ACK ordering stay shared.
@MainActor final class ClaudeFeedApplier {
    enum Effect {
        case handled
        case addition(OutsideImport)
        /// MCP4 handlers return an atomic owner mutation here; no importer or delivery changes required.
        /// The mutation writes its normal owner action with `by: Claude`, and its own undo payload.
        case ownerAction(title: String, apply: (Database) throws -> Void)
    }
    typealias Handler = (ClaudeFeedItem, String, ImportControl) async throws -> Effect
    typealias DeleteImport = (Int64, @escaping (Database) throws -> Void) async throws -> Void
    let deletePendant: ClaudeConnectorDelete.Perform?
    let deleteImport: DeleteImport
    let external: any ClaudeExternalDestination
    let reminderList: () -> String
    let deleteConversation: ((Int64, @escaping (Database) throws -> Void) async throws -> Void)?
    let repository: TranscriptRepository
    let store: ClaudeFeedStore
    private let downloader: any ClaudeAudioDownloading
    private let now: () -> Date
    private let background: (any ImportBackgroundAsserting)?
    static var undoInProgress: Set<String> = []
    var handlers: [String: Handler] = [:]
    init(repository: TranscriptRepository, downloader: any ClaudeAudioDownloading = ClaudeAudioDownload(),
         now: @escaping () -> Date = Date.init, background: (any ImportBackgroundAsserting)? = nil, deleteImport: DeleteImport? = nil, external: (any ClaudeExternalDestination)? = nil, reminderList: @escaping () -> String = { AccountSettings.standard.string(forKey:RemindersPreferences.listID) ?? "" }, deleteConversation: ((Int64, @escaping (Database) throws -> Void) async throws -> Void)? = nil, deletePendant: ClaudeConnectorDelete.Perform? = nil) {
        self.deletePendant = deletePendant
        self.external = external ?? EventKitPhoneActionStore(); self.reminderList = reminderList; self.deleteConversation = deleteConversation
        self.repository = repository; self.store = ClaudeFeedStore(database:repository.database)
        self.deleteImport = deleteImport ?? { id, prepare in
            try await Task.detached { try OutsideAudioPlacement(repository:repository).delete(id:id,prepareRows:prepare) }.value
        }
        self.downloader = downloader; self.now = now; self.background = background
        for kind in ClaudeEdits.kinds {
            handlers[kind] = { [weak self] item, key, _ in
                guard let self else { throw CancellationError() }
                return .ownerAction(title:self.editTitle(item),apply:{ db in
                    let stamp = Int64(Date().timeIntervalSince1970*1000)
                    let undo = try ClaudeEdits.apply(item,key:key,db:db,database:self.repository.database,at:stamp)
                    try ClaudeEdits.persistUndo(undo,db:db,key:key)
                    try ClaudeEdits.journal(db,key:key,item:item,at:stamp)
                })
            }
        }
        handlers["save_to_recap"] = { [weak self] item, key, control in
            guard let self else { throw CancellationError() }; return .addition(try await self.saveRecap(item,key:key,control:control))
        }
        handlers["import_transcript"] = { [weak self] item, key, control in
            guard let self else { throw CancellationError() }; return .addition(try await self.importTranscript(item,key:key,control:control))
        }
        handlers["import_audio"] = { [weak self] item, key, control in
            guard let self else { throw CancellationError() }; return .addition(try await self.importAudio(item,key:key,control:control))
        }
    }
    nonisolated static func key(account: String, id: Int64) -> String { "claude:\(account):\(id)" }
    func apply(_ item: ClaudeFeedItem, account: String) async throws {
        guard try store.outcome(account:account,id:item.id) == nil else { return }
        guard let handler = handlers[item.kind] else { throw ClaudeFeedError.unsupportedKind }
        let control = ImportControl(keepsCancelledProgress: false), key = Self.key(account:account,id:item.id)
        if ["create_reminder","create_event"].contains(item.kind) {
            try await applyExternal(item,account:account,key:key); return
        }
        if item.kind == "delete_conversation" {
            try await applyDelete(item,account:account); return
        }
        // A ready import may precede its receipt if the app died immediately after the importer committed.
        let placement = OutsideAudioPlacement(repository:repository,now:now)
        let existing = try await Task.detached { try placement.duplicate(hash:key) }.value
        let effect: Effect
        if let existing, existing.state == "ready" { effect = .addition(existing) }
        else {
            effect = try await withTaskCancellationHandler {
                try await handler(item,key,control)
            } onCancel: { control.cancel() }
        }
        if case .ownerAction(let title, let mutation) = effect {
            try await repository.database.queue.write { db in
                try ClaudeFeedStore.record(db,account:account,item:item,importID:nil,title:title)
                try mutation(db)
            }
            return
        }
        guard case .addition(let imported) = effect else { return }
        let repository = repository, now = now
        try await Task.detached {
            let store = ProcessingStore(database:repository.database)
            let builder = ConversationBuilder(store:store,coverage:{ try repository.coverage(in:$0) },settings:{ .current() })
            try repository.database.queue.write { db in
                try builder.drain(db)
                if let conversation = try Int64.fetchOne(db,sql:"SELECT id FROM conversation WHERE import_id=?",arguments:[imported.id]) {
                    try db.execute(sql:"INSERT INTO run(kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES('journal_replay',?,0,'journal','Claude',1,1,'journal',?)",arguments:[String(conversation),Int64(now().timeIntervalSince1970*1000)])
                    let run = db.lastInsertedRowID
                    if item.kind == "save_to_recap", let markdown = item.payload.markdown {
                        let title = item.payload.title ?? "From Claude"
                        let body = String(decoding:try JSONSerialization.data(withJSONObject:["title":title,"gist":markdown],options:[.sortedKeys]),as:UTF8.self)
                        try db.execute(sql:"INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation',?,?,0,?) ON CONFLICT(scope,scope_key) DO UPDATE SET body=excluded.body,run_id=excluded.run_id",arguments:[String(conversation),body,run])
                        // Written content is already the owner's recap; don't replace it with extraction.
                        try db.execute(sql:"UPDATE job SET desired=0 WHERE kind='extract' AND target=?",arguments:[String(conversation)])
                        try ExtractionJobs.supersedeUnsent(db,where:"kind='extract' AND target=?",arguments:[String(conversation)],now:Int64(now().timeIntervalSince1970*1000))
                    }
                    for name in item.payload.people ?? [] {
                        guard !SpeakerLabels.isOtherSpeaker(name) else { continue }
                        let person = try Int64.fetchOne(db,sql:"SELECT id FROM person WHERE name=?",arguments:[name])
                        if person == nil {
                            guard !ExtractionValidator.isGenericLabel(name) else { continue }
                            try db.execute(sql:"INSERT INTO person(name,owner_named) VALUES(?,1)",arguments:[name])
                        }
                        let id = try person ?? Int64.fetchOne(db,sql:"SELECT id FROM person WHERE name=?",arguments:[name])!
                        try db.execute(sql:"INSERT OR IGNORE INTO conversation_person(conversation_id,person_id,run_id,owner_added) VALUES(?,?,?,1)",arguments:[conversation,id,run])
                    }
                    for name in item.payload.topics ?? [] {
                        let topic = try Int64.fetchOne(db,sql:"SELECT id FROM thread WHERE title=?",arguments:[name])
                        if topic == nil { try db.execute(sql:"INSERT INTO thread(title,owner_named) VALUES(?,1)",arguments:[name]) }
                        // A reused model-made thread becomes an owner choice too, as `PeopleTopicsStore.add` makes it, so a later
                        // extraction naming this title resolves to it instead of creating a same-named twin.
                        else { try db.execute(sql:"UPDATE thread SET owner_named=1 WHERE title=? AND owner_named=0",arguments:[name]) }
                        let id = try topic ?? Int64.fetchOne(db,sql:"SELECT id FROM thread WHERE title=?",arguments:[name])!
                        try db.execute(sql:"INSERT OR IGNORE INTO conversation_thread(conversation_id,thread_id,run_id) VALUES(?,?,?)",arguments:[conversation,id,run])
                        // Audit 2 (#8): kept like an owner's topic move, so the import's own extraction (or a Redo) keeps it.
                        try db.execute(sql:"INSERT OR IGNORE INTO topic_membership(conversation_id,thread_id,state,at) VALUES(?,?,'in',?)",arguments:[conversation,id,Int64(now().timeIntervalSince1970*1000)])
                    }
                }
                try ClaudeFeedStore.record(db,account:account,item:item,importID:imported.id)
            }
        }.value
    }
    private func date(_ value: String?) throws -> Date? {
        guard let value else { return nil }
        let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime,.withFractionalSeconds]
        guard let date = formatter.date(from:value) ?? ISO8601DateFormatter().date(from:value), date >= ImportTimeEvidence.earliest, date <= now() else {
            throw ClaudeFeedRejection(reason:"The recording date must be between 2001 and now.")
        }
        return date
    }
    private func text(_ item: ClaudeFeedItem, value: String, markdown: Bool, key: String, control: ImportControl) async throws -> OutsideImport {
        let date = try date(item.payload.date), repository = repository, now = now
        return try await Task.detached {
            let parsed: ParsedTranscript
            do { parsed = try markdown ? TranscriptParser.parse(fileData:Data(value.utf8),fileExtension:"md") : TranscriptParser.parse(pastedText:value) }
            catch let error as ImportTextError { throw ClaudeFeedRejection(reason:error.message) }
            let time = date ?? now().addingTimeInterval(parsed.timing == .given ? -Double(parsed.spanMs)/1000 : 0)
            do {
                return try ImportStore(repository:repository,now:now).commitText(parsed,confirmedTime:time,door:"paste",contentHash:key,bytes:value.utf8.count,timeSource:"owner",timeKnown:date != nil,control:control)
            } catch OutsideImportError.future { throw ClaudeFeedRejection(reason:"The transcript’s times extend into the future.") }
        }.value
    }
    private func saveRecap(_ item: ClaudeFeedItem, key: String, control: ImportControl) async throws -> OutsideImport {
        guard let value = item.payload.markdown else { throw ClaudeFeedRejection(reason:"The recap has no text.") }
        return try await text(item,value:value,markdown:true,key:key,control:control)
    }
    private func importTranscript(_ item: ClaudeFeedItem, key: String, control: ImportControl) async throws -> OutsideImport {
        guard let value = item.payload.text else { throw ClaudeFeedRejection(reason:"The transcript has no text.") }
        return try await text(item,value:value,markdown:false,key:key,control:control)
    }
    private func importAudio(_ item: ClaudeFeedItem, key: String, control: ImportControl) async throws -> OutsideImport {
        guard let raw = item.payload.url, let url = URL(string:raw) else { throw ClaudeFeedRejection(reason:"The audio has no download link.") }
        let date = try date(item.payload.date)
        let file = try await downloader.download(url,maxBytes:min(item.payload.max_bytes ?? ClaudeAudioDownload.limit,ClaudeAudioDownload.limit))
        defer { try? FileManager.default.removeItem(at:file) }
        let session = OutsideFileAccess().session(file), repository = repository, now = now
        defer { session.close() }
        let probe: OutsideAudioProbe
        do { probe = try await Task.detached { try control.check(); return try OutsideAudioReader.probe(session,now:now()) }.value }
        catch let error as OutsideImportError {
            switch error {
            case .unreadable, .protected, .noAudio, .empty, .future: throw ClaudeFeedRejection(reason:error.errorDescription ?? "Could not read this audio.")
            default: throw error
            }
        }
        let background = background
        _ = await background?.start(control:control,totalMilliseconds:Int64(probe.duration*1000))
        do {
            let result = try await Task.detached {
                try OutsideAudioPlacement(repository:repository,now:now).add(session:session,probe:probe,hash:key,
                    evidence:date.map { ImportTimeEvidence(start:$0,source:"owner") },control:control,door:"share",progress:{ value in
                        Task { @MainActor in background?.update(milliseconds:value) }
                    })
            }.value
            background?.end(control.wasCancelled ? .handedOff : .finished); return result
        } catch {
            if case OutsideImportError.future = error {
                background?.end(.failed)
                throw ClaudeFeedRejection(reason:"The recording’s times extend into the future.")
            }
            background?.end(.handedOff)
            throw error
        }
    }
}
