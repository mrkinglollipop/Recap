import Foundation
import GRDB

/// Commitments on Today, right under Coming up: what the owner was asked or told to do (including instructions, #797),
/// what they said they would do, and what someone said they would do for them. A line shows who said it and offers
/// the moment to play; there is no task list with open and done states.
///
/// A line shows while it is current: a dated one through its day, an undated one through the day after it was said. The
/// owner's Done (press and hold) hides it early through the same removed list Things to Remember uses, and also sets the
/// commitment's status to done, which the mirror sends so agents read it as handled. An agent's mark_handled sets the same
/// status through the Claude feed, so it leaves Today too. Its recap keeps it.
/// Someone else's chore (direction `none`) never shows. Coming up keeps the calendar; commitments show only here.
enum DayCommitments {
    static let title = "Commitments"

    struct Said: Equatable {
        let itemID: Int64
        let uid: String
        let text: String
        /// "YYYY-MM-DD", or empty when none was said.
        let due: String
        /// `i_owe` (asked of the owner, or they said they would do it) or `owed_to_me`.
        let direction: String
        /// Who asked, or who owes it; nil when it isn't someone the recap named.
        let person: String?
        let conversationID: Int64
        /// When it was said: its first source, else its conversation's start.
        let saidAt: Int64
        /// Its first source in local, playable audio that no Forget overlaps; nil (no play chip) when it has none.
        let anchor: RollupStore.Anchor?
    }

    /// The owner's Done on a commitment: its status becomes done (what the mirror sends to agents). The owner's own removed
    /// list still hides it, so a Redo that gives it a new uid is no worse off than before.
    static func markDone(_ db: Database, uid: String) throws {
        try db.execute(sql: "UPDATE item SET follow_up_status = 'done' WHERE uid = ? AND kind = 'promise' AND follow_up_status != 'done'", arguments: [uid])
    }

    /// Yesterday's and tomorrow's day keys around `today`, by the calendar in `timeZone`.
    static func neighbors(of today: String, timeZone: TimeZone) -> (yesterday: String, tomorrow: String)? {
        guard let bounds = DayLine.dayBounds(today, timeZone: timeZone) else { return nil }
        let noon = Date(timeIntervalSince1970: Double(bounds.lowerBound) / 1000 + 12 * 3600)
        return (DayLine.dayKey(daysBefore: 1, of: noon, timeZone: timeZone), DayLine.dayKey(daysBefore: -1, of: noon, timeZone: timeZone))
    }

    /// The commitments current on `today`, from counted conversations, minus dropped and duplicate items and any line the
    /// owner marked Done (`DayRemember.removed`): ones due today first, then undated ones newest first, then later
    /// dates. `itemID` narrows the read for a tap's proof.
    static func said(_ db: Database, today: String, timeZone: TimeZone, itemID: Int64? = nil) throws -> [Said] {
        guard let days = neighbors(of: today, timeZone: timeZone),
              let since = DayLine.dayBounds(days.yesterday, timeZone: timeZone)?.lowerBound else { return [] }
        let removed = try DayRemember.removed(db)
        // Conversations from the day before yesterday on are read, so one that started late and ran past midnight is
        // judged by when each line was said.
        let rows = try Row.fetchAll(db, sql: """
            SELECT i.id, i.uid, i.text, i.due_date, i.direction, c.id AS conversation_id,
                   CASE WHEN p.is_self = 0 THEN p.name END AS person,
                   COALESCE((SELECT MIN(s.start_time) FROM item_source s WHERE s.item_id = i.id), c.start_time) AS said_at
            FROM item i JOIN conversation c ON c.id = i.conversation_id LEFT JOIN person p ON p.id = i.person_id
            WHERE i.kind = 'promise' AND i.direction IN ('i_owe','owed_to_me') AND i.owner_state != 'dropped'
              AND i.dup_of IS NULL AND i.follow_up_status != 'done' AND \(DayLine.countedConversation)
              AND (i.due_date >= ? OR (i.due_date = '' AND c.start_time >= ?))
              AND (? IS NULL OR i.id = ?)
            ORDER BY said_at, i.id
            """, arguments: [today, since - 86_400_000, itemID, itemID])
        var result: [Said] = []
        for row in rows {
            let uid: String = row["uid"]
            guard !removed.contains(uid) else { continue }
            let due: String = row["due_date"]
            let saidAt: Int64 = row["said_at"]
            let saidDay = DayLine.dayKey(for: Date(timeIntervalSince1970: Double(saidAt) / 1000), timeZone: timeZone)
            guard current(due: due, saidDay: saidDay, today: today, yesterday: days.yesterday, tomorrow: days.tomorrow) else { continue }
            let id: Int64 = row["id"]
            let name = (row["person"] as String?)?.trimmingCharacters(in: .whitespacesAndNewlines)
            result.append(Said(itemID: id, uid: uid, text: row["text"], due: due, direction: row["direction"],
                               person: name?.isEmpty == false ? name : nil, conversationID: row["conversation_id"],
                               saidAt: saidAt, anchor: try source(db, itemID: id)))
        }
        return ordered(result, today: today)
    }

    /// A dated commitment shows from when it was said (today or yesterday) or the day before it is due, through its day;
    /// an undated one shows the day it was said and the next.
    static func current(due: String, saidDay: String, today: String, yesterday: String, tomorrow: String) -> Bool {
        let recent = saidDay >= yesterday && saidDay <= today
        if due.isEmpty { return recent }
        return due >= today && (due <= tomorrow || recent)
    }

    /// Due today first, then undated ones newest first, then dated ones soonest first.
    static func ordered(_ said: [Said], today: String) -> [Said] {
        func rank(_ s: Said) -> Int { s.due == today ? 0 : s.due.isEmpty ? 1 : 2 }
        return said.sorted { a, b in
            if rank(a) != rank(b) { return rank(a) < rank(b) }
            if rank(a) == 2, a.due != b.due { return a.due < b.due }
            return a.saidAt != b.saidAt ? a.saidAt > b.saidAt : a.itemID < b.itemID
        }
    }

    /// The item's first source in local, playable audio that no Forget overlaps.
    static func source(_ db: Database, itemID: Int64) throws -> RollupStore.Anchor? {
        try Row.fetchOne(db, sql: """
            SELECT s.segment_id, s.start_time, s.end_time FROM item_source s JOIN segment seg ON seg.id = s.segment_id
            WHERE s.item_id = ? AND seg.kind = 'audio' AND \(AudioKeeping.playableSQL("seg")) AND s.end_time > s.start_time
              AND NOT EXISTS(SELECT 1 FROM forgotten_range f WHERE f.segment_id = s.segment_id
                             AND f.start_time < s.end_time AND s.start_time < f.end_time)
            ORDER BY s.start_time, s.end_time, s.segment_id LIMIT 1
            """, arguments: [itemID]).map { RollupStore.Anchor(segmentID: $0["segment_id"], startTime: $0["start_time"], endTime: $0["end_time"]) }
    }

    /// Each line shows who made or requested the commitment and, if stated, its date.
    static func lines(_ said: [Said], today: String, timeZone: TimeZone, locale: Locale) -> [DayPageContent.Remembered] {
        let tomorrow = neighbors(of: today, timeZone: timeZone)?.tomorrow
        let weekday = DateFormatter()
        weekday.locale = locale; weekday.timeZone = timeZone
        weekday.setLocalizedDateFormatFromTemplate("EEE")
        return said.map { item in
            let who: String
            if item.direction == "owed_to_me" {
                who = "\(item.person ?? "Someone") said they would"
            } else {
                who = item.person.map { "\($0) asked you" } ?? "You said you would"
            }
            var when = ""
            if item.due == today { when = "today" } else if item.due == tomorrow { when = "tomorrow" }
            else if !item.due.isEmpty, let start = DayLine.dayBounds(item.due, timeZone: timeZone)?.lowerBound {
                when = weekday.string(from: Date(timeIntervalSince1970: Double(start) / 1000))
            }
            let detail = when.isEmpty ? who : "\(who) · \(when)"
            let cited = DayPageContent.Cited(itemID: item.itemID, uid: item.uid, day: today, rollupRunID: 0,
                                             proof: .commitment(conversationID: item.conversationID))
            return DayPageContent.Remembered(line: .init(text: item.text, moment: item.anchor, cited: cited), detail: detail, person: detail)
        }
    }

    /// Also noted rule 3: omit a detail from Also noted when the same moment is already in Commitments.
    /// The sources must share an audio segment, with spans that overlap or start within `sameMoment` of each other.
    static let sameMoment: Int64 = 30_000
    static func twin(_ line: DayPageContent.Line, of commitments: [DayPageContent.Remembered]) -> Bool {
        guard let moment = line.moment else { return false }
        return commitments.contains { other in
            guard let anchor = other.line.moment, anchor.segmentID == moment.segmentID else { return false }
            let overlap = anchor.startTime < moment.endTime && moment.startTime < anchor.endTime
            return overlap || abs(anchor.startTime - moment.startTime) <= sameMoment
        }
    }
}
