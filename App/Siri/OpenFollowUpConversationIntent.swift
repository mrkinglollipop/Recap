import AppIntents
import GRDB

/// Each follow-up row opens the conversation it was said in (R167), with the existing search-line focus. No playback.
struct OpenFollowUpConversationIntent: AppIntent, @unchecked Sendable {
    static var title: LocalizedStringResource = "Open Follow-up Conversation"
    static var description = IntentDescription("Open the conversation where a follow-up was said, at the line that says it.")
    static var isDiscoverable: Bool = false
    static var openAppWhenRun: Bool = true
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    @Parameter(title: "Follow-up", description: "The follow-up whose conversation to open.") var followUp: FollowUpEntity
    let database: RecapDatabase?
    init() { database = nil }
    init(followUp: FollowUpEntity, database: RecapDatabase? = nil) { self.database = database; self.followUp = followUp }
    @MainActor
    func perform() async throws -> some IntentResult {
        let id = followUp.id, database = database
        let target = try await Task.detached { () -> (ConversationEntity, RollupStore.Anchor?)? in
            let database = try database ?? RecapStorage.shared.get().database
            guard let row = try SiriRecapContent(database: database).rows(identifier: id).first,
                  let conversation = try SiriEntityStore(database: database).conversations(identifiers: [row.conversationID]).first else { return nil }
            // Sources can begin inside a transcript chunk; focus the containing line the way search does.
            let line = try row.anchor.map { source in
                try database.queue.read { db in
                    let chunk = try Row.fetchOne(db, sql: """
                        SELECT CAST(round(start_time*1000) AS INTEGER) AS start_ms,
                          CAST(round(end_time*1000) AS INTEGER) AS end_ms FROM transcript_chunk
                        WHERE segment_id=? AND CAST(round(start_time*1000) AS INTEGER)<=?
                          AND CAST(round(end_time*1000) AS INTEGER)>? ORDER BY start_time DESC,id DESC LIMIT 1
                        """, arguments: [source.segmentID, source.startTime, source.startTime])
                    return chunk.map { RollupStore.Anchor(segmentID: source.segmentID, startTime: $0["start_ms"], endTime: $0["end_ms"]) } ?? source
                }
            }
            return (conversation, line)
        }.value
        if let (conversation, anchor) = target { SiriOpening.shared.open(.conversation(conversation), at: anchor) }
        return .result()
    }
}

/// The day's promised snippet, outside its rows, only brings Recap forward. A person's snippet opens their page instead (R167, amended).
struct OpenRecapSnippetIntent: AppIntent {
    static var title: LocalizedStringResource = "Open Recap"
    static var description = IntentDescription("Bring Recap to the front.")
    static var isDiscoverable: Bool = false
    static var openAppWhenRun: Bool = true
    func perform() async throws -> some IntentResult { .result() }
}
