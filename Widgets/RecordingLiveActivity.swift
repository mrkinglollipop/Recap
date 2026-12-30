import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

/// The recording status card on the Lock Screen and in the Dynamic Island. Tapping the card opens Recap. While
/// listening or paused it has one small Pause / Resume button, the same intent as the Control Center tile.
struct RecordingLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RecordingActivityAttributes.self) { context in
            RecordingCardView(state: context.state, stale: context.isStale)
                .padding(.horizontal, 16).padding(.vertical, 14)
        } dynamicIsland: { context in
            let look = RecordingCardLook(state: context.state, stale: context.isStale)
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { look.icon.font(.title2) }
                DynamicIslandExpandedRegion(.trailing) { BatteryLabel(level: context.state.battery) }
                DynamicIslandExpandedRegion(.center) { look.title.font(.headline).lineLimit(1) }
                DynamicIslandExpandedRegion(.bottom) { RecordingToggleButton(look: look) }
            } compactLeading: {
                look.icon
            } compactTrailing: {
                BatteryLabel(level: context.state.battery, compact: true)
            } minimal: {
                look.icon
            }
            .keylineTint(look.tint)
        }
    }
}

struct RecordingCardView: View {
    let state: RecordingActivityAttributes.ContentState
    let stale: Bool
    var body: some View {
        let look = RecordingCardLook(state: state, stale: stale)
        HStack(spacing: 12) {
            look.icon.font(.title2).frame(width: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text("Recap").font(.caption).foregroundStyle(.secondary)
                look.title.font(.headline).lineLimit(1).minimumScaleFactor(0.8)
            }
            Spacer(minLength: 8)
            BatteryLabel(level: state.battery)
            RecordingToggleButton(look: look)
        }
    }
}

/// Pause while listening, Resume while paused; nothing in the other states (a pause is refused with no pendant
/// connected) or once the card is stale. Runs in the app without unlocking. A plain labelled capsule at the trailing
/// edge, no larger than a text button, so a pocket touch is unlikely to land on it.
struct RecordingToggleButton: View {
    let look: RecordingCardLook
    var body: some View {
        if let target = look.toggleTarget {
            Button(intent: SetRecordingIntent(value: target)) {
                Text(target ? "Resume" : "Pause").font(.subheadline.weight(.semibold)).padding(.horizontal, 12).padding(.vertical, 6)
            }
            .buttonStyle(.plain)
            .background(look.tint.opacity(0.2), in: Capsule())
            .foregroundStyle(look.tint)
            .accessibilityLabel(target ? "Resume recording" : "Pause recording")
        }
    }
}

/// Icon, tint and words for one state. A stale card says when the app last confirmed it instead of repeating it.
struct RecordingCardLook {
    let state: RecordingActivityAttributes.ContentState
    let stale: Bool

    var symbol: String {
        if stale { return "clock" }
        switch state.status {
        case .listening: return "waveform"
        case .paused: return "pause.circle.fill"
        case .notConnected: return "antenna.radiowaves.left.and.right.slash"
        case .notRecording: return "exclamationmark.triangle.fill"
        }
    }
    var tint: Color {
        if stale { return .secondary }
        switch state.status {
        case .listening: return .green
        case .paused: return .orange
        case .notConnected: return .secondary
        case .notRecording: return .yellow
        }
    }
    /// The value the button sets: true resumes, false pauses; nil when there is no button.
    var toggleTarget: Bool? {
        if stale { return nil }
        switch state.status {
        case .listening: return false
        case .paused: return true
        case .notConnected, .notRecording: return nil
        }
    }
    var icon: some View { Image(systemName: symbol).foregroundStyle(tint) }
    var title: Text {
        let time = Date.FormatStyle.dateTime.hour().minute()
        if stale { return Text("No update since \(state.updated, format: time)") }
        switch state.status {
        case .listening: return Text("Listening since \(state.since, format: time)")
        case .paused:
            if let until = state.until { return Text("Paused until \(until, format: time)") }
            return Text("Paused")
        case .notConnected: return Text("Not connected since \(state.since, format: time)")
        case .notRecording: return Text("Not recording since \(state.since, format: time)")
        }
    }
}

struct BatteryLabel: View {
    let level: Int?
    var compact = false
    var body: some View {
        if let level {
            HStack(spacing: 3) {
                if !compact { Image(systemName: Self.symbol(level)) }
                Text("\(level)%").monospacedDigit()
            }
            .font(compact ? .caption2 : .subheadline)
            .foregroundStyle(.secondary)
            .accessibilityLabel("Pendant battery \(level) percent")
        }
    }
    static func symbol(_ level: Int) -> String {
        switch level {
        case ..<13: return "battery.0percent"
        case ..<38: return "battery.25percent"
        case ..<63: return "battery.50percent"
        case ..<88: return "battery.75percent"
        default: return "battery.100percent"
        }
    }
}
