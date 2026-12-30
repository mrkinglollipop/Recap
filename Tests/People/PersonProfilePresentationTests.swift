import XCTest
@testable import Recap

/// Person profile refinement: the page's layer decisions. Behaviour, not wording or pixels: what the first screen holds
/// at any volume, what the header pulls out of the card, where paragraphs go, when the review row shows, which actions
/// the menu offers, and how the full conversation list groups and searches.
final class PersonProfilePresentationTests: XCTestCase {
    private let zone = TimeZone(secondsFromGMT: 0)!
    private let locale = Locale(identifier: "en_US")
    private var calendar: Calendar { var value = Calendar(identifier: .gregorian); value.timeZone = zone; value.locale = locale; return value }
    /// 2026-11-20 12:00 UTC.
    private let now = Date(timeIntervalSince1970: 1_795_176_000)
    private func ms(daysAgo: Double) -> Int64 { Int64((now.timeIntervalSince1970 - daysAgo * 86_400) * 1000) }

    private func row(_ id: Int64, daysAgo: Double, title: String = "Talk", gist: String = "") -> PeopleTopicsStore.ConversationRow {
        let start = ms(daysAgo: daysAgo)
        return PeopleTopicsStore.ConversationRow(id: id, title: title, startTime: start, endTime: start + 600_000, day: "", gist: gist)
    }
    private func fact(_ id: Int64, _ field: String, _ value: String) -> ProfileStore.Fact {
        ProfileStore.Fact(id: id, personID: 1, field: field, displayValue: value, normalizedValue: value.lowercased(), unit: nil,
                          author: .owner, observedOn: nil, observedPrecision: nil, firstSeen: nil, lastSeen: nil,
                          createdAt: 0, updatedAt: 0, supersededAt: nil, supersededBy: nil, sources: [])
    }
    private func groups(_ facts: [ProfileStore.Fact], isPet: Bool = false) -> [ProfileGroup] {
        ProfileSections.group(facts, contact: [], isPet: isPet)
    }

    // MARK: Change 1: Recent

    /// Catches a busy person's page growing without end: 3 or 300 conversations give the same three rows, and "All N"
    /// appears only when something is left out.
    func testRecentShowsTheLatestThreeWhateverTheVolume() {
        for count in [0, 1, 3, 4, 300] {
            let rows = (0..<count).map { row(Int64($0), daysAgo: Double($0)) }
            XCTAssertEqual(PersonRecent.visible(rows).map(\.id), Array(rows.prefix(3)).map(\.id))
            XCTAssertEqual(PersonRecent.showsAll(count), count > 3)
        }
    }

    /// Catches the full list losing order or rows when grouped: months newest first, rows newest first in each, every
    /// row once; a past year is named; search keeps only matching titles or gists and drops empty months.
    func testAllConversationsGroupByMonthAndSearch() {
        let rows = [row(1, daysAgo: 1, title: "Marathon plan"), row(2, daysAgo: 5, title: "Lease", gist: "A smaller studio"),
                    row(3, daysAgo: 40, title: "Birthday plans"), row(4, daysAgo: 400, title: "Old marathon")]
        let months = PersonConversationMonth.group(rows, now: now, calendar: calendar, locale: locale)
        XCTAssertEqual(months.map(\.title), ["November", "October", "October 2025"])
        XCTAssertEqual(months.flatMap(\.rows).map(\.id), [1, 2, 3, 4])
        XCTAssertEqual(PersonConversationMonth.group(rows, search: "marathon", now: now, calendar: calendar, locale: locale).flatMap(\.rows).map(\.id), [1, 4])
        XCTAssertEqual(PersonConversationMonth.group(rows, search: "studio", now: now, calendar: calendar, locale: locale).map(\.rows.count), [1])
        XCTAssertTrue(PersonConversationMonth.group(rows, search: "nothing", now: now, calendar: calendar, locale: locale).isEmpty)
    }

    /// Catches a row repeating its title with a trailing period, without hiding a distinct gist.
    func testAGistThatRepeatsTheTitleIsHidden() {
        XCTAssertEqual(ConversationGist.shown(title: "Studio’s new shelves", gist: "Studio’s new shelves."), "")
        XCTAssertEqual(ConversationGist.shown(title: "Lease", gist: "lease"), "")
        XCTAssertEqual(ConversationGist.shown(title: "Lease", gist: "Lease renewal is due."), "Lease renewal is due.")
    }

    // MARK: Change 2: header

    /// Catches a stat line that claims "0 conversations" or repeats itself: none says so plainly; "last" leaves the own
    /// profile; "since" shows only once the history reaches past this month.
    func testTheStatLine() {
        func text(_ count: Int, newest: Double?, oldest: Double?, isSelf: Bool = false) -> String {
            PersonStatLine.text(count: count, newest: newest.map { ms(daysAgo: $0) }, oldest: oldest.map { ms(daysAgo: $0) }, isSelf: isSelf,
                                now: now, calendar: calendar, locale: locale)
        }
        XCTAssertEqual(text(0, newest: nil, oldest: nil), "No conversations yet")
        XCTAssertEqual(text(47, newest: 1, oldest: 600), "47 conversations · last yesterday · since Mar 2025")
        XCTAssertEqual(text(1, newest: 0, oldest: 0), "1 conversation · last today")
        XCTAssertEqual(text(1204, newest: 0, oldest: 600, isSelf: true), "1,204 conversations · since Mar 2025")
        XCTAssertTrue(text(9, newest: 3, oldest: 10).hasPrefix("9 conversations · last "))
        XCTAssertFalse(text(9, newest: 3, oldest: 10).contains("since"))
    }

    /// Catches the header showing the wrong detail: a person's relationship, a pet's breed before its species, "You"
    /// (no detail) on the owner's own page. The unfolded Duo goes side by side, except at accessibility sizes.
    func testTheHeaderDetail() {
        let person = [fact(1, "relationship", "Friend from college"), fact(2, "employer", "Fernhill")]
        XCTAssertEqual(PersonHeaderSubtitle.fact(person, isPet: false, isSelf: false)?.id, 1)
        XCTAssertNil(PersonHeaderSubtitle.fact(person, isPet: false, isSelf: true))
        XCTAssertNil(PersonHeaderSubtitle.fact([fact(2, "employer", "Fernhill")], isPet: false, isSelf: false))
        let pet = [fact(3, "species", "Dog"), fact(4, "breed", "Border collie"), fact(5, "relationship", "Family dog")]
        XCTAssertEqual(PersonHeaderSubtitle.fact(pet, isPet: true, isSelf: false)?.id, 4)
        XCTAssertTrue(PersonHeaderSubtitle.horizontal(regularWidth: true, accessibilitySize: false))
        XCTAssertFalse(PersonHeaderSubtitle.horizontal(regularWidth: true, accessibilitySize: true))
        XCTAssertFalse(PersonHeaderSubtitle.horizontal(regularWidth: false, accessibilitySize: false))
    }

    // MARK: Change 3: one profile card

    /// Catches a well-known person filling the first screen, and the header's detail shown twice: at most five rows, in
    /// page order, without the header's; the count and the All page cover every detail.
    func testTheCardShowsFiveDetailsWithoutTheHeaderOne() {
        let facts = [fact(1, "relationship", "Friend"), fact(2, "birthday", "March 14"), fact(3, "lives_in", "Portland"),
                     fact(4, "employer", "Fernhill"), fact(5, "partner", "Lena"), fact(6, "kids", "Ava and Rosie"), fact(7, "coffee", "Oat milk")]
        let header = PersonHeaderSubtitle.fact(facts, isPet: false, isSelf: false)
        let card = PersonProfileCard.make(groups: groups(facts), summary: nil, header: header)
        XCTAssertEqual(card.entries.count, PersonProfileCard.shown)
        XCTAssertFalse(card.entries.contains { $0.fact?.id == 1 }, "the relationship is the header's line, not a row")
        XCTAssertEqual(card.entries.compactMap(\.fact?.id), Array(groups(facts).flatMap(\.entries).compactMap(\.fact?.id).filter { $0 != 1 }.prefix(5)))
        XCTAssertEqual(card.total, 7)
        XCTAssertTrue(card.showsAll)
        XCTAssertNil(card.lede)

        let few = PersonProfileCard.make(groups: groups(Array(facts.prefix(3))), summary: nil, header: nil)
        XCTAssertEqual(few.entries.count, 3)
        XCTAssertFalse(few.showsAll, "nothing is hidden, so no All row")
        let onlyHeader = PersonProfileCard.make(groups: groups([facts[0]]), summary: nil, header: header)
        XCTAssertTrue(onlyHeader.entries.isEmpty && onlyHeader.showsAll && !onlyHeader.isEmpty, "the one detail stays reachable")
        XCTAssertTrue(PersonProfileCard.make(groups: [], summary: nil, header: nil).isEmpty)
    }

    /// Catches the header promising more details than the card reaches ("PROFILE 4" over three rows and no way to the
    /// fourth): whenever the header's detail is left out of the rows, the count still includes it and "All N details"
    /// shows, for a person's relationship and a pet's breed alike.
    func testTheCountMatchesWhatTheCardReaches() {
        let person = [fact(1, "relationship", "Friend"), fact(2, "birthday", "March 14"), fact(3, "lives_in", "Portland"),
                      fact(4, "employer", "Fernhill")]
        let pet = [fact(5, "breed", "Golden retriever"), fact(6, "birthday", "May 2"), fact(7, "vet", "Dr. Ruiz"),
                   fact(8, "food", "Salmon kibble")]
        for (facts, isPet) in [(person, false), (pet, true)] {
            let header = PersonHeaderSubtitle.fact(facts, isPet: isPet, isSelf: false)
            XCTAssertNotNil(header)
            let card = PersonProfileCard.make(groups: groups(facts, isPet: isPet), summary: nil, header: header)
            XCTAssertEqual(card.entries.count, 3)
            XCTAssertEqual(card.total, 4)
            XCTAssertTrue(card.showsAll, "the header's detail is counted, so the All page must be reachable")
            XCTAssertEqual(card.allTitle, "All 4 details")
        }
    }

    /// Catches an AI paragraph being dropped: About becomes the lede; any other section's paragraph keeps the All row,
    /// where it is shown, even when every detail fits on the card.
    func testParagraphsGoToTheLedeOrTheAllPage() {
        let facts = [fact(2, "birthday", "March 14"), fact(4, "employer", "Fernhill")]
        let about = ProfileSummary(hash: "h", sections: ["about": "Theo is a friend."], placements: [:])
        let aboutCard = PersonProfileCard.make(groups: groups(facts), summary: about, header: nil)
        XCTAssertEqual(aboutCard.lede, "Theo is a friend.")
        XCTAssertFalse(aboutCard.showsAll)
        let work = ProfileSummary(hash: "h", sections: ["work": "Runs a studio."], placements: [:])
        XCTAssertTrue(PersonProfileCard.make(groups: groups(facts), summary: work, header: nil).showsAll)
    }

    // MARK: Change 4: voice

    /// Catches the page growing with the review backlog: one row whatever the count, none when nothing waits.
    func testTheReviewRowOnlyWhileClipsWait() {
        XCTAssertNil(PersonVoiceRows.reviewTitle(count: 0, name: "Theo", isSelf: false))
        XCTAssertEqual(PersonVoiceRows.reviewTitle(count: 1, name: "Theo", isSelf: false), "1 clip might be Theo")
        XCTAssertEqual(PersonVoiceRows.reviewTitle(count: 40, name: "Theo", isSelf: false), "40 clips might be Theo")
        XCTAssertEqual(PersonVoiceRows.reviewTitle(count: 4, name: "Alex", isSelf: true), "4 clips might be you")
        XCTAssertEqual(PersonVoiceRows.status("Not learned yet", samples: 0), "Not learned yet")
        XCTAssertEqual(PersonVoiceRows.status("Learning", samples: 2), "Learning · 2 samples")
    }

    // MARK: Change 6: actions

    /// Catches an action going missing in the move: every action has a place, Delete last; the owner's own page keeps
    /// only Add Detail and Link Contact…; Link Contact… only while it can be done.
    func testTheMenuHoldsEveryAction() {
        XCTAssertEqual(PersonMenuItem.items(isSelf: false, canLinkContact: true), PersonMenuItem.allCases)
        XCTAssertEqual(PersonMenuItem.items(isSelf: false, canLinkContact: false), [.addDetail, .photo, .rename, .merge, .profileType, .delete])
        XCTAssertEqual(PersonMenuItem.items(isSelf: true, canLinkContact: true), [.addDetail, .photo, .linkContact])
        XCTAssertEqual(PersonMenuItem.items(isSelf: true, canLinkContact: false), [.addDetail, .photo])
    }
}
