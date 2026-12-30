import SwiftUI

struct AskActivityLine: View {
    let steps: [AskActivity.Step]
    let running: Bool
    let phrase: String
    let cost: String?
    /// Supplied only by a caller receiving text deltas; completed HTTP rounds are not streaming.
    var isStreaming = false
    var iconPhase: AskIconPhase { isStreaming ? .streaming : .thinking }
    @State private var expanded = false
    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(steps.indices, id: \.self) { index in Text(steps[index].label).frame(maxWidth: .infinity, alignment: .leading) }
                if running { Text(phrase).frame(maxWidth: .infinity, alignment: .leading) }
            }.padding(.top, 8)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if running { AskMark(phase: iconPhase) }
                    Text(AskActivity.summary(steps).isEmpty ? phrase : AskActivity.summary(steps)).fixedSize(horizontal: false, vertical: true).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                }
                if let cost { Text(cost).monospacedDigit().accessibilityLabel("Cost so far \(cost)") }
            }
        }.font(.footnote).foregroundStyle(.recapQuiet)
            .accessibilityIdentifier(running ? "ask.progress" : "ask.activity")
    }
}
