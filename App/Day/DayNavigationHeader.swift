import SwiftUI
import UIKit

struct DayNavigationControls {
    let day: String
    let index: DayNavigation
    let select: (String) -> Void
}

/// Home refinement 1.10: a leading title ("Yesterday ⌄") with the date under it, which opens the day picker, and ‹ › as one
/// glass capsule at the trailing edge, centred on the title's first line. No calendar glyph: the ⌄ already says "pick a day".
struct DayNavigationHeader: View {
    let title: String
    /// "Wednesday, Nov 18" under a relative title; empty when the title is the date.
    var date = ""
    let navigation: DayNavigationControls
    @State private var choosingDate = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .title) private var titleLine: CGFloat = 34

    var body: some View {
        HStack(alignment: .top, spacing: RecapSpacing.medium) {
            Button { choosingDate = true } label: {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(alignment: .firstTextBaseline, spacing: RecapSpacing.xSmall + 2) {
                        Text(visibleTitle).font(typeSize.isAccessibilitySize ? .headline.bold() : .title.bold())
                            .fixedSize(horizontal: false, vertical: true)
                        Image(systemName: "chevron.down").font(.footnote.weight(.semibold)).foregroundStyle(.recapQuiet)
                    }
                    if !date.isEmpty, !typeSize.isAccessibilitySize {
                        Text(date).font(.subheadline).foregroundStyle(.recapQuiet)
                    }
                }.frame(maxWidth: .infinity, minHeight: RecapStyle.minimumTapTarget, alignment: .leading)
                    .contentShape(.rect)
            }.buttonStyle(.plain)
                .accessibilityLabel(navigation.index.spokenDate(navigation.day))
                .accessibilityHint("Choose a recording day")
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("day.date")
            HStack(spacing: 0) {
                step(previous: true)
                step(previous: false)
            }
            .glassEffect(.regular.interactive(), in: .capsule)
            .alignmentGuide(.top) { $0.height > titleLine ? ($0.height - titleLine) / 2 : 0 }
        }
        .sheet(isPresented: $choosingDate) {
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: RecapSpacing.large) {
                        Text("Dots mark days with recordings.").font(.callout).foregroundStyle(.recapQuiet)
                        RecordingDayCalendar(index: navigation.index, selected: navigation.day) { day in
                            choosingDate = false
                            navigation.select(day)
                        }.frame(minHeight: 380)
                    }.padding(RecapSpacing.large)
                }
                .navigationTitle("Choose a day").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Close", systemImage: "xmark", role: .close) { choosingDate = false } } }
            }
        }
    }
    // At accessibility sizes, a short date wraps at spaces instead of splitting a long word
    // like Yesterday. Keep the year visible when browsing older history.
    private var visibleTitle: String {
        guard typeSize.isAccessibilitySize,
              let date = RollupScopes.date(navigation.day, timeZone: navigation.index.timeZone) else { return title }
        let formatter = DateFormatter()
        formatter.timeZone = navigation.index.timeZone; formatter.locale = .current
        formatter.setLocalizedDateFormatFromTemplate("yMMMd")
        return formatter.string(from: date)
    }
    private func step(previous: Bool) -> some View {
        let destination = previous ? navigation.index.previous(navigation.day) : navigation.index.next(navigation.day)
        let name = previous ? "Previous day" : "Next day"
        return Button { if let destination { navigation.select(destination) } } label: {
            Image(systemName: previous ? "chevron.left" : "chevron.right")
                .font(.title3.weight(.semibold))
                .frame(minWidth: RecapStyle.minimumTapTarget, minHeight: RecapStyle.minimumTapTarget)
                .contentShape(.rect)
        }.buttonStyle(.plain).disabled(destination == nil)
            .foregroundStyle(destination == nil ? Color.recapQuiet : Color.primary)
            .accessibilityLabel(destination.map { name + ", " + navigation.index.spokenDate($0) } ?? name)
            .accessibilityIdentifier(previous ? "day.previous" : "day.next")
    }
}

/// Apple's calendar supplies month/year jumping and VoiceOver date navigation. Only recording days
/// are enabled; dots provide the same information visually. Selection immediately opens the day.
struct RecordingDayCalendar: UIViewRepresentable {
    let index: DayNavigation
    let selected: String
    let select: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> UICalendarView {
        let view = UICalendarView()
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = index.timeZone
        view.calendar = calendar; view.timeZone = index.timeZone
        view.delegate = context.coordinator
        view.selectionBehavior = UICalendarSelectionSingleDate(delegate: context.coordinator)
        if let date = RollupScopes.date(selected, timeZone: index.timeZone) {
            let components = calendar.dateComponents([.year, .month, .day], from: date)
            view.visibleDateComponents = components
            (view.selectionBehavior as? UICalendarSelectionSingleDate)?.setSelected(components, animated: false)
        }
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }
    func updateUIView(_ view: UICalendarView, context: Context) {
        let old = context.coordinator.parent.index
        context.coordinator.parent = self
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = index.timeZone
        view.calendar = calendar; view.timeZone = index.timeZone
        if old != index {
            let dates = Set(old.days + index.days).compactMap { RollupScopes.date($0, timeZone: index.timeZone) }
                .map { calendar.dateComponents([.year, .month, .day], from: $0) }
            view.reloadDecorations(forDateComponents: dates, animated: false)
        }
    }
    final class Coordinator: NSObject, UICalendarViewDelegate, UICalendarSelectionSingleDateDelegate {
        var parent: RecordingDayCalendar
        init(_ parent: RecordingDayCalendar) { self.parent = parent }
        private func key(_ components: DateComponents) -> String? {
            var calendar = Calendar(identifier: .gregorian); calendar.timeZone = parent.index.timeZone
            return calendar.date(from: components).map { DayLine.dayKey(for: $0, timeZone: parent.index.timeZone) }
        }
        func calendarView(_ calendarView: UICalendarView, decorationFor dateComponents: DateComponents) -> UICalendarView.Decoration? {
            guard let day = key(dateComponents), parent.index.days.contains(day) else { return nil }
            return .default(color: .label, size: .medium)
        }
        func dateSelection(_ selection: UICalendarSelectionSingleDate, canSelectDate dateComponents: DateComponents?) -> Bool {
            guard let dateComponents, let day = key(dateComponents) else { return false }
            return parent.index.days.contains(day)
        }
        func dateSelection(_ selection: UICalendarSelectionSingleDate, didSelectDate dateComponents: DateComponents?) {
            guard let dateComponents, let day = key(dateComponents), parent.index.days.contains(day) else { return }
            parent.select(day)
        }
    }
}
