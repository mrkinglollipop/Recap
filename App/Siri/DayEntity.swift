import AppIntents
import CoreSpotlight
import Foundation

struct DayEntity: IndexedEntity, SiriIndexedContent {
    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Day"
    static var defaultQuery = DayEntityQuery()
    // Declared per R155; the SDK exposes enforcement on AppIntent, not AppEntity. See SIRI2-REPORT.md.
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    let id: String
    @Property(title: "Day") var line: String
    @Property(title: "Paragraph") var paragraph: String
    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(line)")
    }
    @ComputedProperty(indexingKey: \.contentDescription)
    var indexedDescription: String { paragraph }
    var attributeSet: CSSearchableItemAttributeSet {
        let attributes = defaultAttributeSet
        attributes.title = line
        attributes.contentDescription = paragraph
        attributes.keywords = [id, line]
        return attributes
    }
    var indexedContent: [String] { [line, paragraph] }
    init(id: String, line: String, paragraph: String) {
        self.id = id
        self.line = line
        self.paragraph = paragraph
    }
}

struct DayEntityQuery: EntityStringQuery, @unchecked Sendable {
    // nil means the process database; tests inject their own in-memory database.
    let database: RecapDatabase?
    init() { database = nil }
    init(database: RecapDatabase) { self.database = database }
    func entities(for identifiers: [String]) async throws -> [DayEntity] {
        try await Task.detached {
            let store = try SiriEntityStore(database: database ?? RecapStorage.shared.get().database)
            return try store.days().filter { identifiers.contains($0.id) }
        }.value
    }
    func entities(matching string: String) async throws -> [DayEntity] {
        let values = try await suggestedEntities()
        let relative = Self.relativeDays(string, now: .now, timeZone: .current)
        return values.filter { entity in
            let text = entity.line + " " + entity.paragraph
            return relative.contains(entity.id) || text.localizedStandardContains(string)
        }
    }

    /// SIRI-DAY1: a day's line holds its calendar date, so "today" and "yesterday" are matched here, against
    /// the day keys they mean now.
    static func relativeDays(_ string: String, now: Date, timeZone: TimeZone) -> Set<String> {
        var keys = Set<String>()
        if string.localizedStandardContains("today") { keys.insert(DayLine.dayKey(for: now, timeZone: timeZone)) }
        if string.localizedStandardContains("yesterday") { keys.insert(DayLine.dayKey(daysBefore: 1, of: now, timeZone: timeZone)) }
        return keys
    }
    func suggestedEntities() async throws -> [DayEntity] {
        try await Task.detached {
            let store = try SiriEntityStore(database: database ?? RecapStorage.shared.get().database)
            return try store.days()
        }.value
    }
}
