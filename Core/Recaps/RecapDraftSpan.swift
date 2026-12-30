import Foundation

/// A read-time snapshot of an unfinished transcription upgrade, never a stored recap flag.
struct RecapDraftSpan: Equatable {
    let segmentID: Int64
    let startMilliseconds: Int64
    let endMilliseconds: Int64
    var stopped = false
    var failureDetails: [String] = []

    var timeLabel: String {
        let format = DateIntervalFormatter()
        format.dateTemplate = "hm"
        return format.string(from: Date(timeIntervalSince1970: Double(startMilliseconds) / 1000),
                             to: Date(timeIntervalSince1970: Double(endMilliseconds) / 1000))
            .replacingOccurrences(of: " – ", with: "–").replacingOccurrences(of: " – ", with: "–")
    }
}

extension RecapConversation {
    var hasStoppedDraftSpans: Bool { draftSpans.contains(where: \.stopped) }
    var stoppedDraftSpans: [RecapDraftSpan] { draftSpans.filter(\.stopped) }
    var retryingDraftSpans: [RecapDraftSpan] { draftSpans.filter { !$0.stopped } }
    static func draftTimes(_ spans: [RecapDraftSpan]) -> String {
        ListFormatter.localizedString(byJoining: spans.map(\.timeLabel))
    }
    var draftNote: String? {
        guard !draftSpans.isEmpty else { return nil }
        if !hasFinalRecap, hasStoppedDraftSpans { return "Transcription stopped for part of this conversation." }
        if draftSpans.count >= 3 {
            return "Draft recap · \(draftSpans.count) parts of this conversation"
        }
        var notes: [String] = []
        if !stoppedDraftSpans.isEmpty { notes.append("Transcription couldn't finish for " + Self.draftTimes(stoppedDraftSpans)) }
        if !retryingDraftSpans.isEmpty { notes.append(Self.draftTimes(retryingDraftSpans) + " still transcribing") }
        return "Draft recap · " + notes.joined(separator: ". ")
    }
    var draftSymbol: String { hasStoppedDraftSpans ? "exclamationmark.triangle" : "clock.arrow.circlepath" }
    var draftTranscriptCredit: String? {
        draftSpans.isEmpty ? nil : "with a quick draft for " + Self.draftTimes(draftSpans)
    }
}
