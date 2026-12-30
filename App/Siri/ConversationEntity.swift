import AppIntents
import CoreSpotlight
import CoreTransferable
import Foundation
import UniformTypeIdentifiers

struct ConversationEntity: IndexedEntity, SiriIndexedContent {
    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Conversation"
    static var defaultQuery = ConversationEntityQuery()
    // Declared per R155; the SDK exposes enforcement on AppIntent, not AppEntity. See SIRI2-REPORT.md.
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    let id: String
    @Property(title: "Title") var title: String
    @Property(title: "Gist") var gist: String
    @Property(title: "Day") var day: String
    @Property(title: "Place") var place: String
    @Property(title: "People") var people: [String]
    let startMs: Int64
    let endMs: Int64
    let importUID: String?
    let subtitle: String
    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(title)", subtitle: "\(subtitle)")
    }
    @ComputedProperty(indexingKey: \.contentDescription)
    var indexedDescription: String { gist }
    var attributeSet: CSSearchableItemAttributeSet {
        let attributes = defaultAttributeSet
        attributes.title = title
        attributes.contentDescription = gist
        attributes.keywords = [day, place] + people
        attributes.startDate = Date(timeIntervalSince1970: Double(startMs) / 1000)
        attributes.namedLocation = place
        return attributes
    }
    var indexedContent: [String] { [title, gist, day, place, subtitle, String(startMs), String(endMs), importUID ?? ""] + people }
    init(id: String, title: String, gist: String, day: String, place: String, people: [String], startMs: Int64, endMs: Int64, importUID: String? = nil, subtitle: String) {
        self.id = id
        self.startMs = startMs; self.endMs = endMs; self.importUID = importUID; self.subtitle = subtitle
        self.title = title
        self.gist = gist
        self.day = day
        self.place = place
        self.people = people
    }
}

/// SIRI273-9: lets Siri hand a recap to another app. The PDF comes first, matching "Share Recap";
/// the Markdown matches "Share as Text". Both are built on demand from the current recap.
/// Plain `Transferable` conformance is available on iOS 16, so no availability gate is needed.
extension ConversationEntity: Transferable {
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .pdf) { item in
            let url = try await SiriRecapShare.pdf(for: item)
            return SentTransferredFile(url)
        }
        ProxyRepresentation { (item: ConversationEntity) in try await SiriRecapShare.text(for: item) }
    }
}

struct ConversationEntityQuery: EntityStringQuery, @unchecked Sendable {
    // nil means the process database; tests inject their own in-memory database.
    let database: RecapDatabase?
    init() { database = nil }
    init(database: RecapDatabase) { self.database = database }
    func entities(for identifiers: [String]) async throws -> [ConversationEntity] {
        try await Task.detached {
            let store = try SiriEntityStore(database: database ?? RecapStorage.shared.get().database)
            return try store.conversations(identifiers: identifiers)
        }.value
    }
    func entities(matching string: String) async throws -> [ConversationEntity] {
        let values = try await suggestedEntities()
        return values.filter { entity in
            let text = entity.title + " " + entity.gist + " " + entity.day + " " + entity.place + " " + entity.people.joined(separator: " ")
            return text.localizedStandardContains(string)
        }
    }
    func suggestedEntities() async throws -> [ConversationEntity] {
        try await Task.detached {
            let store = try SiriEntityStore(database: database ?? RecapStorage.shared.get().database)
            return try store.conversations()
        }.value
    }
}
