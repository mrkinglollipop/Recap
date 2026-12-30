import AppIntents
import SwiftUI
import WidgetKit

/// The Pause/Resume tile. On while recording; a tap pauses for the length last picked in Recap, and a second tap resumes.
struct RecordingControlWidget: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: RecordingControl.kind, provider: Provider()) { status in
            ControlWidgetToggle("Recap", isOn: status == .listening, action: SetRecordingIntent()) { isOn in
                Label(Self.title(isOn: isOn, status: status), systemImage: Self.symbol(isOn: isOn, status: status))
            }
        }
        .displayName("Pause Recording")
        .description("Pause or resume pendant recording.")
    }

    static func title(isOn: Bool, status: RecordingControl.Status?) -> String {
        isOn ? "Recording" : status == .paused ? "Paused" : "Not Recording"
    }
    static func symbol(isOn: Bool, status: RecordingControl.Status?) -> String {
        isOn ? "waveform" : status == .paused ? "pause.fill" : "waveform.slash"
    }

    struct Provider: ControlValueProvider {
        var previewValue: RecordingControl.Status? { .listening }
        func currentValue() async throws -> RecordingControl.Status? { RecordingControl.status }
    }
}
