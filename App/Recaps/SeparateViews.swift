import SwiftUI

/// SEP4: the parts Separate adds to the transcript help the owner find their place in a long conversation and
/// pick its cuts. They use Today's small-caps section label, tinted time capsules, quiet notes and a native menu.
struct SeparateLayout: Equatable {
    /// The rows the guide was worked out for (lines, or sentences where words are timed), in order.
    var rowIDs: [AnyHashable] = []
    var rowStarts: [Int64] = []
    var guide = SeparateCues.Guide()

    /// The guide only when it was worked out for exactly these rows.
    func guide(rowCount: Int) -> SeparateCues.Guide? { rowIDs.count == rowCount && !rowIDs.isEmpty ? guide : nil }

    struct JumpItem: Identifiable, Equatable {
        let id: String
        let title: String
        let detail: String
        let suggested: Bool
        let row: AnyHashable
    }
    /// Jump To: the places and calendar events in order, then the hours.
    var landmarks: [JumpItem] {
        var items: [(at: Int64, item: JumpItem)] = []
        for section in guide.sections where section.first < rowIDs.count {
            let at = rowStarts[section.first]
            items.append((at, JumpItem(id: "place.\(section.first)", title: section.name ?? "Start",
                                       detail: Self.clock(at), suggested: guide.suggested.contains(section.first), row: rowIDs[section.first])))
        }
        for event in guide.events {
            guard let row = rowStarts.firstIndex(where: { $0 >= event.start }) ?? (rowStarts.last.map { _ in rowStarts.count - 1 }) else { continue }
            items.append((event.start, JumpItem(id: "event.\(event.start).\(event.title)", title: event.title.isEmpty ? "Calendar event" : event.title,
                                                detail: Self.range(event.start, event.end), suggested: false, row: rowIDs[row])))
        }
        return items.sorted { $0.at < $1.at }.map(\.item)
    }
    var hours: [JumpItem] {
        guard let first = rowStarts.first, let last = rowStarts.last else { return [] }
        let calendar = Calendar.current
        guard var hour = calendar.dateInterval(of: .hour, for: Self.date(first))?.end else { return [] }
        var items: [JumpItem] = []
        while hour <= Self.date(last), items.count < 24 {
            let ms = Int64((hour.timeIntervalSince1970 * 1000).rounded())
            if let row = rowStarts.firstIndex(where: { $0 >= ms }) {
                items.append(JumpItem(id: "hour.\(ms)", title: Self.clock(ms), detail: "", suggested: false, row: rowIDs[row]))
            }
            hour = hour.addingTimeInterval(3600)
        }
        return items
    }

    static func date(_ ms: Int64) -> Date { Date(timeIntervalSince1970: Double(ms) / 1000) }
    static func clock(_ ms: Int64) -> String { date(ms).formatted(date: .omitted, time: .shortened) }
    static func range(_ start: Int64, _ end: Int64) -> String {
        guard end > start else { return clock(start) }
        return (date(start)..<date(end)).formatted(.interval.hour().minute())
    }
    /// What a landmark note reads.
    static func note(_ cue: SeparateCues.Cue) -> String {
        let time = clock(cue.at)
        switch cue.kind {
        case .arrived(let name): return "Arrived at \(name) · \(time)"
        case .left(let name): return "Left \(name) · \(time)"
        case .eventStarts(let title): return "\(title) · \(time)"
        case .eventEnds(let title): return "\(title) ended · \(time)"
        case .quiet(let minutes): return "\(minutes) min pause · \(time)"
        }
    }
}

/// The tinted capsule of the time pills, with scissors: makes the suggested cut. A 44 pt target around a 28 pt capsule.
struct SeparateCutHereButton: View {
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Label("Cut Here", systemImage: "scissors")
                .labelStyle(SeparateCutHereLabelStyle())
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, 10)
                .frame(minHeight: 28)
                .background(.fill.tertiary, in: .capsule)
                .frame(minHeight: RecapStyle.minimumTapTarget)
                .contentShape(.rect)
                .fixedSize()
        }.buttonStyle(.plain)
            .accessibilityHint("Starts the next conversation here")
            .accessibilityIdentifier("separate.cutHere")
    }
}

private struct SeparateCutHereLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: RecapSpacing.xSmall) { configuration.icon.font(.caption2.weight(.bold)); configuration.title.lineLimit(1) }
    }
}

/// A place's header, pinned while its rows scroll so the top always says where you are.
struct SeparatePlaceHeader: View {
    let name: String
    let range: String
    let cutHere: (() -> Void)?
    var body: some View {
        HStack(alignment: .center, spacing: RecapSpacing.small) {
            RecapSectionLabel(name).lineLimit(2)
            Text(range).font(.footnote).monospacedDigit().foregroundStyle(.recapQuiet).lineLimit(1)
            Spacer(minLength: 0)
            if let cutHere { SeparateCutHereButton(action: cutHere) }
        }
        .frame(minHeight: RecapStyle.minimumTapTarget)
        .padding(.horizontal, RecapSpacing.medium + RecapSpacing.page)
        .background(Color(uiColor: .recapBackground))
        .padding(.horizontal, -RecapSpacing.page)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("separate.place")
    }
}

/// A landmark between turns, quiet and centered as Messages shows a time.
struct SeparateNote: View {
    let text: String
    var body: some View {
        Text(text).font(.footnote).foregroundStyle(.recapQuiet).multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity)
            .padding(.vertical, RecapSpacing.small)
            .accessibilityIdentifier("separate.note")
    }
}

/// A suggested cut that is not at a place change (a calendar edge): the pill on its own row above the line.
struct SeparateSuggestedCut: View {
    let cutHere: () -> Void
    var body: some View {
        HStack(spacing: RecapSpacing.small) {
            Text("Suggested cut").font(.footnote).foregroundStyle(.recapQuiet)
            Spacer(minLength: 0)
            SeparateCutHereButton(action: cutHere)
        }
    }
}

/// Jump To in the top bar while separating: the places and events, then the hours. Suggested cuts are marked.
struct SeparateJumpMenu: View {
    let layout: SeparateLayout
    let jump: (AnyHashable) -> Void
    var body: some View {
        let landmarks = layout.landmarks, hours = layout.hours
        Menu {
            if !landmarks.isEmpty {
                Section {
                    ForEach(landmarks) { item in
                        Button { jump(item.row) } label: {
                            Text(item.title)
                            Text(item.suggested ? "\(item.detail) · Suggested cut" : item.detail)
                        }
                    }
                }
            }
            if !hours.isEmpty {
                Section {
                    ForEach(hours) { item in Button(item.title) { jump(item.row) } }
                }
            }
        } label: { Label("Jump To", systemImage: "list.bullet") }
            .disabled(landmarks.isEmpty && hours.isEmpty)
            .accessibilityIdentifier("separate.jump")
    }
}

/// Unfolded: the conversation as a short outline beside the transcript, in the beige card style of Coming up. Places
/// and their events, with the chosen cuts between them. Tapping a row jumps the transcript there.
struct SeparateOutline: View {
    let layout: SeparateLayout
    /// The chosen cuts' rows (indices into the layout's rows), sorted.
    let cutRows: [Int]
    let jump: (AnyHashable) -> Void

    private struct Entry: Identifiable {
        enum Kind { case place(String, String, [String]), cut(String), hour(String) }
        let id: String
        let kind: Kind
        let row: AnyHashable
    }
    private var entries: [Entry] {
        let guide = layout.guide, starts = layout.rowStarts
        var result: [(at: Int64, order: Int, entry: Entry)] = []
        if guide.sections.isEmpty {
            for item in layout.hours { result.append((0, 0, Entry(id: item.id, kind: .hour(item.title), row: item.row))) }
        }
        for section in guide.sections where section.last < starts.count {
            let start = starts[section.first], end = starts[section.last]
            let events = guide.events.filter { $0.start >= start && $0.start <= end }
                .map { "\($0.title.isEmpty ? "Calendar event" : $0.title) \(SeparateLayout.range($0.start, $0.end))" }
            result.append((start, 1, Entry(id: "place.\(section.first)", kind: .place(section.name ?? "Start", SeparateLayout.range(start, end), events),
                                          row: layout.rowIDs[section.first])))
        }
        for row in cutRows where row < starts.count {
            result.append((starts[row], 0, Entry(id: "cut.\(row)", kind: .cut(SeparateLayout.clock(starts[row])), row: layout.rowIDs[row])))
        }
        return result.sorted { ($0.at, $0.order) < ($1.at, $1.order) }.map(\.entry)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: RecapSpacing.small) {
                RecapSectionLabel("Jump To").padding(.horizontal, RecapSpacing.xSmall)
                VStack(alignment: .leading, spacing: 0) {
                    let entries = entries
                    ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                        if index > 0 { Divider().padding(.leading, RecapSpacing.medium) }
                        Button { jump(entry.row) } label: { row(entry) }.buttonStyle(.plain)
                    }
                }
                .background(Color(uiColor: .recapSecondaryBackground), in: .rect(cornerRadius: RecapStyle.cornerRadius))
                Text("Tap a place to jump there.").font(.footnote).foregroundStyle(.recapQuiet).padding(.horizontal, RecapSpacing.xSmall)
            }.padding(RecapSpacing.large)
        }
        .scrollIndicators(.hidden)
        .accessibilityIdentifier("separate.outline")
    }

    @ViewBuilder private func row(_ entry: Entry) -> some View {
        Group {
            switch entry.kind {
            case .place(let name, let range, let events):
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).font(.body.weight(.semibold)).foregroundStyle(.primary)
                    Text(range).font(.footnote).monospacedDigit().foregroundStyle(.recapQuiet)
                    ForEach(events, id: \.self) { Text($0).font(.footnote).foregroundStyle(.recapQuiet) }
                }
            case .cut(let time):
                Label("New conversation · \(time)", systemImage: "scissors").font(.footnote.weight(.semibold)).foregroundStyle(Color.accentColor)
            case .hour(let time):
                Text(time).font(.body).monospacedDigit().foregroundStyle(.primary)
            }
        }
        .frame(maxWidth: .infinity, minHeight: RecapStyle.minimumTapTarget, alignment: .leading)
        .padding(.horizontal, RecapSpacing.medium).padding(.vertical, RecapSpacing.small)
        .contentShape(.rect)
    }
}

/// Scrolls the transcript to a Jump To choice. A modifier so RecapView's own chain stays within the type checker.
struct SeparateJumpScroll: ViewModifier {
    let request: SeparateJumpRequest?
    let proxy: ScrollViewProxy
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        content.onChange(of: request) { _, request in
            guard let request else { return }
            // Below the pinned place header, so the line it jumps to is not under it.
            let anchor = UnitPoint(x: 0.5, y: 0.12)
            if reduceMotion { proxy.scrollTo(request.row, anchor: anchor) }
            else { withAnimation { proxy.scrollTo(request.row, anchor: anchor) } }
        }
    }
}

/// One Jump To choice; the number makes choosing the same place twice scroll again.
struct SeparateJumpRequest: Equatable {
    let row: AnyHashable
    let number: Int
}

/// The landmarks that fall after a row, drawn under it.
struct SeparateNotesBelow: ViewModifier {
    let notes: [SeparateCues.Cue]
    @ViewBuilder func body(content: Content) -> some View {
        if notes.isEmpty { content } else {
            VStack(spacing: 0) {
                content
                ForEach(notes) { SeparateNote(text: SeparateLayout.note($0)) }
            }
        }
    }
}
