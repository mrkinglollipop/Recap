import Foundation

/// What the day page shows, as a plain value: stored data, fixtures and the DEBUG sample all render
/// through the one view. It holds no follow-ups or counts beyond the header's (R43, R47); MIC1 adds capture-gap evidence.
struct DayPageContent: Equatable {
    struct Line: Equatable {
        let text: String
        /// Where its first proven cited item's first source plays; nil when no cited item is proven.
        let moment: RollupStore.Anchor?
        /// Which stored item the moment belongs to, so a tap can prove it again before playing; nil for the sample.
        var cited: Cited? = nil
    }
    /// A cited item as the page proved it: the item's id and uid, and the day rollup run that cited it.
    struct Cited: Equatable {
        let itemID: Int64
        let uid: String
        let day: String
        let rollupRunID: Int64
        /// How a tap proves it again. TRV1's hidden-item case never goes through `DayMoments.proven`, which
        /// stays limited to counted conversations and the rollup's job inputs.
        var proof: Proof = .rollup
    }
    enum Proof: Equatable {
        /// Cited by the day rollup (`DayMoments`).
        case rollup
        /// TRV1, TRV2: a grounded item of a recording the model hid as brief or alone (`DayRemember.hidden`).
        /// `segmentUID` keys a removal that survives a Redo assigning the item a new uid.
        case hiddenItem(conversationID: Int64, segmentUID: String)
        /// Key details on Today: an important key detail the conversation's own recap marked
        /// (`DayRemember.keyDetails`), shown in Things to Remember whether or not the day rollup cited it.
        case keyDetail(conversationID: Int64)
        /// Commitments on Today: a commitment current on the page's day (`DayCommitments.said`).
        case commitment(conversationID: Int64)
    }
    struct Section: Equatable {
        let title: String
        let lines: [Line]
    }
    /// TTR1: a small thing settled or changed in passing. `detail` is when and who; the page puts the time on the line's
    /// play chip and shows `person` under the text.
    struct Remembered: Equatable {
        let line: Line
        let detail: String
        /// Who it names, when that is someone other than the owner.
        var person: String? = nil
        /// "Before you see them": under a Coming up event, a line from the last talk with someone invited; nil elsewhere.
        var lastTalk: LastTalk? = nil
    }
    /// One detail from the last conversation with a person, and the conversation it opens.
    struct LastTalk: Equatable {
        let text: String
        let conversationID: Int64
        /// First name and the date of that talk, shown quietly before the text.
        let name: String
        let when: String
    }
    let title: String
    let meta: String
    /// nil before the day's first rollup lands ("Not written yet").
    let paragraph: String?
    let sections: [Section]
    /// TTR1: "Things to Remember", under the day's paragraph; empty hides the section. Key details on Today:
    /// the important key details the day's recaps marked, then the day rollup's lines for conversations whose recap marked
    /// none (`DayRemember.composed`).
    var remember: [Remembered] = []
    /// TRV2: "Also noted", right under Things to Remember: lighter key details that involve someone or a date, then grounded
    /// details from brief exchanges, newest first. It excludes agent dictation. Empty hides it; it can show without a rollup.
    var alsoNoted: [Remembered] = []
    /// "Coming up", above Things to Remember on today's page: today's and tomorrow's calendar (CALU1, `DayComingUp`).
    /// Commitments due today or tomorrow appear separately in `commitments`. Empty hides it.
    var comingUp: [Remembered] = []
    /// "Commitments", under Coming up on today's page: what the owner is asked to do or says they will do, and what
    /// others owe them, while current (`DayCommitments`). Empty hides it.
    var commitments: [Remembered] = []
    /// TRV1: false on a day reached only by a hidden reminder, which no rollup will ever write; the page then
    /// omits "Not written yet".
    var hasConversations = true
    /// Show the date under a relative title such as "Yesterday"; leave it empty when the title is already the date.
    var date = ""
    /// The day's SQL counts, for the page's one stat line; nil for content built without them.
    var counts: DayLine.Counts? = nil

    /// The header from the day's SQL counts. `now` and `timeZone` decide "Today" and "Yesterday" by
    /// day key; callers supply the phone's current zone (R146).
    static func make(day: String, counts: DayLine.Counts, rollup: (paragraph: String, sections: [Section])?,
                     remember: [Remembered] = [], alsoNoted: [Remembered] = [], now: Date, timeZone: TimeZone, locale: Locale) -> DayPageContent {
        let date = RollupScopes.date(day, timeZone: timeZone)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let title: String
        if day == DayLine.dayKey(for: now, timeZone: timeZone) { title = "Today" }
        else if day == DayLine.dayKey(daysBefore: 1, of: now, timeZone: timeZone) { title = "Yesterday" }
        else if let date { title = ConversationGrouping.dayHeading(date, now: now, calendar: calendar) }
        else { title = day }
        var meta = ""
        if let date {
            let formatter = DateFormatter()
            formatter.locale = locale; formatter.calendar = calendar; formatter.timeZone = timeZone
            formatter.setLocalizedDateFormatFromTemplate("EEEMMMd")
            meta = formatter.string(from: date)
        }
        if counts.conversations > 0 { meta = meta.isEmpty ? counts.text : meta + " · " + counts.text }
        let relative = date.flatMap { ConversationGrouping.relativeDay($0, now: now, calendar: calendar) } != nil
        let shownDate = relative ? date.map { ConversationGrouping.dayDate($0, now: now, calendar: calendar, locale: locale, weekday: true) } ?? "" : ""
        return DayPageContent(title: title, meta: meta, paragraph: rollup?.paragraph, sections: rollup?.sections ?? [], remember: remember,
                              alsoNoted: alsoNoted, hasConversations: counts.conversations > 0, date: shownDate, counts: counts)
    }
}

