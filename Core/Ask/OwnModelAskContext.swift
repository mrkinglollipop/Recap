import Foundation
import GRDB

/// Captures only what a personal answer is allowed to use. Nothing from the shared Ask prompt (SQL,
/// screen titles, attachments, tool results or other providers' history) is sent to the computer.
struct OwnModelAskContext {
    struct History: Equatable {
        let question: String
        let answer: String
        let sources: [AskStore.Anchor]
        let inputs: [AskStore.Anchor]
    }

    let question: String
    let scope: AskStore.Scope
    let selectionID: String
    let timeZone: TimeZone
    let passages: [OwnModelAskEvidence.Passage]
    let history: History?
    private static let historyInputLimit = 40

    static func prepare(_ db: Database, exchange: AskService.ExchangeID, selectionID: String, question: String,
                        scope: AskStore.Scope, timeZone: TimeZone, evidence: OwnModelAskEvidence) throws -> Self {
        try requireCurrent(db, exchange: exchange, question: question, scope: scope, selectionID: selectionID)
        let kept = try AskKeptPrivate(db)
        guard try scopeAllowed(db, scope, kept: kept) else {
            return .init(question: question, scope: scope, selectionID: selectionID, timeZone: timeZone,
                         passages: [], history: nil)
        }
        var history = try eligibleHistory(db, exchange: exchange, scope: scope, selectionID: selectionID,
                                          evidence: evidence, kept: kept)
        var passages = try evidence.retrieve(db, question: question, scope: scope, previousQuestion: history?.question,
                                             previousAnswer: history?.answer, previousSources: history?.sources ?? [],
                                             timeZone: timeZone)
        // If any prior citation no longer belongs in the current scope, do not replay that turn's words either.
        if let previous = history, !previous.sources.allSatisfy({ source in passages.contains { $0.anchor == source } }) {
            history = nil
            passages = try evidence.retrieve(db, question: question, scope: scope, previousQuestion: nil,
                                             previousAnswer: nil, previousSources: [], timeZone: timeZone)
        }
        return .init(question: question, scope: scope, selectionID: selectionID, timeZone: timeZone,
                     passages: passages, history: history)
    }

    func check(_ db: Database, exchange: AskService.ExchangeID, sent: [OwnModelAskEvidence.Passage], evidence: OwnModelAskEvidence) throws {
        try Task.checkCancellation()
        try Self.requireCurrent(db, exchange: exchange, question: question, scope: scope, selectionID: selectionID)
        let kept = try AskKeptPrivate(db)
        guard try Self.scopeAllowed(db, scope, kept: kept) || (sent.isEmpty && history == nil),
              try evidence.checkPassages(db, passages: sent, scope: scope, kept: kept, timeZone: timeZone) else {
            throw OwnModelError.privacyChanged
        }
        if let history {
            guard try Self.eligibleHistory(db, exchange: exchange, scope: scope, selectionID: selectionID,
                                          evidence: evidence, kept: kept) == history else { throw OwnModelError.privacyChanged }
        }
    }

    private static func eligibleHistory(_ db: Database, exchange: AskService.ExchangeID, scope: AskStore.Scope,
                                        selectionID: String, evidence: OwnModelAskEvidence, kept: AskKeptPrivate) throws -> History? {
        guard try scopeAllowed(db, scope, kept: kept),
              let row = try Row.fetchOne(db, sql: """
                SELECT * FROM ask_exchange
                WHERE thread_id=? AND id<? AND state='answered'
                ORDER BY id DESC LIMIT 1
                """, arguments: [exchange.threadID, exchange.id]),
              (row["own_model_selection"] as String?) == selectionID, Self.scope(row) == scope else { return nil }
        let id: Int64 = row["id"], count: Int = row["sent_lines"]
        // Old tool answers and abstentions do not make grounded follow-up history. Refuse an incomplete
        // provenance set rather than replaying words that may have relied on a now-private or deleted input.
        guard (1...historyInputLimit).contains(count) else { return nil }
        let rows = try Row.fetchAll(db, sql: """
            SELECT segment_id,start_time,end_time FROM ask_exchange_input
            WHERE exchange_id=? AND kind='context' ORDER BY segment_id,start_time,end_time
            """, arguments: [id])
        guard rows.count == count else { return nil }
        let spans = rows.compactMap { input -> AnchorKey? in
            guard let segment: Int64 = input["segment_id"], let start: Int64 = input["start_time"],
                  let end: Int64 = input["end_time"] else { return nil }
            return AnchorKey(segmentID: segment, start: start, end: end)
        }
        guard spans.count == count,
              let inputs = try evidence.eligibleAnchors(db, spans: spans, scope: scope, kept: kept) else { return nil }
        let sources = try Row.fetchAll(db, sql: """
            SELECT segment_id,start_time,end_time,quote FROM ask_exchange_source
            WHERE exchange_id=? ORDER BY start_time,end_time,segment_id,ref
            """, arguments: [id]).map {
                AskStore.Anchor(segmentID: $0["segment_id"], startTime: $0["start_time"], endTime: $0["end_time"], quote: $0["quote"])
            }
        guard !sources.isEmpty, sources.allSatisfy(inputs.contains) else { return nil }
        return .init(question: row["question"], answer: AskCitations.strip(row["answer"]), sources: sources, inputs: inputs)
    }

    private static func requireCurrent(_ db: Database, exchange: AskService.ExchangeID, question: String,
                                       scope: AskStore.Scope, selectionID: String) throws {
        guard let row = try Row.fetchOne(db, sql: """
                SELECT * FROM ask_exchange WHERE id=? AND uid=? AND thread_id=? AND state='asking'
                """, arguments: [exchange.id, exchange.uid, exchange.threadID]) else { throw AskStore.StoreError.notFound }
        guard (row["own_model_selection"] as String?) == selectionID, (row["question"] as String) == question,
              Self.scope(row) == scope else { throw OwnModelError.privacyChanged }
    }

    private static func scopeAllowed(_ db: Database, _ scope: AskStore.Scope, kept: AskKeptPrivate) throws -> Bool {
        switch scope {
        case .conversation(let start, let end):
            let lanes = try Row.fetchAll(db, sql: """
                SELECT c.import_id FROM conversation c
                WHERE c.start_time=? AND c.end_time=? AND c.state!='merged' AND \(ConversationOperations.shownSQL)
                """, arguments: [start, end])
            return lanes.contains { !kept.covers(start: start, end: end, importID: $0["import_id"]) }
        case .topic(let id):
            return !kept.topicIDs.contains(id)
        case .everything, .person:
            return true
        }
    }

    private static func scope(_ row: Row) -> AskStore.Scope? {
        switch row["scope_kind"] as String {
        case "everything": return .everything
        case "conversation":
            guard let start: Int64 = row["scope_start"], let end: Int64 = row["scope_end"] else { return nil }
            return .conversation(start: start, end: end)
        case "topic": return (row["scope_topic_id"] as Int64?).map { .topic(id: $0) }
        case "person": return (row["scope_person_id"] as Int64?).map { .person(id: $0) }
        default: return nil
        }
    }
}