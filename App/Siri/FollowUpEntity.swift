import AppIntents
import CoreSpotlight
import Foundation

struct FollowUpEntity: IndexedEntity, SiriIndexedContent {
    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Follow-up"
    static var defaultQuery = FollowUpEntityQuery()
    // Declared per R155; the SDK exposes enforcement on AppIntent, not AppEntity. See SIRI2-REPORT.md.
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    let id: String
    @Property(title: "Words") var words: String
    @Property(title: "Person") var person: String
    @Property(title: "Day") var day: String
    @Property(title: "Said date") var saidDate: String
    var subtitle: String { [person, day].filter { !$0.isEmpty }.joined(separator: " · ") }
    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(words)", subtitle: "\(subtitle)")
    }
    @ComputedProperty(indexingKey: \.contentDescription)
    var indexedDescription: String { words }
    var attributeSet: CSSearchableItemAttributeSet {
        let attributes = defaultAttributeSet
        attributes.title = words
        attributes.contentDescription = words
        attributes.keywords = [person, day, saidDate]
        return attributes
    }
    var indexedContent: [String] { [words, person, day, saidDate] }
    init(id: String, words: String, person: String, day: String, saidDate: String) {
        self.id = id
        self.words = words
        self.person = person
        self.day = day
        self.saidDate = saidDate
    }
}

struct FollowUpEntityQuery: EntityStringQuery, @unchecked Sendable {
    // nil means the process database; tests inject their own in-memory database.
    let database: RecapDatabase?
    init() { database = nil }
    init(database: RecapDatabase) { self.database = database }
    func entities(for identifiers: [String]) async throws -> [FollowUpEntity] {
        try await Task.detached {
            let store = try SiriEntityStore(database: database ?? RecapStorage.shared.get().database)
            return try store.followUps().filter { identifiers.contains($0.id) }
        }.value
    }
    func entities(matching string: String) async throws -> [FollowUpEntity] {
        let values = try await suggestedEntities()
        return values.filter { entity in
            let text = entity.words + " " + entity.person + " " + entity.day + " " + entity.saidDate
            return text.localizedStandardContains(string)
        }
    }
    func suggestedEntities() async throws -> [FollowUpEntity] {
        try await Task.detached {
            let store = try SiriEntityStore(database: database ?? RecapStorage.shared.get().database)
            return try store.followUps()
        }.value
    }
}
