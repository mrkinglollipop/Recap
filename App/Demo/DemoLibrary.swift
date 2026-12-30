#if DEBUG
import SwiftUI
import GRDB

/// DEMO1: a small, wholly fictional library for marketing screenshots (`-F5AskScenario demo`). Every name, place and
/// figure here is made up; nothing reads or writes the owner's database, keys, provider or capture (the Ask preview's
/// in-memory database holds the people and topics). DEBUG only, and only while that launch argument is present.
///
/// The cast: you are Alex. Priya Nair leads the studio's website launch, Marcus Bell builds it, Sam Okafor is a friend,
/// Elena Ruiz is redoing the kitchen, Nora is Alex's partner and Pepper is the dog.
enum DemoLibrary {
    static var active: Bool { AskPreview.scenario == "demo" }
    /// `-DemoAsk YES`: open Ask at launch with the demo question already answered.
    /// Read from the launch arguments like `AskPreview.scenario`, not from defaults (AccountSettingsTests keeps defaults to
    /// AccountSettings and the listed device keys).
    static var opensAsk: Bool {
        let args = ProcessInfo.processInfo.arguments
        guard let index = args.firstIndex(of: "-DemoAsk"), args.indices.contains(index + 1) else { return false }
        return ["YES", "1", "true"].contains(args[index + 1])
    }

    /// The written recap, the one with a full write-up and citations: conversation 1.
    static let heroID: Int64 = 1

    // MARK: People (in-memory database ids)

    static let priya: Int64 = 21, marcus: Int64 = 22, sam: Int64 = 23, elena: Int64 = 24, nora: Int64 = 25, pepper: Int64 = 26
    private static let people: [(id: Int64, name: String, kind: String)] = [
        (priya, "Priya Nair", "person"), (marcus, "Marcus Bell", "person"), (sam, "Sam Okafor", "person"),
        (elena, "Elena Ruiz", "person"), (nora, "Nora", "person"), (pepper, "Pepper", "pet")]

    // MARK: Conversations

    /// (seconds in, speaker number, words). Speaker 1 is you.
    private typealias Said = (Int, Int, String)
    private struct Talk {
        let id: Int64
        let daysAgo: Int
        let hour: Int
        let minute: Int
        let minutes: Int
        let title: String
        let gist: String
        let people: [Int64]
        let lines: [Said]
    }

    private static let talks: [Talk] = [
        Talk(id: heroID, daysAgo: 0, hour: 9, minute: 10, minutes: 32, title: "Website launch plan",
             gist: "The site launch moves to March 12 on an $18,500 budget. Marcus finishes checkout by Friday, and you owe Priya the final homepage copy by Wednesday.",
             people: [priya, marcus], lines: [
                (20, 2, "Okay, launch plan. Engineering says March twelfth is realistic now, not the fifth."),
                (48, 1, "March twelfth works. That gives us the extra week for the checkout pages."),
                (95, 3, "I can have checkout and the order confirmation done by Friday."),
                (160, 2, "The budget came back at eighteen-five for the whole launch, photography included."),
                (230, 1, "I'll send you the final homepage copy by Wednesday."),
                (300, 2, "Great. I'll book the photographer for the week of the second."),
                (390, 3, "Should the Spanish site ship on day one?"),
                (430, 2, "Let's ship English first and add Spanish in April."),
                (520, 1, "Then we need a short note for customers about the new ordering flow."),
                (600, 3, "I'll draft it and run it past you before Thursday's review.")]),
        Talk(id: 2, daysAgo: 0, hour: 11, minute: 30, minutes: 14, title: "Coffee with Sam",
             gist: "Sam signed a lease in Denver and moves the first week of June. He's still in for the April half marathon and recommended The Overstory.",
             people: [sam], lines: [
                (10, 2, "I finally signed the lease in Denver. We move the first week of June."),
                (95, 2, "You have to read The Overstory. I couldn't put it down."),
                (180, 1, "Are you still in for the half marathon in April?"),
                (200, 2, "Definitely. Long run Saturday at seven?")]),
        Talk(id: 3, daysAgo: 0, hour: 13, minute: 15, minutes: 18, title: "Kitchen quote with Elena",
             gist: "Elena quoted $6,200 for quartz counters with an undermount sink. Install can start January 8 if you approve by Friday.",
             people: [elena], lines: [
                (15, 2, "For the quartz with the undermount sink, you're at sixty-two hundred installed."),
                (120, 2, "If you approve by Friday, we can start on January eighth."),
                (210, 1, "Can we keep the existing backsplash?"),
                (240, 2, "Yes, we'll protect it and work around it.")]),
        Talk(id: 4, daysAgo: 0, hour: 15, minute: 40, minutes: 6, title: "Call with Hillside Auto",
             gist: "The front brakes need replacing, about $340 with parts. The car will be ready Thursday after 2 PM.",
             people: [], lines: [
                (5, 2, "The front brakes are down to about two millimeters, so they need replacing."),
                (60, 2, "With parts it comes to about three hundred forty."),
                (110, 1, "Go ahead. When can I pick it up?"),
                (125, 2, "Thursday, any time after two.")]),
        Talk(id: 5, daysAgo: 0, hour: 18, minute: 20, minutes: 22, title: "Weekend plans with Nora",
             gist: "Dinner with the Parks is Saturday at 7. You're picking up flowers and Nora is making the pear tart. Pepper's vet visit moved to Monday at 9.",
             people: [nora, pepper], lines: [
                (20, 2, "Dinner with the Parks is Saturday at seven, at their place."),
                (75, 1, "I'll pick up flowers on the way."),
                (120, 2, "And I'll make the pear tart."),
                (300, 2, "Also, the vet moved Pepper's checkup to Monday at nine.")]),
        Talk(id: 6, daysAgo: 1, hour: 16, minute: 0, minutes: 45, title: "Design review with the studio",
             gist: "The team chose the warmer color palette and cut the blog from launch scope. Marcus will share updated mockups Monday.",
             people: [priya, marcus], lines: [
                (30, 2, "I think the warmer palette reads better on the product pages."),
                (400, 3, "Agreed. And the blog can wait until after launch."),
                (600, 2, "I've been doing pottery on Sunday mornings. It's the only time I'm offline."),
                (900, 3, "I'll share updated mockups Monday.")]),
    ]

    // MARK: The written recap (conversation 1)

    /// (uid, kind, line said, text). A promise is yours to keep.
    private static let heroItems: [(String, String, Int, String)] = [
        ("date", "fact", 0, "The launch moves to March 12, a week later than planned, to finish checkout."),
        ("checkout", "fact", 2, "Marcus will finish checkout and the order confirmation by Friday."),
        ("budget", "fact", 3, "The launch budget is $18,500, photography included."),
        ("copy", "promise", 4, "Send Priya the final homepage copy by Wednesday."),
        ("photo", "fact", 5, "Priya will book the photographer for the week of March 2."),
        ("spanish", "fact", 7, "English ships first; the Spanish site follows in April."),
        ("note", "fact", 9, "Marcus drafts a customer note on the new ordering flow before Thursday's review."),
    ]

    static func detail(for conversationID: Int64?) -> ProcessingStore.RecapDetail? {
        guard active, conversationID == heroID, let hero = conversations().first(where: { $0.conversationID == heroID }) else { return nil }
        let items = heroItems.enumerated().map { index, item in
            let line = hero.lines[min(item.2, hero.lines.count - 1)]
            let from = Int64((line.start * 1000).rounded())
            return ProcessingStore.Item(id: Int64(index + 1), uid: item.0, conversationID: heroID, runID: 1, kind: item.1, text: item.3,
                                        evidence: "", direction: item.1 == "promise" ? "i_owe" : "", personID: nil, personName: nil,
                                        threadID: nil, threadTitle: nil, dueDate: "", confidence: "high", ownerState: "",
                                        ownerAt: nil, lastSeenRunID: nil, dupOf: nil,
                                        sources: [.init(segmentID: line.segmentID, segmentUID: "demo-\(heroID)", startTime: from, endTime: from + 15_000, quote: "")])
        }
        let layout = RecapLayout(groups: [
            .init(heading: "Launch date and scope", items: ["date", "spanish", "checkout"], body: """
            *Timing.* The launch moves to **March 12**, a week later than planned, so the checkout pages can be finished \
            properly[[date]]. English ships first and the Spanish site follows in April[[spanish]]. Marcus will have \
            checkout and the order confirmation done by Friday[[checkout]].
            """),
            .init(heading: "Budget and photography", items: ["budget", "photo"], body: """
            The whole launch comes to **$18,500**, photography included[[budget]]. Priya will book the photographer for \
            the week of March 2[[photo]].
            """),
            .init(heading: "Next steps", items: ["copy", "note"], body: """
            1. You send Priya the final homepage copy by **Wednesday**[[copy]].
            2. Marcus drafts a short customer note on the new ordering flow before Thursday's review[[note]].
            """),
        ], auto: true)
        var detail = ProcessingStore.RecapDetail()
        detail.gist = hero.aiGist
        detail.layout = layout
        detail.byClaude = true
        detail.items = items
        return detail
    }

    /// The written recap's speakers: you, then Marcus and Priya.
    static func speakers(for conversationID: Int64?) -> (speakers: [ConversationSpeaker], numbers: [Int64: Int])? {
        guard active, conversationID == heroID, let hero = conversations().first(where: { $0.conversationID == heroID }),
              let talk = talks.first(where: { $0.id == heroID }) else { return nil }
        let at = hero.startMilliseconds / 1000
        var numbers: [Int64: Int] = [:]
        for (line, said) in zip(hero.lines, talk.lines) { numbers[line.id] = said.1 }
        func seconds(_ number: Int) -> Double { Double(talk.lines.filter { $0.1 == number }.count * 40) }
        let speakers = [
            ConversationSpeaker(number: 1, turnIDs: [1], personID: 20, personName: "Alex", isOwner: true, assignment: .owner,
                                confidence: 1, seconds: seconds(1), firstStart: at + 48),
            ConversationSpeaker(number: 2, turnIDs: [2], personID: priya, personName: "Priya Nair", isOwner: false, assignment: .owner,
                                confidence: 1, seconds: seconds(2), firstStart: at + 20),
            ConversationSpeaker(number: 3, turnIDs: [3], personID: marcus, personName: "Marcus Bell", isOwner: false, assignment: .owner,
                                confidence: 1, seconds: seconds(3), firstStart: at + 95),
        ]
        return (speakers, numbers)
    }

    /// Home's cards, newest first as Home sorts them: today's five, then yesterday's review.
    static func conversations(now: Date = .now, calendar: Calendar = .current) -> [RecapConversation] {
        talks.map { talk in
            let start = self.start(talk, now: now, calendar: calendar)
            let lines = talk.lines.enumerated().map { index, said in
                TranscriptChunk(id: talk.id * 100 + Int64(index), segmentID: 900 + talk.id, start: start + Double(said.0),
                                end: start + Double(said.0 + 15), text: said.2, audioPath: "")
            }
            return RecapConversation(id: "demo-\(talk.id)", startMilliseconds: Int64(start * 1000),
                                     endMilliseconds: Int64((start + Double(talk.minutes * 60)) * 1000), lines: lines,
                                     conversationID: talk.id, aiTitle: talk.title, aiGist: talk.gist)
        }
    }

    private static func start(_ talk: Talk, now: Date, calendar: Calendar) -> TimeInterval {
        let day = calendar.date(byAdding: .day, value: -talk.daysAgo, to: calendar.startOfDay(for: now))!
        return calendar.date(bySettingHour: talk.hour, minute: talk.minute, second: 0, of: day)!.timeIntervalSince1970
    }

    // MARK: Today

    /// Today's bubbles, alphabetical as the app orders them.
    static var dayPeople: [DayPerson] {
        people.filter { person in talks.contains { $0.daysAgo == 0 && $0.people.contains(person.id) } }
            .sorted { $0.name < $1.name }
            .map { person in
                DayPerson(id: person.id, name: person.name, isPet: person.kind == "pet",
                          conversationIDs: talks.filter { $0.daysAgo == 0 && $0.people.contains(person.id) }.map(\.id))
            }
    }

    static func daySource(_ conversations: [RecapConversation], now: Date = .now, calendar: Calendar = .current) -> DayPageSource {
        .sample(dayContent(conversations, now: now, calendar: calendar), day: DayLine.dayKey(for: now, timeZone: calendar.timeZone))
    }

    private static func dayContent(_ conversations: [RecapConversation], now: Date, calendar: Calendar) -> DayPageContent {
        func moment(_ conversation: Int64, _ line: Int) -> RollupStore.Anchor? {
            guard let lines = conversations.first(where: { $0.conversationID == conversation })?.lines, lines.indices.contains(line) else { return nil }
            let chunk = lines[line]
            return RollupStore.Anchor(segmentID: chunk.segmentID, startTime: Int64((chunk.start * 1000).rounded()), endTime: Int64((chunk.end * 1000).rounded()))
        }
        typealias Line = DayPageContent.Line
        let sections: [DayPageContent.Section] = [
            DayPageContent.Section(title: "Website launch", lines: [
                Line(text: "Launch moves to March 12 on an $18,500 budget, photography included.", moment: moment(1, 0)),
                Line(text: "English ships first; the Spanish site follows in April.", moment: moment(1, 7))]),
            DayPageContent.Section(title: "Home", lines: [
                Line(text: "Elena quoted $6,200 for quartz counters; install can start January 8.", moment: moment(3, 0)),
                Line(text: "The car needs front brakes, about $340, ready Thursday after 2 PM.", moment: moment(4, 1))]),
            DayPageContent.Section(title: "Weekend", lines: [
                Line(text: "Dinner with the Parks is Saturday at 7; Nora is making the pear tart.", moment: moment(5, 0))])]
        let remembered: [DayPageContent.Remembered] = [
            .init(line: Line(text: "Sam moves to Denver the first week of June.", moment: moment(2, 0)), detail: "11:30 AM · Sam", person: "Sam"),
            .init(line: Line(text: "Pepper's checkup moved to Monday at 9 AM.", moment: moment(5, 3)), detail: "6:25 PM · Nora", person: "Nora")]
        let commitments: [DayPageContent.Remembered] = [
            .init(line: Line(text: "Send Priya the final homepage copy.", moment: moment(1, 4)), detail: "You said you would · Wed",
                  person: "You said you would · Wed"),
            .init(line: Line(text: "Approve Elena's quote to hold the January 8 install.", moment: moment(3, 1)), detail: "Elena asked you · Fri",
                  person: "Elena asked you · Fri"),
            .init(line: Line(text: "Pick up flowers for Saturday's dinner.", moment: moment(5, 1)), detail: "You said you would · Sat",
                  person: "You said you would · Sat")]
        let paragraph = "Most of today went to the website launch. Priya moved it to March 12, Elena quoted the kitchen counters, and the car will be ready Thursday."
        var content = DayPageContent.make(day: DayLine.dayKey(for: now, timeZone: calendar.timeZone),
                                          counts: DaySample.counts(conversations, now: now, calendar: calendar) ?? DayLine.Counts(conversations: 0, minutes: 0, places: 0),
                                          rollup: (paragraph, sections), remember: remembered, alsoNoted: [],
                                          now: now, timeZone: calendar.timeZone, locale: .current)
        content.commitments = commitments
        return content
    }

    // MARK: Ask

    static let askQuestion = "What do I owe people this week?"
    static let askAnswer = """
    You have three things to do this week:

    - **Send Priya the final homepage copy** by Wednesday. [s1]
    - **Approve Elena's kitchen quote** by Friday to hold the January 8 install.
    - **Pick up flowers** for dinner with the Parks on Saturday.

    The car is also ready Thursday after 2 PM.
    """

    // MARK: The in-memory database (People, Topics, a person page, Ask)

    /// Replaces the Ask preview's one fixture conversation with the demo library: the same ids and times as Home's cards,
    /// their titles and gists, the people in them, a few topics and Priya's details.
    static func seed(_ db: Database, now: Date = .now, calendar: Calendar = .current) throws {
        try db.execute(sql: """
            DELETE FROM conversation_person; DELETE FROM conversation_thread; DELETE FROM thread WHERE id=2; DELETE FROM person WHERE id=2;
            DELETE FROM summary WHERE scope='conversation'; DELETE FROM transcript_chunk; DELETE FROM conversation;
            """)
        let dayFormat = DateFormatter(); dayFormat.dateFormat = "yyyy-MM-dd"; dayFormat.locale = Locale(identifier: "en_US_POSIX")
        for (talk, card) in zip(talks, conversations(now: now, calendar: calendar)) {
            try db.execute(sql: "INSERT OR IGNORE INTO segment(id,uid,start_time) VALUES(?,?,?)",
                           arguments: [900 + talk.id, "demo-segment-\(talk.id)", Double(card.startMilliseconds) / 1000])
            try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(?,?,?,?,'closed')",
                           arguments: [talk.id, card.startMilliseconds, card.endMilliseconds, dayFormat.string(from: card.start)])
            for line in card.lines {
                try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(?,?,?,?,'fixture')",
                               arguments: [line.segmentID, line.start, line.end, line.text])
            }
            let body = String(decoding: try JSONSerialization.data(withJSONObject: ["title": talk.title, "gist": talk.gist]), as: UTF8.self)
            try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation',?,?,1,1)", arguments: [String(talk.id), body])
        }
        for person in people {
            try db.execute(sql: "INSERT INTO person(id,name,owner_named,kind) VALUES(?,?,1,?)", arguments: [person.id, person.name, person.kind])
        }
        for talk in talks {
            for person in talk.people {
                try db.execute(sql: "INSERT OR IGNORE INTO conversation_person(conversation_id,person_id,run_id) VALUES(?,?,1)", arguments: [talk.id, person])
            }
        }
        // Topics: two pinned, two plain.
        let lastSeen = Int64(now.timeIntervalSince1970 * 1000)
        let topics: [(Int64, String, Int, [Int64])] = [(31, "Website launch", 1, [1, 6]), (32, "Kitchen remodel", 1, [3]),
                                                       (33, "Half marathon", 0, [2]), (34, "Car", 0, [4])]
        for topic in topics {
            try db.execute(sql: "INSERT INTO thread(id,title,owner_named,pinned,hidden,last_seen) VALUES(?,?,1,?,0,?)",
                           arguments: [topic.0, topic.1, topic.2, lastSeen])
            for conversation in topic.3 { try db.execute(sql: "INSERT OR IGNORE INTO conversation_thread VALUES(?,?,1)", arguments: [conversation, topic.0]) }
        }
        try seedPriya(db, now: now, calendar: calendar)
    }

    /// Priya's page: details learned from the launch talks (with the sentence each came from) and typed ones, and an
    /// About paragraph that matches them.
    private static func seedPriya(_ db: Database, now: Date, calendar: Calendar) throws {
        let cards = conversations(now: now, calendar: calendar)
        func source(_ conversation: Int64, _ line: Int) -> (start: Int64, sentence: String)? {
            guard let card = cards.first(where: { $0.conversationID == conversation }), card.lines.indices.contains(line) else { return nil }
            return (Int64((card.lines[line].start * 1000).rounded()), card.lines[line].text)
        }
        let typed = Int64(now.timeIntervalSince1970 * 1000) - 3 * 86_400_000
        func fact(_ field: String, _ value: String, observedOn: String? = nil, precision: String? = nil, from: (Int64, Int)? = nil) throws {
            let said = from.flatMap { source($0.0, $0.1) }
            let at = said?.start ?? typed
            try db.execute(sql: """
                INSERT INTO profile_fact(person_id,field,display_value,normalized_value,author,observed_on,observed_precision,first_seen,last_seen,created_at,updated_at)
                VALUES(?,?,?,?,?,?,?,?,?,?,?)
                """, arguments: [priya, field, value, ProfileStore.normalize(value), said == nil ? "owner" : "learned", observedOn, precision,
                                 said?.start, said?.start, at, at])
            guard let said, let from else { return }
            let factID = db.lastInsertedRowID
            try db.execute(sql: """
                INSERT INTO profile_fact_evidence(fact_id,conversation_id,transcript_rev,start_time,end_time,line_key,sentence,speaker_label,created_at)
                VALUES(?,?,0,?,?,?,?,?,?)
                """, arguments: [factID, from.0, said.start, said.start + 6000, "demo-\(from.0)-\(said.start)", said.sentence, "Priya Nair", said.start])
        }
        try fact("relationship", "Leads the studio's web projects")
        try fact("employer", "Fieldnote Studio")
        try fact("hobby", "Pottery on Sunday mornings", from: (6, 2))
        try fact("lives_in", "Oak Park")
        try fact("birthday", "May 9", observedOn: "--05-09", precision: "month_day")
        try fact("coffee", "Oat flat white")
        let stored = try ProfileStore.facts(db, person: priya)
        let current = stored.filter { $0.field == "relationship" } + stored.filter { $0.field != "relationship" }
        let input = ProfileSummaries.input(name: "Priya Nair", isPet: false, isSelf: false,
                                           groups: ProfileSections.group(current, contact: [], isPet: false))
        let about = "Priya leads web projects at Fieldnote Studio and is steering the website launch, now set for March 12. "
            + "She lives in Oak Park, does pottery on Sunday mornings and drinks oat flat whites."
        try ProfileSummaries.save(db, person: priya, ProfileSummary(hash: ProfileSummaries.hash(input, model: AIPreferences.model(for: .people)),
                                                                   sections: ["about": about], placements: [:]))
    }
}

/// Home (and the Files tab's copy) on the demo library: the production card list over the fixed cards, with Today's page.
struct DemoLibraryHome: View {
    @Binding var sidebarState: RecapSidebarState
    var library: FilesLibraryEntry? = nil
    /// Inert fixes, so the recap's ⋯ menu is the one people see; nothing reaches any database.
    @StateObject private var fixer = ORGBSample.makeFixer()
    private let cards = DemoLibrary.conversations()
    var body: some View {
        RecapsList(conversations: cards, updatedAt: nil, playback: nil, sample: true, needsPairing: false,
                   dayPage: DemoLibrary.daySource(cards), onDelete: { _, _ in }, fixer: fixer,
                   sharedSidebarState: $sidebarState, library: library)
    }
}
#endif
