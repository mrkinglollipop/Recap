import SwiftUI

struct VoiceEnrollmentView: View {
    @StateObject var model: VoiceEnrollmentModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize
    static let passages = [
        "Just chat",
        "This morning I opened the window and let the fresh air in. I made a warm drink, found my favorite chair, and thought about what I wanted to do today. Sometimes the best part of a day is a small, ordinary moment.",
        "There’s a little place I like to visit when I have some time to myself. The walk there is familiar, but I always notice something new. I might stop for a snack, call a friend, or just enjoy being outside.",
        "If I could plan a perfect afternoon, I would start with good food and good company. We could talk about the places we’ve been, the things we’re learning, and something funny that happened this week."
    ]
    static let liveAudioHold = "voice sample"
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) { content }
                    .frame(maxWidth: 560, alignment: .leading).frame(maxWidth: .infinity)
                    .padding(24)
            }
            .background(Color(uiColor: .recapGroupedBackground))
            .navigationTitle("Voice sample").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark", role: .cancel) { model.cancel(); dismiss() }.disabled(model.committing) } }
            .interactiveDismissDisabled(model.committing)
        }
        // Battery saver capture: keep live pendant audio on while this screen is open so a pendant sample can record.
        .onAppear { model.holdPendantLiveAudio(true) }
        .onDisappear { model.cancel(); model.holdPendantLiveAudio(false) }
        .onChange(of: scenePhase) { _, phase in if phase != .active && model.stage == .recording { model.pause() } }
    }
    @ViewBuilder private var content: some View {
        switch model.stage {
        case .tutorial:
            icon("waveform")
            Text("A clean start for \(model.name)’s voice").font(.largeTitle.bold())
            Text("Gives Recap a clean example of their voice so it recognizes them better.").font(.title3)
            Label("Have them talk naturally or read a short passage.", systemImage: "text.bubble")
            Label("Samples help a new voice and improve one Recap already knows.", systemImage: "waveform.badge.checkmark")
            Text("Recognition stays automatic. Samples and confident matches keep improving their voice.").foregroundStyle(.secondary)
            primary("Continue") { model.stage = .guidance }
            Button("Skip tutorial") { model.tutorialFinished() }.frame(minHeight: 44)
        case .guidance:
            icon("mic")
            Text("One voice. A quiet room.").font(.largeTitle.bold())
            Label("Hold the phone about an arm’s length away, or wear the pendant where it normally sits.", systemImage: "iphone")
            Label("Only this person should talk. Avoid music and background conversations.", systemImage: "person.fill")
            Text("Choose 30 seconds, 1 minute, or 2 minutes. Recap can finish sooner once there’s enough clear speech. You can stop any time: 8 clear seconds is enough to save, and short samples add up.").foregroundStyle(.secondary)
            primary("Let’s do it") { model.tutorialFinished() }
            Button("Back") { model.stage = .tutorial }.frame(minHeight: 44)
        case .ready:
            Text("Record \(model.name)").font(.largeTitle.bold())
            Text("Have them read this aloud or just chat.").foregroundStyle(.secondary)
            choiceMenu("Sample length", selection: $model.length,
                       options: [(30, "30 seconds"), (60, "1 minute"), (120, "2 minutes")])
            if model.pendantAvailable {
                choiceMenu("Microphone", selection: $model.pendant, options: [(false, "Phone mic"), (true, "Pendant")])
            } else { Label("Phone mic", systemImage: "mic").foregroundStyle(.secondary) }
            choiceMenu("What to say", selection: $model.passage,
                       options: [(0, "Just chat"), (1, "A quiet morning"), (2, "A favorite place"), (3, "A perfect afternoon")])
            passage
            primary("Start recording", symbol: "mic.fill") { model.start() }
            Button("How it works") { model.stage = .tutorial }.frame(minHeight: 44)
        case .recording, .paused:
            Text(model.stage == .paused ? "Paused" : "\(model.name) is talking").font(.title.bold())
            progress
            VStack(spacing: 8) {
                ProgressView(value: max(0, min(1, (model.level + 60) / 60))).tint(model.level > -5 ? .orange : .accentColor)
                    .accessibilityLabel("Microphone level").accessibilityValue(model.levelHint)
                Text(model.levelHint).font(.headline).accessibilityHidden(true)
            }
            primary(model.stage == .paused ? "Resume" : "Pause", symbol: model.stage == .paused ? "mic.fill" : "pause.fill") { model.pause() }
            Button("Finish") { model.finish() }.frame(minHeight: 44)
            Text("At least 8 seconds of clear speech. Every bit helps.").font(.footnote).foregroundStyle(.secondary)
            passage
        case .saving:
            ProgressView().frame(maxWidth: .infinity).padding(.top, 48)
            Text("Checking and saving the sample…").font(.title2.bold())
            Text("Recap is checking for clear speech and building the voice on this device.").foregroundStyle(.secondary)
        case .done:
            icon("checkmark.circle.fill")
            Text("Done ✓").font(.largeTitle.bold())
            Text("Added to \(model.name)’s voice. Recap will recheck their recent conversations.").font(.title3)
            Text("Saved \(model.savedSeconds) seconds. Every bit helps.").foregroundStyle(.secondary)
            primary("Play", symbol: "play.fill") { model.playSaved() }
            Button("Re-record") { model.rerecord() }.frame(minHeight: 44)
            Text("Re-record replaces this sample only after a new one is saved.").font(.footnote).foregroundStyle(.secondary)
            Button("Done") { dismiss() }.frame(minHeight: 44)
        case .failed(let reason):
            icon("waveform.badge.exclamationmark")
            Text("Let’s try that again").font(.largeTitle.bold())
            Text(reason).font(.title3)
            primary("Retry", symbol: "arrow.clockwise") { model.start() }
            Button("Change setup") { model.stage = .ready }.frame(minHeight: 44)
        }
    }
    private func choiceMenu<Value: Equatable>(_ label: String, selection: Binding<Value>, options: [(Value, String)]) -> some View {
        let title = options.first { $0.0 == selection.wrappedValue }?.1 ?? ""
        return Menu {
            ForEach(options.indices, id: \.self) { index in
                let option = options[index]
                Button { selection.wrappedValue = option.0 } label: {
                    if selection.wrappedValue == option.0 { Label(option.1, systemImage: "checkmark") }
                    else { Text(option.1) }
                }.accessibilityAddTraits(selection.wrappedValue == option.0 ? .isSelected : [])
            }
        } label: {
            HStack(spacing: 8) {
                Text(title).fixedSize(horizontal: false, vertical: true).multilineTextAlignment(.leading)
                Image(systemName: "chevron.up.chevron.down").font(.caption).accessibilityHidden(true)
            }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        }.accessibilityLabel(label).accessibilityValue(title)
    }
    private var passage: some View {
        Text(model.passage == 0 ? "Talk about their day, a favorite place, or something they’re looking forward to." : Self.passages[model.passage])
            .font(.body).padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(uiColor: .recapGroupedCard), in: .rect(cornerRadius: 16))
    }
    private var progress: some View {
        ZStack {
            Circle().stroke(Color.accentColor.opacity(0.15), lineWidth: 10)
            Circle().trim(from: 0, to: min(1, model.elapsed / Double(model.length)))
                .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 10, lineCap: .round)).rotationEffect(.degrees(-90))
            VStack { Text("\(model.remaining)s").font(.largeTitle.weight(.semibold).monospacedDigit()).lineLimit(1).minimumScaleFactor(0.7); Text("remaining").font(.caption) }
        }.frame(width: typeSize.isAccessibilitySize ? 220 : 150, height: typeSize.isAccessibilitySize ? 220 : 150).frame(maxWidth: .infinity)
            .accessibilityElement(children: .ignore).accessibilityLabel("Recording progress")
            .accessibilityValue("\(model.remaining) seconds remaining")
    }
    private func icon(_ symbol: String) -> some View {
        Image(systemName: symbol).font(.system(size: 44)).foregroundStyle(Color.accentColor).accessibilityHidden(true)
    }
    private func primary(_ title: String, symbol: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Group { if let symbol { Label(title, systemImage: symbol) } else { Text(title) } }
                .frame(maxWidth: .infinity, minHeight: 44)
        }.buttonStyle(.borderedProminent).controlSize(.large)
    }
}
