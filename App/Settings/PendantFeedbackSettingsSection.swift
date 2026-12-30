import SwiftUI

struct PendantFeedbackSettingsSection: View {
    @ObservedObject var settings: AccountSettings
    let play: ([UInt8]) -> Void
    @State private var saveFailed = false

    var body: some View {
        Section {
            row("Button Presses", description: "One buzz for a tap, two for a double tap",
                key: "pendant.haptic.button", defaultOn: true, pattern: [1, 1])
            row("Pause and Resume", description: "When a rule or Siri pauses or resumes",
                key: "pendant.haptic.pauseResume", defaultOn: false, pattern: [2, 1, 1])
            row("Low Battery", description: "Once at 20%, once at 10%",
                key: "pendant.haptic.lowBattery", defaultOn: false, pattern: [3])
            if saveFailed { Text("Couldn’t save settings. Try again.").foregroundStyle(.red) }
        } header: { Text("Pendant Feedback").accessibilityIdentifier("settings.pendant.feedback") } footer: {
            Text("Each buzz plays once and never repeats. Tap a pattern to feel it. Only while the pendant is connected.")
        }
    }

    private func row(_ title: String, description: String, key: String, defaultOn: Bool, pattern: [UInt8]) -> some View {
        let enabled = Binding(get: {
            (settings.object(forKey: key) as? NSNumber)?.boolValue ?? defaultOn
        }, set: { saveFailed = !settings.set($0, forKey: key) })
        return VStack(alignment: .leading, spacing: 6) {
            Toggle(title, isOn: enabled)
            HStack {
                Text(description).font(.footnote).foregroundStyle(.secondary)
                Spacer()
                Button { play(pattern) } label: { HapticPattern(values: pattern) }
                    .buttonStyle(.plain).accessibilityLabel("Play \(title) pattern")
            }
        }
    }
}

private struct HapticPattern: View {
    let values: [UInt8]
    var body: some View {
        HStack(spacing: 4) {
            ForEach(Array(values.enumerated()), id: \.offset) { _, value in
                Capsule().frame(width: value == 1 ? 7 : 18, height: 7)
            }
        }.foregroundStyle(.tint).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
    }
}
