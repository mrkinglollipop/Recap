import SwiftUI

/// Week look-back: the week a day belongs to, opened from the day page's "This Week" row. The title with ‹ › to step
/// weeks, the week's counts, then (a finished week only) the Monday summary and its top themes, then one row per
/// recording day with up to two of its key details; a day opens its page.
/// It reads what is stored and asks for nothing: the week still running shows its days only.
struct WeekPageView: View {
    /// The week shown first; ‹ › move from it.
    let initialKey: String
    let load: (String) async -> WeekPageContent?
    /// The week of the newest recording day reachable (‹ › never step past it) and of the oldest.
    let newestWeek: String?
    let oldestWeek: String?
    let timeZone: TimeZone
    let openDay: (String) -> Void
    @State private var key: String = ""
    @State private var content: WeekPageContent?
    @State private var themesExpanded = false
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header
                if let content, content.key == key {
                    page(content)
                } else {
                    ProgressView().frame(maxWidth: .infinity).padding(.top, RecapSpacing.pageSection)
                }
            }
            .padding(.horizontal, RecapSpacing.page).padding(.top, RecapSpacing.medium).padding(.bottom, RecapSpacing.pageSection)
        }
        .background(Color(uiColor: .recapBackground))
        .navigationTitle(content?.title ?? "Week")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(removing: .title)
        .onAppear { if key.isEmpty { key = initialKey } }
        .task(id: key) {
            guard !key.isEmpty else { return }
            themesExpanded = false
            let loaded = await load(key)
            guard !Task.isCancelled else { return }
            content = loaded
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: RecapSpacing.medium) {
            VStack(alignment: .leading, spacing: 1) {
                Text(content?.key == key ? content?.title ?? " " : " ").font(.title.bold())
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                if let content, content.key == key {
                    Text(content.range).font(.subheadline).foregroundStyle(.recapQuiet)
                }
            }
            .frame(maxWidth: .infinity, minHeight: RecapStyle.minimumTapTarget, alignment: .leading)
            HStack(spacing: 0) {
                step(previous: true)
                step(previous: false)
            }
            .glassEffect(.regular.interactive(), in: .capsule)
        }
    }

    private func destination(previous: Bool) -> String? {
        guard let next = WeekPage.week(key, offset: previous ? -1 : 1, timeZone: timeZone) else { return nil }
        if previous { return oldestWeek.map { next >= $0 ? next : nil } ?? nil }
        return newestWeek.map { next <= $0 ? next : nil } ?? nil
    }

    private func step(previous: Bool) -> some View {
        let target = destination(previous: previous)
        let name = previous ? "Previous week" : "Next week"
        return Button { if let target { key = target } } label: {
            Image(systemName: previous ? "chevron.left" : "chevron.right")
                .font(.title3.weight(.semibold))
                .frame(minWidth: RecapStyle.minimumTapTarget, minHeight: RecapStyle.minimumTapTarget)
                .contentShape(.rect)
        }
        .buttonStyle(.plain).disabled(target == nil)
        .foregroundStyle(target == nil ? Color.recapQuiet : Color.primary)
        .accessibilityLabel(name)
        .accessibilityIdentifier(previous ? "week.previous" : "week.next")
    }

    @ViewBuilder private func page(_ content: WeekPageContent) -> some View {
        // P11: at accessibility sizes the two counts stack, so neither breaks a word to stay side by side.
        let counts = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6)) : AnyLayout(HStackLayout(spacing: 14))
        counts {
            Label { Text(content.conversations == 1 ? "1 conversation" : "\(content.conversations) conversations").monospacedDigit() }
                icon: { Image(systemName: "bubble.left").imageScale(.small) }
            if content.people > 0 {
                Label { Text(content.people == 1 ? "1 person" : "\(content.people) people").monospacedDigit() }
                    icon: { Image(systemName: "person.2").imageScale(.small) }
            }
        }
        .labelStyle(.titleAndIcon)
        .font(.subheadline).foregroundStyle(.recapQuiet)
        .padding(.top, 14)
        .accessibilityElement(children: .combine)

        if let summary = content.summary {
            Text(summary).font(.body).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 18)
        } else if !content.isOver, !content.days.isEmpty {
            Text("The week’s summary is written Monday.").font(.subheadline).foregroundStyle(.recapQuiet)
                .padding(.top, 18)
        }

        if !content.themes.isEmpty { themes(content.themes).padding(.top, RecapSpacing.pageSection) }

        if content.days.isEmpty {
            Text("No conversations this week.").font(.subheadline).foregroundStyle(.recapQuiet)
                .padding(.top, RecapSpacing.pageSection)
        } else {
            days(content.days).padding(.top, RecapSpacing.pageSection)
        }
    }

    private func themes(_ themes: [WeekPageContent.Theme]) -> some View {
        let shown = themesExpanded ? themes : Array(themes.prefix(WeekPage.themesShown))
        return VStack(alignment: .leading, spacing: RecapSpacing.headerToContent) {
            RecapSectionHeader("Themes", count: themes.count > 1 ? themes.count : nil)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(shown.enumerated()), id: \.offset) { index, theme in
                    if index > 0 { Divider().padding(.leading, RecapSpacing.large) }
                    themeRow(theme)
                }
                if themes.count > WeekPage.themesShown {
                    Divider().padding(.leading, RecapSpacing.large)
                    RecapShowAllButton(title: themesExpanded ? "Show less" : "Show all \(themes.count)", section: "Themes") {
                        withAnimation(.snappy) { themesExpanded.toggle() }
                    }.padding(.horizontal, RecapSpacing.large)
                }
            }
            .background(RoundedRectangle(cornerRadius: RecapStyle.cornerRadius, style: .continuous).fill(RecapSurface.plain.color))
        }
    }

    @ViewBuilder private func themeRow(_ theme: WeekPageContent.Theme) -> some View {
        let label = VStack(alignment: .leading, spacing: 2) {
            Text(theme.text).font(.callout).fixedSize(horizontal: false, vertical: true)
            if !theme.detail.isEmpty { Text(theme.detail).font(.footnote).foregroundStyle(.recapQuiet) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, RecapSpacing.large).padding(.trailing, RecapSpacing.small).padding(.vertical, RecapSpacing.medium)
        .contentShape(Rectangle())
        if let day = theme.day {
            Button { openDay(day) } label: { label }.buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityHint("Opens the day")
        } else {
            label.accessibilityElement(children: .combine)
        }
    }

    private func days(_ days: [WeekPageContent.Day]) -> some View {
        VStack(alignment: .leading, spacing: RecapSpacing.headerToContent) {
            RecapSectionHeader("Days", count: days.count > 1 ? days.count : nil)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(days.enumerated()), id: \.element.key) { index, day in
                    if index > 0 { Divider().padding(.leading, RecapSpacing.large) }
                    dayRow(day)
                }
            }
            .background(RoundedRectangle(cornerRadius: RecapStyle.cornerRadius, style: .continuous).fill(RecapSurface.plain.color))
        }
    }

    private func dayRow(_ day: WeekPageContent.Day) -> some View {
        Button { openDay(day.key) } label: {
            VStack(alignment: .leading, spacing: RecapSpacing.xSmall) {
                HStack(alignment: .firstTextBaseline, spacing: RecapSpacing.small) {
                    Text("\(Text(day.name).fontWeight(.semibold))  \(Text(day.date).foregroundStyle(.recapQuiet))")
                        .font(.callout)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text("\(day.conversations)").font(.footnote).monospacedDigit().foregroundStyle(.recapQuiet)
                    Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                }
                ForEach(Array(day.details.enumerated()), id: \.offset) { _, detail in
                    Text(detail).font(.subheadline).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.leading, RecapSpacing.large).padding(.trailing, RecapSpacing.medium).padding(.vertical, RecapSpacing.medium)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel([day.name, day.date, day.conversations == 1 ? "1 conversation" : "\(day.conversations) conversations"]
            .joined(separator: ", ") + (day.details.isEmpty ? "" : ". " + day.details.joined(separator: ". ")))
        .accessibilityHint("Opens the day")
        .accessibilityIdentifier("week.day.\(day.key)")
    }
}

/// The day page's way into its week: one row styled like the folded sections ("THIS WEEK   Nov 23 – 29 ›").
struct DayWeekRow: View {
    let title: String
    let range: String
    let open: () -> Void
    var body: some View {
        Button(action: open) {
            RecapSectionHeader(title) {
                Text(range).font(.footnote).monospacedDigit().foregroundStyle(.recapQuiet)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity, minHeight: RecapStyle.minimumTapTarget, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title), \(range)")
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Opens the week")
        .accessibilityIdentifier("day.week")
    }
}

/// Week look-back: Back from the week returns to the day it was opened from, folded and unfolded alike.
struct WeekReturnControl: ViewModifier {
    let back: () -> Void
    func body(content: Content) -> some View {
        content.navigationBarBackButtonHidden(true)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(action: back) {
                        Label("Back to the day", systemImage: "chevron.backward")
                    }.accessibilityIdentifier("week.back")
                }
            }
    }
}
