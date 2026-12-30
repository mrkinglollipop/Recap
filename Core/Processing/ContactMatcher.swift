import Foundation

/// CTXI1: the owner's "Use my contacts" switch, owned by Core so processing builds for the Mac logic
/// lane. Matching also needs this phone's Contacts permission (`ContactsSource`).
enum ContactsPreferences {
    static let enabledKey = "contacts.useForPeople"
}

/// CTXI1: one contact as matching sees it, with no Contacts framework type, so Core and its tests
/// never import Contacts. Emails and phones are used on the phone only (calendar attendees); they
/// never go into a request.
struct ContactCard: Equatable, Sendable {
    var id: String
    var givenName: String
    var familyName: String
    var nickname: String
    var emails: [String] = []
    var phones: [String] = []
    var birthday: DateComponents? = nil
    /// This contact's relationship to the owner ("partner"), from the owner's own card; nil when unknown.
    var relation: String? = nil
    /// PRF2: what the profile page shows from the card. Job title, department and company as typed.
    var jobTitle: String = ""
    var department: String = ""
    var organization: String = ""
    /// City and region from the card's home address (or its first address); nil without one.
    var place: String? = nil
    /// The related names and their labels from this contact's card.
    var related: [ContactRelation] = []

    /// "Given Family", or whichever part is there.
    var fullName: String {
        [givenName, familyName].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: " ")
    }
}

/// One related name and its relationship label from the contact card.
struct ContactRelation: Equatable, Sendable {
    var label: String
    var name: String
}

enum ContactLinkedBy: String, Sendable { case auto, owner }

/// A person's link as stored: `contact_id` and `contact_linked_by`. An owner link with no contact
/// is the owner's Unlink, remembered so the automatic pass never links that person again.
struct ContactLink: Equatable, Sendable {
    var contactID: String?
    var linkedBy: ContactLinkedBy?
    static let unlinked = ContactLink(contactID: nil, linkedBy: nil)
}

/// CTXI1: pure contact matching. A person links only when exactly one contact matches; an owner
/// choice (link or unlink) always stands.
enum ContactMatcher {
    static func normalized(_ value: String) -> String { PersonNameMatcher.normalized(value) }

    /// Digits only, the last 10 when longer (a country code), nil when too short to mean one number.
    static func normalizedPhone(_ value: String) -> String? {
        let digits = value.filter(\.isASCII).filter(\.isNumber)
        guard digits.count >= 7 else { return nil }
        return String(digits.suffix(10))
    }

    static func normalizedEmail(_ value: String) -> String? {
        let email = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return email.contains("@") ? email : nil
    }

    /// The cards indexed by name, email and phone. Full names (given or nickname with family) are
    /// tried first; a single name (given name or nickname) only when no full name matched.
    struct Index {
        private var full: [String: Set<String>] = [:]
        private var single: [String: Set<String>] = [:]
        private var emails: [String: Set<String>] = [:]
        private var phones: [String: Set<String>] = [:]
        private(set) var cards: [String: ContactCard] = [:]

        init(_ cards: [ContactCard]) {
            for card in cards {
                self.cards[card.id] = card
                let given = ContactMatcher.normalized(card.givenName), family = ContactMatcher.normalized(card.familyName)
                let nickname = ContactMatcher.normalized(card.nickname)
                if !family.isEmpty {
                    if !given.isEmpty { full[given + " " + family, default: []].insert(card.id) }
                    if !nickname.isEmpty { full[nickname + " " + family, default: []].insert(card.id) }
                }
                for name in [given, nickname] where !name.isEmpty { single[name, default: []].insert(card.id) }
                for email in card.emails.compactMap(ContactMatcher.normalizedEmail) { emails[email, default: []].insert(card.id) }
                for phone in card.phones.compactMap(ContactMatcher.normalizedPhone) { phones[phone, default: []].insert(card.id) }
            }
        }

        var isEmpty: Bool { cards.isEmpty }

        /// The one contact these names (a person's name and aliases) belong to; nil when none or several match.
        func match(names: [String]) -> ContactCard? {
            let keys = Set(names.map(ContactMatcher.normalized).filter { !$0.isEmpty })
            for tier in [full, single] {
                let hits = keys.reduce(into: Set<String>()) { $0.formUnion(tier[$1] ?? []) }
                if hits.count > 1 { return nil }
                if let id = hits.first { return cards[id] }
            }
            return nil
        }

        /// The one contact with this email or phone number; nil when none or several have it.
        func card(email: String) -> ContactCard? { unique(ContactMatcher.normalizedEmail(email).flatMap { emails[$0] }) }
        func card(phone: String) -> ContactCard? { unique(ContactMatcher.normalizedPhone(phone).flatMap { phones[$0] }) }
        private func unique(_ ids: Set<String>?) -> ContactCard? {
            guard let ids, ids.count == 1, let id = ids.first else { return nil }
            return cards[id]
        }
    }

    /// Gives each card its relationship to the owner: the owner's related names, each matched to one
    /// card by the same rule as people. The owner's own card gets none.
    static func applyRelations(_ relations: [ContactRelation], ownerCardID: String?, to cards: [ContactCard]) -> [ContactCard] {
        guard !relations.isEmpty else { return cards }
        let index = Index(cards.filter { $0.id != ownerCardID })
        var found: [String: String] = [:]
        for relation in relations {
            let label = relation.label.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !label.isEmpty, let card = index.match(names: [relation.name]), found[card.id] == nil else { continue }
            found[card.id] = label
        }
        return cards.map { card in
            var card = card
            card.relation = found[card.id]
            return card
        }
    }

    /// What the automatic pass writes, or nil to leave the link as it is. An owner link or unlink
    /// always stands; an automatic link follows the current unique match (ambiguous unlinks it).
    static func autoLink(current: ContactLink, match: String?) -> ContactLink? {
        guard current.linkedBy != .owner else { return nil }
        let next = match.map { ContactLink(contactID: $0, linkedBy: .auto) } ?? ContactLink.unlinked
        return next == current ? nil : next
    }

    /// The linked contact's names to add to a person's aliases in the PEOPLE line: full name and
    /// nickname, without any already there (case-insensitive).
    static func extraAliases(name: String, aliases: [String], card: ContactCard) -> [String] {
        func key(_ value: String) -> String { value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        var seen = Set(([name] + aliases).map(key))
        var extra: [String] = []
        for candidate in [card.fullName, card.nickname] {
            let value = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, seen.insert(key(value)).inserted else { continue }
            extra.append(value)
        }
        return extra
    }

    /// A relationship as the PEOPLE line's bracket shows it: one line, lowercased, no brackets.
    static func relationText(_ label: String?) -> String? {
        guard let label else { return nil }
        // Brackets and line breaks would break the PEOPLE line's "[relation]"; what they leave is one space, never two.
        let text = label.components(separatedBy: CharacterSet(charactersIn: "[]").union(.whitespacesAndNewlines))
            .filter { !$0.isEmpty }.joined(separator: " ").lowercased()
        return text.isEmpty ? nil : text
    }
}

/// CTXI1: the contacts this phone shares with Recap, as Core reads them. `ContactsSource` fills it
/// while "Use my contacts" is on and access is granted, and empties it otherwise, so an empty
/// directory means Contacts adds nothing anywhere.
final class ContactDirectory: @unchecked Sendable {
    static let shared = ContactDirectory()
    private let lock = NSLock()
    private var index = ContactMatcher.Index([])

    init(cards: [ContactCard] = []) { index = ContactMatcher.Index(cards) }

    /// PRF2: posted after the cards change (a contact edit, Contacts turned on or off), so open profile pages
    /// show the card as it is now.
    static let didChange = Notification.Name(RecapIdentity.id("contactDirectoryDidChange"))

    func publish(_ cards: [ContactCard]) {
        let next = ContactMatcher.Index(cards)
        let changed: Bool = lock.withLock {
            let changed = index.cards != next.cards
            index = next
            return changed
        }
        if changed { NotificationCenter.default.post(name: Self.didChange, object: self) }
    }
    func clear() { publish([]) }

    var isEmpty: Bool { lock.withLock { index.isEmpty } }
    var current: ContactMatcher.Index { lock.withLock { index } }
    func card(for contactID: String) -> ContactCard? { lock.withLock { index.cards[contactID] } }

    /// A calendar attendee's `mailto:` or `tel:` address resolved to the one contact that has it.
    func name(forAttendee url: URL?) -> String? {
        guard let url, let scheme = url.scheme?.lowercased() else { return nil }
        let value = String(url.absoluteString.dropFirst(scheme.count + 1)).removingPercentEncoding ?? ""
        let index = current
        let card: ContactCard?
        switch scheme {
        case "mailto": card = index.card(email: value)
        case "tel": card = index.card(phone: value)
        default: card = nil
        }
        guard let name = card?.fullName, !name.isEmpty else { return nil }
        return name
    }
}
