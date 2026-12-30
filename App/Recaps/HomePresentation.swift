import SwiftUI

extension RecapConversation {
    var homeMeta: String { homeMeta(mainPlace: nil) }
    /// Time, length, place, import and pendant mark. The place is left out when it is the day's main place (the day
    /// page names it), so a one-place day does not repeat "Home" on every row.
    func homeMeta(mainPlace: String?) -> String {
        let parts = (estimated ? ["Text"] : [timeRangeLabel, homeLength]) + metaTail(mainPlace: mainPlace)
        return parts.joined(separator: " · ")
    }
    /// TDY1: an ongoing conversation shows its start time and duration so far. The duration uses the day's
    /// `countedMinutes`, so the row and the day page agree.
    func ongoingMeta(mainPlace: String?) -> String {
        (["Since " + timeLabel, homeLength + " so far"] + metaTail(mainPlace: mainPlace)).joined(separator: " · ")
    }
    /// The minutes this card adds to its day's total: a folded ongoing talk counts each part, as `DayLine.counts` does.
    var countedMinutes: Int {
        guard !ongoingParts.isEmpty else { return DayLine.minutes(startMilliseconds: startMilliseconds, endMilliseconds: endMilliseconds) }
        return ongoingParts.reduce(0) { $0 + DayLine.minutes(startMilliseconds: $1.start, endMilliseconds: $1.end) }
    }
    /// TRV1: a recording under a minute reads "<1 min", not "0 min".
    private var homeLength: String {
        length < 60 ? "<1" + DayLine.unitSpace + "min" : DayLine.length(minutes: countedMinutes)
    }
    private func metaTail(mainPlace: String?) -> [String] {
        var parts: [String] = []
        if let placeName, let shown = HomeDayPlace.normalized(placeName), shown != mainPlace.flatMap(HomeDayPlace.normalized) {
            parts.append(placeName.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if importID != nil { parts.append(importLabel) }
        if markedOnPendant { parts.append("Marked on pendant") }
        return parts
    }
}

/// The place a day mostly happened at: the named place with the most conversations (then the most minutes, then the
/// earliest). Rows leave it out of their meta line; a row at any other place still names it.
enum HomeDayPlace {
    static func normalized(_ name: String) -> String? {
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return value.isEmpty ? nil : value
    }
    static func main(of conversations: [RecapConversation]) -> String? {
        struct Tally { var name: String; var count = 0; var minutes = 0; var first: Int64 }
        var tally: [String: Tally] = [:]
        for card in conversations where !card.isAmbient {
            guard let name = card.placeName, let key = normalized(name) else { continue }
            var entry = tally[key] ?? Tally(name: name.trimmingCharacters(in: .whitespacesAndNewlines), first: card.startMilliseconds)
            entry.count += 1
            entry.minutes += card.countedMinutes
            entry.first = min(entry.first, card.startMilliseconds)
            tally[key] = entry
        }
        let best = tally.values.max { left, right in
            if left.count != right.count { return left.count < right.count }
            if left.minutes != right.minutes { return left.minutes < right.minutes }
            return left.first > right.first
        }
        return best?.name
    }
}

/// Conversations bucketed once when the library reloads, rather than regrouped by every view render.
struct RecapDayGroup: Identifiable {
    let id: Date
    let conversations: [RecapConversation]
    /// The day's main place, worked out over the whole day, so a filtered list (Bookmarked) keeps the same rule.
    let mainPlace: String?

    init(id: Date, conversations: [RecapConversation], mainPlace: String? = nil) {
        self.id = id
        self.conversations = conversations
        self.mainPlace = mainPlace
    }

    static func make(_ conversations: [RecapConversation], calendar: Calendar = .current) -> [Self] {
        Dictionary(grouping: conversations) { calendar.startOfDay(for: $0.start) }
            .map { day, conversations in
                Self(id: day, conversations: conversations.sorted {
                    $0.start == $1.start ? $0.id < $1.id : $0.start > $1.start
                }, mainPlace: HomeDayPlace.main(of: conversations))
            }
            .sorted { $0.id > $1.id }
    }
}

/// One day's header in the Home list: "Yesterday" with "Wednesday, Nov 18", or "Monday" with "Nov 17" for an older day.
/// The year shows only for a day outside the current year. No counts: the day page's stat line holds the totals.
struct HomeDayHeading: Equatable {
    static func days(conversations: [RecapConversation], now: Date = .now, includesToday: Bool = true, calendar: Calendar = .current) -> [Date] {
        let today = calendar.startOfDay(for: now)
        let recorded = Set(conversations.map { calendar.startOfDay(for: $0.start) })
        guard includesToday else { return recorded.sorted(by: >) }
        return [today] + recorded.filter { $0 != today }.sorted(by: >)
    }

    /// "Today", "Yesterday" or the weekday.
    let title: String
    /// "Thursday, Nov 19" beside a relative title; "Nov 17" beside a weekday.
    let date: String

    init(day: Date, now: Date = .now, calendar: Calendar = .current, locale: Locale = .current) {
        if let relative = ConversationGrouping.relativeDay(day, now: now, calendar: calendar) {
            title = relative
            date = ConversationGrouping.dayDate(day, now: now, calendar: calendar, locale: locale, weekday: true)
        } else {
            title = ConversationGrouping.weekday(day, calendar: calendar, locale: locale)
            date = ConversationGrouping.dayDate(day, now: now, calendar: calendar, locale: locale, weekday: false)
        }
    }
}

/// The day header's look: the day name (title 3, bold) and its date in grey on one line, and a chevron when it opens
/// the day's page. The day shown beside the list is tinted. When the date does not fit beside the name (large text,
/// a narrow column), it goes under it instead of truncating. Colors are concrete, not hierarchical: an inset-grouped
/// header lowers the hierarchy, and `.primary` there drew grey.
struct HomeDayHeaderLabel: View {
    let heading: HomeDayHeading
    let opens: Bool
    let shown: Bool
    var body: some View {
        HStack(spacing: RecapSpacing.small) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: RecapSpacing.small) { title; date }
                VStack(alignment: .leading, spacing: 2) {
                    title.fixedSize(horizontal: false, vertical: true)
                    date.fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            if opens {
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                    .foregroundStyle(shown ? Color.accentColor : Color.recapQuiet).accessibilityHidden(true)
            }
        }
        .textCase(nil)
        .frame(maxWidth: .infinity, minHeight: RecapStyle.minimumTapTarget, alignment: .leading)
        .contentShape(.rect)
    }
    private var title: some View {
        Text(heading.title).font(.title3.weight(.bold)).foregroundStyle(shown ? Color.accentColor : Color.primary)
    }
    private var date: some View {
        Text(heading.date).font(.subheadline).foregroundStyle(Color.recapQuiet)
    }
}

struct HomeStatusNotice: Equatable {
    enum Destination { case pendant, settings }
    enum Kind { case task, pendant, processing, account }
    let kind: Kind
    let text: String
    var destination: Destination { kind == .pendant ? .pendant : .settings }
    func keyGuidanceBesidePairing(_ processing: String?) -> Self? {
        guard kind == .pendant, let processing, HomeStatusWording.isMissingKeyGuidance(processing) else { return nil }
        return Self(kind: .processing, text: processing)
    }
    static func choose(task: String?, pendant: String?, processing: String?, account: String?) -> Self? {
        for (kind, text) in [(Kind.task, task), (.pendant, pendant), (.processing, processing), (.account, account)] {
            if let text, !text.isEmpty { return Self(kind: kind, text: text) }
        }
        return nil
    }
    /// HDR1: the pendant button carries paused, disconnected, warning and low battery (its sheet says why and
    /// how to fix it). Only "Pair your pendant" stays a row: with no pendant there is no state to draw.
    static func pendant(paired: Bool) -> String? {
        paired ? nil : "Pair your pendant to start recording"
    }
}


/// HOM3: inset warning rows above the days (pairing, processing or account). Transcription is not a notice:
/// its progress shows in the conversation's own row, or in the queued-audio row at the top of Today.
struct HomeStatusRow: View {
    let notice: HomeStatusNotice?
    var identifier = "recaps.status"
    let openPendant: () -> Void
    let openSettings: () -> Void
    var body: some View {
        if let notice {
            Button(action: notice.destination == .pendant ? openPendant : openSettings) {
                HStack(spacing: RecapSpacing.medium) {
                    Image(systemName: notice.kind == .account ? "icloud.slash" : "exclamationmark.triangle.fill")
                        .foregroundStyle(notice.kind == .account ? Color.secondary : Color.yellow)
                        .font(.body).accessibilityHidden(true)
                    Text(notice.text).font(.subheadline).foregroundStyle(.primary)
                        .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    HomeChevron()
                }
                .frame(maxWidth: .infinity, minHeight: RecapStyle.minimumTapTarget, alignment: .leading)
                .contentShape(.rect)
            }.buttonStyle(.plain)
                .accessibilityElement(children: .ignore)
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel(notice.text)
                .accessibilityHint(notice.destination == .pendant ? "Opens Pendant" : "Opens Settings")
                .accessibilityIdentifier(identifier)
                .accessibilityAction { notice.destination == .pendant ? openPendant() : openSettings() }
        }
    }
}

/// Empty Home: the direct route to the existing Imports screen, for someone without a pendant.
struct HomeEmptyImportRow: View {
    let open: () -> Void
    var body: some View {
        Button(action: open) {
            HStack(spacing: RecapSpacing.medium) {
                Image(systemName: "square.and.arrow.down")
                    .foregroundStyle(Color.accentColor).accessibilityHidden(true)
                Text(HomeEmptyStart.importTitle).foregroundStyle(Color.accentColor)
                    .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                HomeChevron()
            }
            .frame(maxWidth: .infinity, minHeight: RecapStyle.minimumTapTarget, alignment: .leading)
            .contentShape(.rect)
        }.buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(HomeEmptyStart.importTitle)
            .accessibilityHint("Opens Imports")
            .accessibilityIdentifier(HomeEmptyStart.importIdentifier)
            .accessibilityAction { open() }
    }
}

/// Empty Home: the one line on what recaps need, with the link that opens AI Settings, while neither Apple's model nor a key can write one.
struct HomeEmptyRecapHelp: View {
    let openSettings: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: RecapSpacing.medium) {
            Text(HomeEmptyStart.recapHelp).font(.footnote).foregroundStyle(.recapQuiet)
                .fixedSize(horizontal: false, vertical: true)
            Button(action: openSettings) {
                HStack(spacing: RecapSpacing.small) {
                    Image(systemName: "gearshape").accessibilityHidden(true)
                    Text(HomeEmptyStart.aiSettings)
                    Spacer(minLength: 0)
                }
                .font(.callout)
                .frame(maxWidth: .infinity, minHeight: RecapStyle.minimumTapTarget, alignment: .leading)
                .contentShape(.rect)
            }.buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
                .accessibilityIdentifier(HomeEmptyStart.aiSettingsIdentifier)
        }
    }
}

/// The items of Home's ⋯ menu, in order: Select, Day Summaries, Hidden (with its count), Import, Settings.
/// Its own view so a render test can show the entry points; offscreen hosting cannot open a Menu.
struct HomeMoreMenuItems: View {
    /// Nil when there is no Collections model to select into.
    let select: (() -> Void)?
    var canSelect = true
    /// Nil when there is no day page.
    let daySummaries: (() -> Void)?
    let hiddenCount: Int
    let hidden: () -> Void
    /// Settings redo, part 2 (decision 2): Imports left Settings for this menu. Nil hides it (sample data).
    var imports: (() -> Void)? = nil
    let settings: () -> Void
    var body: some View {
        if let select {
            Button(action: select) { Label("Select", systemImage: "checkmark.circle") }
                .disabled(!canSelect).accessibilityIdentifier("recaps.select")
        }
        if let daySummaries {
            Button(action: daySummaries) { Label("Day Summaries", systemImage: "calendar") }
                .accessibilityIdentifier("recaps.days")
        }
        // HDR1: Hidden moved here from Home's Library rows. In a menu the second text is the item's subtitle.
        Button(action: hidden) {
            Label("Hidden", systemImage: "eye.slash")
            Text("\(hiddenCount)")
        }
            .accessibilityIdentifier("recaps.hidden")
        if let imports {
            Button(action: imports) { Label("Import Recording or Transcript…", systemImage: "square.and.arrow.down") }
                .accessibilityIdentifier("recaps.imports")
        }
        Button(action: settings) { Label("Settings", systemImage: "gearshape") }
            .accessibilityIdentifier("recaps.settings")
    }
}

struct HomeChevron: View {
    var selected = false
    var body: some View {
        Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
            .foregroundStyle(AnyShapeStyle(.tertiary)).accessibilityHidden(true)
    }
}

/// A Library row: symbol, label (and an optional second line), count and chevron. At accessibility sizes the
/// symbol, count and chevron share the top line and the label wraps below, as Settings does.
struct HomeLibraryRow: View {
    let title: String
    let systemImage: String
    var subtitle: String? = nil
    var count: Int? = nil
    var selected = false
    @Environment(\.dynamicTypeSize) private var typeSize
    var body: some View {
        Group {
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: RecapSpacing.xSmall) {
                    HStack { symbol; Spacer(minLength: RecapSpacing.small); trailing }
                    labels
                }
            } else {
                HStack(spacing: RecapSpacing.medium) {
                    symbol.frame(minWidth: 28)
                    labels
                    Spacer(minLength: RecapSpacing.small)
                    trailing
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: RecapStyle.minimumTapTarget, alignment: .leading)
        .contentShape(.rect)
    }
    private var symbol: some View {
        Image(systemName: systemImage).font(.title3)
            .foregroundStyle(Color.accentColor).accessibilityHidden(true)
    }
    private var labels: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(.body).foregroundStyle(Color.primary)
            if let subtitle {
                Text(subtitle).font(.subheadline).foregroundStyle(Color.recapQuiet)
            }
        }.fixedSize(horizontal: false, vertical: true)
    }
    private var trailing: some View {
        HStack(spacing: RecapSpacing.small) {
            if let count { Text("\(count)").font(.body).monospacedDigit().foregroundStyle(Color.recapQuiet) }
            HomeChevron(selected: selected)
        }
    }
}

enum HomeSidebarStyle {
    /// Use the system sidebar's soft tinted selection with the row's normal text colors.
    static let selectedBackground = Color.accentColor.opacity(0.16)
}

extension View {
    /// A selected sidebar row draws its own card-shaped fill, so its selection never depends on a
    /// `listRowBackground` that the lifted iPadOS sidebar may not render.
    /// One view either way (no `if`), so a List row that carries it stays a single view and the List stays lazy.
    /// Unselected, the padding is zero, the insets are the List's own and the background is the card color
    /// `RecapRows` gives every row (a row's own background replaces the one set around it).
    func homeSelectedRow(_ selected: Bool) -> some View {
        self.padding(.horizontal, selected ? 16 : 0).padding(.vertical, selected ? 10 : 0)
            .background(selected ? HomeSidebarStyle.selectedBackground : Color.clear, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .listRowInsets(selected ? EdgeInsets() : nil)
            .listRowBackground(selected ? Color.clear : Color.recapGroupedCard)
    }
}

/// A small determinate ring for a row's transcription.
struct HomeProgressRing: View {
    let fraction: Double
    var selected = false
    var body: some View {
        ZStack {
            Circle().stroke(AnyShapeStyle(.quaternary), lineWidth: 2.5)
            Circle().trim(from: 0, to: max(0.02, min(1, fraction)))
                .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }.frame(width: 22, height: 22).accessibilityHidden(true)
    }
}

/// A conversation's row in an inset-grouped list: the title (up to 2 lines) to recognise the subject, time and length
/// to place it in the day, and the gist (up to 2 lines) to confirm it. The meta line wraps rather than truncates; its
/// durations use non-breaking spaces, so it only breaks between parts.
struct HomeConversationRow: View {
    let title: String
    let meta: String
    let gist: String
    var isBookmarked = false
    var selected = false
    /// TDY1: a talk still going on: a red live dot leads the title, and no spinner is drawn (nothing is loading).
    var live = false
    /// Transcription still running for this conversation: the ring, and its words joined to the meta line.
    var progress: Double? = nil
    var note: String? = nil
    var noteSymbol = "clock"
    var writingRecap = false
    /// Organize part 1: tag dots and the folder glyph, after the time and length. Nothing for an unfiled, untagged row.
    var filing: RowSignal = .none
    /// VF1: the person glyph while the phone works out who spoke (the gist's "someone"s fill in when it has).
    var voices: VoiceFill.Status? = nil
    @Environment(\.dynamicTypeSize) private var typeSize
    var body: some View {
        HStack(alignment: .center, spacing: RecapSpacing.medium) {
            VStack(alignment: .leading, spacing: 2) {
                titleText.font(.headline).foregroundStyle(Color.primary)
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                    .fixedSize(horizontal: false, vertical: true)
                    .wholeWords(title, style: .headline)
                HStack(alignment: .firstTextBaseline, spacing: RecapSpacing.xSmall) {
                    // P11: the time line wraps between its parts, never leaving a dash or dot alone at a line's start,
                    // and stops growing two steps before the title so one card does not fill the folded screen.
                    // While a ring shows, below the accessibility sizes, it stays on one line (no orphan "· 35%").
                    let keepSingleLine = progress != nil && !typeSize.isAccessibilitySize
                    Text(Self.keepTogether(meta)).monospacedDigit()
                        .lineLimit(keepSingleLine ? 1 : nil)
                        .minimumScaleFactor(keepSingleLine ? 0.8 : 1)
                        .fixedSize(horizontal: false, vertical: true)
                        .dynamicTypeSize(...DynamicTypeSize.accessibility3)
                    VoiceProgressMark(status: voices, size: 13, selected: selected)
                        .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
                    // A shape has no text baseline: its bottom sits on the meta line's baseline, like the bookmark glyph.
                    RowFilingSignal(signal: filing, selected: selected)
                    if isBookmarked {
                        Image(systemName: "bookmark.fill").font(.caption)
                            .foregroundStyle(Color.orange).accessibilityLabel("Bookmarked")
                    }
                }.font(.subheadline).foregroundStyle(quiet)
                if typeSize.isAccessibilitySize { activity }
                // At accessibility sizes the row drops the gist, as Voice Memos does.
                if !gist.isEmpty, !typeSize.isAccessibilitySize {
                    Text(gist).font(.subheadline).foregroundStyle(quiet).lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let note {
                    Label(note, systemImage: noteSymbol).font(.caption).foregroundStyle(quiet)
                        .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("transcription.blocked")
                }
            }
            Spacer(minLength: 0)
            // At accessibility sizes the title needs the row's whole width, so the ring or spinner moves under it.
            if !typeSize.isAccessibilitySize { activity }
        }
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }
    /// The live dot is part of the title's text, so it scales with Dynamic Type and wraps with the title.
    private var titleText: Text {
        guard live else { return Text(title) }
        let dot = Text(Image(systemName: "circle.fill")).font(.caption2).foregroundStyle(Color.red)
        return Text("\(dot) \(title)")
    }
    private var quiet: Color { Color.recapQuiet }
    @ViewBuilder private var activity: some View {
        if let progress { HomeProgressRing(fraction: progress, selected: selected) }
        else if writingRecap { ProgressView().controlSize(.small).tint(.accentColor).accessibilityHidden(true) }
    }
    /// A no-break space before the dash and dot ties each separator to the preceding text.
    static func keepTogether(_ meta: String) -> String {
        meta.replacingOccurrences(of: " · ", with: "\u{00A0}· ").replacingOccurrences(of: " – ", with: "\u{00A0}– ")
    }
}

/// HOM3: the words beside a transcription ring, and the queued audio no conversation row holds yet.
enum HomeTranscription {
    static let phoneFallbackWords = "Using this iPhone."
    /// A provider problem this iPhone is working around: transcription goes on, so a card does not name it.
    static func worksAround(_ reason: String?) -> Bool { reason?.hasSuffix(phoneFallbackWords) == true }
    /// Calm copy shared by queue and conversation rows while local fallback is active.
    /// `serverWaits`: Server only holds new recordings for the Recap server, so this iPhone does not transcribe them
    /// (`TranscriberRoute.serverWaits`); the notice says what Transcription settings says.
    static func cloudFailureNotice(_ kind: CloudFailureKind, allowsPhoneFallback: Bool, serverWaits: Bool = false) -> String {
        if serverWaits { return "\(kind.words). " + TranscriberRoute.serverWaitWords }
        if allowsPhoneFallback { return "\(kind.words). " + phoneFallbackWords }
        return "\(kind.words). Recordings are waiting for Cloud."
    }
    /// "95%, about 1 min left"; "Queued · 95%"; "Waiting for Wi-Fi · 95%". While this iPhone works around a provider
    /// problem a card says only "Transcribing · 95%"; the reason shows once, on the conversation page.
    static func detail(_ progress: TranscriptionProgress, busy: Bool, waitReason: String?, card: Bool = false) -> String {
        if card, worksAround(waitReason) { return "Transcribing · \(progress.percent)" }
        if let waitReason { return "\(waitReason) · \(progress.percent)" }
        guard busy else { return "Queued · \(progress.percent)" }
        guard let left = progress.timeLeft else { return progress.percent }
        return "\(progress.percent), " + left.prefix(1).lowercased() + left.dropFirst()
    }
    /// Pending audio that no listed conversation covers, so it would otherwise not show anywhere.
    /// TDY1: audio that continues an ongoing talk belongs to that talk's card, not to a separate row.
    static func unlisted(_ items: [SegmentTranscriptionProgress], conversations: [RecapConversation]) -> [SegmentTranscriptionProgress] {
        items.filter(\.pending).filter { item in
            !conversations.contains { card in
                if let id = item.importID { return card.importID == id }
                return card.importID == nil && (item.start < card.endMilliseconds && item.end > card.startMilliseconds || continues(card, item))
            }
        }
    }
    /// TDY1: pendant audio recorded after an open talk's last line, within the hard gap, is still that talk.
    /// TDY2: that includes the live recording that began before or inside the talk and runs past its last line.
    static func continues(_ card: RecapConversation, _ item: SegmentTranscriptionProgress) -> Bool {
        card.isOngoing && item.importID == nil && item.pending && item.end > card.endMilliseconds
            && item.start - card.endMilliseconds < ConversationRules.hardGap
    }
    /// The catch-up loop's wait while the newest audio is still being recorded: an ongoing talk's normal state.
    static let recordingWait = "Waiting for the recording to finish."
    /// TDY2: below this an ongoing talk has a real backlog worth a ring; above it, the gap is just the live edge.
    static let ongoingBacklog = 0.95
    /// TDY2: what a card's ring shows. An ongoing talk's card stays steady while it records: the few seconds
    /// of audio not yet transcribed at the live edge are not shown as a ring that comes and goes each pass.
    static func cardProgress(_ card: RecapConversation, _ items: [SegmentTranscriptionProgress]) -> TranscriptionProgress? {
        let progress = items.progress(for: progressCard(card, items))
        guard card.isOngoing else { return progress }
        guard let progress, progress.fraction < ongoingBacklog else { return nil }
        return progress
    }
    /// TDY2: the wait reason worth showing on a card; an ongoing talk waiting for its own recording says nothing.
    static func cardWaitReason(_ card: RecapConversation, _ reason: String?) -> String? {
        guard let reason, card.isOngoing, reason.hasPrefix(recordingWait) else { return reason }
        return nil
    }
    /// TDY2: `HomeStatusWording.transcription`'s wording while catch-up runs, as opposed to a pause or an error.
    static func isBusyStatus(_ status: String) -> Bool { status.hasPrefix("Transcribing ") }
    /// TDY2: every pending recording belongs to an ongoing talk's card, so Today needs no separate queue row.
    static func heldByOngoing(_ items: [SegmentTranscriptionProgress], conversations: [RecapConversation]) -> Bool {
        let pending = items.filter(\.pending)
        return !pending.isEmpty && pending.allSatisfy { item in
            conversations.contains { card in
                card.isOngoing && item.importID == nil
                    && (item.start < card.endMilliseconds && item.end > card.startMilliseconds || continues(card, item))
            }
        }
    }
    /// The span a card's ring measures: an open talk's card also counts the audio that continues it, so
    /// Today shows one ring for the talk instead of a second row that restarts at 0%.
    static func progressCard(_ card: RecapConversation, _ items: [SegmentTranscriptionProgress]) -> RecapConversation {
        // Only an ongoing talk is continued; one pass with no arrays, since Home asks this for every row.
        guard card.isOngoing else { return card }
        var latest: Int64?
        for item in items where continues(card, item) { latest = Swift.max(latest ?? item.end, item.end) }
        guard let tail = latest, tail > card.endMilliseconds else { return card }
        var widened = RecapConversation(id: card.id, startMilliseconds: card.startMilliseconds, endMilliseconds: tail, lines: card.lines,
                                        conversationID: card.conversationID)
        widened.isOpen = card.isOpen
        return widened
    }
    /// TDY1: one part of an ongoing conversation, showing its start time and duration under the card.
    static func partMeta(_ part: OngoingPart) -> String {
        part.startDate.formatted(date: .omitted, time: .shortened) + " · " + DayLine.length(minutes: DayLine.minutes(startMilliseconds: part.start, endMilliseconds: part.end))
    }
    static func queuedTitle(count: Int, busy: Bool, waiting: Bool) -> String {
        if waiting { return "Transcription waiting" }
        if !busy { return "Transcription queued" }
        return count > 1 ? "Transcribing \(count) recordings" : "Transcribing audio"
    }
}

/// HOM3: what Home's detail column shows. A recap opened over a day page returns to it; unfolded with nothing
/// open, today's page is the detail, so the day page is always one step away.
struct HomeRoute: Equatable {
    var selection: String?
    var dayOpen: String?
    enum Detail: Equatable { case recap(String), day(String), empty }
    /// Keeps `dayOpen`: closing the recap shows the day it was opened from.
    mutating func openRecap(_ id: String) { selection = id }
    mutating func openDay(_ key: String) { dayOpen = key; selection = nil }
    mutating func closeRecap() { selection = nil }
    mutating func closeDay() { dayOpen = nil }
    func detail(regular: Bool, todayKey: String?) -> Detail {
        if let selection { return .recap(selection) }
        if let day = day(regular: regular, todayKey: todayKey) { return .day(day) }
        return .empty
    }
    /// The day page the detail falls back to when no recap is open.
    func day(regular: Bool, todayKey: String?) -> String? { dayOpen ?? (regular ? todayKey : nil) }
    /// The day whose header is tinted in the list: unfolded, the day page shown beside it. Nil while a recap is the
    /// detail (its own row is marked instead) and folded, where the list is not beside anything.
    func shownDay(regular: Bool, todayKey: String?) -> String? {
        guard regular, selection == nil else { return nil }
        return day(regular: regular, todayKey: todayKey)
    }
    /// HOMETAB1: a re-tap of the selected Recaps tab lands on Today in one tap: whatever recap or day is open closes,
    /// so unfolded the detail is today's page and folded the list shows.
    mutating func returnToToday() { selection = nil; dayOpen = nil }
}

extension UIColor {
    /// HOM3: unfolded, the sidebar sits a shade above the detail in dark mode; light keeps the grouped paper.
    static let recapSidebar = UIColor(named: "RecapSidebarBackground") ?? .systemGroupedBackground
}

/// One List row under a day, so each ForEach element is exactly one view: a conversation card, a hidden row,
/// an ongoing conversation's card, or one of its parts if that card is open.
struct HomeListRow: Identifiable, Equatable {
    let conversation: RecapConversation
    let part: OngoingPart?
    /// The List's row identity: the conversation's id, which `ScrollViewReader.scrollTo(selection)` asks for. A lazy
    /// List knows a row it has not built only by this id, so it must be the one scrolled to.
    var id: String { part.map { conversation.listKey + "#part-\($0.id)" } ?? conversation.id }
    /// The selection tag: a conversation keeps the `listKey` that Select mode's binding maps.
    var tag: String { part.map { conversation.listKey + "#part-\($0.id)" } ?? conversation.listKey }

    static func rows(_ conversations: [RecapConversation], expanded: Set<String>) -> [HomeListRow] {
        var rows: [HomeListRow] = []
        rows.reserveCapacity(conversations.count)
        for conversation in conversations {
            rows.append(HomeListRow(conversation: conversation, part: nil))
            guard !conversation.isAmbient, conversation.ongoingParts.count > 1, expanded.contains(conversation.listKey) else { continue }
            rows.append(contentsOf: conversation.ongoingParts.map { HomeListRow(conversation: conversation, part: $0) })
        }
        return rows
    }
    #if DEBUG
    /// The conversations whose cards Home has built, for the test that only the rows in view are built.
    @MainActor static var cardsBuilt: Set<String> = []
    #endif
}

#if DEBUG
/// Per-render scan counters for `HomeListScanTests` (not compiled into Release builds).
@MainActor enum HomeListScanMetrics {
    static var sidebarListPasses = 0
    static var homeFilterCalls = 0
    static var todayQueuePasses = 0
    static var queuedAudioCalls = 0
    static var dayHeadingCalls = 0
    static var selectableIDsCalls = 0
    static var listSelectableBuilds = 0
    static var quietClosedSections = 0
    static var quietDetailsCalls = 0

    static func reset() {
        sidebarListPasses = 0
        homeFilterCalls = 0
        todayQueuePasses = 0
        queuedAudioCalls = 0
        dayHeadingCalls = 0
        selectableIDsCalls = 0
        listSelectableBuilds = 0
        quietClosedSections = 0
        quietDetailsCalls = 0
    }
}
#endif

/// Pure helpers keeping `RecapsList` from repeating whole-history filters and set builds per day section.
enum HomeListScanPlan {
    /// Returns the Home day groups containing `listed`, inserting a synthetic empty Today when needed.
    static func homeGroups(from dayGroups: [RecapDayGroup], listed: [RecapConversation],
                           now: Date, showsToday: Bool, calendar: Calendar = .current) -> [RecapDayGroup] {
        let ids = Set(listed.map(\.id))
        var groups = dayGroups.compactMap { group -> RecapDayGroup? in
            let conversations = group.conversations.filter { ids.contains($0.id) }
            return conversations.isEmpty ? nil : RecapDayGroup(id: group.id, conversations: conversations, mainPlace: group.mainPlace)
        }
        let today = calendar.startOfDay(for: now)
        if showsToday, !groups.contains(where: { $0.id == today }) {
            groups.insert(RecapDayGroup(id: today, conversations: []), at: 0)
        }
        return groups
    }

    /// Returns a day header's selectable row IDs only while selecting with non-empty rows.
    static func selectableDayRows(rows: [Int64], selecting: Bool, selectable: () -> Set<Int64>) -> Set<Int64> {
        guard selecting, !rows.isEmpty else { return [] }
        return Set(rows).intersection(selectable())
    }

    /// Builds quiet detail entries only while the quiet line is open.
    static func quietEntries(_ quiet: [RecapConversation], open: Bool,
                             build: ([RecapConversation]) -> [QuietConversations.Entry] = { QuietConversations.details($0) }) -> [QuietConversations.Entry] {
        guard open, !quiet.isEmpty else { return [] }
        return build(quiet)
    }
}
