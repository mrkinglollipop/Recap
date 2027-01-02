import Foundation
import GRDB

/// Phone-owned changes. The value, its inverse and its receipt share the caller's transaction.
enum ClaudeEdits {
    static let kinds = ["update_recap","add_note","update_item","delete_item","fix_transcript","create_follow_up","update_follow_up","delete_follow_up","update_person","set_topics","create_reminder","create_event","delete_conversation","file_conversation","unfile_conversation"]
    static func require(_ text: String?, _ reason: String = "This change has no text.") throws -> String {
        guard let text, !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else { throw ClaudeFeedRejection(reason:reason) }; return text
    }
    static func conversation(_ db: Database, _ payload: ClaudeFeedPayload) throws -> Row {
        guard let id = payload.conversation_id.flatMap(Int64.init),
              let row = try Row.fetchOne(db,sql:"SELECT * FROM conversation WHERE id=? AND state!='merged'",arguments:[id]) else {
            throw ClaudeFeedRejection(reason:"The conversation no longer exists on this iPhone.")
        }
        return row
    }
    static func followUp(_ db: Database, _ uid: String?) throws -> Row {
        guard let uid, let row = try Row.fetchOne(db,sql:"SELECT * FROM item WHERE uid=? AND kind='promise' AND owner_state!='dropped' AND dup_of IS NULL",arguments:[uid]) else {
            throw ClaudeFeedRejection(reason:"The follow-up no longer exists on this iPhone.")
        }
        return row
    }
    static func item(_ db: Database, _ uid: String?) throws -> Row {
        guard let uid, let row = try Row.fetchOne(db,sql:"SELECT * FROM item WHERE uid=? AND kind!='promise' AND owner_state!='dropped' AND dup_of IS NULL",arguments:[uid]) else {
            throw ClaudeFeedRejection(reason:"The item no longer exists on this iPhone.")
        }
        return row
    }
    static func person(_ db: Database, _ id: String?) throws -> Int64? {
        guard let id else { return nil }
        guard let value = Int64(id), try Bool.fetchOne(db,sql:"SELECT EXISTS(SELECT 1 FROM person WHERE id=?)",arguments:[value]) == true else {
            throw ClaudeFeedRejection(reason:"The person no longer exists on this iPhone.")
        }; return value
    }
    /// Why "remove from folder" can't take the conversation out: it is tagged the folder's colour. Nil when it can.
    static func colourRefusal(_ db: Database, folder: Int64, conversation: Int64) throws -> String? {
        guard let raw = try String.fetchOne(db, sql: """
            SELECT t.color FROM collection_color k JOIN conversation_color t ON t.color=k.color
            WHERE k.collection_id=? AND t.conversation_id=?
            """, arguments: [folder, conversation]), let tag = ColorTag(rawValue: raw) else { return nil }
        let name = TagNames(try CollectionsStore.tagNames(db)).name(tag)
        let filed = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM collection_item WHERE collection_id=? AND conversation_id=?)",
                                      arguments: [folder, conversation]) == true
        return filed
            ? "Nothing changed: this conversation is filed here and also tagged \(name), the folder's color, so it would stay in the folder. Remove the \(name) tag in Recap first."
            : "Nothing changed: this conversation is in this folder because it is tagged \(name), the folder's color. Remove the \(name) tag in Recap to take it out."
    }
    /// A replacing edit Claude queued was read from the mirror; the owner may have changed the phone since. Applying it
    /// then would overwrite the newer text, so it is rejected and Claude reads again.
    static let editedSinceRead = "Nothing changed: this was edited on this iPhone after Claude read it. Read it again, then retry."
    static func same(_ a: String, _ b: String) -> Bool {
        a.trimmingCharacters(in: .whitespacesAndNewlines) == b.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    static func run(_ db: Database, conversation: Int64) throws -> Int64 {
        try db.execute(sql:"INSERT INTO run(kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES('journal_replay',?,0,'journal','Claude',1,1,'journal',?)",arguments:[String(conversation),Int64(Date().timeIntervalSince1970*1000)])
        return db.lastInsertedRowID
    }
    /// `at`: when the action happened, the same stamp its journal row keeps (`journal(at:)`), so a journal
    /// replay writes the same membership rows its persisted Undo was captured against.
    /// `replaying`: the action was already applied once (journal restore, a legacy Undo's rebuild). It writes what it
    /// wrote then; refusals that only guard a new request (a colour member's unfile) are skipped.
    static func apply(_ item: ClaudeFeedItem, key: String, db: Database, database: RecapDatabase, at stamp: Int64? = nil,
                      replaying: Bool = false) throws -> ClaudeEditUndo {
        let p = item.payload
        var undo = ClaudeEditUndo()
        var conversation: Row?
        if ["update_follow_up","delete_follow_up","update_item","delete_item"].contains(item.kind) {
            let row = try ["update_item","delete_item"].contains(item.kind) ? self.item(db,p.id) : followUp(db,p.id)
            let id: Int64 = row["conversation_id"]
            conversation = try Row.fetchOne(db,sql:"SELECT * FROM conversation WHERE id=? AND state!='merged'",arguments:[id])
            guard conversation != nil else { throw ClaudeFeedRejection(reason:"The conversation no longer exists on this iPhone.") }
        } else if item.kind != "update_person" { conversation = try self.conversation(db,p) }
        undo.conversationID = conversation?["id"]; undo.day = conversation?["day"]
        let cid = undo.conversationID ?? 0
        let patch = p.changes ?? [:]
        switch item.kind {
        case "file_conversation", "unfile_conversation":
            guard let folder = p.folder_id.flatMap(Int64.init),
                  try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM collection WHERE id=?)", arguments: [folder]) == true else {
                throw ClaudeFeedRejection(reason: "The folder no longer exists on this iPhone.")
            }
            // A conversation tagged the folder's colour is in it whatever collection_item says. Deleting the hand link
            // would leave it there and still report success; untagging it would change more than Claude asked.
            if item.kind == "unfile_conversation", !replaying, let reason = try colourRefusal(db, folder: folder, conversation: cid) {
                throw ClaudeFeedRejection(reason: reason)
            }
            try undo.capture(db, table: "collection_item", filter: "collection_id=? AND conversation_id=?",
                             values: [.number(Double(folder)), .number(Double(cid))])
            if item.kind == "file_conversation" {
                try db.execute(sql: "INSERT OR IGNORE INTO collection_item(collection_id,conversation_id,added_at) VALUES(?,?,?)",
                               arguments: [folder, cid, stamp ?? Int64(Date().timeIntervalSince1970 * 1000)])
            } else {
                try db.execute(sql: "DELETE FROM collection_item WHERE collection_id=? AND conversation_id=?", arguments: [folder, cid])
            }
        case "update_recap":
            undo.recapTitleChanged = patch["title"] != nil
            guard !patch.isEmpty else { throw ClaudeFeedRejection(reason:"The recap patch is empty.") }
            try undo.capture(db,table:"summary",filter:"scope='conversation' AND scope_key=?",values:[.string(String(cid))])
            let before = try String.fetchOne(db,sql:"SELECT body FROM summary WHERE scope='conversation' AND scope_key=?",arguments:[String(cid)]) ?? "{}"
            if !replaying, let base = p.base {
                // The mirror shows the title as "Conversation" until there is one, and a blank gist as "".
                let held = (try? JSONDecoder().decode([String:ClaudeJSON].self,from:Data(before.utf8))) ?? [:]
                for field in ["title","gist"] where patch[field] != nil {
                    guard let expected = base[field]?.string else { continue }
                    let now = field == "title" ? (held["title"]?.string ?? "Conversation") : (held["gist"]?.string ?? "")
                    if !same(now,expected) { throw ClaudeFeedRejection(reason:editedSinceRead) }
                }
            }
            try RecapVersionStore.saveCurrent(db, conversationID: cid, source: p.by == ConversationRename.by ? ConversationRename.versionSource : "Ask")
            var body = (try? JSONDecoder().decode([String:ClaudeJSON].self,from:Data(before.utf8))) ?? [:]
            for (field,value) in patch {
                guard ["title","gist","summary_sections"].contains(field) else { throw ClaudeFeedRejection(reason:"The recap patch contains an unknown field.") }
                if field != "summary_sections", value.string == nil { throw ClaudeFeedRejection(reason:"The recap text is invalid.") }
                body[field] = value
            }
            let json = String(decoding:try JSONEncoder().encode(body),as:UTF8.self)
            try db.execute(sql:"INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation',?,?,0,?) ON CONFLICT(scope,scope_key) DO UPDATE SET body=excluded.body,run_id=excluded.run_id",arguments:[String(cid),json,try run(db,conversation:cid)])
            // Ownership and text commit together, just like item.owner_state. Undo's row snapshot
            // includes these flags, so undoing an edit restores its previous ownership too.
            for (field, column) in OwnerCorrections.summaryFields where patch[field] != nil {
                try db.execute(sql: "UPDATE summary SET \(column)=1 WHERE scope='conversation' AND scope_key=?", arguments: [String(cid)])
            }
        case "add_note","create_follow_up":
            // Journal replay runs forget rows first (OwnerJournal step 3): a conversation whose transcript a later
            // forget removed is about to be deleted, and an item with no source line would make that delete refuse and
            // roll back the whole Restore. The forget wins, so the note is not brought back (hunt 3 DB-1). Only a pendant
            // conversation: one is built from transcript lines, so none left means a forget took them. An import with
            // no speech has none from the start and keeps its notes.
            if replaying, try Bool.fetchOne(db,sql:"SELECT EXISTS(SELECT 1 FROM conversation WHERE id=? AND import_id IS NULL)",arguments:[cid])!,
               try ConversationTranscript.read(db,conversationID:cid,store:ProcessingStore(database:database))?.lines.isEmpty ?? true {
                break
            }
            let uid = (item.kind == "add_note" ? "mcp-note:" : "mcp-follow-up:")+key
            let named = try person(db,p.person)
            // IPL1: links are captured before the item, so Undo puts the item back first and its link check sees that.
            try captureLinks(&undo,db,conversation:cid,people:[named])
            try undo.capture(db,table:"item",filter:"uid=?",values:[.string(uid)])
            try addItem(db,database:database,conversation:cid,uid:uid,text:require(p.text),kind:item.kind == "add_note" ? "fact" : "promise",payload:p)
            if let runID = try Int64.fetchOne(db,sql:"SELECT run_id FROM item WHERE uid=?",arguments:[uid]) {
                try PersonConversationLinks.itemPersonChanged(db,conversation:cid,from:nil,to:named,run:runID)
            }
        case "update_item","delete_item":
            let row = try self.item(db,p.id), uid: String = row["uid"]
            // IPL1: a deleted item no longer keeps its person on the recap; links are captured before the item (as above).
            let previous: Int64? = row["person_id"]
            if item.kind == "delete_item" { try captureLinks(&undo,db,conversation:cid,people:[previous]) }
            try undo.capture(db,table:"item",filter:"uid=?",values:[.string(uid)])
            if item.kind == "delete_item" {
                try db.execute(sql:"UPDATE item SET owner_state='dropped',owner_at=? WHERE uid=?",arguments:[Int64(Date().timeIntervalSince1970*1000),uid])
                try PersonConversationLinks.itemPersonChanged(db,conversation:cid,from:previous,to:nil,run:row["run_id"])
            } else {
                guard Set(patch.keys) == ["text"] else { throw ClaudeFeedRejection(reason:"An item edit must contain only text.") }
                try db.execute(sql:"UPDATE item SET text=?,owner_state='edited',owner_at=? WHERE uid=?",arguments:[try require(patch["text"]?.string),Int64(Date().timeIntervalSince1970*1000),uid])
            }
        case "fix_transcript":
            guard let index = p.idx, let lines = try ConversationTranscript.read(db,conversationID:cid,store:ProcessingStore(database:database))?.lines,
                  let target = try transcriptTarget(lines,idx:index,anchor:p.anchor,newText:require(p.text),conversationStart:conversation?["start_time"] ?? 0) else { throw ClaudeFeedRejection(reason:"The transcript line no longer exists on this iPhone.") }
            let line = lines[target]
            if let id = line.chunkID, let range = line.wordRange {
                guard let row = try Row.fetchOne(db, sql: "SELECT * FROM transcript_chunk WHERE id=?", arguments: [id]),
                      let original: String = row["text"], let start: Double = row["start_time"],
                      let words = TranscriptWordCodec.decode(row["words"], chunkStart: UInt64((start * 1000).rounded())),
                      let spans = SpeakerStore.textRanges(for: words, in: original), range.upperBound <= spans.count else {
                    throw ClaudeFeedRejection(reason:"The transcript line no longer exists on this iPhone.")
                }
                let span = spans[range.lowerBound].lowerBound..<spans[range.upperBound - 1].upperBound
                try undo.capture(db,table:"transcript_chunk",filter:"id=?",values:[.number(Double(id))])
                let replacement = try require(p.text)
                let updated = original.replacingCharacters(in: span, with: replacement)
                try db.execute(sql:"UPDATE transcript_chunk SET text=?,owner_edited=1,words=NULL WHERE id=?",arguments:[updated,id])
                try db.execute(sql:"UPDATE conversation SET transcript_rev=transcript_rev+1 WHERE id=?",arguments:[cid])
                break
            }
            let occurrence = lines.prefix(target).filter { $0.segmentID == line.segmentID && $0.startTime == line.startTime && $0.endTime == line.endTime && $0.text == line.text }.count
            guard let row = try Row.fetchOne(db,sql:"SELECT * FROM transcript_chunk WHERE segment_id=? AND CAST(round(start_time*1000) AS INTEGER)=? AND CAST(round(end_time*1000) AS INTEGER)=? AND text=? ORDER BY id LIMIT 1 OFFSET ?",arguments:[line.segmentID,line.startTime,line.endTime,line.text,occurrence]) else { throw ClaudeFeedRejection(reason:"The transcript line no longer exists on this iPhone.") }
            let id: Int64 = row["id"]
            try undo.capture(db,table:"transcript_chunk",filter:"id=?",values:[.number(Double(id))])
            let text = try require(p.text)
            let label = SpeakerLabels.splitLabel(line.text)?.name
            try db.execute(sql:"UPDATE transcript_chunk SET text=?,owner_edited=1,words=NULL WHERE id=?",arguments:[label.map { $0+": "+text } ?? text,id])
            try db.execute(sql:"UPDATE conversation SET transcript_rev=transcript_rev+1 WHERE id=?",arguments:[cid])
        case "update_follow_up","delete_follow_up":
            let row = try followUp(db,p.id), uid: String = row["uid"]
            // IPL1: a person change moves the recap's item link with it, and a delete takes it off (`named` holds nil);
            // links are captured before the item (as above).
            let previous: Int64? = row["person_id"]
            var named: Int64??
            if item.kind == "delete_follow_up" { named = .some(nil) }
            else if let value = patch["person"] { named = .some(try person(db,value.string)) }
            if let named { try captureLinks(&undo,db,conversation:cid,people:[previous,named]) }
            try undo.capture(db,table:"item",filter:"uid=?",values:[.string(uid)])
            if item.kind == "delete_follow_up" { try db.execute(sql:"UPDATE item SET owner_state='dropped',owner_at=? WHERE uid=?",arguments:[Int64(Date().timeIntervalSince1970*1000),uid]) }
            else {
                guard !patch.isEmpty else { throw ClaudeFeedRejection(reason:"The follow-up patch is empty.") }
                for (field,value) in patch {
                    let column: String
                    switch field {
                    case "text": _ = try require(value.string); column = "text"
                    case "owner": column = "follow_up_owner"
                    case "person": column = "person_id"
                    case "due": column = "due_date"
                    case "status": _ = try require(value.string); column = "follow_up_status"
                    default: throw ClaudeFeedRejection(reason:"The follow-up patch contains an unknown field.")
                    }
                    let v: DatabaseValue
                    if field == "person" { v = try person(db,value.string).databaseValue }
                    else if field == "due" { v = (value.string ?? "").databaseValue }
                    else { v = value.sql }
                    try db.execute(sql:"UPDATE item SET \(column)=?,owner_state='edited',owner_at=? WHERE uid=?",arguments:[v,Int64(Date().timeIntervalSince1970*1000),uid])
                    if field == "owner" { try db.execute(sql:"UPDATE item SET direction=? WHERE uid=?",arguments:[value.string == "Me" ? "i_owe" : value == .null ? "none" : "owed_to_me",uid]) }
                }
            }
            if let named { try PersonConversationLinks.itemPersonChanged(db,conversation:cid,from:previous,to:named,run:row["run_id"]) }
        case "update_person":
            guard let id = try person(db,p.id) else { throw ClaudeFeedRejection(reason:"The person no longer exists on this iPhone.") }
            if let edit = p.profile {
                // PRF1: one typed profile correction through the person page's own operation and its exact Undo.
                guard p.changes == nil else { throw ClaudeFeedRejection(reason:"A person change is a name or alias edit, or one profile correction.") }
                undo.profile = try ClaudeProfileEdits.apply(edit,person:id,baseRevision:p.base_revision,db:db,database:database)
                break
            }
            try undo.capture(db,table:"person",filter:"id=?",values:[.number(Double(id))])
            guard !patch.isEmpty else { throw ClaudeFeedRejection(reason:"The person patch is empty.") }
            if !replaying, let base = p.base, let held = try Row.fetchOne(db,sql:"SELECT name,aliases FROM person WHERE id=?",arguments:[id]) {
                if patch["name"] != nil, let expected = base["name"]?.string, !same(held["name"] as String,expected) { throw ClaudeFeedRejection(reason:editedSinceRead) }
                if patch["aliases"] != nil, let expected = base["aliases"]?.strings {
                    let now = (try? JSONDecoder().decode([String].self,from:Data((held["aliases"] as String).utf8))) ?? []
                    if now != expected { throw ClaudeFeedRejection(reason:editedSinceRead) }
                }
            }
            for (field,value) in patch {
                guard ["name","aliases"].contains(field) else { throw ClaudeFeedRejection(reason:"The person patch contains an unknown field.") }
                if field == "name" { _ = try require(value.string) }
                else if value.strings == nil { throw ClaudeFeedRejection(reason:"The aliases are invalid.") }
                try db.execute(sql:"UPDATE person SET \(field)=?,owner_named=1 WHERE id=?",arguments:[value.sql,id])
            }
        case "set_topics":
            guard let ids = p.topic_ids else { throw ClaudeFeedRejection(reason:"This change has no topic list.") }
            if !replaying, let expected = p.base?["topic_ids"]?.strings {
                // The same set the mirror shows: the recap's topics and those of its live items.
                let now = try Int64.fetchAll(db,sql:"""
                    SELECT thread_id FROM conversation_thread WHERE conversation_id=?
                    UNION SELECT thread_id FROM item WHERE conversation_id=? AND thread_id IS NOT NULL AND owner_state!='dropped' AND dup_of IS NULL
                    """,arguments:[cid,cid])
                if Set(now.map(String.init)) != Set(expected) { throw ClaudeFeedRejection(reason:editedSinceRead) }
            }
            try undo.capture(db,table:"conversation_thread",filter:"conversation_id=?",values:[.number(Double(cid))])
            // Mirror topics also include item links; replace those associations as part of the same edit.
            for row in try Row.fetchAll(db,sql:"SELECT id FROM item WHERE conversation_id=? AND thread_id IS NOT NULL",arguments:[cid]) {
                let id: Int64 = row["id"]; try undo.capture(db,table:"item",filter:"id=?",values:[.number(Double(id))])
            }
            var topics: [Int64] = []
            for id in ids {
                guard let value = Int64(id), try Bool.fetchOne(db,sql:"SELECT EXISTS(SELECT 1 FROM thread WHERE id=?)",arguments:[value]) == true else { throw ClaudeFeedRejection(reason:"A topic no longer exists on this iPhone.") }
                topics.append(value)
            }
            // Audit 2 (#8): Claude's choice is recorded like the owner's own topic moves, so a Redo
            // keeps it (apply re-applies `topic_membership` after every run). Undo restores these rows too.
            try undo.capture(db,table:"topic_membership",filter:"conversation_id=?",values:[.number(Double(cid))])
            let removed = try Set(Int64.fetchAll(db,sql:"SELECT thread_id FROM conversation_thread WHERE conversation_id=?",arguments:[cid])).subtracting(topics)
            // A chosen topic is an owner choice, as `PeopleTopicsStore.add` makes it: a later run that names the
            // same title resolves to it instead of creating a second topic of that name.
            for id in topics {
                try undo.capture(db,table:"thread",filter:"id=?",values:[.number(Double(id))])
                try db.execute(sql:"UPDATE thread SET owner_named=1 WHERE id=? AND owner_named=0",arguments:[id])
            }
            try db.execute(sql:"DELETE FROM conversation_thread WHERE conversation_id=?",arguments:[cid])
            try db.execute(sql:"UPDATE item SET thread_id=NULL WHERE conversation_id=?",arguments:[cid])
            let runID = try run(db,conversation:cid)
            let at = stamp ?? Int64(Date().timeIntervalSince1970*1000)
            for id in topics {
                try db.execute(sql:"INSERT OR IGNORE INTO conversation_thread(conversation_id,thread_id,run_id) VALUES(?,?,?)",arguments:[cid,id,runID])
                try db.execute(sql:"INSERT OR REPLACE INTO topic_membership(conversation_id,thread_id,state,at) VALUES(?,?,'in',?)",arguments:[cid,id,at])
            }
            for id in removed.sorted() {
                try db.execute(sql:"INSERT OR REPLACE INTO topic_membership(conversation_id,thread_id,state,at) VALUES(?,?,'out',?)",arguments:[cid,id,at])
            }
        default: throw ClaudeFeedError.unsupportedKind
        }
        try undo.finishCapture(db)
        if let day = undo.day { try ProcessingStore(database:database).bumpScopes(db,day:day) }
        return undo
    }
    /// FXC (H5): which current line a fix_transcript means. An anchored item matches the line Claude read in the
    /// mirror (same relative start and label-free text), never just whatever sits at idx now; a line already
    /// carrying the new text is the same correction applied again (journal replay). A changed line is a
    /// conflict, reported through the feed's rejection. Items queued before FXC carry no anchor and keep idx.
    static func transcriptTarget(_ lines: [ProcessingStore.TranscriptLine], idx: Int, anchor: ClaudeFeedLineAnchor?, newText: String, conversationStart: Int64) throws -> Int? {
        guard let anchor else { return lines.indices.contains(idx) ? idx : nil }
        let mirrored = lines.map { (start: max(0,$0.startTime - conversationStart), text: SpeakerLabels.splitLabel($0.text)?.rest ?? $0.text) }
        let starting = lines.indices.filter { mirrored[$0].start == anchor.start_ms }
        for text in [anchor.text, newText] {
            let matches = starting.filter { mirrored[$0].text == text }
            if let found = matches.contains(idx) ? idx : matches.first { return found }
        }
        throw ClaudeFeedRejection(reason:"This transcript line changed on this iPhone after Claude read it, so the correction wasn’t applied. Ask Claude to look again.")
    }
    /// IPL1: the recap's person links an item edit may add or remove, for a guarded Undo.
    static func captureLinks(_ undo: inout ClaudeEditUndo, _ db: Database, conversation: Int64, people: [Int64?]) throws {
        for id in Set(people.compactMap { $0 }).sorted() {
            try undo.capture(db,table:"conversation_person",filter:"conversation_id=? AND person_id=?",values:[.number(Double(conversation)),.number(Double(id))])
        }
    }
    static func addItem(_ db: Database, database: RecapDatabase, conversation: Int64, uid: String, text: String, kind: String, payload: ClaudeFeedPayload) throws {
        let personID = try person(db,payload.person), runID = try run(db,conversation:conversation)
        try db.execute(sql:"INSERT INTO item(uid,conversation_id,run_id,kind,text,direction,person_id,due_date,confidence,owner_state,owner_at,follow_up_status,follow_up_owner) VALUES(?,?,?,?,?,?,?,?, 'high','edited',?,?,?)",arguments:[uid,conversation,runID,kind,text,payload.owner == "Me" ? "i_owe" : payload.owner == nil ? "none" : "owed_to_me",personID,payload.due ?? "",Int64(Date().timeIntervalSince1970*1000),payload.status ?? "open",payload.owner])
        let itemID = db.lastInsertedRowID
        if let line = try ConversationTranscript.read(db,conversationID:conversation,store:ProcessingStore(database:database))?.lines.first {
            try db.execute(sql:"INSERT INTO item_source(item_id,segment_id,start_time,end_time,quote) VALUES(?,?,?,?,?)",arguments:[itemID,line.segmentID,line.startTime,max(line.startTime+1,line.endTime),line.text])
        }
    }
    static func persistUndo(_ undo: ClaudeEditUndo, db: Database, key: String) throws {
        try db.execute(sql:"UPDATE claude_feed_application SET undo_json=? WHERE 'claude:'||account_id||':'||change_id=?",arguments:[String(decoding:try JSONEncoder().encode(undo),as:UTF8.self),key])
    }
    static func journal(_ db: Database, key: String, item: ClaudeFeedItem, at: Int64? = nil, by: String = "Claude") throws {
        let data = try JSONEncoder().encode(item)
        let payload = String(decoding:try JSONSerialization.data(withJSONObject:["by":by,"mcp4":String(decoding:data,as:UTF8.self)],options:[.sortedKeys]),as:UTF8.self)
        let stamp = at ?? Int64(Date().timeIntervalSince1970*1000)
        try db.execute(sql:"INSERT OR IGNORE INTO owner_action(uid,kind,at,item_uid,payload,replayed_at) VALUES(?,'edit',?,?,?,?)",arguments:[key,stamp,item.payload.id,payload,stamp])
    }

    /// Undo a Claude edit and durably cancel its journal entry in the same transaction.
    /// Both the feed and Ask use this path so guarded refusals and revision bumps agree.
    static func undo(_ original: ClaudeEditUndo, kind: String, key: String, db: Database, database: RecapDatabase) throws -> ClaudeEditUndo {
        var undo = original
        // DEL-4: a delete took this change's words and blanked its journal; a receipt kept in memory (Ask, a toast)
        // must not undo it fieldwise and journal its text again. A reminder or event Claude made outside Recap can
        // still be removed: its Undo goes on with the blanked receipt (ids only).
        if let payload = try String.fetchOne(db, sql: "SELECT payload FROM owner_action WHERE uid=?", arguments: [key]),
           let object = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any],
           object[ForgetSteps.forgottenEditKey] != nil {
            guard ["create_reminder", "create_event"].contains(kind), undo.externalID != nil else {
                throw ClaudeFeedRejection(reason: ForgetSteps.forgottenUndoReason)
            }
            undo = ForgetSteps.blanked(undo)
        }
        if kind == "delete_conversation" {
            guard undo.deleteCanRestore else { throw ClaudeFeedRejection(reason: ClaudeEditUndo.missingAudio) }
        } else if let cid = undo.conversationID {
            guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM conversation WHERE id=?)", arguments: [cid]) == true else {
                throw ClaudeFeedRejection(reason: "The conversation no longer exists on this iPhone.")
            }
        }
        if let receipt = undo.profile {
            // PRF1: exactly the rows the correction changed come back, unless the owner changed them since.
            do { try ProfileStore(database: database).undo(db, receipt) }
            catch ProfileStore.ProfileError.changed { throw ClaudeFeedRejection(reason: ClaudeProfileEdits.reason(.changed)) }
        }
        if undo.fieldwise != true, kind != "delete_conversation", !undo.statements.isEmpty {
            undo = try legacyUndo(undo, db: db, database: database, key: key)
        }
        if kind == "delete_conversation" {
            undo.statements = undo.statements.map { statement in
                guard statement.sql.hasPrefix("INSERT INTO person(") || statement.sql.hasPrefix("INSERT INTO thread("),
                      let conflict = statement.sql.range(of: " ON CONFLICT(") else { return statement }
                return ClaudeSQL(sql: String(statement.sql[..<conflict.lowerBound]) + " ON CONFLICT DO NOTHING", values: statement.values)
            }
        }
        let required = kind == "create_reminder" && undo.ownerChangedDuringExternalApply != true ? "DELETE FROM item" : nil
        let changed = try undo.run(db, requiredChangePrefix: required)
        if kind == "delete_conversation" { try AskStore.clearUndoneForgetMarks(db) }
        guard changed || !["create_reminder", "set_topics"].contains(kind) || undo.statements.isEmpty else {
            throw ClaudeFeedRejection(reason: "You changed this after Claude did, so Recap left it as you made it.")
        }
        if kind == "fix_transcript", let cid = undo.conversationID {
            try db.execute(sql: "UPDATE conversation SET transcript_rev=transcript_rev+1 WHERE id=?", arguments: [cid])
        }
        if let day = undo.day { try ProcessingStore(database: database).bumpScopes(db, day: day) }
        undo.externalRemovalPending = undo.externalID != nil && undo.externalKind != nil
        try db.execute(sql: "UPDATE claude_feed_application SET undone=1 WHERE 'claude:'||account_id||':'||change_id=?", arguments: [key])
        try persistUndo(undo, db: db, key: key)
        let stamp = Int64(Date().timeIntervalSince1970 * 1000)
        let encoded = String(decoding: try JSONEncoder().encode(undo), as: UTF8.self)
        let object = try JSONSerialization.data(withJSONObject: ["by": "Claude", "mcp4_undo": encoded], options: [.sortedKeys])
        try db.execute(sql: "INSERT OR IGNORE INTO owner_action(uid,kind,at,payload,replayed_at) VALUES(?,'edit',?,?,?)", arguments: [key + ":undo", stamp, String(decoding: object, as: UTF8.self), stamp])
        return undo
    }
}

extension ClaudeEdits {
    /// Shipped receipts contain only the before snapshot. Rebuild a guarded inverse from the
    /// original journal patch in a rolled-back savepoint, never against the owner's current values.
    static func legacyUndo(_ undo: ClaudeEditUndo, db: Database, database: RecapDatabase, key: String) throws -> ClaudeEditUndo {
        guard let payload = try String.fetchOne(db,sql:"SELECT payload FROM owner_action WHERE uid=?",arguments:[key]),
              let object = try JSONSerialization.jsonObject(with:Data(payload.utf8)) as? [String:Any],
              let raw = object["mcp4"] as? String else {
            throw ClaudeFeedRejection(reason:"This older change has no original patch, so it cannot safely be undone.")
        }
        // DEL-4: a delete took this change's words; its patch is blank and must not be rebuilt from.
        guard object[ForgetSteps.forgottenEditKey] == nil else { throw ClaudeFeedRejection(reason:ForgetSteps.forgottenUndoReason) }
        let item = try JSONDecoder().decode(ClaudeFeedItem.self,from:Data(raw.utf8))
        guard !["add_note","create_follow_up","create_reminder"].contains(item.kind) else {
            // Old creation receipts have no after-values. Guessing would risk deleting owner edits.
            throw ClaudeFeedRejection(reason:"This older creation has no saved after-values, so it cannot safely be undone.")
        }
        var rebuilt: ClaudeEditUndo?
        try db.inSavepoint {
            for statement in undo.statements { try statement.run(db) }
            rebuilt = try apply(item,key:key,db:db,database:database,replaying:true)
            return .rollback
        }
        guard var rebuilt else { throw ClaudeFeedError.response }
        rebuilt.externalID = undo.externalID
        rebuilt.externalKind = undo.externalKind
        return rebuilt
    }
}
