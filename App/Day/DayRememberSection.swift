import SwiftUI

/// TTR1: "Things to Remember" on the day page, under the day's paragraph. Small things settled or changed in passing,
/// each with who, and the shared play chip carrying when it was said. Long-press removes one. The first few show
/// (home refinement D5: three), then "Show all N" expands the list in place and "Show less" folds it back.
/// TRV2: the same list, titled "Also noted", holds hidden recordings' details.
struct DayRememberSection: View {
    let items: [DayPageContent.Remembered]
    var title = "Things to Remember"
    /// When set, only this many lines show until the owner taps Show all; nil shows every line.
    var collapsedCount: Int? = nil
    let playing: RollupStore.Anchor?
    let toggle: (DayPageContent.Line) -> Void
    /// nil (the sample page) offers no Remove.
    var remove: ((DayPageContent.Line) -> Void)? = nil
    /// Commitments on Today: "Done" (it is handled, not wrong); everywhere else "Remove". Either hides the line from Today
    /// only; its recap keeps it.
    var removeTitle = "Remove"
    /// TRV1: brings a hidden-source line's whole conversation back into Recaps (with Undo); nil offers nothing.
    var showInRecaps: ((DayPageContent.Line) -> Void)? = nil
    /// Today's glance: when set, the section is one row with its count until the owner opens it.
    var open: Binding<Bool>? = nil
    /// "Before you see them": opens the conversation a Coming up event's last-talk line came from; nil shows the line without a tap.
    var openLastTalk: ((Int64) -> Void)? = nil
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .callout) private var firstLine: CGFloat = 21
    @State private var expanded = false

    /// The lines on screen: all of them, or the first `collapsedCount` until Show all.
    private var visible: [DayPageContent.Remembered] {
        guard let collapsedCount else { return items }
        return Array(items.prefix(DaySectionCap.shown(items.count, cap: collapsedCount, expanded: expanded)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: RecapSpacing.headerToContent) {
            if let open {
                DayFoldHeader(title: title, count: items.count, open: open)
            } else {
                RecapSectionHeader(title, count: items.count > 1 ? items.count : nil)
            }
            if open?.wrappedValue ?? true { list }
        }
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(visible.enumerated()), id: \.offset) { index, item in
                if index > 0 { Divider().padding(.leading, RecapSpacing.large) }
                row(item)
            }
            if visible.count < items.count {
                Divider().padding(.leading, RecapSpacing.large)
                RecapShowAllButton(title: "Show all \(items.count)", section: title) { withAnimation(.snappy) { expanded = true } }
                    .padding(.horizontal, RecapSpacing.large)
            } else if expanded, let collapsedCount, items.count > collapsedCount {
                // Show all opens the list in place; Show less folds it back to the first few.
                Divider().padding(.leading, RecapSpacing.large)
                RecapShowAllButton(title: "Show less", section: title) { withAnimation(.snappy) { expanded = false } }
                    .padding(.horizontal, RecapSpacing.large)
            }
        }
        .background(RoundedRectangle(cornerRadius: RecapStyle.cornerRadius, style: .continuous).fill(RecapSurface.plain.color))
    }

    /// One quiet line under a Coming up event: who and when, then what was said. Tapping opens that conversation.
    @ViewBuilder private func lastTalk(_ talk: DayPageContent.LastTalk) -> some View {
        let line = Text("\(talk.name) · \(talk.when)  ").foregroundStyle(.recapQuiet) + Text(talk.text)
        if let openLastTalk {
            Button { openLastTalk(talk.conversationID) } label: {
                line.font(.footnote).multilineTextAlignment(.leading).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
            .padding(.top, 2)
            .accessibilityLabel("Last talk with \(talk.name), \(talk.when): \(talk.text)")
            .accessibilityHint("Opens that conversation")
            .accessibilityIdentifier("day.lastTalk.\(talk.conversationID)")
        } else {
            line.font(.footnote).lineLimit(2).padding(.top, 2)
        }
    }

    private func row(_ item: DayPageContent.Remembered) -> some View {
        let isPlaying = item.line.moment != nil && item.line.moment == playing
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: RecapSpacing.xSmall))
            : AnyLayout(HStackLayout(alignment: .top, spacing: RecapSpacing.medium))
        return layout {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.line.text).font(.callout).fixedSize(horizontal: false, vertical: true)
                if let person = item.person { Text(person).font(.footnote).foregroundStyle(.recapQuiet) }
                if let talk = item.lastTalk { lastTalk(talk) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            .accessibilityActions {
                if let showInRecaps, case .hiddenItem? = item.line.cited?.proof { Button("Show in Recaps") { showInRecaps(item.line) } }
                if let remove { Button(removeTitle) { remove(item.line) } }
            }
            if item.line.moment != nil {
                Button { toggle(item.line) } label: { TimeChip(DayPageElement.chipTime(item.line), playing: isPlaying) }
                    .buttonStyle(.plain)
                    .alignmentGuide(.top) { $0.height > firstLine ? ($0.height - firstLine) / 2 : 0 }
                    .accessibilityLabel(isPlaying ? DayPageElement.pauseLabel : DayPageElement.playLabel(item.line))
            }
        }
        .padding(.leading, RecapSpacing.large).padding(.trailing, RecapSpacing.small).padding(.vertical, RecapSpacing.medium)
        .contentShape(Rectangle())
        .contextMenu {
            if let showInRecaps, case .hiddenItem? = item.line.cited?.proof {
                Button { showInRecaps(item.line) } label: { Label("Show in Recaps", systemImage: "eye") }
            }
            if let remove {
                if removeTitle == "Remove" {
                    Button(role: .destructive) { remove(item.line) } label: { Label("Remove", systemImage: "minus.circle") }
                } else {
                    Button { remove(item.line) } label: { Label(removeTitle, systemImage: "checkmark.circle") }
                }
            }
        }
    }
}

/// Today's glance: a section folded to one row that opens in place. The row always shows the item count.
struct DayFoldHeader: View {
    let title: String
    let count: Int
    @Binding var open: Bool

    var body: some View {
        Button { withAnimation(.snappy) { open.toggle() } } label: {
            RecapSectionHeader(title, count: count) {
                Image(systemName: open ? "chevron.down" : "chevron.right").font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary).accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity, minHeight: RecapStyle.minimumTapTarget, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(count == 1 ? "1 line" : "\(count) lines")
        .accessibilityAddTraits([.isHeader, .isButton])
        .accessibilityHint(open ? "Folds it" : "Shows it")
        .accessibilityIdentifier("day.fold.\(title)")
    }
}
