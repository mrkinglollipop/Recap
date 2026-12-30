#if DEBUG
import Foundation

/// `-RecapSampleOpenDay YES` opens the day page at launch in sample mode, for screenshots. Read here,
/// as `RecapLaunch` reads its own arguments, so the shared launch file stays untouched.
enum DayLaunch {
    static var openDay: Bool { UserDefaults.standard.bool(forKey: "RecapSampleOpenDay") }
}

/// The sample day's line and page: the mock's paragraph and sections word for word, with moments that
/// point at the sample conversations' times. The counts come from the same `DayLine` functions as in
/// production, over the sample, so the numbers follow the sample (R127 L1 (4)), not the mock's.
enum DaySample {
    /// Week look-back on the sample day (screen tour): the running week, so its days only, with the sample day's top
    /// details. No summary: the sample never stands for a written week.
    static func week(_ key: String, content: DayPageContent, day: String, conversations: [RecapConversation],
                     now: Date = .now, timeZone: TimeZone = .current, locale: Locale = .current) -> WeekPageContent? {
        guard let days = RollupScopes.days(ofWeek: key, timeZone: timeZone) else { return nil }
        let count = conversations.filter { DayLine.dayKey(for: $0.start, timeZone: timeZone) == day }.count
        let labels = WeekPage.dayLabels(day, now: now, timeZone: timeZone, locale: locale)
        let rows = days.contains(day) && count > 0
            ? [WeekPageContent.Day(key: day, name: labels.name, date: labels.date, conversations: count,
                                   details: content.remember.prefix(WeekPage.detailsPerDay).map(\.line.text))]
            : []
        let nowMs = Int64((now.timeIntervalSince1970 * 1000).rounded())
        return WeekPageContent(key: key, title: WeekPage.title(key, now: now, timeZone: timeZone, locale: locale),
                               range: WeekPage.range(days, now: now, timeZone: timeZone, locale: locale),
                               conversations: rows.first?.conversations ?? 0, people: DemoLibrary.active ? DemoLibrary.dayPeople.count : people.count,
                               isOver: (RollupScopes.weekEnd(key, timeZone: timeZone) ?? .max) <= nowMs,
                               summary: nil, themes: [], days: rows)
    }

    /// Today's sample conversations: their count and the sum of their cards' whole minutes. No places.
    static func counts(_ conversations: [RecapConversation], now: Date = .now, calendar: Calendar = .current) -> DayLine.Counts? {
        let today = conversations.filter { calendar.isDate($0.start, inSameDayAs: now) }
        guard !today.isEmpty else { return nil }
        return DayLine.Counts(conversations: today.count, minutes: today.reduce(0) { $0 + $1.countedMinutes }, places: 0)
    }

    /// LOC6: the sample day's places for the screen tour: Home before and after a print pickup, so Places shows Home
    /// once with both stays, and Change Place can open on the pickup. Fictional spots near Apple Park.
    static func places(day: String, timeZone: TimeZone = .current) -> [PlaceStore.DayStop] {
        guard let bounds = DayLine.dayBounds(day, timeZone: timeZone) else { return [] }
        func at(_ hour: Double) -> Int64 { bounds.lowerBound + Int64(hour * 3_600_000) }
        let home = (id: Int64(-1), latitude: 37.3318, longitude: -122.0312)
        let pickup = (id: Int64(-2), latitude: 37.3349, longitude: -122.0090)
        func stop(_ id: Int64, _ number: Int, _ place: (id: Int64, latitude: Double, longitude: Double), _ name: String, _ start: Int64?, _ end: Int64?) -> PlaceStore.DayStop {
            PlaceStore.DayStop(id: id, number: number, placeID: place.id, name: name, latitude: place.latitude, longitude: place.longitude,
                               start: start, end: end, conversationIDs: [], voices: [], stays: [PlaceStore.Stay(start: start, end: end)])
        }
        return [stop(-11, 1, home, "Home", nil, at(14.25)), stop(-12, 2, pickup, "Print shop", at(14.5), at(14.9)),
                stop(-13, 1, home, "Home", at(15.1), nil)]
    }

    /// People on Today: the bubbles and their People lines show in the app's sample day (the screen tour launches with
    /// `-RecapSampleDay`), not in the unit tests' sample pages, whose shape stays as it was.
    static var showsPeople: Bool { ProcessInfo.processInfo.arguments.contains("-RecapSampleDay") }

    /// More people than fit one folded line, so the tour shows "+N"; a pet among them. Ids are the sample's own, and
    /// each names the sample conversations (`sample-N`) they are in.
    static var people: [DayPerson] {
        guard showsPeople else { return [] }
        return [DayPerson(id: 1, name: "Nora", conversationIDs: [1, 3]),
                DayPerson(id: 2, name: "Dan Ortiz", conversationIDs: [3, 4]),
                DayPerson(id: 3, name: "Biscuit", isPet: true, conversationIDs: [1]),
                DayPerson(id: 4, name: "Jen", conversationIDs: [1]),
                DayPerson(id: 5, name: "Maya Rivera", conversationIDs: [2]),
                DayPerson(id: 6, name: "Priya Shah", conversationIDs: [2]),
                DayPerson(id: 7, name: "Theo Marsh", conversationIDs: [2]),
                DayPerson(id: 8, name: "Ivy", conversationIDs: [1])]
    }

    static func source(_ conversations: [RecapConversation], written: Bool = true, remember: Bool = false, now: Date = .now, calendar: Calendar = .current,
                       locale: Locale = .current) -> DayPageSource {
        .sample(content(conversations, written: written, remember: remember, now: now, calendar: calendar, locale: locale),
                day: DayLine.dayKey(for: now, timeZone: calendar.timeZone))
    }

    static func content(_ conversations: [RecapConversation], written: Bool = true, remember: Bool = false, now: Date = .now, calendar: Calendar = .current,
                        locale: Locale = .current) -> DayPageContent {
        func moment(_ conversation: Int64, _ line: Int) -> RollupStore.Anchor? {
            guard let chunk = conversations.first(where: { $0.id == "sample-\(conversation)" })?.lines[safe: line] else { return nil }
            return RollupStore.Anchor(segmentID: chunk.segmentID, startTime: Int64((chunk.start * 1000).rounded()), endTime: Int64((chunk.end * 1000).rounded()))
        }
        typealias Line = DayPageContent.Line
        let sections: [DayPageContent.Section] = [
            DayPageContent.Section(title: "Deck", lines: [
                Line(text: "Going with cedar boards, about $4,800, and five-foot stairs.", moment: moment(4, 0)),
                Line(text: "Dan starts the week of Nov 17, once he has the footing photos.", moment: moment(4, 2))]),
            DayPageContent.Section(title: "Club", lines: [
                Line(text: "The science lab moves to Thursday at 1 PM; two parents still need to confirm.", moment: moment(2, 0)),
                Line(text: "Jen drives Monday and Wednesday; you take Thursday after the lab.", moment: moment(1, 0))]),
            DayPageContent.Section(title: "Garden", lines: [
                Line(text: "Untreated pine for two raised beds comes to about $140, delivered Saturday morning.", moment: moment(3, 0))])]
            // People on Today: in the screen tour every People line names someone in a bubble, so it moves to their sheets.
            + (!showsPeople ? [] : [DayPageContent.Section(title: "People", lines: [
                Line(text: "Dan wants photos of the two footings by Friday before he decides on new ones.", moment: moment(4, 2)),
                Line(text: "Jen will check Friday with you before the carpool schedule is final.", moment: moment(1, 1))])])
        // TTR1: things settled in passing that need remembering, not doing (those are follow-ups).
        let remembered: [DayPageContent.Remembered] = !remember ? [] : [
            .init(line: Line(text: "Dan’s crew parks on the street, not in the driveway.", moment: moment(4, 0)), detail: "9:52 AM · Dan", person: "Dan"),
            .init(line: Line(text: "The lumber yard closes at noon on Saturdays.", moment: moment(3, 0)), detail: "1:08 PM · Lumber yard", person: "Lumber yard"),
            .init(line: Line(text: "Lab pickup is at the side door from now on.", moment: moment(2, 0)), detail: "1:31 PM · Club", person: "Club"),
            .init(line: Line(text: "Pizza on Friday instead of cooking.", moment: moment(1, 0)), detail: "3:54 PM · Jen", person: "Jen")]
        // TRV2: details kept from recordings hidden as brief or alone; more than three shows Show all.
        let alsoNoted: [DayPageContent.Remembered] = !remember ? [] : [
            .init(line: Line(text: "The dentist moved the cleaning to Dec 2 at 8 AM.", moment: moment(3, 0)), detail: "4:40 PM"),
            .init(line: Line(text: "Paid the water bill, $62.", moment: moment(2, 0)), detail: "11:15 AM"),
            .init(line: Line(text: "Decided to skip the gym this week.", moment: moment(1, 0)), detail: "8:05 AM"),
            .init(line: Line(text: "The car is due for an oil change at 48,000 miles.", moment: moment(4, 0)), detail: "7:42 AM")]
        // Commitments on Today: what the owner was asked to do or said they would do, and what others owe them.
        let commitments: [DayPageContent.Remembered] = !remember ? [] : [
            .init(line: Line(text: "Send Dan the footing photos before Thursday.", moment: moment(4, 2)), detail: "Dan asked you · Thu", person: "Dan asked you · Thu"),
            .init(line: Line(text: "Pick up the lab kit at the side door after 1 PM.", moment: moment(2, 0)), detail: "Jen asked you", person: "Jen asked you"),
            .init(line: Line(text: "Confirm the carpool schedule with you on Friday.", moment: moment(1, 1)), detail: "Jen said they would · Fri", person: "Jen said they would · Fri")]
        let paragraph = "Most of today went to the deck and the club. Dan settled the deck plan in the back yard, the science lab moved to Thursday, and you priced lumber for the raised beds."
        var content = DayPageContent.make(day: DayLine.dayKey(for: now, timeZone: calendar.timeZone),
                                          counts: counts(conversations, now: now, calendar: calendar) ?? DayLine.Counts(conversations: 0, minutes: 0, places: 0),
                                          rollup: written ? (paragraph, sections) : nil, remember: written ? remembered : [], alsoNoted: alsoNoted,
                                          now: now, timeZone: calendar.timeZone, locale: locale)
        content.commitments = commitments
        return content
    }
}

extension RecapConversation {
    /// The sample conversation's number (`sample-4` is 4); nil for any other card.
    var sampleNumber: Int64? { id.hasPrefix("sample-") ? Int64(id.dropFirst("sample-".count)) : nil }
}

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
#endif
