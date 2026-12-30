import Foundation
import GRDB

/// Topic adapters for ASK-R's registry, card and receipt. No alternate confirmation UI.
struct AskTopicActions {
    let database: RecapDatabase
    struct Plan: Codable {
        let arguments: [String: String]
        let ids: [Int64]
        let conversation: Int64?
        let names: [String]
        let context: [String]
        let before: TopicActionSnapshot
        var after: TopicActionSnapshot?
        let title: String
        let detail: String
    }
    private func id(_ args: [String: String], _ key: String) throws -> Int64 {
        guard let id = args[key].flatMap(Int64.init), id > 0 else { throw AskActionError.badArguments }
        return id
    }
    private func wanted(_ args: [String: String]) throws -> [Int64] {
        let text = args["topic_ids"] ?? ""
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return [] }
        return try Array(Set(text.split(separator: ",", omittingEmptySubsequences: false).map {
            guard let id = Int64($0.trimmingCharacters(in: .whitespacesAndNewlines)), id > 0 else { throw AskActionError.badArguments }
            return id
        })).sorted()
    }
    private func topic(_ db: Database, _ id: Int64) throws -> Row {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM thread WHERE id=?", arguments: [id]) else {
            throw AskRecapError.reason("This topic no longer exists. Ask again to make a fresh plan.")
        }
        return row
    }
    private func summary(_ db: Database, _ row: Row) throws -> String {
        let id: Int64 = row["id"]
        let links = try Int64.fetchAll(db, sql: "SELECT conversation_id FROM conversation_thread WHERE thread_id=? ORDER BY conversation_id", arguments: [id])
        return "“\(row["title"] as String)” (topic \(id)); aliases \(row["aliases"] as String); \((row["pinned"] as Bool) ? "pinned" : "unpinned"), \((row["hidden"] as Bool) ? "hidden" : "shown"); conversations \(links.map(String.init).joined(separator: ", "))"
    }
    func plan(_ db: Database, action: AskRecapAction, arguments args: [String: String]) throws -> Plan {
        var ids: [Int64] = [], conversation: Int64?, names: [String] = [], context: [String] = []
        var title = "Topics", before = "", after = ""
        let cleanTitle = (args["title"] ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        switch action {
        case .createTopic:
            guard !PeopleTopicsStore.key(cleanTitle).isEmpty else { throw PeopleTopicsStore.EditError.emptyName }
            names = [cleanTitle]; title = cleanTitle
            if let existing = try PeopleTopicsStore.topic(db, matching: cleanTitle) {
                ids = [existing]; before = try summary(db, topic(db, existing)); after = "Show existing topic and keep its memberships"
            } else {
                ids = [try Int64.fetchOne(db, sql: "SELECT COALESCE(MAX(id),0)+1 FROM thread") ?? 1]
                let matches = try PeopleTopicsStore.matchingConversations(db, title: cleanTitle)
                context = matches.map(String.init)
                before = "No topic named “\(cleanTitle)”"
                after = "Create “\(cleanTitle)”, shown and unpinned; add matching conversations: \(matches.isEmpty ? "none" : matches.map(String.init).joined(separator: ", "))"
            }
        case .addTopic, .removeTopic, .setTopics:
            let cid = try id(args, "conversation_id"); conversation = cid
            guard let row = try Row.fetchOne(db, sql: "SELECT id,state,transcript_rev,start_time,end_time FROM conversation WHERE id=? AND state!='merged'", arguments: [cid]) else { throw AskRecapError.reason("This conversation is no longer available. Ask again.") }
            context = row.map { String(describing: $0.1) }
            let current = try Int64.fetchAll(db, sql: "SELECT thread_id FROM conversation_thread WHERE conversation_id=? ORDER BY thread_id", arguments: [cid])
            let requested = try action == .setTopics ? wanted(args) : [id(args, "topic_id")]
            ids = Array(Set(current + requested)).sorted()
            for tid in ids { _ = try topic(db, tid) }
            let result = action == .setTopics ? requested : action == .addTopic ? Array(Set(current + requested)).sorted() : current.filter { !requested.contains($0) }
            func labels(_ list: [Int64]) throws -> String {
                try list.map { "“\(try topic(db, $0)["title"] as String)” (\($0))" }.joined(separator: ", ")
            }
            title = "Conversation \(cid) topics"
            before = try current.isEmpty ? "No topics" : labels(current)
            after = try result.isEmpty ? "No topics" : labels(result)
        default:
            ids = action == .mergeTopics ? try [id(args, "keep_id"), id(args, "remove_id")] : try [id(args, "topic_id")]
            guard Set(ids).count == ids.count else { throw PeopleTopicsStore.EditError.sameEntity }
            let rows = try ids.map { try topic(db, $0) }
            title = rows.map { $0["title"] as String }.joined(separator: " + ")
            before = try rows.map { try summary(db, $0) }.joined(separator: "\n")
            switch action {
            case .renameTopic:
                guard !PeopleTopicsStore.key(cleanTitle).isEmpty else { throw PeopleTopicsStore.EditError.emptyName }
                if let other = try PeopleTopicsStore.topic(db, matching: cleanTitle), other != ids[0] { throw PeopleTopicsStore.EditError.nameTaken(other) }
                names.append(cleanTitle); after = "Rename to “\(cleanTitle)”; keep the previous title as an alias"
            case .pinTopic: after = "Pinned; keep visibility and memberships"
            case .unpinTopic: after = "Unpinned; keep visibility and memberships"
            case .hideTopic: after = "Hidden and unpinned; keep memberships as owner choices"
            case .showTopic: after = "Shown; keep pin state and memberships"
            case .mergeTopics: after = "Keep topic \(ids[0]); merge topic \(ids[1]) into it, including aliases and memberships; pinned if either was pinned; keep destination visibility"
            case .deleteTopic: after = "Delete topic \(ids[0]) and its memberships; keep conversations; block its title and aliases from automatic recreation"
            default: throw AskActionError.badArguments
            }
        }
        for tid in ids {
            if let row = try Row.fetchOne(db, sql: "SELECT title,aliases FROM thread WHERE id=?", arguments: [tid]) {
                names.append(row["title"])
                names += (try? JSONDecoder().decode([String].self, from: Data((row["aliases"] as String).utf8))) ?? []
            }
        }
        let snapshot = try TopicActionSnapshot.capture(db, topics: ids, conversation: conversation, names: names)
        return .init(arguments: args, ids: ids, conversation: conversation, names: names, context: context, before: snapshot, title: title,
                     detail: "Before: \(before)\nAfter: \(after)\nLocal change · no cost")
    }
    private func encoded(_ plan: Plan) throws -> String { String(decoding: try JSONEncoder().encode(plan), as: UTF8.self) }
    func propose(_ db: Database, action: AskRecapAction, arguments: [String: String], exchangeID: Int64) throws -> String {
        let plan = try plan(db, action: action, arguments: arguments), uid = UUID().uuidString
        try db.execute(sql: "INSERT INTO ask_action(uid,exchange_id,kind,title,target,detail) VALUES(?,?,?,?,?,?)", arguments: [uid, exchangeID, action.rawValue, plan.title, try encoded(plan), plan.detail])
        return uid
    }
    func apply(_ db: Database, _ card: AskAction) throws {
        var shown = try JSONDecoder().decode(Plan.self, from: Data(card.target.utf8))
        guard let action = AskRecapAction(rawValue: card.kind) else { throw AskActionError.badArguments }
        let fresh = try plan(db, action: action, arguments: shown.arguments)
        guard fresh.ids == shown.ids, fresh.before == shown.before, fresh.context == shown.context, fresh.detail == shown.detail else {
            throw AskRecapError.reason("This topic or its memberships changed. Cancel this card and ask again.")
        }
        let store = PeopleTopicsStore(database: database)
        switch action {
        case .createTopic: _ = try store.createTopic(db, title: shown.arguments["title"]!)
        case .renameTopic: try store.renameTopic(db, id: shown.ids[0], to: shown.arguments["title"]!)
        case .pinTopic, .unpinTopic: try store.setPinned(db, id: shown.ids[0], action == .pinTopic)
        case .hideTopic, .showTopic: try store.setHidden(db, id: shown.ids[0], action == .hideTopic)
        case .mergeTopics: _ = try store.mergeTopics(db, keep: shown.ids[0], remove: shown.ids[1])
        case .deleteTopic: _ = try store.deleteTopic(db, id: shown.ids[0])
        case .addTopic: try store.add(db, conversation: shown.conversation!, toTopic: id(shown.arguments, "topic_id"))
        case .removeTopic: _ = try store.remove(db, conversation: shown.conversation!, fromTopic: id(shown.arguments, "topic_id"))
        case .setTopics:
            let wanted = Set(try wanted(shown.arguments))
            let current = Set(try Int64.fetchAll(db, sql: "SELECT thread_id FROM conversation_thread WHERE conversation_id=?", arguments: [shown.conversation!]))
            for tid in wanted.subtracting(current).sorted() { try store.add(db, conversation: shown.conversation!, toTopic: tid) }
            for tid in current.subtracting(wanted).sorted() { _ = try store.remove(db, conversation: shown.conversation!, fromTopic: tid) }
        default: throw AskActionError.badArguments
        }
        shown.after = try TopicActionSnapshot.capture(db, topics: shown.ids, conversation: shown.conversation, names: shown.names, retaining: shown.before)
        try db.execute(sql: "UPDATE ask_action SET target=?,state='added',detail='Applied · local change' WHERE uid=?", arguments: [try encoded(shown), card.uid])
    }
    func undo(_ db: Database, _ card: AskAction) throws {
        let plan = try JSONDecoder().decode(Plan.self, from: Data(card.target.utf8))
        guard let after = plan.after else { return }
        let current = try TopicActionSnapshot.capture(db, topics: plan.ids, conversation: plan.conversation, names: plan.names, retaining: plan.before)
        guard current.withoutSummaryState == after.withoutSummaryState else { throw AskRecapError.reason("These topics changed since this action. Undo cannot replace newer edits.") }
        try PeopleTopicsStore(database: database).undoTopics(db, before: plan.before, after: after)
        try db.execute(sql: "UPDATE ask_action SET state='undone',detail='Undone' WHERE uid=?", arguments: [card.uid])
    }
}
