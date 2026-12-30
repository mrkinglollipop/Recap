import Foundation

// MARK: v1 vocabulary (SCH). Still the words today's screens use, and the shape `recording.rules` stored.

/// SCH: what a rule does while it matches.
enum RecordingRuleEffect: String, Codable, CaseIterable {
    /// Recording happens only while at least one "Record only" rule matches.
    case recordOnly
    /// Recording pauses while the rule matches. Beats "Record only".
    case dontRecord
    var title: String { self == .recordOnly ? "Record only" : "Don’t record" }
}

/// A weekly window in local wall time. A window belongs to the weekday it starts on, so "11 PM to 7 AM" on
/// Monday runs into Tuesday morning. `start == end` is the whole day.
struct TimeWindowRule: Codable, Equatable {
    /// `Calendar` weekdays: 1 is Sunday, 7 is Saturday.
    var weekdays: Set<Int>
    /// Minutes after local midnight, 0..<1440.
    var start: Int
    var end: Int
}

struct PlaceRule: Codable, Equatable {
    var name: String
    var latitude: Double
    var longitude: Double
    /// Metres.
    var radius: Double
}

/// Matches calendar events by calendar, title words, invitees, location and kind. An empty part matches
/// anything. All-day events never match (they would cover the whole day), and neither do cancelled events or
/// ones the owner declined (BLZ2), as in conversation matching.
struct CalendarRule: Codable, Equatable {
    var calendarIDs: [String]
    /// Shown in the list; the ids decide.
    var calendarTitles: [String]
    /// One or more words, comma separated; the title must hold any one of them. A single word is what older
    /// builds saved and still read.
    var titleWord: String
    var leadMinutes: Int
    var tailMinutes: Int
    /// Invitee names or emails; the event must invite any one of them. Empty: anyone.
    var with: [String] = []
    /// A word in the event's location. Empty: anywhere.
    var place: String = ""
    var kind: CalendarEventKind = .any
}

/// What sort of event a calendar rule wants.
enum CalendarEventKind: String, Codable, CaseIterable, Identifiable {
    case any
    /// Someone besides the owner is invited.
    case withOthers
    /// Has a video call link (Zoom, Meet, Teams, Webex, FaceTime) in its location, link or notes.
    case videoCall
    /// Has a place and no video call link.
    case inPerson
    var id: String { rawValue }
    var title: String {
        switch self {
        case .any: "Any Event"
        case .withOthers: "Meetings with Others"
        case .videoCall: "Video Calls"
        case .inPerson: "In Person"
        }
    }
}

extension CalendarRule {
    private enum Keys: String, CodingKey { case calendarIDs, calendarTitles, titleWord, leadMinutes, tailMinutes, with, place, kind }
    /// Rules saved before With, Where and Kind existed decode with those empty.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: Keys.self)
        calendarIDs = try values.decode([String].self, forKey: .calendarIDs)
        calendarTitles = try values.decode([String].self, forKey: .calendarTitles)
        titleWord = try values.decode(String.self, forKey: .titleWord)
        leadMinutes = try values.decode(Int.self, forKey: .leadMinutes)
        tailMinutes = try values.decode(Int.self, forKey: .tailMinutes)
        with = (try? values.decodeIfPresent([String].self, forKey: .with)) ?? []
        place = (try? values.decodeIfPresent(String.self, forKey: .place)) ?? ""
        // A kind from a newer build reads as any, which matches more rather than less.
        kind = (try? values.decodeIfPresent(CalendarEventKind.self, forKey: .kind)) ?? .any
    }
    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: Keys.self)
        try values.encode(calendarIDs, forKey: .calendarIDs)
        try values.encode(calendarTitles, forKey: .calendarTitles)
        try values.encode(titleWord, forKey: .titleWord)
        try values.encode(leadMinutes, forKey: .leadMinutes)
        try values.encode(tailMinutes, forKey: .tailMinutes)
        if !with.isEmpty { try values.encode(with, forKey: .with) }
        if !place.isEmpty { try values.encode(place, forKey: .place) }
        if kind != .any { try values.encode(kind, forKey: .kind) }
    }

    /// The same match with no lead or tail, for a condition.
    var withoutPadding: CalendarRule { var copy = self; copy.leadMinutes = 0; copy.tailMinutes = 0; return copy }
    /// The title words, trimmed, empty ones dropped.
    var titleWords: [String] { Self.split(titleWord) }
    static func split(_ text: String) -> [String] {
        text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
    /// The title words as one phrase: "Doctor", "Doctor or Dentist".
    var titlePhrase: String? {
        let words = titleWords
        guard let last = words.last else { return nil }
        return words.count == 1 ? last : words.dropLast().joined(separator: ", ") + " or " + last
    }

    /// Whether `event` counts for this rule. Lead and tail are the caller's.
    func matches(_ event: RuleCalendarEvent) -> Bool {
        guard !event.allDay, !event.cancelled, !event.declined,
              calendarIDs.isEmpty || calendarIDs.contains(event.calendarID) else { return false }
        let words = titleWords
        if !words.isEmpty, !words.contains(where: { Self.has(event.title, $0) }) { return false }
        let people = with.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if !people.isEmpty, !people.contains(where: { person in event.attendees.contains { Self.namesMatch($0, person) } }) { return false }
        let spot = place.trimmingCharacters(in: .whitespaces)
        if !spot.isEmpty, !Self.has(event.location, spot) { return false }
        switch kind {
        case .any: return true
        case .withOthers: return event.others > 0
        case .videoCall: return event.video
        case .inPerson: return !event.video && !event.location.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    /// Video call hosts found in an event's location, link or notes.
    static let videoHosts = ["zoom.us", "zoomgov.com", "meet.google.com", "teams.microsoft.com", "teams.live.com",
                             "webex.com", "facetime.apple.com", "whereby.com", "gotomeeting.com", "chime.aws", "bluejeans.com"]
    static func hasVideoLink(_ text: String) -> Bool { videoHosts.contains { text.range(of: $0, options: .caseInsensitive) != nil } }
    static func has(_ text: String, _ word: String) -> Bool {
        text.range(of: word, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }
    /// An invitee matches a typed person by full email, or when every typed word starts a word of the name
    /// ("Dan" matches "Dan Smith" and "Daniel", not "Jordan").
    static func namesMatch(_ invitee: String, _ person: String) -> Bool {
        if person.contains("@") { return invitee.compare(person, options: [.caseInsensitive]) == .orderedSame }
        let fold: (String) -> [String] = { text in
            text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
                .split { !$0.isLetter && !$0.isNumber }.map(String.init)
        }
        let names = fold(invitee), wanted = fold(person)
        return !wanted.isEmpty && wanted.allSatisfy { word in names.contains { $0.hasPrefix(word) } }
    }
}

/// The v1 rule's one condition.
enum RecordingRuleCondition: Codable, Equatable {
    case time(TimeWindowRule)
    case place(PlaceRule)
    case calendar(CalendarRule)
}

/// RUL-A: a rule as `recording.rules` stored it before v2. Read once to migrate; never written.
struct RecordingRuleV1: Codable, Equatable {
    var id: UUID
    var enabled: Bool
    var effect: RecordingRuleEffect
    var condition: RecordingRuleCondition

    /// §2 of the RUL scope: every v1 rule becomes a While rule with the same id, so CLMonitor conditions, place
    /// state and owned pause ids carry over. A time rule keeps its weekdays on the window: the window belongs to
    /// the day it starts on, which a separate calendar-day condition would cut at midnight.
    var migrated: RecordingRule {
        let thing: RuleThing
        switch condition {
        case .time(let window): thing = .time(window)
        case .place(let place): thing = .place(place)
        case .calendar(let match): thing = .calendar(match)
        }
        return RecordingRule(id: id, enabled: enabled, trigger: RuleTrigger(thing: thing, moment: .while),
                             actions: [effect == .recordOnly ? .onlyRecord : .dontRecord])
    }
}

// MARK: v2 (RUL): one trigger, zero or more conditions, one or more actions

/// When a trigger acts: at its start edge, at its end edge, or for as long as it holds.
enum RuleMoment: String, Codable, CaseIterable {
    case starts, ends
    case `while`
}

/// A Focus by name. iOS never tells an app which Focus is on; the owner attaches Recap's Focus filter to a Focus in
/// Settings and picks the same name there (`RecapFocusFilter`), so the id is the name, trimmed and lowercased.
struct RuleFocus: Codable, Equatable {
    var id: String
    var name: String
    /// The Focuses iOS ships with, in the order Settings lists them.
    static let standardNames = ["Do Not Disturb", "Personal", "Work", "Sleep", "Driving", "Fitness", "Mindfulness", "Reading", "Gaming"]
    static func named(_ name: String) -> RuleFocus { RuleFocus(id: key(name), name: name) }
    static func key(_ name: String) -> String { name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
}

/// The thing a trigger watches. Time and calendar triggers are computed ahead; the rest change only
/// when something reports a signal. The pendant button is not a trigger.
enum RuleThing: Codable, Equatable {
    /// "At a time" is the window's start edge; "while" is the window.
    case time(TimeWindowRule)
    case calendar(CalendarRule)
    case place(PlaceRule)
    case focus(RuleFocus)
    case carPlay
    /// Nil device name means any Bluetooth device.
    case bluetooth(device: String?)
    case charging
    /// The paired pendant is resting on its charger (distinct from the phone charger).
    case pendantCharging
    /// The paired pendant is connected over Bluetooth. A drop counts only once it has lasted a while
    /// (`CaptureSession.pendantLinkGrace`), so a brief blip is not an edge.
    case pendantConnected
    /// Phone battery below this percentage.
    case phoneBattery(below: Int)
    /// Pendant battery below this percentage.
    case pendantBattery(below: Int)
    /// A conversation's first recap is written and the conversation matches. This fires once per conversation;
    /// only filing actions run on it (`RoutineFiling`).
    case recapWritten(ConversationMatch)

    var isClock: Bool {
        switch self { case .time, .calendar: true; default: false }
    }
}

struct RuleTrigger: Codable, Equatable {
    var thing: RuleThing
    var moment: RuleMoment
}

/// All of a rule's conditions must hold. Each is a state the engine already tracks for triggers.
enum RuleCondition: Codable, Equatable {
    /// Calendar days, local time; `Calendar` weekdays.
    case days(Set<Int>)
    /// A daily span in local wall time; minutes after midnight. Ends after midnight when `end <= start`.
    case timeRange(start: Int, end: Int)
    /// At (or, with `inside == false`, not at) a place. `id` is its own monitor identifier.
    case place(id: UUID, PlaceRule, inside: Bool)
    /// Any timed event on these calendars (empty: any calendar).
    case calendarBusy(calendarIDs: [String], calendarTitles: [String])
    /// During an event that matches, without its lead and tail.
    case calendarEvent(CalendarRule)
    case phoneBatteryAbove(Int)
    case focus(RuleFocus, on: Bool)
    case charging(Bool)

    var isClock: Bool {
        switch self { case .days, .timeRange, .calendarBusy, .calendarEvent: true; default: false }
    }
}

/// How private a Keep private stretch is (RUL scope §1, item 2). The stricter wins when two overlap.
enum RulePrivateLevel: String, Codable, CaseIterable, Comparable {
    /// Transcribed and summarised on the phone only.
    case noCloudAI
    /// The above, and left out of the Recap connector mirror.
    case noCloudAIOrClaude
    static func < (a: Self, b: Self) -> Bool { a == .noCloudAI && b == .noCloudAIOrClaude }
}

/// What a rule does. Stretch actions (`onlyRecord`, `dontRecord`) need a While rule; moment actions (start, stop,
/// pause, bookmark) need a starts/ends rule; `keepPrivate` and `transcribeWith` work with either. "Notify When It
/// Runs" is the rule's `notify` switch, not an action (RUL2).
enum RuleAction: Codable, Equatable {
    /// "Only record then": with any of these on, recording happens only while one holds.
    case onlyRecord
    /// "Don't record": beats everything.
    case dontRecord
    /// Transcribe and summarise on the phone only, at a level.
    case keepPrivate(RulePrivateLevel)
    /// A transcriber by its settings identifier.
    case transcribeWith(String)
    /// A named recap template uid; an empty uid means no override.
    case recapTemplate(String)
    /// The model that writes the first recap of a conversation that starts in this stretch
    /// (`RoutineRecapModels`); an unknown or empty id means no override.
    case recapModel(String)
    /// Resume recording.
    case start
    /// Pause until resumed.
    case stop
    /// A timed pause of one of the existing lengths (raw `CapturePauseLength`).
    case pauseFor(String)
    case bookmark
    /// Filing: run once on a conversation matched by a Recap Is Written routine.
    /// A folder by `collection.uid`; a colour tag by `ColorTag` raw value; a topic by title (an existing topic only);
    /// the importance mark (`ConversationImportance`); a notification with this text (empty: the recap's title).
    case addToFolder(String)
    case colorTag(String)
    case addTopic(String)
    case markImportance(String)
    case notify(String)
    /// Send Commitments to Reminders (`RoutineReminders`): the new recap's commitments go to the Reminders list chosen
    /// in Settings. The value is a `RoutineRemindersScope` raw value: "mine" or "all" (mine and owed to me).
    case sendCommitments(String)
    /// Send to Agent (`RoutineAgentSend`): send the new recap, or only its commitments or key details, and the
    /// owner's instructions to their saved AI agent connection. The key stays in this iPhone's Keychain.
    case sendToAgent(AgentSend)

    var isFiling: Bool {
        switch self { case .addToFolder, .colorTag, .addTopic, .markImportance, .notify, .sendCommitments, .sendToAgent: true; default: false }
    }
    var isReminders: Bool { if case .sendCommitments = self { true } else { false } }
    /// Actions that send something outside Recap: they run on new recaps only, never on earlier ones.
    var sendsOut: Bool {
        switch self { case .sendCommitments, .sendToAgent: true; default: false }
    }
    var isStretchOnly: Bool { self == .onlyRecord || self == .dontRecord }
    var isMomentOnly: Bool {
        switch self { case .start, .stop, .pauseFor, .bookmark: true; default: false }
    }

    // The same JSON shape Swift synthesises for this enum (`{"pauseFor":{"_0":"1h"}}`), written out so a Keep
    // private stored without a level (RUL-A's shape) reads as No cloud AI instead of failing the whole list.
    private enum Key: String, CodingKey { case onlyRecord, dontRecord, keepPrivate, transcribeWith, recapTemplate, recapModel, start, stop, pauseFor, bookmark,
                                          addToFolder, colorTag, addTopic, markImportance, notify, sendCommitments, sendToAgent }
    private enum Value: String, CodingKey { case _0 }
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        guard let key = container.allKeys.first, container.allKeys.count == 1 else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "One action expected"))
        }
        func value<T: Decodable>(_ type: T.Type) throws -> T? {
            try container.nestedContainer(keyedBy: Value.self, forKey: key).decodeIfPresent(type, forKey: ._0)
        }
        switch key {
        case .onlyRecord: self = .onlyRecord
        case .dontRecord: self = .dontRecord
        case .keepPrivate: self = .keepPrivate(try value(RulePrivateLevel.self) ?? .noCloudAI)
        case .transcribeWith: self = .transcribeWith(try value(String.self) ?? "")
        case .recapTemplate: self = .recapTemplate(try value(String.self) ?? "")
        case .recapModel: self = .recapModel(try value(String.self) ?? "")
        case .start: self = .start
        case .stop: self = .stop
        case .pauseFor: self = .pauseFor(try value(String.self) ?? CapturePauseLength.oneHour.rawValue)
        case .bookmark: self = .bookmark
        case .addToFolder: self = .addToFolder(try value(String.self) ?? "")
        case .colorTag: self = .colorTag(try value(String.self) ?? "")
        case .addTopic: self = .addTopic(try value(String.self) ?? "")
        case .markImportance: self = .markImportance(try value(String.self) ?? ConversationImportance.matters)
        case .notify: self = .notify(try value(String.self) ?? "")
        case .sendCommitments: self = .sendCommitments(try value(String.self) ?? RoutineRemindersScope.mine.rawValue)
        case .sendToAgent: self = .sendToAgent(try value(AgentSend.self) ?? AgentSend())
        }
    }
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        func empty(_ key: Key) { _ = container.nestedContainer(keyedBy: Value.self, forKey: key) }
        func value(_ key: Key, _ string: String) throws {
            var nested = container.nestedContainer(keyedBy: Value.self, forKey: key); try nested.encode(string, forKey: ._0)
        }
        switch self {
        case .onlyRecord: empty(.onlyRecord)
        case .dontRecord: empty(.dontRecord)
        case .keepPrivate(let level): try value(.keepPrivate, level.rawValue)
        case .transcribeWith(let id): try value(.transcribeWith, id)
        case .recapTemplate(let uid): try value(.recapTemplate, uid)
        case .recapModel(let id): try value(.recapModel, id)
        case .start: empty(.start)
        case .stop: empty(.stop)
        case .pauseFor(let length): try value(.pauseFor, length)
        case .bookmark: empty(.bookmark)
        case .addToFolder(let uid): try value(.addToFolder, uid)
        case .colorTag(let color): try value(.colorTag, color)
        case .addTopic(let title): try value(.addTopic, title)
        case .markImportance(let mark): try value(.markImportance, mark)
        case .notify(let text): try value(.notify, text)
        case .sendCommitments(let scope): try value(.sendCommitments, scope)
        case .sendToAgent(let send):
            var nested = container.nestedContainer(keyedBy: Value.self, forKey: .sendToAgent); try nested.encode(send, forKey: ._0)
        }
    }
}

enum RuleDelivery: String, Codable, CaseIterable {
    case quietly
    case silentNotification
    case notification
    case buzzOnce
    case buzzTwice
    case longBuzz

    var title: String {
        switch self {
        case .quietly: "Quietly"
        case .silentNotification: "Silent Notification"
        case .notification: "Notification"
        case .buzzOnce: "Buzz Once"
        case .buzzTwice: "Buzz Twice"
        case .longBuzz: "Long Buzz"
        }
    }
    var postsNotification: Bool { self == .silentNotification || self == .notification }
    var usesPendant: Bool { self == .buzzOnce || self == .buzzTwice || self == .longBuzz }
}

struct RecordingRule: Codable, Equatable, Identifiable {
    var id = UUID()
    var enabled = true
    var trigger: RuleTrigger
    var conditions: [RuleCondition] = []
    var actions: [RuleAction]
    /// "Notify When It Runs" (RUL2): a local notification when a When rule fires or a While rule starts holding.
    /// Off for every rule stored before the switch existed. RUL-C posts it for When rules.
    var delivery: RuleDelivery = .quietly
    /// The routine this rule is a step of (Routines.swift). Nil for rules saved before routines: each is its own.
    var routine: RoutineInfo?
    /// Compatibility for the engine and callers written for the old switch.
    var notify: Bool {
        get { delivery.postsNotification }
        set { delivery = newValue ? .notification : .quietly }
    }

    init(id: UUID = UUID(), enabled: Bool = true, trigger: RuleTrigger, conditions: [RuleCondition] = [], actions: [RuleAction], notify: Bool = false, delivery: RuleDelivery? = nil) {
        self.id = id; self.enabled = enabled; self.trigger = trigger; self.conditions = conditions; self.actions = actions
        self.delivery = delivery ?? (notify ? .notification : .quietly)
    }
    private enum CodingKeys: String, CodingKey { case id, enabled, trigger, conditions, actions, notify, delivery, routine }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        enabled = try values.decode(Bool.self, forKey: .enabled)
        trigger = try values.decode(RuleTrigger.self, forKey: .trigger)
        conditions = try values.decodeIfPresent([RuleCondition].self, forKey: .conditions) ?? []
        actions = try values.decode([RuleAction].self, forKey: .actions)
        if let stored = try values.decodeIfPresent(RuleDelivery.self, forKey: .delivery) {
            delivery = stored
        } else {
            delivery = try values.decodeIfPresent(Bool.self, forKey: .notify) == true ? .notification : .quietly
        }
        // A damaged routine block never costs the step: it falls back to a routine of its own.
        routine = try? values.decodeIfPresent(RoutineInfo.self, forKey: .routine)
    }
    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id); try values.encode(enabled, forKey: .enabled)
        try values.encode(trigger, forKey: .trigger); try values.encode(conditions, forKey: .conditions)
        try values.encode(actions, forKey: .actions); try values.encode(delivery, forKey: .delivery)
        try values.encode(delivery.postsNotification, forKey: .notify)
        try values.encodeIfPresent(routine, forKey: .routine)
    }
    /// A rule of one of today's three shapes, built through the v1 migration.
    init(id: UUID = UUID(), enabled: Bool = true, effect: RecordingRuleEffect, condition: RecordingRuleCondition) {
        self = RecordingRuleV1(id: id, enabled: enabled, effect: effect, condition: condition).migrated
    }

    /// The recording stretch a While rule holds: "Don't record" wins over "Only record then" within a rule.
    /// Nil for When rules and for rules with neither. Setting replaces the rule's recording stretch action.
    var effect: RecordingRuleEffect? {
        get {
            guard trigger.moment == .while else { return nil }
            if actions.contains(.dontRecord) { return .dontRecord }
            return actions.contains(.onlyRecord) ? .recordOnly : nil
        }
        set {
            actions.removeAll(where: \.isStretchOnly)
            if let newValue { actions.insert(newValue == .recordOnly ? .onlyRecord : .dontRecord, at: 0) }
        }
    }
    var place: PlaceRule? { if case .place(let place) = trigger.thing { return place }; return nil }
    /// Every place this rule needs watched, keyed by monitor identifier: the trigger's place under the rule id
    /// (the identifier SCH2 registered), each place condition under its own id.
    var watchedPlaces: [UUID: PlaceRule] {
        var result: [UUID: PlaceRule] = [:]
        if let place { result[id] = place }
        for case .place(let conditionID, let place, _) in conditions { result[conditionID] = place }
        return result
    }
    /// RUL-C: a When rule fires once at its trigger's edge (starts or ends) instead of holding a stretch.
    var isWhen: Bool { trigger.moment != .while }
    /// The signal whose change is this rule's trigger edge: a place under the rule id, later Focus, CarPlay…
    /// Nil for clock triggers, whose edges are computed.
    var triggerSignal: SignalKey? {
        switch trigger.thing {
        case .time, .calendar: nil
        case .place: .place(id)
        case .focus(let focus): .focus(focus.id)
        case .carPlay: .carPlay
        case .bluetooth(let device): .bluetooth(device)
        case .charging: .charging
        case .pendantCharging: .pendantCharging
        case .pendantConnected: .pendantConnected
        case .phoneBattery(let below): .phoneBatteryBelow(below)
        case .pendantBattery(let below): .pendantBatteryBelow(below)
        case .recapWritten: nil
        }
    }
    var usesCalendar: Bool {
        if case .calendar = trigger.thing { return true }
        return conditions.contains { switch $0 { case .calendarBusy, .calendarEvent: true; default: false } }
    }

    /// The rule's name in the list, the chip and diagnostics.
    func name(locale: Locale = .current) -> String {
        switch trigger.thing {
        case .time(let window):
            let days = RecordingRuleWording.days(window.weekdays, locale: locale)
            switch trigger.moment {
            case .while: return "\(days) \(RecordingRuleWording.span(window, locale: locale))"
            // RUL-C: a When time rule is its moment, "Weekdays at 5 PM".
            case .starts: return "\(days) at \(RecordingRuleWording.minutes(window.start, locale: locale))"
            case .ends: return "\(days) at \(RecordingRuleWording.minutes(window.end, locale: locale))"
            }
        case .place(let place):
            return place.name.isEmpty ? "Place" : place.name
        case .calendar(let rule):
            if let words = rule.titlePhrase { return "“\(words)” events" }
            if rule.calendarTitles.isEmpty { return "All events" }
            return rule.calendarTitles.joined(separator: ", ")
        case .focus(let focus): return focus.name.isEmpty ? "Focus" : focus.name
        case .carPlay: return "CarPlay"
        case .bluetooth(let device): return device ?? "Bluetooth"
        case .charging: return "Charging"
        case .pendantCharging: return "Pendant charging"
        case .pendantConnected: return "Pendant connected"
        case .phoneBattery(let below): return "Battery below \(below)%"
        case .pendantBattery(let below): return "Pendant battery below \(below)%"
        case .recapWritten(let match): return match.subject
        }
    }
}

/// What the controller remembers between launches (`RecordingRuleController.stateKey`).
struct RecordingRuleState: Codable, Equatable {
    var lastEvaluated: UInt64?
    var lastFlip: UInt64?
    var lastManual: UInt64?
    var lastPaused: Bool?
    var owned: Set<Int64> = []
    /// RUL-A: what the engine reads but cannot compute (SCH's `inside` places, later Focus, CarPlay…).
    var signals: [SignalKey: Bool] = [:]
    var processingMatches: [String: Bool] = [:]
    var processingLastEvaluated: UInt64?
    /// RUL-C: signals reported at least once. The first report of a signal is its starting state, not an edge, so
    /// a new "When I arrive" rule saved while already there does not fire.
    var seen: Set<SignalKey> = []
    /// Location evidence is separate from the signal that drives live rule actions.
    var placeReports: [UUID: PlaceReport] = [:]
    struct PlaceReport: Codable, Equatable {
        let time: UInt64
        let inside: Bool
        let place: PlaceRule
    }
    /// RUL-C: when each enabled When rule was saved (or last changed). Only its edges after this replay.
    var armed: [UUID: UInt64] = [:]
    /// RUL-C: the pause a When rule's Stop or Pause For opened, so the chip can name the rule.
    var momentPause: MomentPause?
    struct MomentPause: Codable, Equatable {
        var id: Int64
        var rule: UUID
    }

    init() {}
    private enum CodingKeys: String, CodingKey { case lastEvaluated, lastFlip, lastManual, lastPaused, owned, signals, inside, seen, armed, momentPause, processingMatches, processingLastEvaluated, placeReports }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        lastEvaluated = try values.decodeIfPresent(UInt64.self, forKey: .lastEvaluated)
        lastFlip = try values.decodeIfPresent(UInt64.self, forKey: .lastFlip)
        lastManual = try values.decodeIfPresent(UInt64.self, forKey: .lastManual)
        lastPaused = try values.decodeIfPresent(Bool.self, forKey: .lastPaused)
        processingMatches = try values.decodeIfPresent([String: Bool].self, forKey: .processingMatches) ?? [:]
        processingLastEvaluated = try values.decodeIfPresent(UInt64.self, forKey: .processingLastEvaluated)
        owned = try values.decode(Set<Int64>.self, forKey: .owned)
        if let signals = try values.decodeIfPresent([SignalKey: Bool].self, forKey: .signals) {
            self.signals = signals
        } else {
            // State saved before v2: the places SCH2 had seen us inside.
            for id in try values.decodeIfPresent(Set<UUID>.self, forKey: .inside) ?? [] { signals[.place(id)] = true }
        }
        // State saved before RUL-C: a signal stored as on was reported.
        seen = try values.decodeIfPresent(Set<SignalKey>.self, forKey: .seen) ?? Set(signals.keys)
        armed = try values.decodeIfPresent([UUID: UInt64].self, forKey: .armed) ?? [:]
        momentPause = try values.decodeIfPresent(MomentPause.self, forKey: .momentPause)
        placeReports = try values.decodeIfPresent([UUID: PlaceReport].self, forKey: .placeReports) ?? [:]
    }
    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encodeIfPresent(lastEvaluated, forKey: .lastEvaluated)
        try values.encodeIfPresent(lastFlip, forKey: .lastFlip)
        try values.encodeIfPresent(lastManual, forKey: .lastManual)
        try values.encodeIfPresent(lastPaused, forKey: .lastPaused)
        try values.encode(processingMatches, forKey: .processingMatches)
        try values.encodeIfPresent(processingLastEvaluated, forKey: .processingLastEvaluated)
        try values.encode(owned, forKey: .owned)
        try values.encode(signals, forKey: .signals)
        try values.encode(seen, forKey: .seen)
        try values.encode(armed, forKey: .armed)
        try values.encodeIfPresent(momentPause, forKey: .momentPause)
        try values.encode(placeReports, forKey: .placeReports)
        // Also as v1 read it, so a downgrade keeps its place state and owned pauses for one release.
        try values.encode(inside, forKey: .inside)
    }
    /// The places reported inside.
    var inside: Set<UUID> { Set(signals.compactMap { $0.value ? $0.key.placeID : nil }) }
}

/// A state the engine reads but cannot compute from the clock: a place's inside/outside, a Focus, CarPlay,
/// Bluetooth, charging, a battery threshold. A missing signal is off. Stored as a string so the state encodes as
/// a plain JSON object.
struct SignalKey: Hashable, Codable, CodingKeyRepresentable, CustomStringConvertible {
    let rawValue: String
    init(rawValue: String) { self.rawValue = rawValue }
    static func place(_ id: UUID) -> SignalKey { SignalKey(rawValue: "place:" + id.uuidString) }
    static func focus(_ id: String) -> SignalKey { SignalKey(rawValue: "focus:" + id) }
    static let carPlay = SignalKey(rawValue: "carPlay")
    static func bluetooth(_ device: String?) -> SignalKey { SignalKey(rawValue: "bluetooth:" + (device ?? "")) }
    static let charging = SignalKey(rawValue: "charging")
    static let pendantCharging = SignalKey(rawValue: "pendantCharging")
    static let pendantConnected = SignalKey(rawValue: "pendantConnected")
    static func phoneBatteryBelow(_ percent: Int) -> SignalKey { SignalKey(rawValue: "phoneBatteryBelow:\(percent)") }
    static func pendantBatteryBelow(_ percent: Int) -> SignalKey { SignalKey(rawValue: "pendantBatteryBelow:\(percent)") }
    /// The place id, for a place signal.
    var placeID: UUID? { rawValue.hasPrefix("place:") ? UUID(uuidString: String(rawValue.dropFirst(6))) : nil }
    var description: String { rawValue }

    init(from decoder: Decoder) throws { rawValue = try decoder.singleValueContainer().decode(String.self) }
    func encode(to encoder: Encoder) throws { var container = encoder.singleValueContainer(); try container.encode(rawValue) }
    private struct Key: CodingKey {
        var stringValue: String; var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }
    var codingKey: CodingKey { Key(stringValue: rawValue) }
    init?<T: CodingKey>(codingKey: T) { rawValue = codingKey.stringValue }
}

struct RuleCalendarEvent: Equatable {
    let id: String
    let calendarID: String
    let title: String
    let start: Date
    let end: Date
    var allDay = false
    /// Cancelled by the organizer; such events stay on Exchange and Google calendars.
    var cancelled = false
    /// The owner declined it.
    var declined = false
    /// Invitees' names and emails, the owner left out.
    var attendees: [String] = []
    var location = ""
    /// A video call link in its location, link or notes.
    var video = false
    /// How many people besides the owner are invited.
    var others = 0
}

struct RuleCalendarInfo: Equatable, Identifiable, Hashable {
    let id: String
    let title: String
}

/// A rule's chosen calendars: the ids decide matching and the titles are what the list shows. A toggle changes
/// both in one value, so one write saves them together.
struct CalendarPick: Equatable {
    var ids: [String]
    var titles: [String]
    /// Ticks or unticks `calendar`. A pick saved out of step (an older build saved titles without ids) keeps its
    /// ids, which are what matching read, and takes their titles from `known`.
    func toggling(_ calendar: RuleCalendarInfo, known: [RuleCalendarInfo]) -> CalendarPick {
        var ids = self.ids, titles = self.titles
        if ids.count != titles.count {
            titles = ids.map { id in known.first { $0.id == id }?.title ?? "Removed calendar" }
        }
        if let index = ids.firstIndex(of: calendar.id) {
            ids.remove(at: index); titles.remove(at: index)
        } else {
            ids.append(calendar.id); titles.append(calendar.title)
        }
        return CalendarPick(ids: ids, titles: titles)
    }
}

/// Why rules paused recording, for the chip, the pendant sheet and Capture diagnostics.
enum RulePauseReason: Equatable {
    /// A "Don't record" place: "Paused: Home".
    case at(String)
    /// The next time rules allow recording: "Paused until 7:00 AM".
    case until(Date)
    /// A "Record only" rule that does not match and has no known end: "Paused: outside Office".
    case outside(String)

    func text(now: Date, calendar: Calendar = .current, locale: Locale = .current) -> String {
        switch self {
        case .at(let name): return "Paused: \(name)"
        case .until(let date): return "Paused until \(RecordingRuleWording.clock(date, now: now, calendar: calendar, locale: locale))"
        case .outside(let name): return "Paused: outside \(name)"
        }
    }
    /// The line under "Paused" in the pendant sheet.
    func detail(now: Date, calendar: Calendar = .current, locale: Locale = .current) -> String {
        switch self {
        case .at(let name): return name
        case .until(let date): return "Until \(RecordingRuleWording.clock(date, now: now, calendar: calendar, locale: locale))"
        case .outside(let name): return "Outside \(name)"
        }
    }
}

enum RecordingRuleWording {
    static func clock(_ date: Date, now: Date, calendar: Calendar, locale: Locale) -> String {
        let formatter = DateFormatter(); formatter.locale = locale; formatter.timeZone = calendar.timeZone
        formatter.setLocalizedDateFormatFromTemplate(calendar.isDate(date, inSameDayAs: now) ? "jmm" : "EEEjmm")
        return formatter.string(from: date)
    }
    static func minutes(_ value: Int, locale: Locale) -> String {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let date = Date(timeIntervalSince1970: Double(value % 1440) * 60)
        let formatter = DateFormatter(); formatter.locale = locale; formatter.timeZone = calendar.timeZone
        formatter.setLocalizedDateFormatFromTemplate(value % 60 == 0 ? "j" : "jmm")
        return formatter.string(from: date)
    }
    static func span(_ window: TimeWindowRule, locale: Locale) -> String {
        window.start == window.end ? "all day" : "\(minutes(window.start, locale: locale))–\(minutes(window.end, locale: locale))"
    }
    static func days(_ weekdays: Set<Int>, locale: Locale) -> String {
        switch weekdays {
        case Set(1...7): return "Every day"
        case Set(2...6): return "Weekdays"
        case [1, 7]: return "Weekends"
        case []: return "No days"
        default:
            var calendar = Calendar(identifier: .gregorian); calendar.locale = locale
            let symbols = calendar.shortWeekdaySymbols
            let first = calendar.firstWeekday
            return (0..<7).map { (first - 1 + $0) % 7 + 1 }.filter(weekdays.contains).map { symbols[$0 - 1] }.joined(separator: " ")
        }
    }
}

/// RUL-C: a When rule firing at its edge.
struct RuleMomentFiring: Equatable {
    let rule: RecordingRule
    let time: Date
}

/// The verdict at one moment. `cause` is the rule that paused recording; nil while recording.
struct RuleVerdict: Equatable {
    let paused: Bool
    let cause: RecordingRule?
    static let record = RuleVerdict(paused: false, cause: nil)
}

/// Pure rule evaluation. Precedence: any matching "Don't record" rule pauses; otherwise, when "Only record then"
/// rules exist, recording happens only while one of them matches. Only enabled While rules with a recording
/// stretch take part in the verdict; When rules fire once at their edges (`firings`, RUL-C). A rule matches while its trigger and every condition hold:
/// clock parts (time, calendar, days, time range, calendar busy) are computed from the clock, so their edges are
/// known ahead, and the rule's windows are the intersection of its clock parts' windows; signal parts (places,
/// Focus, CarPlay, charging, battery) are taken as given and change only when reported.
struct RecordingRuleEngine {
    let rules: [RecordingRule]
    /// Enabled rules in list order, including processing-only actions that have no While effect.
    let processingRules: [RecordingRule]
    /// RUL-C: enabled When rules with a moment action (Start, Stop, Pause For, Bookmark), in list order.
    let whenRules: [RecordingRule]
    let signals: [SignalKey: Bool]
    let events: [RuleCalendarEvent]
    let calendar: Calendar
    /// How far ahead "until" looks and how far back a missed stretch is replayed.
    static let horizon: TimeInterval = 8 * 86_400

    init(rules: [RecordingRule], signals: [SignalKey: Bool] = [:], events: [RuleCalendarEvent] = [], calendar: Calendar = .current) {
        self.rules = rules.filter { $0.enabled && $0.effect != nil }; self.signals = signals; self.events = events; self.calendar = calendar
        whenRules = rules.filter { $0.enabled && $0.isWhen && $0.actions.contains(where: \.isMomentOnly) }
        processingRules = rules.filter { $0.enabled }
    }

    var isEmpty: Bool { rules.isEmpty }

    func verdict(at time: Date) -> RuleVerdict {
        if let blocking = rules.first(where: { $0.effect == .dontRecord && matches($0, at: time) }) {
            return RuleVerdict(paused: true, cause: blocking)
        }
        let only = rules.filter { $0.effect == .recordOnly }
        guard let first = only.first else { return .record }
        return only.contains { matches($0, at: time) } ? .record : RuleVerdict(paused: true, cause: first)
    }

    /// #443 H1: whether a pendant-charging rule takes part in the pause the verdict holds at `time`, so the pendant's
    /// charging state, which the app sees only while connected, can keep or end it. This is a matching Don't-record
    /// charging rule or, when no Don't-record rule pauses, an Only-record charging rule that would match if charging.
    /// The latter must depend on charging alone, not on its clock or other conditions. A pause held only by other
    /// rules is not the charging rule's.
    func pendantChargingHoldsPause(at time: Date) -> Bool {
        let charging = rules.filter { $0.trigger.thing == .pendantCharging }
        guard !charging.isEmpty, verdict(at: time).paused else { return false }
        if charging.contains(where: { $0.effect == .dontRecord && matches($0, at: time) }) { return true }
        guard !rules.contains(where: { $0.effect == .dontRecord && matches($0, at: time) }) else { return false }
        var docked = signals; docked[.pendantCharging] = true
        let ifDocked = RecordingRuleEngine(rules: rules, signals: docked, events: events, calendar: calendar)
        return charging.contains { $0.effect == .recordOnly && ifDocked.matches($0, at: time) }
    }

    /// Hunt 2, routines-rules-5: the same for a pendant-battery rule. The battery level, like charging, is seen only
    /// while connected, so a recharge out of reach must not leave the pause dropping audio the app never saw.
    func pendantBatteryHoldsPause(at time: Date) -> Bool {
        let battery = rules.filter { if case .pendantBattery = $0.trigger.thing { return true }; return false }
        guard !battery.isEmpty, verdict(at: time).paused else { return false }
        if battery.contains(where: { $0.effect == .dontRecord && matches($0, at: time) }) { return true }
        guard !rules.contains(where: { $0.effect == .dontRecord && matches($0, at: time) }) else { return false }
        var low = signals
        for rule in battery { if case .pendantBattery(let below) = rule.trigger.thing { low[.pendantBatteryBelow(below)] = true } }
        let ifLow = RecordingRuleEngine(rules: rules, signals: low, events: events, calendar: calendar)
        return battery.contains { $0.effect == .recordOnly && ifLow.matches($0, at: time) }
    }

    /// Place observations matter only when a pause could change if the location did. An independently
    /// matching Don't Record rule still covers the audio. A clock condition that is false stays false.
    func placesHoldingPause(at time: Date) -> Set<UUID> {
        guard rules.contains(where: { !$0.watchedPlaces.isEmpty }) else { return [] }
        let blocking = rules.filter { $0.effect == .dontRecord && matches($0, at: time) }
        if !blocking.isEmpty {
            guard blocking.allSatisfy({ !$0.watchedPlaces.isEmpty }) else { return [] }
            return Set(blocking.flatMap { $0.watchedPlaces.keys })
        }
        let only = rules.filter { $0.effect == .recordOnly }
        guard !only.contains(where: { matches($0, at: time) }) else { return [] }
        return Set(only.filter { matches($0, at: time, ignoringPlace: true) }.flatMap { $0.watchedPlaces.keys })
    }

    func matches(_ rule: RecordingRule, at time: Date, ignoringPlace: Bool = false) -> Bool {
        guard signalsHold(rule, ignoringPlace: ignoringPlace) else { return false }
        guard hasClockParts(rule) else { return true }
        return windows(of: rule, around: time, through: time).contains { $0.lowerBound <= time && time < $0.upperBound }
    }

    func triggerMatches(_ rule: RecordingRule, at time: Date) -> Bool {
        var trigger = rule; trigger.conditions = []
        return matches(trigger, at: time)
    }

    private func hasClockParts(_ rule: RecordingRule) -> Bool { rule.trigger.thing.isClock || rule.conditions.contains(where: \.isClock) }

    private func signal(_ key: SignalKey) -> Bool { signals[key] ?? false }

    /// The rule's signal trigger and signal conditions, as currently reported.
    private func signalsHold(_ rule: RecordingRule, ignoringPlace: Bool = false) -> Bool {
        let trigger: Bool
        switch rule.trigger.thing {
        case .time, .calendar: trigger = true
        case .place: trigger = ignoringPlace || signal(.place(rule.id))
        case .focus(let focus): trigger = signal(.focus(focus.id))
        case .carPlay: trigger = signal(.carPlay)
        case .bluetooth(let device): trigger = signal(.bluetooth(device))
        case .charging: trigger = signal(.charging)
        case .pendantCharging: trigger = signal(.pendantCharging)
        case .pendantConnected: trigger = signal(.pendantConnected)
        case .phoneBattery(let below): trigger = signal(.phoneBatteryBelow(below))
        case .pendantBattery(let below): trigger = signal(.pendantBatteryBelow(below))
        case .recapWritten: trigger = false
        }
        guard trigger else { return false }
        return rule.conditions.allSatisfy { condition in
            switch condition {
            case .days, .timeRange, .calendarBusy, .calendarEvent: return true
            case .place(let id, _, let inside): return ignoringPlace || signal(.place(id)) == inside
            case .phoneBatteryAbove(let percent): return !signal(.phoneBatteryBelow(percent))
            case .focus(let focus, let on): return signal(.focus(focus.id)) == on
            case .charging(let on): return signal(.charging) == on
            }
        }
    }

    /// Every [start, end) window of a rule's clock parts, intersected, that can touch [from, through]. Empty for a
    /// rule with no clock parts.
    func windows(of rule: RecordingRule, around from: Date, through: Date) -> [Range<Date>] {
        var parts: [[Range<Date>]] = []
        switch rule.trigger.thing {
        case .time(let window): parts.append(timeWindows(window, around: from, through: through))
        case .calendar(let match): parts.append(eventWindows(match))
        default: break
        }
        for condition in rule.conditions {
            if let windows = conditionWindows(condition, around: from, through: through) { parts.append(windows) }
        }
        guard var result = parts.first else { return [] }
        for part in parts.dropFirst() {
            result = result.flatMap { a in part.compactMap { b in
                let lower = max(a.lowerBound, b.lowerBound), upper = min(a.upperBound, b.upperBound)
                return lower < upper ? lower..<upper : nil
            } }
        }
        return result
    }

    /// A clock condition's windows; nil for a signal condition.
    private func conditionWindows(_ condition: RuleCondition, around from: Date, through: Date) -> [Range<Date>]? {
        switch condition {
        case .days(let weekdays):
            timeWindows(TimeWindowRule(weekdays: weekdays, start: 0, end: 0), around: from, through: through)
        case .timeRange(let start, let end):
            timeWindows(TimeWindowRule(weekdays: Set(1...7), start: start, end: end), around: from, through: through)
        case .calendarBusy(let ids, _):
            eventWindows(CalendarRule(calendarIDs: ids, calendarTitles: [], titleWord: "", leadMinutes: 0, tailMinutes: 0))
        case .calendarEvent(let match):
            eventWindows(match.withoutPadding)
        default: nil
        }
    }

    private func timeWindows(_ window: TimeWindowRule, around from: Date, through: Date) -> [Range<Date>] {
        guard let first = calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: from)) else { return [] }
        var result: [Range<Date>] = []
        var day = first
        while day <= through {
            if window.weekdays.contains(calendar.component(.weekday, from: day)),
               let start = wallTime(window.start, on: day),
               let endDay = window.end <= window.start ? calendar.date(byAdding: .day, value: 1, to: day) : day,
               let end = wallTime(window.end, on: endDay), end > start {
                result.append(start..<end)
            }
            guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }
        return result
    }

    private func eventWindows(_ match: CalendarRule) -> [Range<Date>] {
        events.compactMap { event in
            guard match.matches(event) else { return nil }
            let start = event.start.addingTimeInterval(-Double(max(0, match.leadMinutes)) * 60)
            let end = event.end.addingTimeInterval(Double(max(0, match.tailMinutes)) * 60)
            return end > start ? start..<end : nil
        }
    }

    /// Local wall time on a day. A time skipped by a DST jump moves to the next valid time; a repeated one takes
    /// its first occurrence.
    private func wallTime(_ minutes: Int, on day: Date) -> Date? {
        let start = calendar.startOfDay(for: day)
        if minutes == 0 { return start }
        return calendar.date(bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: start,
                             matchingPolicy: .nextTime, repeatedTimePolicy: .first, direction: .forward)
    }

    /// Schedule edges (window starts and ends) in (after, through], sorted and unique.
    func edges(after: Date, through: Date) -> [Date] {
        var all = Set<Date>()
        for rule in processingRules {
            var trigger = rule; trigger.conditions = []
            let spans = windows(of: rule, around: after, through: through)
                + (rule.trigger.moment == .while ? [] : windows(of: trigger, around: after, through: through))
            for window in spans {
                for edge in [window.lowerBound, window.upperBound] where edge > after && edge <= through { all.insert(edge) }
            }
        }
        return all.sorted()
    }

    /// The edges in (after, through] where paused/recording flips, with the verdict that starts there.
    func flips(after: Date, through: Date) -> [(Date, RuleVerdict)] {
        var current = verdict(at: after).paused
        var result: [(Date, RuleVerdict)] = []
        for edge in edges(after: after, through: through) {
            let next = verdict(at: edge)
            if next.paused != current { result.append((edge, next)); current = next.paused }
        }
        return result
    }

    /// The next time paused/recording flips after `time`, within the horizon; places assumed unchanged.
    func nextFlip(after time: Date) -> Date? {
        nextFlip(after: time, initialPaused: verdict(at: time).paused)
    }

    private func nextFlip(after time: Date, initialPaused: Bool) -> Date? {
        Self.firstFlip(in: edges(after: time, through: time.addingTimeInterval(Self.horizon)),
                       initialPaused: initialPaused) { verdict(at: $0).paused }
    }

    static func firstFlip(in edges: [Date], initialPaused: Bool, pausedAt: (Date) -> Bool) -> Date? {
        for edge in edges where pausedAt(edge) != initialPaused { return edge }
        return nil
    }
    /// The next edge after `time` (whether or not it flips), for the controller's timer.
    func nextEdge(after time: Date) -> Date? { edges(after: time, through: time.addingTimeInterval(2 * 86_400)).first }

    // MARK: When rules (RUL-C)

    /// Whether every condition of a When rule holds at `time`: clock conditions from the clock, signal conditions
    /// as currently reported.
    func conditionsHold(_ rule: RecordingRule, at time: Date) -> Bool {
        rule.conditions.allSatisfy { condition in
            switch condition {
            case .place(let id, _, let inside): signal(.place(id)) == inside
            case .phoneBatteryAbove(let percent): !signal(.phoneBatteryBelow(percent))
            case .focus(let focus, let on): signal(.focus(focus.id)) == on
            case .charging(let on): signal(.charging) == on
            case .days, .timeRange, .calendarBusy, .calendarEvent:
                (conditionWindows(condition, around: time, through: time) ?? []).contains { $0.contains(time) }
            }
        }
    }

    /// The clock edges of When rules in (after, through] where the rule fires, oldest first (list order on a tie).
    /// "At start" is a time window's or event's start, "at end" its end; lead and tail minutes move them.
    /// Conditions are checked at the firing instant for either edge (RUL scope §1).
    func firings(after: Date, through: Date) -> [RuleMomentFiring] {
        var result: [(RuleMomentFiring, Int)] = []
        for (order, rule) in whenRules.enumerated() where rule.trigger.thing.isClock {
            let windows: [Range<Date>]
            switch rule.trigger.thing {
            case .time(let window): windows = timeWindows(window, around: after, through: through)
            case .calendar(let match): windows = eventWindows(match)
            default: windows = []
            }
            var edges = Set<Date>()
            for window in windows {
                let edge = rule.trigger.moment == .starts ? window.lowerBound : window.upperBound
                guard edge > after, edge <= through, edges.insert(edge).inserted else { continue }
                if conditionsHold(rule, at: edge) { result.append((RuleMomentFiring(rule: rule, time: edge), order)) }
            }
        }
        return result.sorted { ($0.0.time, $0.1) < ($1.0.time, $1.1) }.map(\.0)
    }

    /// The next When-rule clock firing after `time`, for the controller's timer.
    func nextFiring(after time: Date) -> Date? { firings(after: time, through: time.addingTimeInterval(2 * 86_400)).first?.time }

    /// Why recording is paused at `time`; nil while rules allow recording.
    func reason(at time: Date) -> RulePauseReason? {
        let now = verdict(at: time)
        guard now.paused, let cause = now.cause else { return nil }
        if cause.effect == .dontRecord, let place = cause.place { return .at(place.name.isEmpty ? "Place" : place.name) }
        if let until = nextFlip(after: time, initialPaused: now.paused) { return .until(until) }
        return cause.effect == .dontRecord ? .at(cause.name()) : .outside(cause.name())
    }
}

/// Write Recap With: a routine can use any model the app offers for a conversation's first recap.
/// The routine always uses the owner's explicit pick.
enum RoutineRecapModels {
    static var choices: [String] { AIModels.all }
    static func allowed(_ id: String) -> Bool { choices.contains(id) }
}
