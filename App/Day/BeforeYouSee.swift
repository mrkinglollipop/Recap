import Foundation
import GRDB

/// "Before you see them": under a Coming up event with someone Recap knows, one line from the
/// owner's last talk with them (a date, an amount, a changed plan, a promise), which opens that conversation. Everything is
/// read from what is already stored on the phone, with no AI call and no new table. Only clear matches count: an invitee
/// whose contact is linked to a person, or whose name is exactly one person's name. Calendar invitees never label voices;
/// this only reads. With no good detail, or no clear person, the event shows nothing extra.
enum BeforeYouSee {
    /// A talk older than this is not "last time"; the line stays off.
    static let window: Int64 = 90 * 86_400_000
    /// The same bar Today's glance uses for Things to Remember (`DayRemember.glanceWeight`).
    static let bar = DayRemember.glanceWeight

    /// One invitee as the calendar gives them: a display name and a `mailto:` or `tel:` address, either may be missing.
    struct Invitee: Equatable {
        var name: String?
        var address: String?
    }

    /// The events with their last-talk line attached. Only events still to come with invitees are read.
    static func attaching(_ db: Database, to events: [DayComingUp.Event], now: Date, timeZone: TimeZone, locale: Locale,
                          directory: ContactDirectory = .shared) throws -> [DayComingUp.Event] {
        try events.map { event in
            guard event.end > now, !event.invitees.isEmpty else { return event }
            var event = event
            event.lastTalk = try lastTalk(db, invitees: event.invitees, now: now, timeZone: timeZone, locale: locale, directory: directory)
            return event
        }
    }

    /// The best line across the event's matched people: the most recent last talk that has a good detail.
    static func lastTalk(_ db: Database, invitees: [Invitee], now: Date, timeZone: TimeZone, locale: Locale,
                         directory: ContactDirectory = .shared) throws -> DayPageContent.LastTalk? {
        var best: (start: Int64, talk: DayPageContent.LastTalk)?
        for person in try people(db, invitees: invitees, directory: directory) {
            guard let found = try lastTalk(db, person: person, now: now, timeZone: timeZone, locale: locale) else { continue }
            if best == nil || found.start > best!.start { best = found }
        }
        return best?.talk
    }

    /// The people the invitees clearly are. A linked contact wins; otherwise the invitee's name must be exactly one
    /// person's name, and never where the owner unlinked that contact. The owner, pets and ambiguous names never match.
    static func people(_ db: Database, invitees: [Invitee], directory: ContactDirectory = .shared) throws -> [(id: Int64, name: String)] {
        let index = directory.current
        var contactIDs = Set<String>()
        var names = Set<String>()
        for invitee in invitees {
            if let url = invitee.address.flatMap(URL.init(string:)), let scheme = url.scheme?.lowercased() {
                let value = String(url.absoluteString.dropFirst(scheme.count + 1)).removingPercentEncoding ?? ""
                let card = scheme == "mailto" ? index.card(email: value) : scheme == "tel" ? index.card(phone: value) : nil
                if let card { contactIDs.insert(card.id) }
            }
            let name = normalized(invitee.name)
            if !name.isEmpty, !name.contains("@") { names.insert(name) }
        }
        let rows = try Row.fetchAll(db, sql: """
            SELECT id, name, contact_id, contact_linked_by FROM person WHERE kind = 'person' AND is_self = 0 ORDER BY id
            """)
        var byName: [String: [Int64]] = [:]
        var result: [(id: Int64, name: String)] = []
        var seen = Set<Int64>()
        for row in rows {
            let id: Int64 = row["id"], name: String = row["name"]
            let contact: String? = row["contact_id"]
            if let contact, contactIDs.contains(contact), seen.insert(id).inserted { result.append((id, name)); continue }
            // The owner's Unlink says this person is not that contact; their name alone never revives it.
            let unlinked = contact == nil && (row["contact_linked_by"] as String?) == "owner"
            if !unlinked { byName[normalized(name), default: []].append(id) }
        }
        for name in names {
            guard let ids = byName[name], ids.count == 1, let id = ids.first, seen.insert(id).inserted,
                  let row = rows.first(where: { ($0["id"] as Int64) == id }) else { continue }
            result.append((id, row["name"]))
        }
        return result
    }

    private static func normalized(_ name: String?) -> String {
        (name ?? "").lowercased().components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// The person's latest counted conversation inside the window, and its best detail if it clears the bar.
    static func lastTalk(_ db: Database, person: (id: Int64, name: String), now: Date, timeZone: TimeZone, locale: Locale)
        throws -> (start: Int64, talk: DayPageContent.LastTalk)? {
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        guard let row = try Row.fetchOne(db, sql: """
            SELECT c.id, c.start_time FROM conversation c JOIN conversation_person cp ON cp.conversation_id = c.id
            WHERE cp.person_id = ? AND \(DayLine.countedConversation) AND c.start_time < ? AND c.start_time > ?
            ORDER BY c.start_time DESC, c.id DESC LIMIT 1
            """, arguments: [person.id, nowMs, nowMs - window]) else { return nil }
        let conversation: Int64 = row["id"], start: Int64 = row["start_time"]
        let startDate = Date(timeIntervalSince1970: Double(start) / 1000)
        let day = DayLine.dayKey(for: startDate, timeZone: timeZone)
        let wanted = normalized(person.name)
        // Key details the recap marked, weighed as Today weighs them; one that names someone else is not about this person.
        var candidates: [(weight: Int, order: Int64, text: String)] = []
        for detail in try DayRemember.keyDetails(db, day: day, timeZone: timeZone) {
            guard detail.conversationID == conversation, detail.important, detail.weight >= bar else { continue }
            if let named = detail.person, normalized(named) != wanted { continue }
            candidates.append((weight: detail.weight, order: detail.itemID, text: detail.text))
        }
        // A promise still ahead, said to or by this person: Coming up carries it on its day, this reminds before they meet.
        let today = DayLine.dayKey(for: now, timeZone: timeZone)
        for promise in try Row.fetchAll(db, sql: """
            SELECT id, text, owner_state FROM item
            WHERE conversation_id = ? AND person_id = ? AND kind = 'promise' AND dup_of IS NULL AND owner_state != 'dropped'
              AND due_date != '' AND due_date >= ?
            ORDER BY id
            """, arguments: [conversation, person.id, today]) {
            let text: String = promise["text"]
            let id: Int64 = promise["id"]
            candidates.append((weight: bar, order: id, text: SummaryNames.clean(text)))
        }
        guard let pick = candidates.sorted(by: { $0.weight != $1.weight ? $0.weight > $1.weight : $0.order < $1.order }).first,
              !pick.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let formatter = DateFormatter()
        formatter.locale = locale; formatter.timeZone = timeZone
        formatter.setLocalizedDateFormatFromTemplate("MMMd")
        let first = person.name.split(separator: " ").first.map(String.init) ?? person.name
        return (start, .init(text: pick.text, conversationID: conversation, name: first, when: formatter.string(from: startDate)))
    }
}
