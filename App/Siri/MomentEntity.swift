import AppIntents
import CoreSpotlight
import CoreTransferable
import Foundation

struct MomentEntity: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Moment"
    static var defaultQuery = MomentEntityQuery()
    // Declared per R155; the SDK exposes enforcement on AppIntent, not AppEntity. See SIRI2-REPORT.md.
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    let id: String
    @Property(title: "Text") var text: String
    @Property(title: "Conversation") var conversationTitle: String
    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(text)", subtitle: "\(conversationTitle)")
    }
    init(id: String, text: String, conversationTitle: String) {
        self.id = id
        self.text = text
        self.conversationTitle = conversationTitle
    }
    init(line: TranscriptChunk, conversationTitle: String) {
        self.init(id: "\(Int64((line.start * 1000).rounded()))-\(Int64((line.end * 1000).rounded()))",
                  text: line.text, conversationTitle: conversationTitle)
    }
    var startMilliseconds: Int64? {
        let parts = id.split(separator: "-")
        guard parts.count == 2, let start = Int64(parts[0]), let end = Int64(parts[1]), end >= start else { return nil }
        return start
    }
}

/// SIRI273-9: a moment goes to another app as its words.
extension MomentEntity: Transferable {
    static var transferRepresentation: some TransferRepresentation {
        ProxyRepresentation { (item: MomentEntity) in item.text }
    }
}

struct MomentEntityQuery: EntityStringQuery, @unchecked Sendable {
    // nil means the process database; tests inject their own in-memory database.
    let database: RecapDatabase?
    init() { database = nil }
    init(database: RecapDatabase) { self.database = database }
    func entities(for identifiers: [String]) async throws -> [MomentEntity] {
        try await Task.detached {
            let store = try SiriEntityStore(database: database ?? RecapStorage.shared.get().database)
            return try store.moments(identifiers: identifiers)
        }.value
    }
    func entities(matching string: String) async throws -> [MomentEntity] {
        try await Task.detached {
            let store = try SiriEntityStore(database: database ?? RecapStorage.shared.get().database)
            return try store.moments(matching: string)
        }.value
    }
    func suggestedEntities() async throws -> [MomentEntity] {
        try await Task.detached {
            let store = try SiriEntityStore(database: database ?? RecapStorage.shared.get().database)
            return try store.moments()
        }.value
    }
}
