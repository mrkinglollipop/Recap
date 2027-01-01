import Foundation

/// Under the exact matches, the mirror ranks transcript lines that say the same thing in other words.
/// This needs a Recap account with Claude search consent and on-device-only off. Otherwise only exact matches show.
struct SearchMeaning: Sendable {
    /// The query, and the keys (`KeywordSearch.key`) of lines the exact search already shows.
    let run: @Sendable (_ query: String, _ excluding: Set<String>) async -> [KeywordSearch.Group]

    static func live(search: KeywordSearch) -> SearchMeaning {
        SearchMeaning { query, excluding in
            let client = AskSemanticSearch {
                guard let session = AccountCoordinator.shared?.ordinarySession,
                      let generation = MirrorUploader.shared?.askSearchConsent(for: session) else { return nil }
                return .init(session: session, consentGeneration: generation)
            }
            let semantic = AskSemanticSearch.Search(client: client, question: query, scope: .everything,
                                                    permitsNetwork: { !AccountSettings.standard.bool(forKey: "processing.onDeviceOnly") })
            let arguments: [String: Any] = ["kinds": [String](), "from": "", "to": "", "page": "", "query": query]
            guard let filters = AskSemanticSearch.Filters(arguments: arguments, timeZone: .current),
                  let results = await semantic.results(database: search.database, filters: filters), !Task.isCancelled else { return [] }
            do {
                let hits = try await search.database.queue.read { db in
                    try semantic.matches(db, store: ProcessingStore(database: search.database), results: results).map { match in
                        KeywordSearch.Hit(anchor: .init(segmentID: match.anchor.segmentID, start: match.anchor.startTime,
                                                        end: match.anchor.endTime, quote: match.anchor.quote),
                                          conversationID: match.importUID == nil ? match.conversationID : nil, importUID: match.importUID)
                    }
                }
                return try search.groups(for: hits, excluding: excluding)
            } catch {
                return []
            }
        }
    }
}
