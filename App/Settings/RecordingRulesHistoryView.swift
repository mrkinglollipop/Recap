import SwiftUI

/// History as a card under the routines: the last firing, opening the full list.
struct RoutinesHistoryLink: View {
    @ObservedObject var log: RuleFiringLog = .shared
    var calendar = Calendar.current
    var body: some View {
        if let latest = log.entries.first {
            NavigationLink {
                RecordingRulesHistoryView(log: log)
            } label: {
                HStack(spacing: 12) {
                    RuleFiringTile(symbol: "clock.arrow.circlepath", tint: .gray)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("History").foregroundStyle(.primary)
                        Text("\(latest.what) \(RuleFiringDay.clock(latest.time, calendar: calendar))").font(.subheadline).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary).accessibilityHidden(true)
                }
                .frame(minHeight: 44)
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(Color.recapGroupedCard, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("recordingRules.history")
        }
    }
}

/// RUL-D: the last 200 firings by day, newest first: what happened, why (the trigger in words), and when.
struct RecordingRulesHistoryView: View {
    @ObservedObject var log: RuleFiringLog
    var now = Date()
    var calendar = Calendar.current
    @State private var confirmingDelete = false
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        List { RecapRows {
            ForEach(RuleFiringDay.groups(log.entries, now: now, calendar: calendar)) { day in
                Section(day.title) {
                    ForEach(day.entries) { entry in row(entry) }
                }
            }
            if log.entries.isEmpty {
                ContentUnavailableView("No history", systemImage: "clock.arrow.circlepath", description: Text("Routines that run show up here."))
                    .listRowBackground(Color.clear)
            } else {
                Section {
                    Button("Delete All", role: .destructive) { confirmingDelete = true }
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .accessibilityIdentifier("recordingRules.history.deleteAll")
                }
            }
        } }.recapGroupedList()
        .navigationTitle("History").navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Delete all history?", isPresented: $confirmingDelete, titleVisibility: .visible) {
            Button("Delete All", role: .destructive) { log.deleteAll() }
        }
    }

    private func row(_ entry: RuleFiring) -> some View {
        let time = RuleFiringDay.clock(entry.time, calendar: calendar)
        let words = VStack(alignment: .leading, spacing: 2) {
            Text(entry.what)
            Text(entry.why).font(.subheadline).foregroundStyle(.secondary)
        }
        let clock = Text(time).font(.subheadline).monospacedDigit().foregroundStyle(.secondary)
        return Group {
            if typeSize.isAccessibilitySize {
                // Large text: the time drops under the words rather than squeezing them into slivers.
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .top, spacing: 12) { RuleFiringTile(symbol: entry.kind.symbol, tint: entry.kind.tint); words }
                    clock
                }.frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack(spacing: 12) {
                    RuleFiringTile(symbol: entry.kind.symbol, tint: entry.kind.tint)
                    words
                    Spacer(minLength: 8)
                    clock
                }
            }
        }
        .frame(minHeight: 44)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(entry.what), \(entry.why), \(time)")
    }
}

extension RuleFiring.Kind {
    var symbol: String {
        switch self {
        case .paused: "pause.circle"
        case .resumed, .recording: "record.circle"
        case .bookmarked: "bookmark.fill"
        case .keptPrivate: "lock.fill"
        case .skipped: "forward.fill"
        }
    }
    var tint: Color {
        switch self {
        case .paused, .bookmarked: .orange
        case .resumed, .recording: .red
        case .keptPrivate: .indigo
        case .skipped: .gray
        }
    }
}

/// A Shortcuts-style coloured tile, as the rules mocks draw them.
private struct RuleFiringTile: View {
    let symbol: String
    let tint: Color
    /// Grows with Dynamic Type, so the glyph always fits its tile.
    @ScaledMetric(relativeTo: .body) private var size: CGFloat = 28
    var body: some View {
        Image(systemName: symbol).font(.system(size: size * 0.55, weight: .semibold)).foregroundStyle(.white)
            .frame(width: size, height: size).background(tint, in: RoundedRectangle(cornerRadius: size * 0.27))
            .accessibilityHidden(true)
    }
}
