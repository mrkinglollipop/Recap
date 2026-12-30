import SwiftUI
import GRDB

// RUL-B: the words, tiles and availability of rule triggers, moments, conditions and actions, shared by the
// Recording Rules screens. "Live" is what works today; the rest show greyed with "Coming soon" until their slice
// (RUL-E Keep private and Transcribe with, RUL-F/G/H the other triggers). RUL-C made the When moments, the four
// moment actions and Notify (for When rules) live.

/// The triggers the New Rule list offers, in its order.
enum RuleTriggerKind: String, CaseIterable, Identifiable {
    case time, calendar, place, pendantCharging, pendantConnection, pendantBattery, conversationEnds, recapWritten, tagAdded, focus, carPlay, bluetooth, charger, battery
    var id: String { rawValue }
    enum Group: String, CaseIterable { case placesAndTime = "Places and Time", pendant = "Pendant", conversations = "Conversations", iPhone = "iPhone" }
    var group: Group {
        switch self {
        case .time, .calendar, .place: .placesAndTime
        case .pendantCharging, .pendantConnection, .pendantBattery: .pendant
        case .conversationEnds, .recapWritten, .tagAdded: .conversations
        default: .iPhone
        }
    }
    var title: String {
        switch self {
        case .time: "Time of Day"
        case .calendar: "Calendar Event"
        case .place: "Place"
        case .pendantCharging: "Pendant Charging"
        case .pendantConnection: "Pendant Connection"
        case .conversationEnds: "A Conversation Ends"
        case .recapWritten: "A Recap Is Written"
        case .tagAdded: "A Tag Is Added"
        case .focus: "Focus"
        case .carPlay: "CarPlay"
        case .bluetooth: "Bluetooth"
        case .charger: "Charger"
        case .battery: "Battery Level"
        case .pendantBattery: "Pendant Battery"
        }
    }
    var symbol: String {
        switch self {
        case .time: "clock.fill"
        case .calendar: "calendar"
        case .place: "location.fill"
        case .pendantCharging: "bolt.circle.fill"
        case .pendantConnection: "link.circle.fill"
        case .conversationEnds: "text.bubble.fill"
        case .recapWritten: "doc.text.fill"
        case .tagAdded: "tag.fill"
        case .focus: "moon.fill"
        case .carPlay: "car.fill"
        case .bluetooth: "headphones"
        case .charger: "bolt.fill"
        case .battery, .pendantBattery: "battery.25"
        }
    }
    var tint: Color {
        switch self {
        case .time: .blue
        case .calendar: .red
        case .place, .pendantCharging, .charger: .green
        case .pendantConnection: .blue
        case .conversationEnds, .recapWritten, .focus: .purple
        case .tagAdded, .battery: .orange
        case .carPlay: .indigo
        case .bluetooth: .cyan
        case .pendantBattery: .gray
        }
    }
    /// Pendant charging rules (#370) stay hidden until release-review finding H1 (#443, PR #445) is fixed:
    /// an unplug while the phone is out of reach can drop audio. The code stays; nothing can turn it on.
    static let pendantChargingShown = false
    /// Only the triggers the engine and controller already watch.
    var isLive: Bool {
        group == .placesAndTime || self == .pendantConnection || self == .pendantBattery || self == .recapWritten || self == .focus
            || (self == .pendantCharging && Self.pendantChargingShown)
    }
    /// What New Rule lists: only the triggers that work. The rest stay in the catalog, so turning one on is one line.
    static var chooserKinds: [RuleTriggerKind] { allCases.filter(\.isLive) }
    init(_ thing: RuleThing) {
        switch thing {
        case .time: self = .time
        case .calendar: self = .calendar
        case .place: self = .place
        case .focus: self = .focus
        case .carPlay: self = .carPlay
        case .bluetooth: self = .bluetooth
        case .charging: self = .charger
        case .pendantCharging: self = .pendantCharging
        case .pendantConnected: self = .pendantConnection
        case .phoneBattery: self = .battery
        case .pendantBattery: self = .pendantBattery
        case .recapWritten: self = .recapWritten
        }
    }
    /// The draft a picked trigger starts from: a While rule with no actions yet.
    var newRule: RecordingRule? {
        let thing: RuleThing
        switch self {
        case .time: thing = .time(TimeWindowRule(weekdays: Set(2...6), start: 9 * 60, end: 17 * 60))
        case .place: thing = .place(PlaceRule(name: "", latitude: .nan, longitude: .nan, radius: 200))
        case .calendar: thing = .calendar(CalendarRule(calendarIDs: [], calendarTitles: [], titleWord: "", leadMinutes: 5, tailMinutes: 5))
        case .pendantCharging: thing = .pendantCharging
        case .pendantConnection: thing = .pendantConnected
        case .pendantBattery: thing = .pendantBattery(below: 20)
        case .focus: thing = .focus(.named("Work"))
        case .recapWritten:
            // An event: it happens once per conversation, so its one moment is Happens (stored as `.ends`).
            return RecordingRule(trigger: RuleTrigger(thing: .recapWritten(ConversationMatch()), moment: .ends), actions: [])
        default: return nil
        }
        return RecordingRule(trigger: RuleTrigger(thing: thing, moment: .while), actions: [])
    }
    /// The trigger's moments, in the order the trigger screen lists them.
    var moments: [(moment: RuleMoment, title: String)] {
        switch self {
        case .place: [(.starts, "Arrive"), (.ends, "Leave"), (.while, "While There")]
        case .time: [(.starts, "At Start"), (.ends, "At End"), (.while, "During")]
        case .focus, .charger: [(.starts, "Turns On"), (.ends, "Turns Off"), (.while, "While On")]
        case .pendantCharging: [(.starts, "On Charger"), (.ends, "Off"), (.while, "While On")]
        case .carPlay, .bluetooth, .pendantConnection: [(.starts, "Connects"), (.ends, "Disconnects"), (.while, "While Connected")]
        case .conversationEnds, .recapWritten, .tagAdded: [(.ends, "Happens")]
        case .battery, .pendantBattery: [(.starts, "Falls Below"), (.ends, "Rises Above"), (.while, "While Below")]
        case .calendar: [(.starts, "Starts"), (.ends, "Ends"), (.while, "While On")]
        }
    }
}

/// The actions Add Action offers, grouped as the sheet shows them.
enum RuleActionKind: String, CaseIterable, Identifiable {
    case start, stop, pauseFor, bookmark, onlyRecord, dontRecord, keepPrivate, transcribeWith, recapTemplate, recapModel,
         addToFolder, colorTag, addTopic, markImportance, notify, sendCommitments, sendToAgent
    var id: String { rawValue }
    /// Filing actions run on a conversation once its recap is written; they go only with A Recap Is Written.
    var isFiling: Bool { make().isFiling }
    var isAfterwards: Bool { self == .keepPrivate || self == .transcribeWith || self == .recapTemplate || self == .recapModel }
    var title: String {
        switch self {
        case .start: "Start Recording"
        case .stop: "Stop Recording"
        case .pauseFor: "Pause Recording For"
        case .bookmark: "Bookmark"
        case .onlyRecord: "Only Record Then"
        case .dontRecord: "Don’t Record"
        case .keepPrivate: "Keep Private"
        case .transcribeWith: "Transcribe With"
        case .recapTemplate: "Recap Template"
        case .recapModel: "Write Recap With"
        case .addToFolder: "Add to Folder"
        case .colorTag: "Tag"
        case .addTopic: "Add to Topic"
        case .markImportance: "Mark Importance"
        case .notify: "Notify Me"
        case .sendCommitments: "Send Commitments to Reminders"
        case .sendToAgent: "Send to Agent"
        }
    }
    var symbol: String {
        switch self {
        case .start: "record.circle"
        case .stop: "stop.circle"
        case .pauseFor: "pause.circle"
        case .bookmark: "bookmark.fill"
        case .onlyRecord: "mic.fill"
        case .dontRecord: "mic.slash.fill"
        case .keepPrivate: "lock.fill"
        case .transcribeWith: "waveform"
        case .recapTemplate: "text.badge.checkmark"
        case .recapModel: "text.alignleft"
        case .addToFolder: "folder.fill"
        case .colorTag: "tag.fill"
        case .addTopic: "number"
        case .markImportance: "star.fill"
        case .notify: "bell.fill"
        case .sendCommitments: "checklist"
        case .sendToAgent: "paperplane.fill"
        }
    }
    var tint: Color {
        switch self {
        case .start: .red
        case .stop, .dontRecord: .gray
        case .pauseFor, .bookmark: .orange
        case .onlyRecord: .blue
        case .keepPrivate: .indigo
        case .transcribeWith: .teal
        case .recapTemplate: .blue
        case .recapModel: .purple
        case .addToFolder: .blue
        case .colorTag: .orange
        case .addTopic: .teal
        case .markImportance: .yellow
        case .notify: .red
        case .sendCommitments: .green
        case .sendToAgent: .indigo
        }
    }
    /// The recording stretches (While rules) and the moment actions (When rules, RUL-C). Keep private and
    /// Transcribe with wait for their engine (RUL-E).
    var isLive: Bool { !isAfterwards || self == .recapTemplate || self == .recapModel }
    /// Whether the action can be part of this step: filing actions only on A Recap Is Written, and that trigger
    /// takes nothing else (it has no stretch or moment for recording).
    func fits(_ rule: RecordingRule) -> Bool {
        if case .recapWritten = rule.trigger.thing { return isFiling }
        return !isFiling && fits(rule.trigger.moment)
    }
    /// What Add Action lists: only the actions that work (Keep private and Transcribe with are not listed yet).
    static var listedKinds: [RuleActionKind] { allCases.filter(\.isLive) }
    /// Whether the action can be part of a rule with this moment (RUL scope §1).
    func fits(_ moment: RuleMoment) -> Bool {
        let action = make()
        if action.isStretchOnly { return moment == .while }
        if action.isMomentOnly { return moment != .while }
        return true
    }
    func make() -> RuleAction {
        switch self {
        case .start: .start
        case .stop: .stop
        case .pauseFor: .pauseFor(CapturePauseLength.oneHour.rawValue)
        case .bookmark: .bookmark
        case .onlyRecord: .onlyRecord
        case .dontRecord: .dontRecord
        case .keepPrivate: .keepPrivate(.noCloudAI)
        case .transcribeWith: .transcribeWith(TranscriberSettings.Choice.parakeet.rawValue)
        case .recapTemplate: .recapTemplate("")
        case .recapModel: .recapModel(RoutineRecapModels.offered.first ?? RoutineRecapModels.choices[1])
        case .addToFolder: .addToFolder("")
        case .colorTag: .colorTag(ColorTag.blue.rawValue)
        case .addTopic: .addTopic("")
        case .markImportance: .markImportance(ConversationImportance.matters)
        case .notify: .notify("")
        case .sendCommitments: .sendCommitments(RoutineRemindersScope.mine.rawValue)
        case .sendToAgent: .sendToAgent(AgentSend())
        }
    }
    init(_ action: RuleAction) {
        switch action {
        case .start: self = .start
        case .stop: self = .stop
        case .pauseFor: self = .pauseFor
        case .bookmark: self = .bookmark
        case .onlyRecord: self = .onlyRecord
        case .dontRecord: self = .dontRecord
        case .keepPrivate: self = .keepPrivate
        case .transcribeWith: self = .transcribeWith
        case .recapTemplate: self = .recapTemplate
        case .recapModel: self = .recapModel
        case .addToFolder: self = .addToFolder
        case .colorTag: self = .colorTag
        case .addTopic: self = .addTopic
        case .markImportance: self = .markImportance
        case .notify: self = .notify
        case .sendCommitments: self = .sendCommitments
        case .sendToAgent: self = .sendToAgent
        }
    }
}

extension RulePrivateLevel {
    var title: String { self == .noCloudAI ? "No cloud AI" : "No cloud AI or Claude" }
}

extension CapturePauseLength {
    var tokenTitle: String {
        switch self {
        case .fifteenMinutes: "15 minutes"
        case .oneHour: "1 hour"
        case .fourHours: "4 hours"
        case .untilResume: "until resumed"
        }
    }
}

extension TranscriberSettings.Choice {
    var title: String {
        switch self {
        case .parakeet: "Parakeet"
        case .apple: "Apple"
        case .cloud: "Cloud"
        }
    }
}

extension RuleAction {
    var kind: RuleActionKind { RuleActionKind(self) }
    /// Start, Stop and Pause For: the moment actions that change recording.
    var isRecordingMoment: Bool { isMomentOnly && self != .bookmark }
    /// The block's sentence, before its token.
    var sentence: String {
        switch self {
        case .start: "Start recording"
        case .stop: "Stop recording"
        case .pauseFor: "Pause recording for"
        case .bookmark: "Bookmark"
        case .onlyRecord: "Only record then"
        case .dontRecord: "Don’t record"
        case .keepPrivate: "Keep private:"
        case .transcribeWith: "Transcribe with"
        case .recapTemplate: "Recap template"
        case .recapModel: "Write recap with"
        case .addToFolder: "Add to folder"
        case .colorTag: "Tag"
        case .addTopic: "Add to topic"
        case .markImportance: "Mark as"
        case .notify: "Notify me:"
        case .sendCommitments: "Send commitments to Reminders:"
        case .sendToAgent: "Send to"
        }
    }
    /// The tappable value in the block, if the action has one.
    var token: String? {
        switch self {
        case .pauseFor(let raw): (CapturePauseLength(rawValue: raw) ?? .oneHour).tokenTitle
        case .keepPrivate(let level): level.title
        case .transcribeWith(let id): TranscriberSettings.Choice(rawValue: id)?.title ?? id
        case .recapModel(let id): RoutineRecapModels.allowed(id) ? AIModels.title(model: id) : "Default"
        case .addToFolder(let uid): uid.isEmpty ? "Choose" : (RoutineFilingChoices.folderName(uid) ?? "Missing folder")
        case .colorTag(let raw): ColorTag(rawValue: raw).map(RoutineFilingChoices.tagName) ?? "Choose"
        case .addTopic(let title): title.isEmpty ? "Choose" : (RoutineFilingChoices.topicTitle(title) ?? "Missing topic")
        case .markImportance(let mark): mark == ConversationImportance.noise ? "Not Important" : "Matters"
        case .notify(let text): text.isEmpty ? "the recap’s title" : text
        case .sendCommitments(let raw): RoutineRemindersScope(raw: raw).title
        case .sendToAgent(let send): RoutineAgentChoices.name(send.connection) ?? (send.connection.isEmpty ? "Choose" : "Missing agent")
        default: nil
        }
    }
    /// The action in the list's summary line.
    var summary: String {
        switch self {
        case .keepPrivate: "Keep private"
        default: [sentence, token].compactMap { $0 }.joined(separator: " ")
        }
    }
}

extension RecordingRule {
    var triggerKind: RuleTriggerKind { RuleTriggerKind(trigger.thing) }
    /// A Recap Is Written step: it files conversations instead of changing recording.
    var isFilingStep: Bool { if case .recapWritten = trigger.thing { return true }; return false }

    /// The list's bold line, Shortcuts-style: "While I’m at Home", "When I arrive at Office on weekdays".
    func headline(locale: Locale = .current) -> String {
        ([triggerPhrase(locale: locale)] + conditions.map { $0.phrase(locale: locale) }).joined(separator: " ")
    }

    /// The trigger alone, for the rule screen's When row.
    func triggerPhrase(locale: Locale = .current) -> String {
        let moment = trigger.moment
        func edge(_ whileText: String, _ starts: String, _ ends: String) -> String {
            switch moment { case .while: whileText; case .starts: starts; case .ends: ends }
        }
        switch trigger.thing {
        case .time(let window):
            let days = RuleCondition.daysPhrase(window.weekdays, locale: locale).map { " " + $0 } ?? ""
            return edge("While it’s \(RecordingRuleWording.span(window, locale: locale))",
                        "At \(RecordingRuleWording.minutes(window.start, locale: locale))",
                        "At \(RecordingRuleWording.minutes(window.end, locale: locale))") + days
        case .place(let place):
            let name = place.name.isEmpty ? "a place" : place.name
            return edge("While I’m at \(name)", "When I arrive at \(name)", "When I leave \(name)")
        case .calendar(let match):
            let subject = Self.eventSubject(match)
            return edge("While \(subject) is on", "When \(subject) starts", "When \(subject) ends")
        case .focus(let focus):
            let name = focus.name.isEmpty ? "a Focus" : "\(focus.name) Focus"
            return edge("While \(name) is on", "When \(name) turns on", "When \(name) turns off")
        case .carPlay:
            return edge("While connected to CarPlay", "When CarPlay connects", "When CarPlay disconnects")
        case .bluetooth(let device):
            let name = device ?? "Bluetooth"
            return edge("While connected to \(name)", "When \(name) connects", "When \(name) disconnects")
        case .charging:
            return edge("While charging", "When charging starts", "When charging stops")
        case .pendantCharging:
            return edge("While pendant charging", "When pendant is on charger", "When pendant is off charger")
        case .pendantConnected:
            return edge("While the pendant is connected", "When the pendant connects", "When the pendant disconnects")
        case .phoneBattery(let below):
            return edge("While battery is below \(below)%", "When battery falls below \(below)%", "When battery rises above \(below)%")
        case .pendantBattery(let below):
            return edge("While pendant battery is below \(below)%", "When pendant battery falls below \(below)%", "When pendant battery rises above \(below)%")
        case .recapWritten(let match):
            return "When \(match.subject) is written"
        }
    }

    /// "a Doctor event", "a “Meeting” event", "any event".
    static func eventSubject(_ match: CalendarRule) -> String {
        if let words = match.titlePhrase { return "a “\(words)” event" }
        switch match.kind {
        case .withOthers: return "a meeting with others"
        case .videoCall: return "a video call"
        case .inPerson: return "an in-person event"
        case .any: break
        }
        guard let first = match.calendarTitles.first else { return "any event" }
        let names = match.calendarTitles.joined(separator: " or ")
        return ("AEIOUaeiou".contains(first.prefix(1)) ? "an " : "a ") + names + " event"
    }

    /// The rule screen's line under the trigger: its conditions, and Notify when on.
    func triggerDetail(locale: Locale = .current) -> String {
        (conditions.map { $0.short(locale: locale) } + (notify ? ["Notify"] : [])).joined(separator: " · ")
    }

    /// The list's line beside the action tiles.
    var actionSummary: String { actions.map(\.summary).joined(separator: ", ") }

    /// A rule the editor can save: a usable trigger value and at least one action, each fitting the moment.
    var isComplete: Bool {
        if case .time(let window) = trigger.thing, window.weekdays.isEmpty { return false }
        // A filing action waits for its folder or topic.
        let unchosen = actions.contains { action in
            switch action {
            case .addToFolder(let value), .addTopic(let value): value.isEmpty
            case .sendToAgent(let send): send.connection.isEmpty
            default: false
            }
        }
        return !actions.isEmpty && misfitActions.isEmpty && !unchosen && missingChoice == nil
    }
    /// The folder or topic a filing action points at was deleted since the step was saved: the step can't run as
    /// set up, so it asks for a new choice instead of quietly doing nothing.
    var missingChoice: String? {
        for action in actions {
            switch action {
            case .addToFolder(let uid) where !uid.isEmpty && RoutineFilingChoices.folderIsMissing(uid): return "folder"
            case .addTopic(let title) where !title.isEmpty && RoutineFilingChoices.topicIsMissing(title): return "topic"
            case .sendToAgent(let send) where !send.connection.isEmpty && RoutineAgentChoices.isMissing(send.connection): return "agent"
            default: continue
            }
        }
        return nil
    }
    /// Actions that don't fit the moment, left over after the moment changed: "Don't record" on an Arrive rule.
    var misfitActions: [RuleAction] { actions.filter { !$0.kind.fits(self) } }
}

extension RuleDelivery {
    /// Buzz Once, Buzz Twice and Long Buzz stay hidden until a rule firing drives the pendant's motor (PR #372 review):
    /// nothing plays them yet. The cases and their stored values stay; nothing can choose them.
    static let pendantBuzzShown = false
    /// The Let Me Know choices that do something when a rule of this moment runs. RUL-C posts notifications for
    /// When firings only, so a While rule offers none and its editor leaves the section out.
    static func offered(for moment: RuleMoment) -> [RuleDelivery] {
        guard moment != .while else { return [] }
        return allCases.filter { !$0.usesPendant || pendantBuzzShown }
    }
}

/// The conditions Add Condition offers.
enum RuleConditionKind: String, CaseIterable, Identifiable {
    case days, timeRange, atPlace, notAtPlace, calendarBusy, battery, focus, charging
    var id: String { rawValue }
    var title: String {
        switch self {
        case .days: "Days"
        case .timeRange: "Time Range"
        case .atPlace: "At a Place"
        case .notAtPlace: "Not at a Place"
        case .calendarBusy: "During an Event"
        case .battery: "Battery Above"
        case .focus: "Focus"
        case .charging: "Charging"
        }
    }
    var symbol: String {
        switch self {
        case .days: "calendar.day.timeline.left"
        case .timeRange: "clock"
        case .atPlace, .notAtPlace: "location"
        case .calendarBusy: "calendar"
        case .battery: "battery.75"
        case .focus: "moon"
        case .charging: "bolt"
        }
    }
    /// Clock conditions, places and Focus: the engine computes or already watches them. Battery and charging need
    /// the signals RUL-F/G bring.
    var isLive: Bool { switch self { case .battery, .charging: false; default: true } }
    /// What Add Condition lists for this trigger: only the conditions that work and fit it.
    static func menuKinds(for thing: RuleThing) -> [RuleConditionKind] { allCases.filter { $0.isLive && $0.fits(thing) } }
    func make() -> RuleCondition {
        switch self {
        case .days: .days(Set(2...6))
        case .timeRange: .timeRange(start: 9 * 60, end: 17 * 60)
        case .atPlace: .place(id: UUID(), PlaceRule(name: "", latitude: .nan, longitude: .nan, radius: 200), inside: true)
        case .notAtPlace: .place(id: UUID(), PlaceRule(name: "", latitude: .nan, longitude: .nan, radius: 200), inside: false)
        case .calendarBusy: .calendarEvent(CalendarRule(calendarIDs: [], calendarTitles: [], titleWord: "", leadMinutes: 0, tailMinutes: 0))
        case .battery: .phoneBatteryAbove(20)
        case .focus: .focus(.named("Work"), on: true)
        case .charging: .charging(true)
        }
    }
    /// A time trigger already carries its days and hours.
    func fits(_ thing: RuleThing) -> Bool {
        if case .time = thing { return self != .days && self != .timeRange }
        // A recap is written after the fact: only when the conversation happened can be checked, not the phone's state.
        if case .recapWritten = thing { return self == .days || self == .timeRange }
        return true
    }
}

extension RuleCondition {
    static func daysPhrase(_ weekdays: Set<Int>, locale: Locale) -> String? {
        switch weekdays {
        case Set(1...7): nil
        case Set(2...6): "on weekdays"
        case [1, 7]: "on weekends"
        default: "on " + RecordingRuleWording.days(weekdays, locale: locale)
        }
    }
    /// The condition inside a headline: "on weekdays", "at Home", "when busy".
    func phrase(locale: Locale) -> String {
        switch self {
        case .days(let weekdays): Self.daysPhrase(weekdays, locale: locale) ?? "every day"
        case .timeRange(let start, let end): "from \(RecordingRuleWording.span(TimeWindowRule(weekdays: [], start: start, end: end), locale: locale))"
        case .place(_, let place, let inside): (inside ? "at " : "not at ") + (place.name.isEmpty ? "a place" : place.name)
        case .calendarBusy(_, let titles): titles.isEmpty ? "when busy" : "when busy in \(titles.joined(separator: ", "))"
        case .calendarEvent(let match): "during " + RecordingRule.eventSubject(match)
        case .phoneBatteryAbove(let percent): "above \(percent)% battery"
        case .focus(let focus, let on): "with \(focus.name.isEmpty ? "Focus" : focus.name) \(on ? "on" : "off")"
        case .charging(let on): on ? "while charging" : "not charging"
        }
    }
    /// The condition's title and value in the Only if list, and its short form under the When row.
    func row(locale: Locale) -> (title: String, value: String) {
        switch self {
        case .days(let weekdays): ("Days", RecordingRuleWording.days(weekdays, locale: locale))
        case .timeRange(let start, let end): ("Time", RecordingRuleWording.span(TimeWindowRule(weekdays: [], start: start, end: end), locale: locale))
        case .place(_, let place, let inside): (inside ? "At" : "Not At", place.name.isEmpty ? "Choose" : place.name)
        case .calendarBusy(_, let titles): ("Busy In", titles.isEmpty ? "Any Calendar" : titles.joined(separator: ", "))
        case .calendarEvent(let match): ("During", match.titlePhrase ?? (match.kind != .any ? match.kind.title : match.calendarTitles.isEmpty ? "Any Event" : match.calendarTitles.joined(separator: ", ")))
        case .phoneBatteryAbove(let percent): ("Battery Above", "\(percent)%")
        case .focus(let focus, let on): (on ? "Focus On" : "Focus Off", focus.name)
        case .charging(let on): ("Charging", on ? "Yes" : "No")
        }
    }
    func short(locale: Locale) -> String {
        switch self {
        case .days(let weekdays): RecordingRuleWording.days(weekdays, locale: locale)
        case .place(_, let place, let inside): (inside ? "At " : "Not at ") + (place.name.isEmpty ? "a place" : place.name)
        default: row(locale: locale).value
        }
    }
    var kind: RuleConditionKind {
        switch self {
        case .days: .days
        case .timeRange: .timeRange
        case .place(_, _, let inside): inside ? .atPlace : .notAtPlace
        case .calendarBusy, .calendarEvent: .calendarBusy
        case .phoneBatteryAbove: .battery
        case .focus: .focus
        case .charging: .charging
        }
    }
    /// A place condition needs a picked place before the rule is saved.
    var isComplete: Bool {
        if case .place(_, let place, _) = self { return !place.latitude.isNaN && !place.longitude.isNaN }
        if case .days(let weekdays) = self { return !weekdays.isEmpty }
        if case .focus(let focus, _) = self { return !focus.id.isEmpty }
        return true
    }
}

/// A Shortcuts-style coloured tile.
struct RuleTile: View {
    let symbol: String
    let tint: Color
    var size: CGFloat = 30
    @ScaledMetric private var scale: CGFloat = 1
    var body: some View {
        let side = size * min(scale, 1.6)
        // The glyph follows the tile, so it never outgrows it at the largest text sizes.
        Image(systemName: symbol).font(.system(size: side * 0.55, weight: .semibold)).foregroundStyle(.white)
            .frame(width: side, height: side).background(tint, in: RoundedRectangle(cornerRadius: side * 0.27))
            .accessibilityHidden(true)
    }
}

/// A row in the New Rule and Add Action lists: tile, name, an optional trailing note, greyed when unavailable.
struct RulePickRow: View {
    let symbol: String
    let tint: Color
    let title: String
    var trailing: String?
    var enabled = true
    var body: some View {
        HStack(spacing: 12) {
            RuleTile(symbol: symbol, tint: enabled ? tint : .gray, size: 28)
            Text(title).foregroundStyle(enabled ? .primary : .secondary)
            Spacer(minLength: 8)
            if let trailing { Text(trailing).font(.subheadline).foregroundStyle(.secondary) }
        }
        .frame(minHeight: 44).contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

extension RoutineRecapModels {
    /// The choices that can actually be sent now (a key for that vendor), so a routine never queues a recap that
    /// would wait forever; the saved choice stays listed even when its key is gone.
    static var offered: [String] {
        let usable = Set(AIModels.usable())
        return AIModels.menu(choices.filter { usable.contains($0) })
    }
}

/// The folders, tags and topics the filing tokens offer, read when a menu opens.
enum RoutineFilingChoices {
    private static var database: RecapDatabase? { try? RecapStorage.shared.get().database }
    static func folders() -> [(uid: String, name: String)] {
        (try? database?.queue.read { db in
            try Row.fetchAll(db, sql: "SELECT uid,name FROM collection ORDER BY name COLLATE NOCASE").map { ($0["uid"] as String, $0["name"] as String) }
        }) ?? []
    }
    static func folderName(_ uid: String) -> String? {
        try? database?.queue.read { db in try String.fetchOne(db, sql: "SELECT name FROM collection WHERE uid=?", arguments: [uid]) }
    }
    /// Only a read that worked and found nothing counts as missing (no database, as in previews, is not).
    static func folderIsMissing(_ uid: String) -> Bool {
        guard let database, let name = try? database.queue.read({ db in
            try String.fetchOne(db, sql: "SELECT name FROM collection WHERE uid=?", arguments: [uid]) ?? ""
        }) else { return false }
        return name.isEmpty
    }
    /// A topic's current title: a renamed or merged topic keeps its old title as an alias, which the step still names.
    static func topicTitle(_ title: String) -> String? {
        try? database?.queue.read { db in
            guard let id = try PeopleTopicsStore.topic(db, matching: title) else { return nil }
            return try String.fetchOne(db, sql: "SELECT title FROM thread WHERE id=?", arguments: [id])
        }
    }
    static func topicIsMissing(_ title: String) -> Bool {
        guard let database, let found = try? database.queue.read({ db in try PeopleTopicsStore.topic(db, matching: title) != nil }) else { return false }
        return !found
    }
    static func tagName(_ tag: ColorTag) -> String {
        (try? database?.queue.read { db in try String.fetchOne(db, sql: "SELECT name FROM color_tag_name WHERE color=?", arguments: [tag.rawValue]) }) ?? tag.defaultName
    }
    /// Topics the owner can see, most recent first.
    static func topics() -> [String] {
        (try? database?.queue.read { db in
            try String.fetchAll(db, sql: "SELECT title FROM thread WHERE hidden=0 ORDER BY COALESCE(last_seen,0) DESC,id DESC LIMIT 60")
        }) ?? []
    }
}
