import AppIntents
import CoreSpotlight
import Foundation

struct TopicEntity: IndexedEntity, SiriIndexedContent {
    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Topic"
    static var defaultQuery = TopicEntityQuery()
    // Declared per R155; the SDK exposes enforcement on AppIntent, not AppEntity. See SIRI2-REPORT.md.
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    let id: String
    @Property(title: "Title") var title: String
    @Property(title: "Where it stands") var standing: String
    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(title)", subtitle: "\(standing)")
    }
    @ComputedProperty(indexingKey: \.contentDescription)
    var indexedDescription: String { standing }
    var attributeSet: CSSearchableItemAttributeSet {
        let attributes = defaultAttributeSet
        attributes.title = title
        attributes.contentDescription = standing
        attributes.keywords = [title, standing]
        return attributes
    }
    var indexedContent: [String] { [title, standing] }
    init(id: String, title: String, standing: String) {
        self.id = id
        self.title = title
        self.standing = standing
    }
}

struct TopicEntityQuery: EntityStringQuery, @unchecked Sendable {
    // nil means the process database; tests inject their own in-memory database.
    let database: RecapDatabase?
    init() { database = nil }
    init(database: RecapDatabase) { self.database = database }
    func entities(for identifiers: [String]) async throws -> [TopicEntity] {
        try await Task.detached {
            let store = try SiriEntityStore(database: database ?? RecapStorage.shared.get().database)
            return try store.topics().filter { identifiers.contains($0.id) }
        }.value
    }
    func entities(matching string: String) async throws -> [TopicEntity] {
        let values = try await suggestedEntities()
        return values.filter { entity in
            let text = entity.title + " " + entity.standing
            return text.localizedStandardContains(string)
        }
    }
    func suggestedEntities() async throws -> [TopicEntity] {
        try await Task.detached {
            let store = try SiriEntityStore(database: database ?? RecapStorage.shared.get().database)
            return try store.topics()
        }.value
    }
}
