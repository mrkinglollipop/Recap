import Foundation

/// SIRI273-9: export a Siri conversation entity using the Share menu's `RecapPDFShare` and `RecapMarkdownShare`
/// so the content matches the share sheet. The owner line belongs only to family shares (`SharedRecap.ownerLine`).
enum SiriRecapShare {
    enum ShareError: LocalizedError {
        case gone
        var errorDescription: String? { "That conversation isn't in Recap any more." }
    }

    /// The recap card the share files read from, and the database they read the recap from.
    struct Source: @unchecked Sendable {
        let conversation: RecapConversation
        let database: RecapDatabase
    }

    /// Finds the card the Share menu would share. The stored row is re-read first so a merged
    /// conversation resolves to the one it became.
    static func resolve(for entity: ConversationEntity, database: RecapDatabase? = nil) async throws -> Source {
        try await Task.detached(priority: .userInitiated) { () throws -> Source in
            let storage = try RecapStorage.shared.get()
            let db = database ?? storage.database
            guard let live = try SiriEntityStore(database: db).conversations(identifiers: [entity.id]).first else { throw ShareError.gone }
            let repository = try TranscriptRepository(database: db, root: storage.root, rewriteAfterCommit: false)
            let cards = try ConversationGrouping.foldOngoing(repository.recapConversations())
            guard let card = SiriOpening.conversation(live, in: cards) else { throw ShareError.gone }
            return Source(conversation: card, database: db)
        }.value
    }

    /// The polished recap PDF, written to the same temporary folder the Share menu uses.
    static func pdf(for entity: ConversationEntity) async throws -> URL {
        let source = try await resolve(for: entity)
        let share = RecapPDFShare(conversation: source.conversation, detail: ProcessingStore.RecapDetail(), database: source.database)
        return try await share.prepared()
    }

    /// The Markdown text "Share as Text" sends.
    static func text(for entity: ConversationEntity) async throws -> String {
        let source = try await resolve(for: entity)
        let share = RecapMarkdownShare(conversation: source.conversation, detail: ProcessingStore.RecapDetail(), database: source.database)
        let prepared = try await share.prepared()
        return prepared.text
    }
}
