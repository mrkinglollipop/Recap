import Foundation
import GRDB

/// Flow 8's rollup input, built in the style of flow 2: plain text, static prompt and schema
/// first (the adapter places them), then the variable part. A rollup reads extracted items and
/// conversation summaries only, never transcript (decision summary 7).
///
/// Day: the day's items that are not dropped and have no `dup_of`, from non-merged, non-ambient
/// conversations (decision 8), then each such conversation's title and gist. Week: the same item
/// lines for every day of the ISO week, then conversation titles only (decision 4). A
/// conversation with no `summary` row gives its items and no title or gist (R58).
///
/// An item line carries its ref, kind, text, person name, topic title, conversation title and
/// owner state (`none`, `confirmed`, `edited`: whether the owner checked its wording, not a task
/// status). It never carries `due_date`, and no line has a status, done, open or due field (R43).
/// ULB1: a day's item line also carries its conversation's local start time ("conversation 3:24 PM
/// \"Title\""), as the CONVERSATIONS lines do, so the model can tell which of two items came later.
/// SRC1: a day's item line also says whose voice its cited spans are (`said`), whether its words hedge or set a
/// condition (`tentative`), and a low extraction confidence, so the day does not credit the owner with an
/// unidentified voice, settle a maybe, or repeat an assistant's report as fact. The week's item line is unchanged.
struct RollupInputBuilder {
    static func fingerprint(_ material: Material, timeZone: TimeZone, template: String? = nil) -> String {
        RefreshInputs.hash(Self().render(material, timeZone: timeZone, template: template))
    }
    /// Audit 2 #16: what the week says, without what can change while its content does not.
    /// Times are stored instants (not the phone's current zone), and people and topics are their
    /// ids (not their current names). A trip abroad or a rename then leaves past weeks alone,
    /// while a real change (an item, its person or topic, a recap title, a conversation added or
    /// removed) still moves it. Never sent; only compared with the one saved at apply.
    static func contentFingerprint(_ material: Material) -> String {
        func id(_ value: Int64?) -> String { value.map(String.init) ?? "" }
        var lines: [[String]] = [[material.kind, material.key] + material.days]
        for item in material.items {
            lines.append([item.ref, item.kind, item.text, id(item.personID), id(item.threadID), String(item.conversationID),
                          item.conversationTitle, item.ownerState])
        }
        for note in material.conversations {
            lines.append([String(note.id), note.day, String(note.startTime), String(note.endTime), note.title, note.gist])
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let text = (try? encoder.encode(lines)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        return RefreshInputs.hash(text)
    }
    struct ItemLine: Equatable {
        let id: Int64
        let kind: String
        let text: String
        let personID: Int64?
        let person: String
        let threadID: Int64?
        let thread: String
        let conversationID: Int64
        let conversationTitle: String
        /// ULB1: the item's conversation start, ms. Rendered on a day's item line; the week's is unchanged.
        let conversationStart: Int64
        let ownerState: String
        let runID: Int64
        /// Every source span of the item, `[start, end]` in ms: inputs, never sent.
        let sources: [[Int64]]
        /// SRC1, day only: whose voice the cited spans are. Nil when no diarized turn reaches them.
        var said: Speaker? = nil
        /// SRC1, day only: the item's words or evidence hedge or set a condition.
        var tentative = false
        /// SRC1, day only: the extraction rated the item low confidence.
        var lowConfidence = false
        var ref: String { "i\(id)" }
    }
    /// SRC1: who spoke an item's cited spans.
    enum Speaker: Equatable {
        case owner, person(String), assistant, media, unknown
    }
    struct ConversationNote: Equatable {
        let id: Int64
        let startTime: Int64
        let endTime: Int64
        let day: String
        let title: String
        let gist: String
        let runID: Int64
    }
    /// What one rollup request reads, before it is rendered.
    struct Material: Equatable {
        let kind: String
        let key: String
        let days: [String]
        let items: [ItemLine]
        let conversations: [ConversationNote]
        /// "No eligible item and no title" (decision 3).
        var isEmpty: Bool { items.isEmpty && conversations.isEmpty }
        /// The refs sent, in input order: what apply validates citations against.
        var refs: [String] { items.map(\.ref) }
    }

    /// R109's estimator, ceil(UTF-8 bytes / 3); the queue may inject another one.
    var estimateTokens: (String) -> Int = { ($0.utf8.count + 2) / 3 }
    static let tokenLimit = ExtractionInputBuilder.tokenLimit

    /// Hosted summaries have one small request. Shorten text fields first but keep every ref,
    /// then trim the oldest items and notes until the rendered input fits the supplied check.
    func fitting(_ material: Material, timeZone: TimeZone, template: String?, fits: (String) -> Bool) -> (material: Material, input: String)? {
        let full = render(material, timeZone: timeZone, template: template)
        if fits(full) { return (material, full) }
        for limit in [400, 240, 140, 80, 40, 20] {
            let shortened = shortened(material, limit: limit)
            let text = render(shortened, timeZone: timeZone, template: template)
            if fits(text) { return (shortened, text) }
        }
        let compact = shortened(material, limit: 20)
        var items = compact.items
        var notes = compact.conversations
        while !items.isEmpty || !notes.isEmpty {
            if !items.isEmpty {
                items.removeFirst(max(1, items.count / 4))
            } else {
                notes.removeFirst(max(1, notes.count / 4))
            }
            let candidate = Material(kind: material.kind, key: material.key, days: material.days, items: items, conversations: notes)
            let text = render(candidate, timeZone: timeZone, template: template)
            if fits(text) { return (candidate, text) }
        }
        return nil
    }

    private func shortened(_ material: Material, limit: Int) -> Material {
        func cut(_ text: String) -> String { text.count > limit ? String(text.prefix(limit)) : text }
        let items = material.items.map { item in
            ItemLine(id: item.id, kind: item.kind, text: cut(item.text), personID: item.personID, person: cut(item.person),
                     threadID: item.threadID, thread: cut(item.thread), conversationID: item.conversationID,
                     conversationTitle: cut(item.conversationTitle), conversationStart: item.conversationStart,
                     ownerState: item.ownerState, runID: item.runID, sources: item.sources,
                     said: item.said, tentative: item.tentative, lowConfidence: item.lowConfidence)
        }
        let notes = material.conversations.map { note in
            ConversationNote(id: note.id, startTime: note.startTime, endTime: note.endTime, day: note.day,
                             title: cut(note.title), gist: cut(note.gist), runID: note.runID)
        }
        return Material(kind: material.kind, key: material.key, days: material.days, items: items, conversations: notes)
    }

    /// Reads the scope's material on the caller's connection (the request transaction). Nil for
    /// a key that is not a day or an ISO week.
    static func collect(_ db: Database, key: String, timeZone: TimeZone) throws -> Material? {
        let kind = RollupScopes.kind(of: key)
        guard let days = RollupScopes.days(of: key, timeZone: timeZone) else { return nil }
        let marks = days.map { _ in "?" }.joined(separator: ",")
        let conversations = try Row.fetchAll(db, sql: """
            SELECT c.id,c.start_time,c.end_time,c.day,s.body,s.run_id FROM conversation c
            LEFT JOIN summary s ON s.scope='conversation' AND s.scope_key=CAST(c.id AS TEXT)
            WHERE \(DayLine.countedConversation) AND c.day IN (\(marks))
            ORDER BY c.start_time,c.end_time,c.id
            """, arguments: StatementArguments(days))
        var titles: [Int64: String] = [:]
        var notes: [ConversationNote] = []
        for row in conversations {
            let id: Int64 = row["id"]
            guard let body: String = row["body"], let run: Int64 = row["run_id"] else { continue }
            let object = (try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any]) ?? [:]
            let title = (object["title"] as? String) ?? "", gist = (object["gist"] as? String) ?? ""
            titles[id] = title
            // The week takes titles only, so a week note needs a title to say anything.
            let says = kind == "week" ? !title.isEmpty : !(title.isEmpty && gist.isEmpty)
            guard says else { continue }
            notes.append(ConversationNote(id: id, startTime: row["start_time"], endTime: row["end_time"], day: row["day"],
                                          title: title, gist: kind == "week" ? "" : gist, runID: run))
        }
        let rows = try Row.fetchAll(db, sql: """
            SELECT i.id,i.kind,i.text,i.evidence,i.confidence,i.person_id,p.name AS person,i.thread_id,t.title AS thread,i.conversation_id,c.start_time AS conversation_start,i.owner_state,i.run_id
            FROM item i JOIN conversation c ON c.id=i.conversation_id
            LEFT JOIN person p ON p.id=i.person_id LEFT JOIN thread t ON t.id=i.thread_id
            WHERE \(DayLine.countedConversation) AND c.day IN (\(marks)) AND i.owner_state!='dropped' AND i.dup_of IS NULL
            ORDER BY c.start_time,c.end_time,c.id,i.id
            """, arguments: StatementArguments(days))
        let items = try rows.map { row -> ItemLine in
            let id: Int64 = row["id"], conversation: Int64 = row["conversation_id"]
            let spans = try Row.fetchAll(db, sql: "SELECT segment_id,start_time,end_time FROM item_source WHERE item_id=? ORDER BY start_time,end_time", arguments: [id])
            let sources = spans.map { [$0["start_time"] as Int64, $0["end_time"] as Int64] }
            var line = ItemLine(id: id, kind: row["kind"], text: row["text"], personID: row["person_id"], person: row["person"] ?? "",
                                threadID: row["thread_id"], thread: row["thread"] ?? "", conversationID: conversation,
                                conversationTitle: titles[conversation] ?? "", conversationStart: row["conversation_start"], ownerState: row["owner_state"], runID: row["run_id"], sources: sources)
            if kind != "week" {
                // A span no diarized turn reaches says nothing; spans that disagree are `unknown`.
                let said = try spans.compactMap { try Self.speaker(db, segment: $0["segment_id"], start: $0["start_time"], end: $0["end_time"]) }
                if let first = said.first { line.said = said.allSatisfy { $0 == first } ? first : .unknown }
                line.tentative = Self.isTentative(line.text) || Self.isTentative((row["evidence"] as String?) ?? "")
                line.lowConfidence = (row["confidence"] as String?) == "low"
            }
            return line
        }
        return Material(kind: kind, key: key, days: days, items: items, conversations: notes)
    }

    /// SRC1: an explicit hedge or condition. A bare "if" is too common in speech to count on its own.
    static let hedge = try! NSRegularExpression(pattern: """
        \\b(?:maybe|perhaps|possibly|probably|might|tentativ\\w*|not (?:yet )?sure|\
        (?:don't|do not|didn't|did not) know (?:if|whether|how)|even if|only if|\
        unless|depending on|as long as|if (?:i|we|you|he|she|they|it|there)\\b[^.!?;]*,)
        """, options: [.caseInsensitive])
    static func isTentative(_ words: String) -> Bool {
        let words = words.replacingOccurrences(of: "\u{2019}", with: "'")
        return hedge.firstMatch(in: words, range: NSRange(words.startIndex..., in: words)) != nil
    }
    /// SRC1: the voice of one cited span. A voice counts when it is sure (an owner-confirmed tag, or an
    /// automatic match at `VoiceLabels.sureAt`, or a voice the owner set aside as an assistant or media), covers
    /// at least 60% of the span, and other voices cover at most 15%. Anything else is `unknown`; nil when no turn
    /// overlaps the span (not yet diarized), so an undiarized day reads as before.
    static func speaker(_ db: Database, segment: Int64, start: Int64, end: Int64) throws -> Speaker? {
        guard end > start else { return nil }
        let turns = try Row.fetchAll(db, sql: """
            SELECT t.start_time,t.end_time,t.mixed_clip,t.assignment,t.confidence,t.owner_confirmed,
                   t.suppressed_profile_id,t.suppression_owned,t.person_id,p.name,p.is_self,
                   v.kind AS disposition,v.reason,r.turn_id IS NOT NULL AS rejected
            FROM speaker_turn t LEFT JOIN person p ON p.id=t.person_id
            LEFT JOIN voice_profile v ON v.id=t.suppressed_profile_id
            LEFT JOIN voice_rejection r ON r.turn_id=t.id AND r.person_id=t.person_id
            WHERE t.segment_id=? AND t.start_time<? AND t.end_time>?
            """, arguments: [segment, end, start])
        guard !turns.isEmpty else { return nil }
        var covered: [(Speaker, [(Int64, Int64)])] = []
        for turn in turns {
            let who = voice(turn)
            let overlap = (max(start, turn["start_time"] as Int64), min(end, turn["end_time"] as Int64))
            if let index = covered.firstIndex(where: { $0.0 == who }) { covered[index].1.append(overlap) } else { covered.append((who, [overlap])) }
        }
        let duration = end - start
        for (who, spans) in covered where who != .unknown && union(spans) * 100 >= duration * 60 {
            let others = covered.filter { $0.0 != who }.flatMap { $0.1 }
            if union(others) * 100 <= duration * 15 { return who }
        }
        return .unknown
    }
    private static func voice(_ turn: Row) -> Speaker {
        if turn["mixed_clip"] as Bool { return .unknown }
        let sure = (turn["assignment"] as String) == "auto" && ((turn["confidence"] as Double?) ?? 0) >= VoiceLabels.sureAt
        if (turn["suppressed_profile_id"] as Int64?) != nil {
            guard (turn["disposition"] as String?) == "non_person", (turn["suppression_owned"] as Bool) || sure else { return .unknown }
            switch turn["reason"] as String? {
            case NonPersonReason.voiceAssistant.rawValue: return .assistant
            case NonPersonReason.media.rawValue: return .media
            default: return .unknown
            }
        }
        guard (turn["person_id"] as Int64?) != nil, !(turn["rejected"] as Bool),
              ((turn["assignment"] as String) == "owner" && (turn["owner_confirmed"] as Bool)) || sure else { return .unknown }
        if (turn["is_self"] as Bool?) == true { return .owner }
        guard let name = turn["name"] as String?, !name.isEmpty else { return .unknown }
        return .person(name)
    }
    private static func union(_ spans: [(Int64, Int64)]) -> Int64 {
        var reach: Int64 = 0, total: Int64 = 0
        for (from, to) in spans.sorted(by: { $0 < $1 }) {
            total += max(0, to - max(from, reach)); reach = max(reach, to)
        }
        return total
    }

    /// The variable input text. Every text field is a JSON string literal, so a quote or a line
    /// break inside spoken words stays inside its field.
    /// TPL-A: a day's frozen nightly outline goes in as a TEMPLATE line after the DAY line.
    func render(_ material: Material, timeZone: TimeZone, template: String? = nil) -> String {
        func quoted(_ text: String) -> String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes]
            return (try? encoder.encode(text)).map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
        }
        // TIM1: times are the recap inputs' one 12-hour clock (`ExtractionInputBuilder.Clock`).
        let formatter = ExtractionInputBuilder.Clock.formatter(timeZone)
        let clock = ExtractionInputBuilder.Clock.minute
        func format(_ pattern: String, _ ms: Int64) -> String {
            formatter.dateFormat = pattern
            return formatter.string(from: Date(timeIntervalSince1970: Double(ms) / 1000))
        }
        func dayLabel(_ day: String) -> String {
            guard let date = RollupScopes.date(day, timeZone: timeZone) else { return day }
            return format("EEE", Int64(date.timeIntervalSince1970 * 1000)) + " " + day
        }
        var lines: [String] = []
        if material.kind == "week" {
            lines.append("WEEK \(material.key) \(dayLabel(material.days.first ?? "")) to \(dayLabel(material.days.last ?? ""))")
        } else {
            lines.append("DAY \(dayLabel(material.key))")
            if let template { lines.append(RecapTemplates.promptLine(template)) }
        }
        lines.append("ITEMS:")
        for item in material.items {
            // ULB1: a day's item says when its conversation started, in the CONVERSATIONS lines' clock.
            let when = material.kind == "week" ? "" : "\(format(clock, item.conversationStart)) "
            var line = "\(item.ref) \(item.kind) \(quoted(item.text)) person \(quoted(item.person)) topic \(quoted(item.thread)) conversation \(when)\(quoted(item.conversationTitle)) owner \(item.ownerState)"
            if material.kind != "week" {
                // SRC1: whose voice, hedged, low confidence. An absent marker adds nothing.
                switch item.said {
                case .owner?: line += " said owner"
                case .person(let name)?: line += " said \(quoted(name))"
                case .assistant?: line += " said assistant"
                case .media?: line += " said media"
                case .unknown?: line += " said unknown"
                case nil: break
                }
                if item.tentative { line += " tentative" }
                if item.lowConfidence { line += " confidence low" }
            }
            lines.append(line)
        }
        lines.append("CONVERSATIONS:")
        for note in material.conversations {
            if material.kind == "week" {
                lines.append("\(dayLabel(note.day)) \(format(clock, note.startTime)) \(quoted(note.title))")
            } else {
                lines.append("\(format(clock, note.startTime))-\(format(clock, note.endTime)) \(quoted(note.title)) notes \(quoted(note.gist))")
            }
        }
        return lines.joined(separator: "\n")
    }
}
