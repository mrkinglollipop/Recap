import Foundation
import GRDB

/// VF1: a voice the phone has not identified when the recap is written gets its name filled in later, with no model call.
///
/// A first recap waits up to an hour once labelling can run (`SpeakerHold`) so the model can use known names on its first
/// pass. Voices still unlabelled or unmatched when the wait ends are filled in here. Where the model would write "someone"
/// for a person whose own words are on a line, it writes `{cN}` (the request's line id) instead
/// (`ExtractionContract.prompt`, prompt 30, schema 5). The validator turns each one into a stored token naming that
/// line by its segment and wall-clock span, `{voice:segment:start:end}`, which outlives the request's c
/// numbering, and keeps two texts: the plain text with "someone" in each place, which is what is stored and
/// what every reader (Home, share, PDF, search, Ask, the mirror, the day summary) reads, and the template.
///
/// When diarization labels those lines, or the owner names or corrects a voice, `refresh` renders the template
/// again from the voices as they are now and writes the plain text back, so the names reach the recap's text,
/// its follow-up owners and (through the speaker turns, `PersonConversationLinks.voice`) its people, with no
/// model call, no new run and no `transcript_rev` change. A text someone else changed since (the owner, Claude,
/// a restored version) is never written over: its row is dropped instead.
enum VoiceFill {
    /// The token the recap model writes for the person who speaks on request line cN. Case and spaces inside the braces
    /// are forgiven ("{C14}", "{ c14 }").
    static let requestPattern = #"\{\s*[cC]([1-9][0-9]{0,6})\s*\}"#
    /// The stored form of a line: its segment and its span in wall-clock milliseconds.
    static let storedPattern = #"\{voice:([0-9]{1,19}):([0-9]{1,19}):([0-9]{1,19})\}"#
    /// What a person not identified yet reads as.
    static let someone = "someone"

    struct Line: Hashable { let segmentID: Int64; let start: Int64; let end: Int64 }
    enum Name: Equatable { case someone, owner, person(id: Int64, name: String) }

    private static let request = try? NSRegularExpression(pattern: requestPattern)
    private static let stored = try? NSRegularExpression(pattern: storedPattern)
    /// What is left of a request token that is not one line's: several lines in one ("{c14, c15}"), odd spacing or
    /// words inside ("{c14 and c15}"), one cut off by a length limit ("{c1", "{c14, c1"), or a text cut right after
    /// "{c". Never a word in braces ("{config}"): the c must be followed by a digit, or end the text.
    private static let leftoverRequest =
        #"\{\s*[cC]\s*[0-9][^{}\n]{0,40}\}|\{\s*[cC]\s*[0-9]+(?:\s*[,&]\s*[cC]?\s*[0-9]+)*(?:\s*\})?|\{\s*[cC]\s*…?$"#
    /// A stored-looking token, complete or cut off ("{voice:12:").
    private static let anyVoice = #"\{\s*voice:[0-9:]*\}?"#
    /// Either kind, complete or not.
    private static let anyToken = try? NSRegularExpression(pattern: leftoverRequest + "|" + anyVoice)
    /// What is left of request tokens after conversion.
    private static let requestPiece = try? NSRegularExpression(pattern: leftoverRequest)
    /// Any stored-looking token in a reply, complete or not: never trusted.
    private static let untrustedVoice = try? NSRegularExpression(pattern: anyVoice)

    // MARK: Text

    /// Text where no token may stand (a title, a label, a subpoint): every token, of either kind, reads "someone".
    static func plain(_ text: String) -> String {
        replace(text, anyToken) { _, before in cased(someone, after: before) }
    }

    static func containsToken(_ text: String) -> Bool {
        guard let anyToken else { return false }
        return anyToken.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil
    }

    /// The model's gist or item text: the plain text to store, and the template when at least one `{cN}` named a
    /// line of this request. A `{cN}` naming no line of the request reads "someone" in both. A stored-looking token
    /// in the reply is never trusted (it would name whoever spoke at that time in any recording).
    static func split(_ text: String, sourceMap: [String: ExtractionSource]) -> (plain: String, template: String?) {
        let untrusted = replace(text, untrustedVoice) { _, before in cased(someone, after: before) }
        var named = false
        let converted = replace(untrusted, request) { groups, before in
            guard groups.count > 1, let source = sourceMap["c" + groups[1]], source.segmentID > 0, source.startTime < source.endTime else {
                return cased(someone, after: before)
            }
            named = true
            return "{voice:\(source.segmentID):\(source.startTime):\(source.endTime)}"
        }
        // A request token cut off by a length limit reads "someone".
        let template = replace(converted, requestPiece) { _, before in cased(someone, after: before) }
        guard named else { return (template, nil) }
        return (render(template) { _ in .someone }, template)
    }

    /// The lines a template names, in order, each once.
    static func lines(in template: String) -> [Line] {
        guard let stored else { return [] }
        let ns = template as NSString
        var seen = Set<Line>(), result: [Line] = []
        for match in stored.matches(in: template, range: NSRange(location: 0, length: ns.length)) where match.numberOfRanges == 4 {
            guard let segment = Int64(ns.substring(with: match.range(at: 1))), let start = Int64(ns.substring(with: match.range(at: 2))),
                  let end = Int64(ns.substring(with: match.range(at: 3))) else { continue }
            let line = Line(segmentID: segment, start: start, end: end)
            if seen.insert(line).inserted { result.append(line) }
        }
        return result
    }

    /// An item's follow-up owner: the one voice its text names, as a token; nil for none or for several.
    static func soleVoice(_ template: String?) -> String? {
        guard let template else { return nil }
        let named = lines(in: template)
        guard named.count == 1, let line = named.first else { return nil }
        return "{voice:\(line.segmentID):\(line.start):\(line.end)}"
    }

    /// The template with each token as `name` reads its line now: a person's name, "you" for the owner, or "someone".
    static func render(_ template: String, name: (Line) -> Name) -> String {
        replace(template, stored) { groups, before in
            guard groups.count == 4, let segment = Int64(groups[1]), let start = Int64(groups[2]), let end = Int64(groups[3]) else {
                return cased(someone, after: before)
            }
            switch name(Line(segmentID: segment, start: start, end: end)) {
            case .someone: return cased(someone, after: before)
            case .owner: return cased("you", after: before)
            case .person(_, let person): return person
            }
        }
    }

    /// "Someone" or "You" where a sentence starts (after opening quotes, brackets or bold markers), else as given.
    static func cased(_ word: String, after before: String) -> String {
        var rest = Substring(before)
        while let last = rest.last, last.isWhitespace || "\"“‘'(*_".contains(last) { rest.removeLast() }
        if let last = rest.last, !".!?".contains(last) { return word }
        guard let first = word.first else { return word }
        return first.uppercased() + word.dropFirst()
    }

    private static func replace(_ text: String, _ regex: NSRegularExpression?, _ with: ([String], String) -> String) -> String {
        guard let regex else { return text }
        let ns = text as NSString
        var out = "", last = 0
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: last, length: match.range.location - last))
            let groups = (0..<match.numberOfRanges).map { index -> String in
                let range = match.range(at: index)
                return range.location == NSNotFound ? "" : ns.substring(with: range)
            }
            out += with(groups, out)
            last = match.range.location + match.range.length
        }
        return out + ns.substring(from: last)
    }

    // MARK: Storage

    /// `vf1-voice-fill`. Additive and phone-local; a deleted summary takes its gist row, a deleted item its row.
    /// An item that moves to another conversation (a split, a rebuild, Separate) takes its row along, so its names
    /// fill in from the voices of the conversation it is in now, and so does a gist a regroup carries to the conversation
    /// that absorbed its own (`ConversationBuilder.retire` moves the summary's `scope_key`).
    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE voice_fill (id INTEGER PRIMARY KEY,
              conversation_id INTEGER NOT NULL REFERENCES conversation(id) ON DELETE CASCADE,
              item_id INTEGER REFERENCES item(id) ON DELETE CASCADE,       -- NULL: the recap's gist
              template TEXT NOT NULL,                                      -- the text with {voice:segment:start:end} tokens
              rendered TEXT NOT NULL,                                      -- the stored text as this table last wrote it
              owner_voice TEXT,                                            -- items: the one voice the item names, as a token
              owner_person_id INTEGER,                                     -- items: the person_id this table set, if it set one
              open INTEGER NOT NULL DEFAULT 1,                             -- some token still reads "someone"
              created_at INTEGER NOT NULL);
            CREATE UNIQUE INDEX voice_fill_slot ON voice_fill(conversation_id, COALESCE(item_id, 0));
            CREATE INDEX voice_fill_item ON voice_fill(item_id) WHERE item_id IS NOT NULL;
            CREATE TRIGGER voice_fill_summary_gone AFTER DELETE ON summary WHEN OLD.scope='conversation' BEGIN
              DELETE FROM voice_fill WHERE conversation_id=CAST(OLD.scope_key AS INTEGER) AND item_id IS NULL;
            END;
            CREATE TRIGGER voice_fill_item_moved AFTER UPDATE OF conversation_id ON item WHEN NEW.conversation_id!=OLD.conversation_id BEGIN
              UPDATE voice_fill SET conversation_id=NEW.conversation_id WHERE item_id=NEW.id;
            END;
            CREATE TRIGGER voice_fill_summary_moved AFTER UPDATE OF scope_key ON summary
              WHEN OLD.scope='conversation' AND NEW.scope='conversation' AND NEW.scope_key!=OLD.scope_key BEGIN
              DELETE FROM voice_fill WHERE conversation_id=CAST(NEW.scope_key AS INTEGER) AND item_id IS NULL;
              UPDATE voice_fill SET conversation_id=CAST(NEW.scope_key AS INTEGER) WHERE conversation_id=CAST(OLD.scope_key AS INTEGER) AND item_id IS NULL;
            END;
            """)
    }

    /// Restore: the owner chose that version's words, so the gist stops following the voices (its items are not restored
    /// and keep theirs). Text equality alone cannot tell, when the version's gist reads as the last one this table wrote.
    static func releaseGist(_ db: Database, conversationID: Int64) throws {
        try db.execute(sql: "DELETE FROM voice_fill WHERE conversation_id=? AND item_id IS NULL", arguments: [conversationID])
    }

    /// Undo of a voice edit that created `people`: the follow-up owners this table set to one of them are let go first
    /// (`item.person_id` has no ON DELETE action, so deleting the person would fail). The next refresh sets them again
    /// from the voices as they are after the Undo.
    static func release(_ db: Database, people: [Int64]) throws {
        guard !people.isEmpty else { return }
        let list = people.map { _ in "?" }.joined(separator: ",")
        try db.execute(sql: """
            UPDATE item SET person_id=NULL WHERE person_id IN (\(list))
              AND id IN (SELECT item_id FROM voice_fill WHERE item_id IS NOT NULL AND owner_person_id IN (\(list)))
            """, arguments: StatementArguments(people + people))
        try db.execute(sql: "UPDATE voice_fill SET owner_person_id=NULL WHERE owner_person_id IN (\(list))", arguments: StatementArguments(people))
    }

    /// Apply: the row for a gist (`itemID` nil) or an item just written as `rendered`.
    static func save(_ db: Database, conversationID: Int64, itemID: Int64?, template: String, rendered: String,
                     ownerVoice: String?, now: Int64) throws {
        if let itemID {
            try db.execute(sql: "DELETE FROM voice_fill WHERE item_id=?", arguments: [itemID])
        } else {
            try db.execute(sql: "DELETE FROM voice_fill WHERE conversation_id=? AND item_id IS NULL", arguments: [conversationID])
        }
        try db.execute(sql: """
            INSERT INTO voice_fill(conversation_id,item_id,template,rendered,owner_voice,created_at) VALUES(?,?,?,?,?,?)
            """, arguments: [conversationID, itemID, template, rendered, ownerVoice, now])
    }

    /// Who speaks each line now. A line is a person's only when one voice holds at least
    /// three fifths of the diarized time inside it (an unlabeled line can hold more than one speaker); never a
    /// non-person or mixed voice, and never a voice the phone has not matched or the owner has not named.
    /// `lines` are the lines the templates cite: their own turns are read by segment and span, so a line that a split,
    /// a rebuild or Separate has since moved into another conversation still gets its name.
    static func names(_ db: Database, speakers store: SpeakerStore, conversationID: Int64, lines: [Line] = []) throws -> (Line) -> Name {
        var turns = try store.turns(db, conversationID: conversationID)
        var seen = Set(turns.map(\.id))
        for line in lines {
            for turn in try Row.fetchAll(db, sql: """
                SELECT * FROM speaker_turn WHERE segment_id=? AND start_time<? AND end_time>? ORDER BY start_time,id
                """, arguments: [line.segmentID, line.end, line.start]).map(SpeakerStore.Turn.init(row:)) {
                if seen.insert(turn.id).inserted { turns.append(turn) }
            }
        }
        turns.sort { ($0.start, $0.id) < ($1.start, $1.id) }
        guard !turns.isEmpty else { return { _ in .someone } }
        let speakers = try store.speakers(db, turns: turns, evaluateSureness: false)
        var byTurn: [Int64: ConversationSpeaker] = [:]
        for speaker in speakers { for id in speaker.turnIDs { byTurn[id] = speaker } }
        let bySegment = Dictionary(grouping: turns, by: \.segmentID)
        // A line diarization has not reached the end of yet is nobody's: a batch can stop mid-line, and its first part's
        // voice would otherwise count as the whole line's (10 s of Maya in a 30 s line whose last 20 s are Dana's). Only
        // audio the diarization pass will still go through waits; a segment it gave up on (`SpeakerHold.state`'s limits)
        // or whose audio is gone is read as it stands.
        var through: [Int64: Int64] = [:]
        for segment in Set(turns.map(\.segmentID)) {
            if let mark = try Int64.fetchOne(db, sql: """
                SELECT COALESCE(d.through_ms,0) FROM segment s JOIN transcription_progress p ON p.segment_id=s.id
                  LEFT JOIN diarization_progress d ON d.segment_id=s.id
                  WHERE s.id=? AND s.audio_path IS NOT NULL AND p.consumed_through_ms IS NOT NULL
                    AND COALESCE(d.failures,0)<3 AND COALESCE(d.pass_failures,0)<5
                    AND COALESCE(d.through_ms,0)<p.consumed_through_ms
                """, arguments: [segment]) {
                through[segment] = mark
            }
        }
        let unfinished = through
        return { line in
            if let mark = unfinished[line.segmentID], mark < line.end { return .someone }
            var overlap: [Int: Int64] = [:]
            var total: Int64 = 0
            for turn in bySegment[line.segmentID] ?? [] {
                let shared = min(turn.end, line.end) - max(turn.start, line.start)
                guard shared > 0, let speaker = byTurn[turn.id] else { continue }
                total += shared
                overlap[speaker.number, default: 0] += shared
            }
            guard total > 0, let best = overlap.max(by: { ($0.value, -$0.key) < ($1.value, -$1.key) }), best.value * 5 >= total * 3,
                  let speaker = speakers.first(where: { $0.number == best.key }),
                  speaker.nonPersonReason == nil, !speaker.spansSeveralVoices, let id = speaker.personID else { return .someone }
            if speaker.isOwner { return .owner }
            guard let name = speaker.personName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return .someone }
            return .person(id: id, name: name)
        }
    }

    /// Writes the conversation's gist and item texts again from their templates and the voices as they are now.
    /// Writes nothing when nothing changed, so an observer that calls this on every change settles.
    static func refresh(_ db: Database, speakers store: SpeakerStore, conversationID id: Int64) throws {
        let rows = try Row.fetchAll(db, sql: """
            SELECT id,item_id,template,rendered,owner_voice,owner_person_id,open FROM voice_fill WHERE conversation_id=? ORDER BY id
            """, arguments: [id])
        let layout = try proseLayout(db, conversationID: id)
        guard !rows.isEmpty || layout != nil else { return }
        guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM conversation WHERE id=? AND state!='merged')", arguments: [id]) == true else {
            try db.execute(sql: "DELETE FROM voice_fill WHERE conversation_id=?", arguments: [id])
            return
        }
        var cited: [Line] = rows.flatMap { row in lines(in: row["template"] as String) + lines(in: (row["owner_voice"] as String?) ?? "") }
        for group in layout?.groups ?? [] { cited += lines(in: group.bodyTemplate ?? "") }
        let name = try names(db, speakers: store, conversationID: id, lines: Array(Set(cited)))
        var renamed: Set<Int64> = []
        defer { try? fillProse(db, conversationID: id, name: name, renamed: renamed) }
        for row in rows {
            let fillID: Int64 = row["id"]
            let template: String = row["template"], rendered: String = row["rendered"]
            let wasOpen: Bool = row["open"]
            let previousPerson: Int64? = row["owner_person_id"]
            let text = render(template, name: name)
            let open = lines(in: template).contains { name($0) == .someone }
            var person = previousPerson
            if let itemID: Int64 = row["item_id"] {
                // Only an item nobody has touched since: the owner's edit, confirm or drop, or any other writer, wins.
                guard let item = try Row.fetchOne(db, sql: "SELECT text,person_id,owner_state FROM item WHERE id=?", arguments: [itemID]),
                      (item["owner_state"] as String) == "none", (item["text"] as String) == rendered else {
                    try db.execute(sql: "DELETE FROM voice_fill WHERE id=?", arguments: [fillID])
                    continue
                }
                if text != rendered { try db.execute(sql: "UPDATE item SET text=? WHERE id=?", arguments: [text, itemID]); renamed.insert(itemID) }
                // The follow-up's owner, unless the reply or someone else already chose one.
                let current: Int64? = item["person_id"]
                if let token: String = row["owner_voice"], let line = lines(in: token).first, current == nil || current == previousPerson {
                    var resolved: Int64?
                    if case let .person(personID, _) = name(line) { resolved = personID }
                    if resolved != current { try db.execute(sql: "UPDATE item SET person_id=? WHERE id=?", arguments: [resolved, itemID]) }
                    person = resolved
                }
            } else {
                guard let gist = try String.fetchOne(db, sql: """
                        SELECT json_extract(body,'$.gist') FROM summary WHERE scope='conversation' AND scope_key=? AND gist_owner_edited=0
                        """, arguments: [String(id)]), gist == rendered else {
                    try db.execute(sql: "DELETE FROM voice_fill WHERE id=?", arguments: [fillID])
                    continue
                }
                if text != rendered {
                    try db.execute(sql: "UPDATE summary SET body=json_set(body,'$.gist',?) WHERE scope='conversation' AND scope_key=?",
                                   arguments: [text, String(id)])
                }
            }
            if text != rendered || open != wasOpen || person != previousPerson {
                try db.execute(sql: "UPDATE voice_fill SET rendered=?,open=?,owner_person_id=? WHERE id=?", arguments: [text, open, person, fillID])
            }
        }
    }

    /// FMT2: the conversation's layout when a section's prose follows the voices (has a `bodyTemplate`), else nil.
    static func proseLayout(_ db: Database, conversationID id: Int64) throws -> RecapLayout? {
        guard let text = try String.fetchOne(db, sql: "SELECT layout FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(id)]),
              text.contains("\"bodyTemplate\""), let layout = RecapLayout.decode(text),
              layout.groups.contains(where: { $0.body != nil && $0.bodyTemplate != nil }) else { return nil }
        return layout
    }

    /// FMT2: a section's prose written with voice tokens (`bodyTemplate`) is drawn again from the voices as they are now,
    /// like an item's text. Prose is never edited by anyone, so it is always the template's to write.
    /// Review #715 M2: prose without a template (written before prompt 42, or naming no line) still reads "someone" for
    /// every voice, so once an item it cites gets a name (or loses one) that section goes back to the list, where the
    /// item's own words show, as it does after the owner edits an item.
    static func fillProse(_ db: Database, conversationID id: Int64, name: (Line) -> Name, renamed items: Set<Int64>) throws {
        guard let text = try String.fetchOne(db, sql: "SELECT layout FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(id)]),
              var layout = RecapLayout.decode(text) else { return }
        var uids = Set<String>()
        if !items.isEmpty {
            let list = items.map { _ in "?" }.joined(separator: ",")
            uids = Set(try String.fetchAll(db, sql: "SELECT uid FROM item WHERE id IN (\(list))", arguments: StatementArguments(Array(items))))
        }
        var changed = false
        let groups = layout.groups.map { group -> RecapLayout.Group in
            guard let body = group.body else { return group }
            var group = group
            if let template = group.bodyTemplate {
                let drawn = render(template, name: name)
                guard drawn != body else { return group }
                group.body = drawn
            } else {
                guard !Set(RecapProse.citations(in: body)).isDisjoint(with: uids) else { return group }
                group.body = nil
            }
            changed = true
            return group
        }
        guard changed else { return }
        layout = RecapLayout(groups: groups, auto: layout.auto, notes: layout.notes, signal: layout.signal)
        try db.execute(sql: "UPDATE summary SET layout=? WHERE scope='conversation' AND scope_key=?", arguments: [layout.encoded(), String(id)])
    }

    /// Conversations whose templates name a line of this segment (diarization just labelled some of it).
    static func refresh(_ db: Database, speakers store: SpeakerStore, segmentID: Int64) throws {
        let pattern = "%{voice:\(segmentID):%"
        // FMT2: and those whose prose names one, among the conversations this segment's labelled audio falls in.
        for id in try Int64.fetchAll(db, sql: """
            SELECT conversation_id FROM voice_fill WHERE template LIKE ? OR owner_voice LIKE ?
            UNION
            SELECT c.id FROM conversation c JOIN summary s ON s.scope='conversation' AND s.scope_key=CAST(c.id AS TEXT)
              WHERE c.end_time>=(SELECT MIN(start_time) FROM speaker_turn WHERE segment_id=?)
                AND c.start_time<=(SELECT MAX(end_time) FROM speaker_turn WHERE segment_id=?)
                AND s.layout LIKE ?
            ORDER BY 1
            """, arguments: [pattern, pattern, segmentID, segmentID, pattern]) {
            try refresh(db, speakers: store, conversationID: id)
        }
    }

    /// Voice edits made anywhere (Review, a person's page) reach recent recaps here, in a write of its own: never inside
    /// the edit, whose Undo receipt must hold only the edit's rows. Every recap of the last few days, and one that still
    /// reads "someone" for two weeks. An older recap fills in when it is opened (`RecapView`).
    static let recentWindow: Int64 = 3 * 86_400_000
    static let openWindow: Int64 = 14 * 86_400_000
    static func refreshRecent(_ db: Database, speakers store: SpeakerStore, now: Int64) throws {
        // FMT2: and every recent recap whose prose follows the voices.
        for id in try Int64.fetchAll(db, sql: """
            SELECT f.conversation_id FROM voice_fill f JOIN conversation c ON c.id=f.conversation_id
            WHERE c.end_time>=? OR (f.open=1 AND c.end_time>=?)
            UNION
            SELECT c.id FROM conversation c JOIN summary s ON s.scope='conversation' AND s.scope_key=CAST(c.id AS TEXT)
            WHERE c.end_time>=? AND s.layout LIKE '%"bodyTemplate"%'
            ORDER BY 1
            """, arguments: [now - recentWindow, now - openWindow, now - recentWindow]) {
            try refresh(db, speakers: store, conversationID: id)
        }
    }

    static func hasRows(_ db: Database, conversationID: Int64) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM voice_fill WHERE conversation_id=?)", arguments: [conversationID]) == true
            || proseLayout(db, conversationID: conversationID) != nil
    }

    // MARK: The person glyph

    /// Where the phone is with this conversation's voices. nil is done: every voice diarized (named or left unknown),
    /// or a phone where diarization does not run, an import, or a conversation older than `statusWindow`.
    enum Status: Equatable {
        /// Diarization has not reached this conversation's audio: the phone does not know who spoke which line.
        case waiting
        /// Some of it is diarized: `matched` of `voices` (non-person sound excluded) are a person or the owner.
        case identifying(matched: Int, voices: Int)
    }
    static let statusWindow: Int64 = 3 * 86_400_000

    static func status(_ db: Database, speakers store: SpeakerStore, conversationID id: Int64, end: Int64, now: Int64) throws -> Status? {
        guard end >= now - statusWindow, try SpeakerHold.waiting(db, conversation: id, now: now) else { return nil }
        let voices = try store.speakers(db, turns: store.turns(db, conversationID: id), evaluateSureness: false)
            .filter { $0.nonPersonReason == nil && $0.hasCleanClip && !$0.spansSeveralVoices }
        guard !voices.isEmpty else { return .waiting }
        return .identifying(matched: voices.filter { $0.personID != nil }.count, voices: voices.count)
    }

    static func status(_ db: Database, speakers store: SpeakerStore, conversationID id: Int64, now: Int64) throws -> Status? {
        guard let end = try Int64.fetchOne(db, sql: "SELECT end_time FROM conversation WHERE id=? AND import_id IS NULL AND state!='merged'",
                                           arguments: [id]) else { return nil }
        return try status(db, speakers: store, conversationID: id, end: end, now: now)
    }

    /// How much of the glyph is filled, from the feet up: none while waiting, n of m while identifying, full when done.
    static func fill(_ status: Status?) -> Double {
        switch status {
        case nil: return 1
        case .waiting?: return 0
        case let .identifying(matched, voices)?: return voices > 0 ? min(1, max(0, Double(matched) / Double(voices))) : 0
        }
    }

    /// The words beside the glyph on the recap: "Identifying voices · 1 of 2".
    static func statusText(_ status: Status) -> String {
        switch status {
        case .waiting: return "Identifying voices"
        case let .identifying(matched, voices): return "Identifying voices · \(matched) of \(voices)"
        }
    }

    /// VoiceOver: "Voices: 1 of 2 identified", or "Voices not identified yet".
    static func accessibilityLabel(_ status: Status) -> String {
        switch status {
        case .waiting: return "Voices not identified yet"
        case let .identifying(matched, voices): return "Voices: \(matched) of \(voices) identified"
        }
    }
    static let accessibilityHint = "Names fill in when the voices are identified."
}
