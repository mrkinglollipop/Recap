import Foundation
import GRDB

/// Stored answers only. This reader never queues processing or writes a rollup.
struct SiriDayRecap {
    let day: String
    let header: String
    let page: DayPageContent
    /// The calendar date, "Tuesday, November 18", so Siri never has to work out what "Yesterday" meant.
    var date: String = ""
    /// The day's counted conversations, oldest first: the same set the day page counts.
    var conversations: [ConversationEntity] = []

    /// What Siri says aloud: the day's paragraph, or, before Recap has written it, which conversations the day holds.
    var dialogText: String {
        if let paragraph = page.paragraph { return paragraph }
        guard !conversations.isEmpty else { return "Not written yet" }
        let titles = conversations.map(\.title)
        let list = titles.count == 1 ? titles[0] : titles.dropLast().joined(separator: ", ") + " and " + titles[titles.count - 1]
        let count = conversations.count == 1 ? "1 conversation" : "\(conversations.count) conversations"
        let name = ["Today", "Yesterday"].contains(page.title) ? page.title.lowercased() : page.title
        return "Recap hasn't written the summary for \(name) yet. It has \(count): \(list)."
    }

    /// SIRI-DAY1: everything Recap holds for the day, for Siri's model to answer "what happened today" and
    /// "what were the key points" from Recap alone: the summary, its sections, Things to Remember, and each
    /// conversation with its time, place, people and gist.
    var toolText: String {
        var lines: [String] = []
        let when = date.isEmpty ? page.title : (date + (["Today", "Yesterday"].contains(page.title) ? " (\(page.title.lowercased()))" : ""))
        let counts = header.components(separatedBy: " · ").dropFirst().joined(separator: " · ")
        lines.append(counts.isEmpty ? when + ": no conversations." : when + ": " + counts + ".")
        if let paragraph = page.paragraph {
            lines.append("Summary: " + paragraph)
        } else if !conversations.isEmpty {
            lines.append("Summary: not written yet. Use the conversations below.")
        }
        for section in page.sections where !section.lines.isEmpty {
            lines.append(section.title + ":")
            lines += section.lines.map { "- " + $0.text }
        }
        if !page.remember.isEmpty {
            lines.append("Things to remember:")
            lines += page.remember.map { "- " + $0.line.text + ($0.detail.isEmpty ? "" : " (" + $0.detail + ")") }
        }
        if !conversations.isEmpty {
            lines.append("Conversations:")
            lines += conversations.map { item in
                var head = item.subtitle
                if !item.people.isEmpty { head += " · with " + item.people.joined(separator: ", ") }
                return "- " + head + ": " + item.title + (item.gist.isEmpty ? "" : ". " + item.gist)
            }
        }
        return lines.joined(separator: "\n")
    }
}

/// TTR1: the day page's Things to Remember, as stored. Empty when the day has no rollup yet or nothing proven.
struct SiriRemembered {
    let day: String
    let title: String
    let header: String
    let paragraph: String
    let items: [DayPageContent.Remembered]
    let emptyDialog: String
    var dialogText: String { items.isEmpty ? emptyDialog : items.map(\.line.text).joined(separator: "\n") }
}

struct SiriFollowUp: Identifiable {
    let entity: FollowUpEntity
    let conversationID: String
    let conversationTitle: String
    let weekday: String
    let anchor: RollupStore.Anchor?
    var id: String { entity.id }
    var meta: String { weekday + " · " + conversationTitle }
}

struct SiriPromised {
    let title: String
    let rows: [SiriFollowUp]
    let emptyDialog: String
    /// Set for a person's list: tapping the card opens that person's page. A day's list has none.
    var person: PersonEntity? = nil
    var dialogText: String { rows.isEmpty ? emptyDialog : rows.map(\.entity.words).joined(separator: "\n") }
}

/// Key details a day's recaps marked worth finding again, as one spoken list.
struct SiriKeyDetails {
    let title: String
    let rows: [String]
    let emptyDialog: String
    /// At most this many are read aloud.
    static let spokenLimit = 8
    var dialogText: String { rows.isEmpty ? emptyDialog : rows.prefix(Self.spokenLimit).joined(separator: "\n") }
}

struct SiriRecapContent {
    let database: RecapDatabase

    /// The key details of a day's conversations, in the order they were said. Read from stored recaps only.
    func keyDetails(day: String? = nil, now: Date = .now, timeZone: TimeZone = .current, locale: Locale = .current) throws -> SiriKeyDetails {
        let key = day ?? DayLine.dayKey(for: now, timeZone: timeZone)
        let title = DayPageContent.make(day: key, counts: .init(conversations: 0, minutes: 0, places: 0), rollup: nil,
                                        now: now, timeZone: timeZone, locale: locale).title
        let rows = try database.queue.read { db -> [String] in
            var rows: [String] = []
            for id in try DayLine.conversationGroups(db, day: key, timeZone: timeZone).flatMap({ $0 }) {
                let layout = RecapLayout.decode(try String.fetchOne(db, sql: "SELECT layout FROM summary WHERE scope='conversation' AND scope_key=?",
                                                                    arguments: [String(id)]))
                let keys = Set((layout?.notes ?? [:]).filter { $0.value.key == true }.map(\.key))
                guard !keys.isEmpty else { continue }
                for row in try Row.fetchAll(db, sql: """
                    SELECT uid,text,owner_state FROM item WHERE conversation_id=? AND kind!='promise' AND dup_of IS NULL AND owner_state!='dropped'
                    ORDER BY id
                    """, arguments: [id]) where keys.contains(row["uid"] as String) {
                    let text: String = row["text"]
                    rows.append((row["owner_state"] as String) == "edited" ? text : SummaryNames.clean(text))
                }
            }
            return rows
        }
        return SiriKeyDetails(title: title, rows: rows,
                              emptyDialog: title == "Today" ? "No key details today yet." : "No key details for \(title).")
    }

    func day(_ key: String? = nil, now: Date = .now, timeZone: TimeZone = .current, locale: Locale = .current) throws -> SiriDayRecap {
        let key = key ?? DayLine.dayKey(for: now, timeZone: timeZone)
        let store = ProcessingStore(database: database)
        let page = try DayModel.loadPage(store: store, day: key, now: now, locale: locale, timeZone: timeZone)
        let counts = try DayLine.counts(store: store, day: key, timeZone: timeZone)
        let header = page.title + (counts.conversations > 0 ? " · " + counts.text : "")
        // The same cards Today shows: an ongoing talk held as several open rows is one conversation.
        let groups = try database.queue.read { try DayLine.conversationGroups($0, day: key, timeZone: timeZone) }
        let entities = try groups.isEmpty ? [] : SiriEntityStore(database: database).conversations(identifiers: groups.flatMap { $0 }.map(String.init))
        let byID = Dictionary(entities.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let conversations = groups.compactMap { group in SiriEntityStore.folded(group.compactMap { byID[String($0)] }) }
        return SiriDayRecap(day: key, header: header, page: page, date: Self.calendarDate(key, timeZone: timeZone, locale: locale),
                            conversations: conversations)
    }

    /// "Tuesday, November 18, 2026" for a day key; empty for a key that isn't a date.
    static func calendarDate(_ key: String, timeZone: TimeZone = .current, locale: Locale = .current) -> String {
        guard let date = RollupScopes.date(key, timeZone: timeZone) else { return "" }
        let formatter = DateFormatter()
        formatter.locale = locale; formatter.timeZone = timeZone
        formatter.setLocalizedDateFormatFromTemplate("EEEEMMMMdyyyy")
        return formatter.string(from: date)
    }

    /// The day page's Things to Remember, read from the same stored page as `day`. Never queues processing.
    func remembered(_ key: String? = nil, now: Date = .now, timeZone: TimeZone = .current, locale: Locale = .current) throws -> SiriRemembered {
        let recap = try day(key, now: now, timeZone: timeZone, locale: locale)
        let title = recap.page.title
        return SiriRemembered(day: recap.day, title: title, header: recap.header, paragraph: recap.page.paragraph ?? "",
                              items: recap.page.remember,
                              emptyDialog: title == "Today" ? "Nothing to remember today." : "Nothing to remember for \(title).")
    }

    /// Slice 2 indexes promises in both directions. A spoken answer is specifically what I owe.
    func followUps(person: PersonEntity) throws -> SiriPromised {
        SiriPromised(title: person.name, rows: try rows(personID: person.id), emptyDialog: "No follow-ups for \(person.name).", person: person)
    }

    func followUps(day: String? = nil, now: Date = .now, timeZone: TimeZone = .current, locale: Locale = .current) throws -> SiriPromised {
        let key = day ?? DayLine.dayKey(for: now, timeZone: timeZone)
        let title = DayPageContent.make(day: key, counts: .init(conversations: 0, minutes: 0, places: 0), rollup: nil,
                                        now: now, timeZone: timeZone, locale: locale).title
        return SiriPromised(title: title, rows: try rows(dueDay: key, timeZone: timeZone, locale: locale),
                            emptyDialog: title == "Today" ? "Nothing due today." : "Nothing due \(title).")
    }

    func rows(personID: String? = nil, dueDay: String? = nil, identifier: String? = nil,
              timeZone: TimeZone = .current, locale: Locale = .current) throws -> [SiriFollowUp] {
        try database.queue.read { db in
            var filter = ""
            var arguments = StatementArguments()
            if let personID { filter += " AND i.person_id=?"; arguments += [personID] }
            if let dueDay { filter += " AND i.due_date=?"; arguments += [dueDay] }
            if let identifier { filter += " AND i.uid=?"; arguments += [identifier] }
            let formatter = DateFormatter()
            formatter.locale = locale; formatter.timeZone = timeZone
            formatter.setLocalizedDateFormatFromTemplate("EEE")
            return try Row.fetchAll(db, sql: """
                SELECT i.uid,i.text,i.due_date,i.id AS item_id,c.id AS conversation_id,c.start_time,
                  p.name,s.body FROM item i JOIN conversation c ON c.id=i.conversation_id
                LEFT JOIN person p ON p.id=i.person_id
                LEFT JOIN summary s ON s.scope='conversation' AND s.scope_key=CAST(c.id AS TEXT)
                WHERE i.kind='promise' AND i.direction='i_owe' AND i.dup_of IS NULL AND i.owner_state!='dropped'
                  AND \(DayLine.countedConversation) \(filter)
                ORDER BY c.start_time DESC,i.id DESC LIMIT 5
                """, arguments: arguments).map { row in
                let start: Int64 = row["start_time"]
                let date = Date(timeIntervalSince1970: Double(start) / 1000)
                let source = try Row.fetchOne(db, sql: """
                    SELECT src.segment_id,src.start_time,src.end_time FROM item_source src
                    JOIN segment s ON s.id=src.segment_id WHERE src.item_id=?
                    ORDER BY src.start_time,src.end_time,s.uid LIMIT 1
                    """, arguments: [row["item_id"] as Int64])
                let anchor = source.map { RollupStore.Anchor(segmentID: $0["segment_id"], startTime: $0["start_time"], endTime: $0["end_time"]) }
                return SiriFollowUp(entity: FollowUpEntity(id: row["uid"], words: row["text"], person: row["name"] ?? "",
                                                           day: DayLine.dayKey(for: date, timeZone: timeZone), saidDate: row["due_date"]),
                                    conversationID: String(row["conversation_id"] as Int64),
                                    conversationTitle: SiriEntityStore.object(row["body"])["title"] as? String ?? "Conversation",
                                    weekday: formatter.string(from: date), anchor: anchor)
            }
        }
    }
}
