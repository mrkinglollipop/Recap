import Foundation
import GRDB

/// People on Today: small bubbles under the stat line, one per named person or pet in the day's conversations.
/// A tap shows that person's conversations from the day.
/// Who appears follows the People tab's own link (`PersonConversationLinks.any`): a tagged voice or a stored link,
/// never the owner and never an unnamed voice.
struct DayPerson: Equatable, Identifiable {
    let id: Int64
    let name: String
    var isPet = false
    /// The day's conversations this person is in (stored conversation ids), earliest first.
    let conversationIDs: [Int64]

    /// What the bubble's caption shows: the first word of the name ("Dan" for "Dan Ortiz").
    var shortName: String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        return trimmed.split(separator: " ").first.map(String.init) ?? trimmed
    }
}

enum DayPeople {
    /// The day's people in alphabetical order.
    /// `conversations`: the day's shown conversations (stored ids), as Today's cards hold them.
    static func read(_ db: Database, conversations: [Int64]) throws -> [DayPerson] {
        let ids = Array(Set(conversations)).sorted()
        guard !ids.isEmpty else { return [] }
        let marks = ids.map { _ in "?" }.joined(separator: ",")
        let rows = try Row.fetchAll(db, sql: """
            SELECT p.id,p.name,p.kind,c.id AS conversation_id,c.start_time
            FROM conversation c JOIN person p ON p.is_self=0 AND p.assistant=0
            WHERE c.id IN (\(marks)) AND c.state!='merged' AND TRIM(p.name)!='' AND \(PersonConversationLinks.any())
            ORDER BY c.start_time,c.id
            """, arguments: StatementArguments(ids))
        var order: [Int64] = []
        var found: [Int64: (name: String, pet: Bool, conversations: [Int64])] = [:]
        for row in rows {
            let id: Int64 = row["id"]
            let conversation: Int64 = row["conversation_id"]
            if found[id] == nil {
                order.append(id)
                found[id] = (row["name"], (row["kind"] as String?) == ProfileStore.Kind.pet.rawValue, [])
            }
            if found[id]?.conversations.contains(conversation) == false { found[id]?.conversations.append(conversation) }
        }
        let people = order.compactMap { id in found[id].map { DayPerson(id: id, name: $0.name, isPet: $0.pet, conversationIDs: $0.conversations) } }
        return sorted(people, firstSeen: order)
    }

    /// What decides the bubbles, read cheaply: the conversations' states, their stored person links, the people the
    /// voices heard in their span are tagged as, and every other person's name and kind. Today watches this instead of
    /// the full read, so a new speaker turn while a talk records costs one small indexed query, and only a real change
    /// (a voice tagged, a person linked or renamed, a merge) reads the bubbles again.
    static func signature(_ db: Database, conversations: [Int64]) throws -> [String] {
        let ids = Array(Set(conversations)).sorted()
        guard !ids.isEmpty else { return [] }
        let marks = ids.map { _ in "?" }.joined(separator: ",")
        let arguments = StatementArguments(ids)
        var signature = try String.fetchAll(db, sql: """
            SELECT 'c'||id||':'||state||':'||COALESCE(import_id,'') FROM conversation WHERE id IN (\(marks)) ORDER BY id
            """, arguments: arguments)
        let links = try String.fetchAll(db, sql: """
            SELECT 'l'||conversation_id||':'||person_id FROM conversation_person WHERE conversation_id IN (\(marks))
            ORDER BY conversation_id,person_id
            """, arguments: arguments)
        signature += links
        // Live recordings: who is tagged in each conversation's span (a turn may start a little before its conversation
        // does), per conversation, so a second talk with someone already in a bubble still counts.
        let voices = try String.fetchAll(db, sql: """
            SELECT DISTINCT 'v'||c.id||':'||st.person_id FROM conversation c
            JOIN speaker_turn st INDEXED BY speaker_turn_span ON st.start_time>=c.start_time-600000 AND st.start_time<c.end_time
            WHERE c.id IN (\(marks)) AND c.import_id IS NULL AND st.person_id IS NOT NULL AND st.suppressed_profile_id IS NULL
            ORDER BY 1
            """, arguments: arguments)
        signature += voices
        // Imports: tagged turns on the imports' own segments.
        let imported = try String.fetchAll(db, sql: """
            SELECT DISTINCT 'i'||c.id||':'||st.person_id FROM conversation c JOIN segment seg ON seg.import_id=c.import_id
            JOIN speaker_turn st ON st.segment_id=seg.id
            WHERE c.id IN (\(marks)) AND st.person_id IS NOT NULL AND st.suppressed_profile_id IS NULL ORDER BY 1
            """, arguments: arguments)
        signature += imported
        let names = try String.fetchAll(db, sql: "SELECT 'p'||id||':'||name||':'||COALESCE(kind,'')||':'||assistant FROM person WHERE is_self=0 ORDER BY id")
        signature += names
        return signature
    }

    /// Alphabetical, the way every people bubble row reads.
    static func sorted(_ people: [DayPerson], firstSeen: [Int64] = []) -> [DayPerson] {
        people.sorted { alphabetical($0.name, $0.id, before: $1.name, $1.id) }
    }

    /// Name order, ignoring case and accents as Contacts does; the id breaks a tie so the order never flickers.
    static func alphabetical(_ name: String, _ id: Int64, before other: String, _ otherID: Int64) -> Bool {
        switch name.localizedStandardCompare(other) {
        case .orderedAscending: return true
        case .orderedDescending: return false
        case .orderedSame: return id < otherID
        }
    }

    /// Whether a section is the day summary's People section, which the bubbles replace.
    static func isPeopleSection(_ title: String) -> Bool {
        title.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare("People") == .orderedSame
    }

    /// Whether a summary line names this person: their full name, or their first name as a whole word.
    static func mentions(_ text: String, person: DayPerson) -> Bool {
        let words = normalizedWords(text)
        let name = normalizedWords(person.name)
        guard let first = name.first else { return false }
        // Whole words only: the full name as a run of words ("Ann Lee" never matches inside "Joann Leeds"), or the first name.
        if name.count > 1, words.count >= name.count,
           (0...(words.count - name.count)).contains(where: { Array(words[$0..<($0 + name.count)]) == name }) { return true }
        return words.contains(first)
    }

    /// The day summary's People lines that name this person.
    static func lines(_ sections: [DayPageContent.Section], person: DayPerson) -> [DayPageContent.Line] {
        sections.filter { isPeopleSection($0.title) }.flatMap(\.lines).filter { mentions($0.text, person: person) }
    }

    /// The day's sections as the page shows them under the bubbles: the People section keeps only the lines that name no
    /// one in a bubble (those lines are in the bubbles' sheets), and goes away when none are left.
    static func sections(_ sections: [DayPageContent.Section], people: [DayPerson]) -> [DayPageContent.Section] {
        guard !people.isEmpty else { return sections }
        return sections.compactMap { section in
            guard isPeopleSection(section.title) else { return section }
            let left = section.lines.filter { line in !people.contains { mentions(line.text, person: $0) } }
            return left.isEmpty ? nil : DayPageContent.Section(title: section.title, lines: left)
        }
    }

    /// How many bubbles fit on one line of `width`, each `bubble` wide with `spacing` between. When everyone does not
    /// fit, the last place holds the "+N" bubble, so one fewer person shows.
    static func folded(count: Int, width: CGFloat, bubble: CGFloat, spacing: CGFloat) -> (shown: Int, more: Int) {
        guard count > 0, bubble > 0 else { return (0, 0) }
        let fit = max(1, Int(((width + spacing) / (bubble + spacing)).rounded(.down)))
        if count <= fit { return (count, 0) }
        let shown = max(0, fit - 1)
        return (shown, count - shown)
    }

    private static func normalizedWords(_ text: String) -> [String] {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        return folded.split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }
}
