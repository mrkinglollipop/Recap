import Foundation
import GRDB

/// The read-tool URL contract in server/recap_server/mcp_links.py.
enum MCPRecapLink {
    enum Destination: Equatable {
        case conversation(Int64), day(String), week(String), person(Int64), topic(Int64)
    }
    static func destination(url: URL) -> Destination? {
        guard url.scheme == RecapIdentity.urlScheme,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = components.host else { return nil }
        let name = ["day", "week"].contains(host) ? "date" : "id"
        let values = (components.queryItems ?? []).filter { $0.name == name }
        guard values.count == 1, let value = values.first?.value, !value.isEmpty else { return nil }
        switch host {
        case "conversation", "person", "topic":
            guard let id = Int64(value), id > 0 else { return nil }
            switch host {
            case "conversation": return .conversation(id)
            case "person": return .person(id)
            default: return .topic(id)
            }
        case "day", "week":
            guard RollupScopes.date(value, timeZone: .current) != nil else { return nil }
            return host == "day" ? .day(value) : .week(value)
        default: return nil
        }
    }
    static func target(url: URL, database: RecapDatabase) throws -> SiriOpening.Destination? {
        guard let destination = destination(url: url) else { return nil }
        switch destination {
        case .conversation(let id):
            return try SiriEntityStore(database: database).conversations(identifiers: [String(id)]).first.map { .conversation($0) }
        case .day(let day):
            guard try database.queue.read({ try DayLine.counts($0, day: day).conversations > 0 }) else { return nil }
            return .day(day)
        case .person(let id):
            guard try PeopleTopicsStore(database: database).people().contains(where: { $0.id == id }) else { return nil }
            return .person(id)
        case .topic(let id):
            guard try PeopleTopicsStore(database: database).topic(id) != nil else { return nil }
            return .topic(id)
        case .week(let monday):
            // No week screen yet: open the first day of that week that has conversations.
            let f = DateFormatter(); f.calendar = Calendar(identifier: .gregorian); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = .current; f.dateFormat = "yyyy-MM-dd"
            guard let start = f.date(from: monday) else { return nil }
            for offset in 0..<7 {
                guard let date = Calendar(identifier: .gregorian).date(byAdding: .day, value: offset, to: start) else { continue }
                let day = f.string(from: date)
                if try database.queue.read({ try DayLine.counts($0, day: day).conversations > 0 }) { return .day(day) }
            }
            return nil
        }
    }
    @MainActor @discardableResult
    static func open(_ url: URL, database: RecapDatabase? = nil, router: SiriOpening? = nil) -> Bool {
        guard destination(url: url) != nil else { return false }
        let router = router ?? .shared
        Task {
            let value = await Task.detached {
                guard let database = database ?? (try? RecapStorage.shared.get().database) else { return nil as SiriOpening.Destination? }
                return try? target(url: url, database: database)
            }.value
            if let value { router.open(value) }
        }
        return true
    }
}
