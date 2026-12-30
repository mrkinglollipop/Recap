import AppIntents
import CoreSpotlight
import Foundation

/// What the owner tagged this identity as (`person.kind`). A name and this kind are all Siri and Spotlight learn
/// about a profile: no facts, details or excerpts (PRF1).
enum PersonKind: String, AppEnum {
    case person
    case pet
    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Kind"
    static var caseDisplayRepresentations: [PersonKind: DisplayRepresentation] = [
        .person: "Person",
        .pet: "Pet"
    ]
}

struct PersonEntity: IndexedEntity, SiriIndexedContent {
    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Person"
    static var defaultQuery = PersonEntityQuery()
    // Declared per R155; the SDK exposes enforcement on AppIntent, not AppEntity. See SIRI2-REPORT.md.
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    let id: String
    @Property(title: "Name") var name: String
    @Property(title: "Kind") var kind: PersonKind
    /// "last mentioned Tue", or empty. "Mentioned" fits a pet, which is never one of the speakers.
    @Property(title: "Last mentioned") var lastMentioned: String
    /// "Pet · last mentioned Tue", "last mentioned Tue" for a person, "Pet" with nothing mentioned yet.
    var subtitle: String {
        [kind == .pet ? "Pet" : "", lastMentioned].filter { !$0.isEmpty }.joined(separator: " · ")
    }
    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", subtitle: "\(subtitle)")
    }
    @ComputedProperty(indexingKey: \.contentDescription)
    var indexedDescription: String { subtitle }
    var attributeSet: CSSearchableItemAttributeSet {
        let attributes = defaultAttributeSet
        attributes.title = name
        attributes.contentDescription = subtitle
        attributes.keywords = [name, kind == .pet ? "Pet" : "", lastMentioned].filter { !$0.isEmpty }
        return attributes
    }
    var indexedContent: [String] { [name, kind.rawValue, lastMentioned] }
    init(id: String, name: String, lastMentioned: String, kind: PersonKind = .person) {
        self.id = id
        self.name = name
        self.kind = kind
        self.lastMentioned = lastMentioned
    }
}

struct PersonEntityQuery: EntityStringQuery, @unchecked Sendable {
    // nil means the process database; tests inject their own in-memory database.
    let database: RecapDatabase?
    init() { database = nil }
    init(database: RecapDatabase) { self.database = database }
    func entities(for identifiers: [String]) async throws -> [PersonEntity] {
        try await Task.detached {
            let store = try SiriEntityStore(database: database ?? RecapStorage.shared.get().database)
            return try store.people().filter { identifiers.contains($0.id) }
        }.value
    }
    func entities(matching string: String) async throws -> [PersonEntity] {
        let values = try await suggestedEntities()
        return values.filter { entity in
            let text = entity.name + " " + entity.subtitle
            return text.localizedStandardContains(string)
        }
    }
    func suggestedEntities() async throws -> [PersonEntity] {
        try await Task.detached {
            let store = try SiriEntityStore(database: database ?? RecapStorage.shared.get().database)
            return try store.people()
        }.value
    }
}
