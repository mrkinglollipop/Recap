import Foundation
import GRDB

/// DEL-4: an owner-edited transcript line a delete took, read before the delete (wall-clock ms).
struct ForgottenEditedLine {
    let segmentID: Int64
    let start: Int64
    let end: Int64
    let text: String
}

/// DEL-4: step 6 for the edits Claude, Ask and the owner journal as nested `mcp4` / `mcp4_undo` JSON.
extension ForgetSteps {
    /// DEL-4: marks an edit row (`mcp4` or `mcp4_undo`) whose words a delete took. Replay settles it with no effect.
    static let forgottenEditKey = "forgotten"
    /// The Activity line's title (shown on Settings) held the words the delete took, so it is replaced too.
    static let forgottenActivityTitle = "Change removed with deleted words"
    static let forgottenUndoReason = "Can’t undo: the words this change touched were deleted."

    /// DEL-4: Claude, Ask and owner edits (recap renames and edits, line edits, notes, transcript fixes) journal
    /// their item as a nested JSON string under `mcp4`, and their Undo under `mcp4_undo` and in
    /// `claude_feed_application.undo_json` (the text before the edit). An edit is the delete's when the words it
    /// wrote or kept went with it: its conversation is gone; a recap edit on a card whose recap the delete
    /// removed (step 3.4); an item edit or note whose item went; a transcript fix whose words were on a line the
    /// deleted spans reached and are on no line the card keeps. When unsure, the edit is left whole. Its text is
    /// blanked, ids stay, and both rows are marked so replay (OwnerJournal) settles them with no effect; its Undo keeps only what removes an outside reminder or event.
    /// Edits of other conversations, and of what this card keeps, are left as they are.
    static func blankEdits(_ db: Database, _ edits: ForgottenEdits) throws {
        guard !edits.conversations.isEmpty else { return }
        var keys: [String] = []
        for row in try Row.fetchAll(db, sql: "SELECT id,uid,payload FROM owner_action WHERE kind='edit' ORDER BY id") {
            let text: String = row["payload"], key: String = row["uid"]
            guard var payload = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
                  payload[forgottenEditKey] == nil, let raw = payload["mcp4"] as? String,
                  let item = try? JSONDecoder().decode(ClaudeFeedItem.self, from: Data(raw.utf8)),
                  try edits.took(db, item, key: key) else { continue }
            payload["mcp4"] = String(decoding: try JSONEncoder().encode(blanked(item)), as: UTF8.self)
            payload[forgottenEditKey] = true
            let rewritten = String(decoding: try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]), as: UTF8.self)
            try db.execute(sql: "UPDATE owner_action SET payload=? WHERE id=?", arguments: [rewritten, row["id"] as Int64])
            keys.append(key)
        }
        for key in keys {
            if let row = try Row.fetchOne(db, sql: "SELECT id,payload FROM owner_action WHERE uid=?", arguments: [key + ":undo"]),
               var payload = (try? JSONSerialization.jsonObject(with: Data((row["payload"] as String).utf8))) as? [String: Any],
               let raw = payload["mcp4_undo"] as? String {
                let undo = try? JSONDecoder().decode(ClaudeEditUndo.self, from: Data(raw.utf8))
                payload["mcp4_undo"] = String(decoding: try JSONEncoder().encode(blanked(undo)), as: UTF8.self)
                payload[forgottenEditKey] = true
                let rewritten = String(decoding: try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]), as: UTF8.self)
                try db.execute(sql: "UPDATE owner_action SET payload=? WHERE id=?", arguments: [rewritten, row["id"] as Int64])
            }
            if let raw = try String.fetchOne(db, sql: "SELECT undo_json FROM claude_feed_application WHERE 'claude:'||account_id||':'||change_id=?", arguments: [key]) {
                let undo = try? JSONDecoder().decode(ClaudeEditUndo.self, from: Data(raw.utf8))
                try db.execute(sql: "UPDATE claude_feed_application SET undo_json=? WHERE 'claude:'||account_id||':'||change_id=?",
                               arguments: [String(decoding: try JSONEncoder().encode(blanked(undo)), as: UTF8.self), key])
            }
            // The title is Activity's own line and holds the words too, whether or not the receipt kept an Undo.
            try db.execute(sql: "UPDATE claude_feed_application SET undo_reason=?,title=? WHERE 'claude:'||account_id||':'||change_id=?",
                           arguments: [forgottenUndoReason, forgottenActivityTitle, key])
        }
    }

    /// The item with its ids and kind only: no text, names, dates or bases.
    static func blanked(_ item: ClaudeFeedItem) -> ClaudeFeedItem {
        var payload = ClaudeFeedPayload()
        payload.by = item.payload.by
        payload.conversation_id = item.payload.conversation_id
        payload.folder_id = item.payload.folder_id
        payload.id = item.payload.id
        payload.idx = item.payload.idx
        payload.follow_up_id = item.payload.follow_up_id
        payload.topic_ids = item.payload.topic_ids
        return ClaudeFeedItem(id: item.id, kind: item.kind, payload: payload, created_at: item.created_at)
    }

    /// An Undo with no rows: only what finds the card and removes an outside reminder or event Claude made.
    static func blanked(_ undo: ClaudeEditUndo?) -> ClaudeEditUndo {
        var kept = ClaudeEditUndo()
        kept.conversationID = undo?.conversationID
        kept.day = undo?.day
        kept.externalID = undo?.externalID
        kept.externalKind = undo?.externalKind
        kept.externalRemovalPending = undo?.externalRemovalPending
        return kept
    }

    /// DEL-4: what step 6 needs to find the edits a delete took, read before step 2 deletes anything.
    /// When it is unsure whether the delete took an edit's words, it leaves the edit alone: a kept edit blanked
    /// is an edit Restore loses, while one left whole is a known gap (decision: under-blank, never over-blank).
    struct ForgottenEdits {
        /// Every card whose recap the delete removes (overlapped or covered), and every card merged into one of
        /// them (`deleteConversation` takes those too), with its span before the delete.
        var conversations: [Int64: (start: Int64, end: Int64)] = [:]
        /// Cards whose edits go only when the card itself went: merged-in cards and an import's card.
        var goneOnly: Set<Int64> = []
        /// Their items, by uid, with their card.
        var items: [String: Int64] = [:]
        /// The text of each card's owner-edited lines the delete took, read before it (`ForgetSteps.forgottenEditedLines`).
        var takenLines: [Int64: [String]] = [:]

        static func read(_ db: Database, conversations ids: Set<Int64>, deletedLines: [ForgottenEditedLine], goneOnly: Bool = false) throws -> ForgottenEdits {
            var result = ForgottenEdits()
            for id in ids {
                guard let row = try Row.fetchOne(db, sql: "SELECT start_time,end_time FROM conversation WHERE id=?", arguments: [id]) else { continue }
                let start: Int64 = row["start_time"], end = max((row["end_time"] as Int64?) ?? start, start + 1)
                result.conversations[id] = (start, end)
                if goneOnly { result.goneOnly.insert(id) }
                for uid in try String.fetchAll(db, sql: "SELECT uid FROM item WHERE conversation_id=? AND uid IS NOT NULL", arguments: [id]) {
                    result.items[uid] = id
                }
                result.takenLines[id] = deletedLines.filter { $0.start < end && start < max($0.end, $0.start + 1) }.map(\.text)
                let merged = try Row.fetchAll(db, sql: """
                    WITH RECURSIVE h(id) AS (
                      SELECT id FROM conversation WHERE merged_into=?
                      UNION SELECT c.id FROM conversation c JOIN h ON c.merged_into=h.id)
                    SELECT c.id,c.start_time,c.end_time FROM conversation c JOIN h ON h.id=c.id
                    """, arguments: [id])
                for row in merged {
                    let mergedID: Int64 = row["id"], mergedStart: Int64 = row["start_time"]
                    guard result.conversations[mergedID] == nil else { continue }
                    result.conversations[mergedID] = (mergedStart, max((row["end_time"] as Int64?) ?? mergedStart, mergedStart + 1))
                    result.goneOnly.insert(mergedID)
                }
            }
            return result
        }

        /// True when the delete took the words this edit wrote or kept (read after steps 2 to 5).
        func took(_ db: Database, _ item: ClaudeFeedItem, key: String) throws -> Bool {
            let p = item.payload
            func gone(item uid: String) throws -> Bool {
                try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM item WHERE uid=?)", arguments: [uid]) != true
            }
            let itemKinds = ["update_item", "delete_item", "update_follow_up", "delete_follow_up"]
            // The item a note, follow-up or reminder made (or, for a reminder, the follow-up it was sent from).
            let made: String?
            switch item.kind {
            case "add_note": made = "mcp-note:" + key
            case "create_follow_up": made = "mcp-follow-up:" + key
            case "create_reminder": made = p.follow_up_id ?? "mcp-reminder:" + key
            default: made = nil
            }
            // An edit of an item names its card through the item, wherever a merge moved it; an item already gone before
            // this delete falls back to the card the edit names, and then counts only when that card went.
            let byItem = itemKinds.contains(item.kind) ? p.id.flatMap { items[$0] } : made.flatMap { items[$0] }
            let cid: Int64?
            if let byItem { cid = byItem }
            else if item.kind == "update_person" { cid = nil }
            else { cid = p.conversation_id.flatMap(Int64.init) }
            guard let cid, let span = conversations[cid] else { return false }
            if try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM conversation WHERE id=?)", arguments: [cid]) != true { return true }
            if goneOnly.contains(cid) { return false }
            switch item.kind {
            case "update_recap": return true
            case _ where itemKinds.contains(item.kind):
                guard byItem != nil, let uid = p.id else { return false }
                return try gone(item: uid)
            case "add_note", "create_follow_up", "create_reminder":
                guard let made, byItem != nil else { return false }
                return try gone(item: made)
            case "fix_transcript":
                // Taken only when a line the deleted spans reached held the fix's words, and no line of the card
                // holds them now. A later fix, Undo or regroup can move or reword the line; position is not trusted.
                guard let fixed = p.text, !fixed.isEmpty, takenLines[cid]?.contains(where: { $0.contains(fixed) }) == true else { return false }
                let remains = try Bool.fetchOne(db, sql: """
                    SELECT EXISTS(SELECT 1 FROM transcript_chunk t JOIN segment s ON s.id=t.segment_id
                    WHERE s.import_id IS NULL AND instr(t.text,?)>0
                      AND CAST(round(t.start_time*1000) AS INTEGER)<? AND ?<MAX(CAST(round(t.end_time*1000) AS INTEGER),CAST(round(t.start_time*1000) AS INTEGER)+1))
                    """, arguments: [fixed, span.end, span.start])
                return remains != true
            default: return false
            }
        }
    }
}
