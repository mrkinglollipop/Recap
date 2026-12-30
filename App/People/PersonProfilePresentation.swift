import Foundation

/// Person profile refinement (`docs/design/person-profile/`): what the person page shows and in what order, kept out
/// of the views so each decision is tested on its own. Layer 1 is the header, the duplicate card, the About paragraph
/// and Recent; layer 2 the profile card and the voice rows; layer 3 Contact, Files and the ⋯ menu.

/// Change 1: the latest three conversations, then "All N" when there are more.
enum PersonRecent {
    static let shown = 3

    static func visible(_ rows: [PeopleTopicsStore.ConversationRow]) -> [PeopleTopicsStore.ConversationRow] {
        Array(rows.prefix(shown))
    }
    static func showsAll(_ count: Int) -> Bool { count > shown }
    static func allTitle(_ count: Int) -> String { "All \(count.formatted())" }
    /// One quiet line instead of a large empty state.
    static func emptyLine(name: String, isSelf: Bool) -> String {
        isSelf ? "Your conversations show up here once Recap knows your voice."
            : "Conversations with \(name) show up here once \(name) is named in one."
    }
}

/// Change 2: the one stat line under the name: "47 conversations · last yesterday · since Mar 2024".
enum PersonStatLine {
    /// `newest` and `oldest` are the first and last rows' start times (rows come newest first). The own profile leaves
    /// out "last" (it is nearly always today); "since" shows once the conversations reach back before this month.
    static func text(count: Int, newest: Int64?, oldest: Int64?, isSelf: Bool, now: Date = .now,
                     calendar: Calendar = .current, locale: Locale = .current) -> String {
        guard count > 0 else { return "No conversations yet" }
        var parts = [count == 1 ? "1 conversation" : "\(count.formatted(.number.locale(locale))) conversations"]
        if !isSelf, let newest { parts.append("last " + lastLabel(date(newest), now: now, calendar: calendar, locale: locale)) }
        if let oldest {
            let first = date(oldest)
            if !calendar.isDate(first, equalTo: now, toGranularity: .month) {
                parts.append("since " + first.formatted(style(calendar, locale).month(.abbreviated).year()))
            }
        }
        return parts.joined(separator: " · ")
    }
    /// The line wraps only between its " · " parts, so "since Sep 2026" never splits across lines; the dot stays at
    /// the end of the line it follows.
    static func keepingPhrasesTogether(_ line: String) -> String {
        line.components(separatedBy: " · ")
            .map { $0.replacingOccurrences(of: " ", with: "\u{00A0}") }
            .joined(separator: "\u{00A0}· ")
    }
    /// "today", "yesterday", else "Mon, Nov 16": only the relative words are lowercased.
    static func lastLabel(_ date: Date, now: Date, calendar: Calendar, locale: Locale) -> String {
        if calendar.isDate(date, inSameDayAs: now) { return "today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) { return "yesterday" }
        return date.formatted(style(calendar, locale).weekday(.abbreviated).month(.abbreviated).day())
    }
    private static func date(_ milliseconds: Int64) -> Date { Date(timeIntervalSince1970: Double(milliseconds) / 1000) }
    private static func style(_ calendar: Calendar, _ locale: Locale) -> Date.FormatStyle {
        Date.FormatStyle(date: .omitted, time: .omitted, locale: locale, calendar: calendar, timeZone: calendar.timeZone)
    }
}

/// Change 2: the line under the name. The owner reads "You"; a person their Relationship detail; a pet its breed or
/// species. The detail itself is still a detail: the line opens its sources and is not repeated in the card.
enum PersonHeaderSubtitle {
    static let petFields = ["pet_breed", "breed", "pet_species", "species"]

    static func fact(_ current: [ProfileStore.Fact], isPet: Bool, isSelf: Bool) -> ProfileStore.Fact? {
        if isSelf { return nil }
        if isPet {
            for field in petFields { if let fact = current.first(where: { $0.field == field }) { return fact } }
            return nil
        }
        return current.first { $0.field == "relationship" }
    }
    /// The unfolded Duo (and any regular width) puts the avatar beside the name; accessibility sizes keep it stacked.
    static func horizontal(regularWidth: Bool, accessibilitySize: Bool) -> Bool { regularWidth && !accessibilitySize }
}

/// Change 3: one profile card. The first five details in page order (by section, as before), without the one the
/// header shows; then "All N details" whenever the card hides a detail or a section paragraph lives only there.
struct PersonProfileCard: Equatable {
    static let shown = 5
    /// The rows the card shows.
    let entries: [ProfileEntry]
    /// Every detail the person has, the header's included: the All details page lists them all.
    let total: Int
    let showsAll: Bool
    /// The About paragraph, shown as the page's lede; nil until Recap has written one.
    let lede: String?

    var isEmpty: Bool { total == 0 }
    var allTitle: String { total == 1 ? "All 1 detail" : "All \(total.formatted()) details" }

    /// `earlier` (PRF3): how many details sit under Earlier on the All details page; they count, and keep "All N details".
    static func make(groups: [ProfileGroup], summary: ProfileSummary?, header: ProfileStore.Fact?, earlier: Int = 0) -> PersonProfileCard {
        let all = groups.flatMap(\.entries)
        let listed = all.filter { entry in header.map { entry.fact?.id != $0.id } ?? true }
        let paragraphsElsewhere = groups.contains { $0.kind != .about && summary?.paragraph($0.kind) != nil }
        let entries = Array(listed.prefix(shown))
        // The header counts every detail, the header's own included, so "All N details" appears whenever the card
        // lists fewer than that: past the first five, or when the header's detail is the one left out.
        return PersonProfileCard(entries: entries, total: all.count + earlier,
                                 showsAll: entries.count < all.count || paragraphsElsewhere || earlier > 0,
                                 lede: summary?.paragraph(.about))
    }
    static func emptyTitle(name: String, isSelf: Bool) -> String { isSelf ? "Add what you know about yourself" : "Add what you know about \(name)" }
}

/// Change 4: one Voice row, and one review row above it only while clips wait.
enum PersonVoiceRows {
    /// "4 clips might be Theo"; nil when nothing waits.
    static func reviewTitle(count: Int, name: String, isSelf: Bool) -> String? {
        guard count > 0 else { return nil }
        let who = isSelf ? "you" : name
        return count == 1 ? "1 clip might be \(who)" : "\(count.formatted()) clips might be \(who)"
    }
    /// "Learning · 2 samples"; the status alone before any sample.
    static func status(_ status: String, samples: Int) -> String {
        guard samples > 0 else { return status }
        return status + " · " + (samples == 1 ? "1 sample" : "\(samples.formatted()) samples")
    }
}

/// Change 6: the ⋯ menu, in order. The owner's own profile keeps only Add Detail and Link Contact….
enum PersonMenuItem: Equatable, CaseIterable {
    case addDetail, photo, rename, merge, profileType, linkContact, delete

    static func items(isSelf: Bool, canLinkContact: Bool) -> [PersonMenuItem] {
        let link: [PersonMenuItem] = canLinkContact ? [.linkContact] : []
        if isSelf { return [.addDetail, .photo] + link }
        return [.addDetail, .photo, .rename, .merge, .profileType] + link + [.delete]
    }
}

/// Change 6: the duplicate card's words.
enum PersonDuplicateCard {
    static func text(other: String) -> String { "Might be the same person as “\(other)”" }
}

/// Change 1: the All conversations page, newest first, grouped by month, filtered by the search field.
struct PersonConversationMonth: Identifiable, Equatable {
    let id: Date
    let title: String
    let rows: [PeopleTopicsStore.ConversationRow]

    /// "November" in the current year, "November 2025" before it. Rows keep their order (newest first).
    static func group(_ rows: [PeopleTopicsStore.ConversationRow], search: String = "", now: Date = .now,
                      calendar: Calendar = .current, locale: Locale = .current) -> [PersonConversationMonth] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let matching = query.isEmpty ? rows : rows.filter {
            $0.title.localizedCaseInsensitiveContains(query) || $0.gist.localizedCaseInsensitiveContains(query)
        }
        var months: [PersonConversationMonth] = []
        let style = Date.FormatStyle(date: .omitted, time: .omitted, locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        for row in matching {
            let date = Date(timeIntervalSince1970: Double(row.startTime) / 1000)
            guard let start = calendar.dateInterval(of: .month, for: date)?.start else { continue }
            if let last = months.last, last.id == start {
                months[months.count - 1] = PersonConversationMonth(id: start, title: last.title, rows: last.rows + [row])
            } else {
                let sameYear = calendar.isDate(start, equalTo: now, toGranularity: .year)
                let title = sameYear ? start.formatted(style.month(.wide)) : start.formatted(style.month(.wide).year())
                months.append(PersonConversationMonth(id: start, title: title, rows: [row]))
            }
        }
        return months
    }
}

/// A conversation row's gist, or nothing when it only repeats the title apart from punctuation.
enum ConversationGist {
    static func shown(title: String, gist: String) -> String {
        func key(_ text: String) -> String {
            text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)).lowercased()
        }
        return key(gist) == key(title) ? "" : gist
    }
}

/// PRF3: a detail that changes with time (a child's development, something going on lately) says when it was last said,
/// so "crawling" reads as of a day, not as now. Other details are true until corrected and say nothing.
enum ProfileAsOf {
    static let fields: Set<String> = ["development", "ongoing"]

    /// "Nov 26", or "Nov 26, 2025" before this year; nil for other fields, the owner's details and typed-only ones.
    static func text(_ fact: ProfileStore.Fact, now: Date = .now, calendar: Calendar = .current, locale: Locale = .current) -> String? {
        guard fields.contains(fact.field), fact.author == .learned, let seen = fact.lastSeen else { return nil }
        let date = Date(timeIntervalSince1970: Double(seen) / 1000)
        let style = Date.FormatStyle(date: .omitted, time: .omitted, locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        return calendar.isDate(date, equalTo: now, toGranularity: .year)
            ? date.formatted(style.month(.abbreviated).day())
            : date.formatted(style.month(.abbreviated).day().year())
    }
}
