import Foundation

/// VCE1: the "Voices in this conversation" sheet's layout. People first, by time spoken; every
/// non-person or dismissed voice goes under one folded "Not people" row, grouped by reason.
/// SHV1: unnamed voices whose share is too small to recognize (`VoiceShare.meaningful`, also used by the recap's
/// people and Unknown voices) are grouped under "Short voices" rather than taking up one row each.
struct ConversationVoiceSections: Equatable {
    /// One row under "Not people": a reason group (merged when it holds 2 or more voices) or one dismissed voice.
    struct Group: Identifiable, Equatable {
        let id: String
        let title: String
        let voices: [ConversationSpeaker]
        /// Two or more voices share this row: it shows ×N and unfolds to one clip row per voice, with no single "Mark as Person".
        var isMerged: Bool { voices.count > 1 }
        var seconds: Double { voices.reduce(0) { $0 + $1.seconds } }
    }
    let people: [ConversationSpeaker]
    /// SHV1: unnamed voices too short to recognize, longest first. Each can still be named from the unfolded row.
    let short: [ConversationSpeaker]
    let notPeople: [Group]
    /// Where the conversation's speech starts, for each clip's "at m:ss".
    let start: Int64
    var notPeopleCount: Int { notPeople.reduce(0) { $0 + $1.voices.count } }

    static func isPerson(_ speaker: ConversationSpeaker) -> Bool { speaker.nonPersonReason == nil && !speaker.namingDismissed }

    init(_ speakers: [ConversationSpeaker]) {
        start = speakers.map(\.firstStart).min() ?? 0
        // Named people by time spoken, then voices still to name by time spoken.
        let voices = speakers.filter(Self.isPerson)
        let total = voices.reduce(0) { $0 + $1.seconds }
        let isShort = { (speaker: ConversationSpeaker) in
            speaker.personID == nil && !speaker.isOwner && !VoiceShare.meaningful(seconds: speaker.seconds, total: total)
        }
        short = voices.filter(isShort).sorted { ($0.seconds, -$0.number) > ($1.seconds, -$1.number) }
        people = voices.filter { !isShort($0) }.sorted {
            let named = ($0.personID != nil || $0.isOwner, $1.personID != nil || $1.isOwner)
            if named.0 != named.1 { return named.0 }
            if $0.seconds != $1.seconds { return $0.seconds > $1.seconds }
            return $0.number < $1.number
        }
        let others = speakers.filter { !Self.isPerson($0) }.sorted { ($0.firstStart, $0.number) < ($1.firstStart, $1.number) }
        let reasons = Dictionary(grouping: others.filter { $0.nonPersonReason != nil }, by: { $0.nonPersonReason! })
        let grouped = reasons.map { reason, voices in Group(id: "reason-\(reason.rawValue)", title: reason.title, voices: voices) }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        let dismissed = others.filter { $0.nonPersonReason == nil }
            .map { Group(id: "dismissed-\($0.number)", title: $0.displayLabel, voices: [$0]) }
        notPeople = grouped + dismissed
    }

    /// "0:31": a clip's length.
    static func clock(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        return total >= 3600 ? String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60) : String(format: "%d:%02d", total / 60, total % 60)
    }
    /// "14 min" / "40 sec": a person's time spoken.
    static func spoken(_ seconds: Double) -> String {
        seconds < 60 ? "\(max(1, Int(seconds.rounded()))) sec" : "\(Int((seconds / 60).rounded())) min"
    }
    /// "0:31 · at 2:14": length, then where in the conversation the voice first speaks.
    func clipDetail(_ speaker: ConversationSpeaker) -> String {
        "\(Self.clock(speaker.seconds)) · at \(Self.clock(Double(speaker.firstStart - start) / 1000))"
    }
    /// What a person row says under the name.
    static func status(_ speaker: ConversationSpeaker) -> String {
        if speaker.isOwner { return "You" }
        if speaker.personID == nil { return "Not named yet" }
        return speaker.assignment == .auto ? "Recognized automatically" : "Named by you"
    }
}
