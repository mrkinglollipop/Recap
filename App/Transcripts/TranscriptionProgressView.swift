import SwiftUI

struct TranscriptionProgressView: View {
    let progress: TranscriptionProgress
    var title = "Transcribing"
    var isPaused = false
    var audioTime: String?
    var waitingReason: String?
    /// UPG1: stored, key-free reasons for the upgrades this line is waiting on; tap the line to show them.
    var failureDetails: [String] = []
    @State var showsDetails = false
    private var canExplain: Bool { waitingReason != nil && !failureDetails.isEmpty }
    private var displayTitle: String { waitingReason != nil ? "Transcription waiting" : isPaused ? "Transcription paused" : title }
    private var estimate: String? { isPaused || waitingReason != nil ? nil : progress.timeLeft }
    private var content: TranscriptionContentState {
        .init(progress: progress, isDone: progress.total > 0 && progress.completed >= progress.total)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                HStack { heading; Spacer(minLength: 8); if let percent = content.percent { Text(percent).monospacedDigit() } }
                VStack(alignment: .leading, spacing: 4) { heading; if let percent = content.percent { Text(percent).monospacedDigit() } }
            }.font(.footnote).foregroundStyle(.recapQuiet)
            ProgressView(value: progress.fraction)
                .accessibilityLabel(displayTitle).accessibilityValue(content.percent ?? "Complete")
            if let audioTime { Text(audioTime).font(.caption).foregroundStyle(.recapQuiet) }
            if let waitingReason {
                if canExplain {
                    (Text(waitingReason) + Text(showsDetails ? " Hide details" : " Why?").foregroundStyle(Color.accentColor))
                        .font(.caption).foregroundStyle(.recapQuiet).fixedSize(horizontal: false, vertical: true)
                        .contentShape(Rectangle()).onTapGesture { showsDetails.toggle() }
                        .accessibilityIdentifier("transcription.waiting")
                    if showsDetails {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(failureDetails, id: \.self) { Text($0) }
                        }.font(.caption).foregroundStyle(.recapQuiet).fixedSize(horizontal: false, vertical: true)
                    }
                } else { Text(waitingReason).font(.caption).foregroundStyle(.recapQuiet).fixedSize(horizontal: false, vertical: true) }
            }
            if let estimate { Text(estimate).font(.caption).foregroundStyle(.recapQuiet) }
        }.accessibilityElement(children: .ignore)
            .accessibilityLabel(displayTitle)
            .accessibilityValue(([content.percent ?? (content.isDone ? "Complete" : nil), audioTime, waitingReason, estimate] + (showsDetails && canExplain ? failureDetails : [])).compactMap { $0 }.joined(separator: ", "))
            .accessibilityHint(canExplain ? (showsDetails ? "Double-tap to hide why it is waiting." : "Double-tap to show why it is waiting.") : "")
            .accessibilityAction { if canExplain { showsDetails.toggle() } }
            .accessibilityIdentifier("transcription.progress")
    }
    @ViewBuilder private var heading: some View {
        if content.isDone { Label(displayTitle, systemImage: "checkmark") }
        else { Text(displayTitle) }
    }
}
