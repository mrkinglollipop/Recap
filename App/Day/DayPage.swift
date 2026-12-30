import SwiftUI
import AppIntents
import GRDB

/// S3's range playback, in wall-clock milliseconds: the seam between the day page and the audio
/// engine. `RecapAudioPlayback` takes a chunk, not a range, so this is a second, narrower protocol.
@MainActor
protocol DayMomentPlayback: AnyObject {
    func stop()
    /// `gate` runs once the audio is ready, just before sound starts; false plays nothing.
    func play(segment: Int64, start: Int64, end: Int64, offset: TimeInterval, rate: Float, gate: (@MainActor () async -> Bool)?) async throws
    /// Same, and `onFinish` runs when the audio played to its end (not after a stop, a pause-then-replay or a newer play).
    func play(segment: Int64, start: Int64, end: Int64, offset: TimeInterval, rate: Float, gate: (@MainActor () async -> Bool)?, onFinish: (@MainActor () -> Void)?) async throws
    /// Silences the sound and keeps the position for `resume`.
    func pause()
    /// Continues a paused moment; false (and stopped) when the Forget gate or the foreground check says no.
    func resume() -> Bool
}
extension DayMomentPlayback {
    func play(segment: Int64, start: Int64, end: Int64, offset: TimeInterval, rate: Float, gate: (@MainActor () async -> Bool)?, onFinish: (@MainActor () -> Void)?) async throws {
        try await play(segment: segment, start: start, end: end, offset: offset, rate: rate, gate: gate)
    }
    func pause() { stop() }
    func resume() -> Bool { false }
}

/// A moment a tap may play, and the check its playback must pass just before sound starts.
struct DayMomentApproval {
    let anchor: RollupStore.Anchor
    /// nil for the sample page, which has no store.
    let gate: (@MainActor () async -> Bool)?
}
extension TranscriptPlayback: DayMomentPlayback {}

/// Plays a line's moment through the app's one playback, so a moment and a recap never play at once.
@MainActor
final class DayMomentPlayer: ObservableObject {
    /// Proves a stored line's moment again at tap time (`DayModel.verify`); nil means play nothing.
    typealias Verify = @MainActor (DayPageContent.Line) async -> DayMomentApproval?
    @Published private(set) var error: String?
    private let playback: (any DayMomentPlayback)?
    private let verify: Verify?
    private var generation = 0
    /// The latest tap's check and playback, so a test can await it.
    private(set) var current: Task<Void, Never>?

    init(playback: (any DayMomentPlayback)?, verify: Verify? = nil) { self.playback = playback; self.verify = verify }

    /// The moment playing now and the one paused (at most one of each). Both are cleared by a stop.
    @Published private(set) var playingMoment: RollupStore.Anchor?
    @Published private(set) var pausedMoment: RollupStore.Anchor?
    /// Changes on every new play and every stop (not on a resume), so an old finish signal changes nothing.
    private var token = 0
    /// Whether the engine has started sound for the playing moment (false while its audio is being prepared).
    private var soundStarted = false
    /// The playing moment's stored-page check, asked again before a resume.
    private var resumeGate: (@MainActor () async -> Bool)?

    /// What a line's play button calls: pause the playing line, resume the paused one, otherwise play it from the start.
    func toggle(_ line: DayPageContent.Line) {
        guard let moment = line.moment else { return }
        if moment == playingMoment { pause() }
        else if moment == pausedMoment { resume(moment) }
        else { play(line) }
    }

    /// What a line's play button calls: its moment once proven again (stored pages), or nothing when it has none
    /// or the check fails.
    func play(_ line: DayPageContent.Line) {
        guard let moment = line.moment else { return }
        guard let verify else { play(moment); return }
        start(moment) { await verify(line) }
    }
    /// A later tap restarts with that line's moment (the engine's `play` stops what was playing).
    func play(_ moment: RollupStore.Anchor) { start(moment) { DayMomentApproval(anchor: moment, gate: nil) } }

    private func start(_ moment: RollupStore.Anchor, resolve: @escaping @MainActor () async -> DayMomentApproval?) {
        guard let playback else { return }
        generation += 1
        token += 1
        let request = generation, mine = token
        error = nil
        // A tap on another line silences the old sound now, not after this tap's check: if the check says no,
        // nothing may keep sounding with every button showing play.
        if playingMoment != nil || pausedMoment != nil { playback.stop() }
        soundStarted = false
        resumeGate = nil
        playingMoment = moment
        pausedMoment = nil
        current?.cancel()
        current = Task { [weak self] in
            // A newer tap or a stop while the check runs wins: this one plays nothing.
            guard let approval = await resolve(), !Task.isCancelled, self?.generation == request else {
                if let self, self.generation == request { self.playingMoment = nil }
                return
            }
            self?.resumeGate = approval.gate
            // Asked again just before sound starts: still this tap, and (stored pages) still eligible.
            let gate: @MainActor () async -> Bool = { [weak self] in
                guard !Task.isCancelled, self?.generation == request else { return false }
                if let check = approval.gate, !(await check()) { return false }
                return !Task.isCancelled && self?.generation == request
            }
            // The engine says when the moment played to its end; a stop, a replay or a pause-then-replay is ignored.
            let finished: @MainActor () -> Void = { [weak self] in
                guard let self, self.token == mine else { return }
                self.playingMoment = nil
                self.pausedMoment = nil
                self.soundStarted = false
            }
            do {
                try await playback.play(segment: approval.anchor.segmentID, start: approval.anchor.startTime, end: approval.anchor.endTime, offset: 0, rate: 1, gate: gate, onFinish: finished)
                if let self, self.generation == request { self.soundStarted = self.playingMoment != nil }
            }
            catch is CancellationError { if let self, self.generation == request { self.playingMoment = nil } }
            catch {
                // A completion older than the latest tap changes nothing.
                guard let self, self.generation == request else { return }
                self.playingMoment = nil
                self.error = error.localizedDescription
            }
        }
    }

    /// Pauses the engine and keeps the line paused, so the next tap on it resumes. Before sound has started
    /// there is nothing to pause, so it stops instead.
    func pause() {
        guard let moment = playingMoment else { return }
        guard soundStarted else { stop(); return }
        playback?.pause()
        playingMoment = nil
        pausedMoment = moment
    }

    /// Resume passes the stored page's check and then the engine's own (Forget, foreground); if either says no, nothing plays.
    private func resume(_ moment: RollupStore.Anchor) {
        guard let playback else { return }
        generation += 1
        let request = generation
        error = nil
        current?.cancel()
        let check = resumeGate
        current = Task { [weak self] in
            let allowed = await check?() ?? true
            // No await below: still this tap, then the engine's own gate check and sound in one run.
            guard !Task.isCancelled, let self, self.generation == request else { return }
            if allowed, playback.resume() {
                self.playingMoment = moment
                self.pausedMoment = nil
            } else {
                self.stop()
            }
        }
    }

    func stop() {
        generation += 1
        token += 1
        current?.cancel()
        soundStarted = false
        resumeGate = nil
        playingMoment = nil
        pausedMoment = nil
        playback?.stop()
    }
}

/// Today's glance: the first screen is the summary, Coming up and the top Things to Remember. Also noted and the
/// summary's sections (Highlights, People…) fold to one row each with a count, a tap away.
/// They fold only on a day that has a summary or Things to Remember to glance at; otherwise they are the page and stay open.
enum DayGlance {
    static func folds(_ content: DayPageContent) -> Bool {
        (content.paragraph != nil && !content.alsoNoted.isEmpty) || !content.remember.isEmpty
    }
}

/// What the day page's first layer draws, in order, and what VoiceOver reads for each piece, followed by the sections and
/// their lines: the view takes its labels and traits from `accessibility`. Tests check the live tree the hosted view publishes.
enum DayPageElement: Equatable {
    case title(String)
    /// Home refinement: the one line of the day's totals, wake and sleep (the only place totals appear).
    case stats(DayStatLine)
    case paragraph(String)
    /// No summary yet: when it is written (replaces the floating "Not written yet").
    case pending
    case section(String)
    case line(DayPageContent.Line)

    struct Accessibility: Equatable {
        let label: String
        var isHeader = false
        var isButton = false
    }
    static let playLabel = "Play this moment"
    static let pauseLabel = "Pause this moment"
    /// The real schedule (`RollupScheduler`): a day is written from conversations that have ended and have their recap,
    /// at most every 30 minutes, so the summary can come during the day, not only after it ends.
    static let pendingText = "The day's summary is written once a conversation has ended and has its recap."
    static let pendingSoFarText = "Until then, here is what has been recorded so far."

    /// The header, the stat line (when the day has anything to count), then the paragraph (or the pending line), then each
    /// section's title and its lines. `soFar`: a talk on the day is still going on. `day` is the page's key, for the
    /// spoken sleep time; nil leaves the weekday out.
    static func elements(_ content: DayPageContent, sleep: SleepWindow.Day? = nil, soFar: Bool = false, day: String? = nil,
                         timeZone: TimeZone = .current, locale: Locale = .current) -> [DayPageElement] {
        var list: [DayPageElement] = [.title(content.title)]
        let stats = DayStatLine.make(counts: content.counts, soFar: soFar, sleep: sleep, day: day, timeZone: timeZone, locale: locale)
        if !stats.isEmpty { list.append(.stats(stats)) }
        // TRV1: a day with only a hidden reminder never gets a rollup, so it says nothing about one being written.
        if let paragraph = content.paragraph { list.append(.paragraph(paragraph)) }
        else if content.hasConversations || (content.remember.isEmpty && content.alsoNoted.isEmpty) { list.append(.pending) }
        for section in content.sections {
            list.append(.section(section.title))
            list += section.lines.map { .line($0) }
        }
        return list
    }
    /// The moment's clock time, shown on its play chip; nil when the line has no moment.
    static func chipTime(_ line: DayPageContent.Line, timeZone: TimeZone = .current, locale: Locale = .current) -> String? {
        line.moment.map { TranscriptTimestamp.clock(Date(timeIntervalSince1970: Double($0.startTime) / 1000), timeZone: timeZone, locale: locale) }
    }
    /// What a line's play button says it plays: this moment, and when it was said.
    static func playLabel(_ line: DayPageContent.Line, timeZone: TimeZone = .current, locale: Locale = .current) -> String {
        chipTime(line, timeZone: timeZone, locale: locale).map { "\(playLabel), said at \($0)" } ?? playLabel
    }

    /// One entry per accessibility element; a line with a moment adds its play button after its text.
    var primaryAccessibility: Accessibility {
        switch self {
        case .title(let title): return Accessibility(label: title, isHeader: true)
        case .stats(let stats): return Accessibility(label: stats.spoken)
        case .paragraph(let text): return Accessibility(label: text)
        case .pending: return Accessibility(label: Self.pendingText)
        case .section(let title): return Accessibility(label: title, isHeader: true)
        case .line(let line): return Accessibility(label: line.text)
        }
    }
    /// TRV1: a day with only a hidden reminder has no day sentence; "Things to Remember" and "Also noted" still follow
    /// the header.
    static func remembersAfterHeader(_ content: DayPageContent) -> Bool {
        (!content.remember.isEmpty || !content.alsoNoted.isEmpty) && !elements(content).contains { $0.isDaySentence }
    }
    /// The paragraph or the pending line: the end of the first layer's text.
    var isDaySentence: Bool {
        switch self {
        case .paragraph, .pending: return true
        default: return false
        }
    }
    var accessibility: [Accessibility] {
        guard case .line(let line) = self else { return [primaryAccessibility] }
        return [Accessibility(label: line.text)] + (line.moment == nil ? [] : [Accessibility(label: Self.playLabel(line), isButton: true)])
    }
}

private extension View {
    func dayAccessibility(_ value: DayPageElement.Accessibility) -> some View {
        accessibilityLabel(value.label)
            .accessibilityAddTraits(value.isHeader ? .isHeader : [])
            .accessibilityAddTraits(value.isButton ? .isButton : [])
    }
}

/// The day page (R47, home refinement): layer 1 is the title with the date under it, the previous/next control, one stat
/// line, the summary and the top three Things to Remember; then the narrative sections, then Places and Related, each with
/// a fixed shape, so a heavy day changes counts, not the layout. Folded it is a pushed screen ending with the day's
/// conversations; unfolded it fills the detail column beside the list.
struct DayPage: View {
    let content: DayPageContent?
    let navigation: DayNavigationControls?
    let recaps: [RecapConversation]
    let openRecap: ((RecapConversation) -> Void)?
    /// MAP1: the day's stops; empty hides the places.
    let places: [PlaceStore.DayStop]
    /// TTR1: removes a Things to Remember line; nil for the sample page.
    let removeRemembered: ((DayPageContent.Line) -> Void)?
    let showRememberedInRecaps: ((DayPageContent.Line) -> Void)?
    /// "Before you see them": opens a conversation by id (a last talk from an earlier day); nil leaves the line untapped.
    let openConversation: ((Int64) -> Void)?
    /// REL1: the day's related links, gathered from its recaps; empty hides the row.
    let related: [RelatedLinks.Link]
    let openLink: (RelatedLinks.Link) -> Void
    let dismissLink: (RelatedLinks.Link) -> Void
    /// CTXI3: the day's wake and sleep times from Health; nil leaves them off the stat line.
    let sleep: SleepWindow.Day?
    /// "So far": what the database knows about the day's talks still going on; none for the sample.
    let soFarFacts: DaySoFar.Facts
    /// People on Today: the day's people as bubbles under the stat line; empty hides the row.
    let people: [DayPerson]
    /// Week look-back: opens the week a day belongs to; nil hides the row.
    let openWeek: ((String) -> Void)?
    /// The bubble whose sheet is open, and the recap its sheet asked to open once it has gone.
    @State private var openPerson: DayPerson?
    @State private var pendingRecap: RecapConversation?
    /// The selected place: its pin and rows are marked and the conversations below are only its own.
    @State private var selectedPlace: Int64?
    /// LOC6: the place whose name the owner is changing.
    @State private var changingPlace: PlaceStore.DayStop?
    /// Sections the owner expanded in place, by title.
    @State private var expanded: Set<String> = []
    private let quietConversationsOpen: Binding<Bool>?
    @State private var localQuietConversationsOpen = false
    @StateObject private var player: DayMomentPlayer
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var sizeClass
    /// HOMETAB1: a Recaps-tab re-tap brings the page back to its top, with the list beside it.
    @Environment(\.homeScrollToTopRequest) private var scrollToTopRequest
    @State private var scrollPosition = ScrollPosition(edge: .top)

    init(content: DayPageContent?, playback: (any DayMomentPlayback)?, verify: DayMomentPlayer.Verify? = nil,
         navigation: DayNavigationControls? = nil, recaps: [RecapConversation] = [], openRecap: ((RecapConversation) -> Void)? = nil,
         places: [PlaceStore.DayStop] = [], removeRemembered: ((DayPageContent.Line) -> Void)? = nil,
         showRememberedInRecaps: ((DayPageContent.Line) -> Void)? = nil, openConversation: ((Int64) -> Void)? = nil,
         related: [RelatedLinks.Link] = [],
         openLink: @escaping (RelatedLinks.Link) -> Void = { _ in }, dismissLink: @escaping (RelatedLinks.Link) -> Void = { _ in },
         sleep: SleepWindow.Day? = nil, soFarFacts: DaySoFar.Facts = .empty, people: [DayPerson] = [],
         openWeek: ((String) -> Void)? = nil, quietConversationsOpen: Binding<Bool>? = nil) {
        self.content = content
        self.quietConversationsOpen = quietConversationsOpen
        self.openWeek = openWeek
        self.people = people
        self.sleep = sleep
        self.soFarFacts = soFarFacts
        self.navigation = navigation; self.recaps = recaps; self.openRecap = openRecap; self.places = places
        self.removeRemembered = removeRemembered
        self.showRememberedInRecaps = showRememberedInRecaps
        self.openConversation = openConversation
        self.related = related; self.openLink = openLink; self.dismissLink = dismissLink
        _player = StateObject(wrappedValue: DayMomentPlayer(playback: playback, verify: verify))
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                if let content {
                    let ongoing = recaps.contains { $0.isOngoing }
                    let elements = DayPageElement.elements(content, sleep: sleep, soFar: ongoing, day: navigation?.day)
                    // Provisional, and only while nothing is written: the real summary replaces it.
                    let soFar = content.paragraph == nil ? DaySoFar.make(recaps, facts: soFarFacts) : DaySoFar(talks: [])
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(elements.filter { !$0.isSectionPart }.enumerated()), id: \.offset) { _, element in
                            view(element, content: content, soFar: soFar).padding(.top, gap(before: element))
                        }
                        if !soFar.isEmpty {
                            DaySoFarSection(soFar: soFar, recaps: recaps, openRecap: openRecap).padding(.top, RecapSpacing.pageSection)
                        }
                        remembered(content)
                        // Today's glance: once the day has its summary and details up top, each narrative section is
                        // one row with its count, a tap away; packed closer, as one list of what to dig into.
                        let folds = DayGlance.folds(content)
                        // The bubbles replace the summary's People row; its lines are in the bubbles' sheets.
                        ForEach(Array(DayPeople.sections(content.sections, people: people).enumerated()), id: \.offset) { index, section in
                            DayNarrativeSection(section: section, expanded: expansion("section." + section.title),
                                                playing: player.playingMoment, toggle: { player.toggle($0) },
                                                open: folds ? expansion("open.section." + section.title) : nil)
                                .padding(.top, folds && (index > 0 || !content.alsoNoted.isEmpty) ? RecapSpacing.small : RecapSpacing.pageSection)
                        }
                        // Week look-back: one row like the folded sections opens the day's week.
                        if let openWeek, let day = navigation?.day, let zone = navigation?.index.timeZone,
                           let week = WeekPage.week(ofDay: day, timeZone: zone), let weekDays = RollupScopes.days(ofWeek: week, timeZone: zone) {
                            DayWeekRow(title: WeekPage.title(week, now: .now, timeZone: zone, locale: .current),
                                       range: WeekPage.range(weekDays, now: .now, timeZone: zone, locale: .current)) { openWeek(week) }
                                .padding(.top, folds ? RecapSpacing.small : RecapSpacing.pageSection)
                        }
                        // D1: where you were matters less than what happened, so Places follows the narrative.
                        if !places.isEmpty {
                            DayPlacesSection(stops: places, selected: $selectedPlace, day: navigation?.day).padding(.top, RecapSpacing.pageSection)
                            if let selectedPlace { placeRecaps(selectedPlace) }
                        }
                        if !related.isEmpty, selectedPlace == nil {
                            RecapRelatedSection(links: related, cap: DaySectionCap.related, open: openLink, dismiss: dismissLink)
                                .padding(.top, RecapSpacing.pageSection)
                        }
                        // Folded, no list sits beside the page, so it ends with the day's conversations (audit 2.17).
                        if sizeClass != .regular, selectedPlace == nil || places.isEmpty, let openRecap, !recaps.isEmpty {
                            let shownDetails = Set((content.remember + content.alsoNoted + content.commitments).compactMap(\.line.cited?.uid))
                            DayConversationsSection(recaps: recaps, shownDetails: shownDetails, open: openRecap,
                                                    expanded: expansion("conversations", startingOpen: content.paragraph == nil),
                                                    quietOpen: quietConversationsOpen ?? $localQuietConversationsOpen)
                                .padding(.top, RecapSpacing.pageSection)
                        }
                        if let error = player.error { Text(error).font(.footnote).foregroundStyle(.recapQuiet).padding(.top, 16) }
                    }.padding(.horizontal, RecapSpacing.page).padding(.top, RecapSpacing.medium).padding(.bottom, RecapSpacing.pageSection)
                } else {
                    ProgressView("Loading day…").padding()
                }
            }
            .scrollPosition($scrollPosition)
            .onChange(of: scrollToTopRequest) { _, _ in withAnimation { scrollPosition.scrollTo(edge: .top) } }
            .simultaneousGesture(DragGesture(minimumDistance: 50).onEnded { value in
                guard let navigation, abs(value.translation.width) > abs(value.translation.height) * 1.5 else { return }
                let day = value.translation.width > 0 ? navigation.index.previous(navigation.day) : navigation.index.next(navigation.day)
                if let day { navigation.select(day) }
            })
        }.background(Color(uiColor: .recapBackground))
            .navigationTitle(content?.title ?? "")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(removing: .title)
            .toolbar {
                // Audit 3.5: Share keeps its slot on a day with nothing written yet, dimmed, so the side column never jumps.
                ToolbarItem(placement: .topBarTrailing) {
                    let shareable = content.map { $0.paragraph != nil || !$0.sections.isEmpty } ?? false
                    ShareLink(item: MarkdownShare(text: content.map { RecapMarkdown.day($0) } ?? "", fileName: RecapMarkdown.fileName(content?.title ?? "Day")),
                              preview: SharePreview(content?.title ?? "Day")) { Label("Share as Markdown", systemImage: "square.and.arrow.up") }
                        .disabled(!shareable)
                        .accessibilityIdentifier("day.share")
                }
            }
            .onDisappear { player.stop() }
            .sheet(item: $changingPlace) { stop in PlaceChoiceSheet(stop: stop, service: .shared) }
            .sheet(item: $openPerson, onDismiss: {
                // A card tapped in the sheet opens once the sheet is down, so the push never races the dismissal.
                if let recap = pendingRecap { pendingRecap = nil; openRecap?(recap) }
            }) { person in
                DayPersonSheet(person: person, dayTitle: content?.title ?? "", lines: DayPeople.lines(content?.sections ?? [], person: person),
                               recaps: personRecaps(person), player: player,
                               openRecap: openRecap == nil ? nil : { pendingRecap = $0 })
            }
            .onChange(of: people) { _, list in
                if let shown = openPerson, !list.contains(where: { $0.id == shown.id }) { openPerson = nil }
            }
            .onChange(of: places) { _, stops in
                if let selected = selectedPlace, !stops.contains(where: { $0.placeID == selected }) { selectedPlace = nil }
            }
            .onChange(of: scenePhase) { _, phase in if phase != .active { player.stop() } }
    }

    private func expansion(_ key: String, startingOpen initial: Bool = false) -> Binding<Bool> {
        // A key toggled away from its default is stored, so the default can follow the content (written or not).
        Binding(get: { expanded.contains(key) != initial },
                set: { value in
                    if value != initial { _ = expanded.insert(key) } else { _ = expanded.remove(key) }
                })
    }

    /// Coming up (the calendar), Commitments, TTR1's Things to Remember (the first three on screen), then
    /// (TRV2) "Also noted" directly under it, each only when it has lines.
    @ViewBuilder private func remembered(_ content: DayPageContent) -> some View {
        if !content.comingUp.isEmpty {
            // CALU1: today's and tomorrow's calendar, above Commitments. An event has no moment, so no play chip.
            DayRememberSection(items: content.comingUp, title: DayComingUp.title, collapsedCount: DaySectionCap.remember,
                               playing: nil, toggle: { _ in }, remove: removeRemembered, openLastTalk: openConversation)
                .padding(.top, RecapSpacing.pageSection)
        }
        if !content.commitments.isEmpty {
            // Commitments on Today: what the owner was asked to do or said they would, while current. Press and hold
            // for Done; the play chip plays the moment it was said, proved again on tap.
            DayRememberSection(items: content.commitments, title: DayCommitments.title, collapsedCount: DaySectionCap.remember,
                               playing: player.playingMoment, toggle: { player.toggle($0) }, remove: removeRemembered,
                               removeTitle: "Done")
                .padding(.top, content.comingUp.isEmpty ? RecapSpacing.pageSection : RecapSpacing.section)
        }
        if !content.remember.isEmpty {
            DayRememberSection(items: content.remember, collapsedCount: DaySectionCap.remember,
                               playing: player.playingMoment, toggle: { player.toggle($0) }, remove: removeRemembered,
                               showInRecaps: showRememberedInRecaps)
                .padding(.top, content.comingUp.isEmpty && content.commitments.isEmpty ? RecapSpacing.pageSection : RecapSpacing.section)
        }
        if !content.alsoNoted.isEmpty {
            DayRememberSection(items: content.alsoNoted, title: "Also noted", collapsedCount: DaySectionCap.remember,
                               playing: player.playingMoment, toggle: { player.toggle($0) }, remove: removeRemembered,
                               showInRecaps: showRememberedInRecaps,
                               open: DayGlance.folds(content) ? expansion("open.alsoNoted") : nil)
                .padding(.top, content.remember.isEmpty && content.comingUp.isEmpty && content.commitments.isEmpty
                         ? RecapSpacing.pageSection : RecapSpacing.section)
        }
    }

    /// A bubble's conversations: the day's cards holding any of the person's conversations, newest first, as the page lists them.
    private func personRecaps(_ person: DayPerson) -> [RecapConversation] {
        let ids = Set(person.conversationIDs)
        return recaps.filter { recap in
            #if DEBUG
            if let number = recap.sampleNumber { return ids.contains(number) }
            #endif
            return !ids.isDisjoint(with: recap.rowIDs)
        }
    }

    /// The conversations at the selected place, under the places (screen 2).
    private func placeRecaps(_ place: Int64) -> some View {
        let ids = Set(places.filter { $0.placeID == place }.flatMap(\.conversationIDs))
        let shown = recaps.filter { $0.conversationID.map { ids.contains($0) } ?? false }.sorted { $0.start > $1.start }
        let stop = places.first { $0.placeID == place }
        let name = stop.map(DayPlacesFormat.name) ?? "This place"
        return VStack(alignment: .leading, spacing: RecapSpacing.headerToContent) {
            RecapSectionHeader("At \(name)", count: shown.count > 1 ? shown.count : nil)
            if let stop {
                Button { changingPlace = stop } label: { Label("Change Place", systemImage: "mappin.and.ellipse") }
                    .font(.footnote).frame(minHeight: RecapStyle.minimumTapTarget).accessibilityIdentifier("day.place.change")
            }
            if shown.isEmpty { Text("No conversations here.").font(.callout).foregroundStyle(.recapQuiet) }
            ForEach(shown) { recap in
                if let openRecap {
                    Button { openRecap(recap) } label: {
                        RecapCard(meta: recap.homeMeta, title: recap.homeTitle, gist: recap.homeGist, isBookmarked: recap.bookmarked)
                    }.buttonStyle(.plain).accessibilityLabel(recap.accessibilityLabel).accessibilityHint("Opens this recap")
                        .accessibilityIdentifier("day.place.recap.\(recap.id)")
                } else {
                    RecapCard(meta: recap.homeMeta, title: recap.homeTitle, gist: recap.homeGist, isBookmarked: recap.bookmarked)
                }
            }
        }.padding(.top, RecapSpacing.section)
    }

    /// One rhythm (audit 2.10): the first layer is tight, sections are 32 apart.
    private func gap(before element: DayPageElement) -> CGFloat {
        switch element {
        case .title: return 0
        case .stats: return 14
        case .paragraph, .pending: return 18
        case .section, .line: return RecapSpacing.pageSection
        }
    }

    @ViewBuilder private func view(_ element: DayPageElement, content: DayPageContent, soFar: DaySoFar) -> some View {
        let accessibility = element.primaryAccessibility
        switch element {
        case .title(let title):
            if let navigation {
                DayNavigationHeader(title: title, date: content.date, navigation: navigation)
            } else {
                // The sample and test pages have no navigation: the same title and date, leading, without the control.
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.title.bold()).fixedSize(horizontal: false, vertical: true).dayAccessibility(accessibility)
                    if !content.date.isEmpty { Text(content.date).font(.subheadline).foregroundStyle(.recapQuiet) }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        case .stats(let stats):
            VStack(alignment: .leading, spacing: RecapSpacing.medium + 2) {
                DayStatLineView(line: stats).accessibilityElement(children: .ignore).dayAccessibility(accessibility)
                if !people.isEmpty { DayPeopleRow(people: people) { openPerson = $0 } }
            }
        case .paragraph(let text):
            Text(text).font(.body).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading).dayAccessibility(accessibility)
        case .pending:
            HStack(alignment: .firstTextBaseline, spacing: RecapSpacing.medium) {
                Image(systemName: "clock").foregroundStyle(.recapQuiet).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(DayPageElement.pendingText).font(.callout).fixedSize(horizontal: false, vertical: true)
                        .dayAccessibility(accessibility).accessibilityIdentifier("day.pending")
                    if !soFar.isEmpty {
                        Text(DayPageElement.pendingSoFarText).font(.subheadline).foregroundStyle(.recapQuiet)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(.horizontal, RecapSpacing.large).padding(.vertical, RecapSpacing.medium + 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RecapSurface.plain.color, in: RoundedRectangle(cornerRadius: RecapStyle.cornerRadius, style: .continuous))
        case .section, .line:
            EmptyView()
        }
    }
}

private extension DayPageElement {
    /// Drawn by the section views, not the first layer's loop.
    var isSectionPart: Bool {
        switch self {
        case .section, .line: return true
        default: return false
        }
    }
}

/// The stat line: symbol and words per item, wrapping as a flow rather than truncating; leading aligned.
private struct DayStatLineView: View {
    let line: DayStatLine
    var body: some View {
        DayFlowLayout(spacing: 14, lineSpacing: 6) {
            ForEach(line.items) { item in
                Label { Text(item.text).monospacedDigit() } icon: { Image(systemName: item.symbol) }
                    .labelStyle(DayStatLabelStyle())
                    .fixedSize()
            }
        }
        .font(.subheadline).foregroundStyle(.recapQuiet)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct DayStatLabelStyle: LabelStyle {
    func makeBody(configuration: LabelStyleConfiguration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            configuration.icon.imageScale(.small)
            configuration.title
        }
    }
}

/// Lays children out left to right, wrapping onto new lines: the stat line at any width and text size.
struct DayFlowLayout: Layout {
    var spacing: CGFloat
    var lineSpacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews: subviews)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.reduce(0) { $0 + $1.height } + lineSpacing * CGFloat(max(0, rows.count - 1))
        return CGSize(width: proposal.width.map { min($0, width) } ?? width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(width: bounds.width, subviews: subviews) {
            var x = bounds.minX
            for index in row.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: y + (row.height - size.height) / 2), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + lineSpacing
        }
    }

    private struct Row { var indices: [Int] = []; var width: CGFloat = 0; var height: CGFloat = 0 }
    private func arrange(width: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var current = Row()
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            let needed = current.indices.isEmpty ? size.width : current.width + spacing + size.width
            if needed > width, !current.indices.isEmpty {
                rows.append(current)
                current = Row()
            }
            current.width = current.indices.isEmpty ? size.width : current.width + spacing + size.width
            current.height = max(current.height, size.height)
            current.indices.append(index)
        }
        if !current.indices.isEmpty { rows.append(current) }
        return rows
    }
}

/// A narrative section (Highlights, Decisions, People…): bare bullets, each with the shared play chip in the trailing
/// column, the first four on screen and "Show all N" for the rest.
private struct DayNarrativeSection: View {
    let section: DayPageContent.Section
    @Binding var expanded: Bool
    let playing: RollupStore.Anchor?
    let toggle: (DayPageContent.Line) -> Void
    /// Today's glance: when set, the section is one row with its count until the owner opens it.
    var open: Binding<Bool>? = nil

    var body: some View {
        let count = section.lines.count
        let shown = open?.wrappedValue == false ? 0 : DaySectionCap.shown(count, cap: DaySectionCap.narrative, expanded: expanded)
        VStack(alignment: .leading, spacing: RecapSpacing.headerToContent) {
            if let open {
                DayFoldHeader(title: section.title, count: count, open: open)
            } else {
                RecapSectionHeader(section.title, count: count > 1 ? count : nil)
            }
            if shown > 0 {
                VStack(alignment: .leading, spacing: RecapSpacing.medium) {
                    ForEach(Array(section.lines.prefix(shown).enumerated()), id: \.offset) { _, line in
                        DayMomentRow(line: line, playing: line.moment != nil && line.moment == playing) { toggle(line) }
                    }
                }
                if shown < count {
                    RecapShowAllButton(title: "Show all \(count)", section: section.title) { withAnimation(.snappy) { expanded = true } }
                }
            }
        }
    }
}

/// A bullet, its text and its play chip, the dot and chip on the first line; stacked at accessibility sizes. No chip
/// when every cited item is gone.
struct DayMomentRow: View {
    let line: DayPageContent.Line
    let playing: Bool
    let toggle: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .callout) private var firstLine: CGFloat = 21

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: RecapSpacing.xSmall))
            : AnyLayout(HStackLayout(alignment: .top, spacing: RecapSpacing.medium))
        layout {
            HStack(alignment: .top, spacing: RecapSpacing.medium) {
                // Centred on the first line, not its baseline (audit 2.9).
                Circle().fill(Color.recapQuiet).frame(width: 5, height: 5).frame(height: firstLine).accessibilityHidden(true)
                Text(line.text).font(.callout).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .dayAccessibility(.init(label: line.text))
            }
            if line.moment != nil {
                Button(action: toggle) { TimeChip(DayPageElement.chipTime(line), playing: playing) }
                    .buttonStyle(.plain)
                    .alignmentGuide(.top) { $0.height > firstLine ? ($0.height - firstLine) / 2 : 0 }
                    .dayAccessibility(.init(label: playing ? DayPageElement.pauseLabel : DayPageElement.playLabel(line), isButton: true))
            }
        }
    }
}

/// Folded only: "Conversations · 5" at the page's end, collapsed on a written day (the summary covers them) and open on a
/// day with nothing written yet, where they are the content.
private struct DayConversationsSection: View {
    let recaps: [RecapConversation]
    /// Item uids Things to Remember and Also noted already show, so the quiet line never repeats them.
    var shownDetails: Set<String> = []
    let open: (RecapConversation) -> Void
    @Binding var expanded: Bool
    @Binding var quietOpen: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let split = QuietConversations.split(recaps)
        VStack(alignment: .leading, spacing: RecapSpacing.headerToContent) {
            RecapSectionHeader("Conversations", count: recaps.count > 1 ? recaps.count : nil)
            // A recap that replaced this page can return to an open quiet group even though the outer section was rebuilt.
            if expanded || quietOpen {
                VStack(alignment: .leading, spacing: RecapSpacing.medium) {
                    ForEach(split.shown) { recap in
                        Button { open(recap) } label: {
                            RecapCard(meta: recap.homeMeta, title: recap.homeTitle, gist: recap.homeGist, isBookmarked: recap.bookmarked)
                        }.buttonStyle(.plain).accessibilityLabel(recap.accessibilityLabel)
                            .accessibilityHint("Opens this recap")
                            .accessibilityIdentifier("day.recap.\(recap.id)")
                    }
                    if !split.quiet.isEmpty { quietLine(split.quiet) }
                }
            } else {
                Button { withAnimation(.snappy) { expanded = true } } label: {
                    HStack {
                        Text(recaps.count == 1 ? "Show the day's conversation" : "Show the day's \(recaps.count) conversations").font(.callout)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.down").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary).accessibilityHidden(true)
                    }
                    .padding(.horizontal, RecapSpacing.large)
                    .frame(maxWidth: .infinity, minHeight: RecapStyle.minimumTapTarget + 8, alignment: .leading)
                    .background(RecapSurface.plain.color, in: RoundedRectangle(cornerRadius: RecapStyle.cornerRadius, style: .continuous))
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("day.conversations")
            }
        }
    }
}

private extension DayConversationsSection {
    /// The count alone when folded; compact rows below it when opened, never full cards in the time order.
    func quietLine(_ quiet: [RecapConversation]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(reduceMotion ? nil : .snappy) {
                    // Closing the inner group must leave the outer Conversations section open, even after returning from a recap.
                    if quietOpen { expanded = true }
                    quietOpen.toggle()
                }
            } label: {
                HStack {
                    Text(QuietConversations.label(quiet.count)).font(.callout).foregroundStyle(.recapQuiet)
                    Spacer(minLength: 0)
                    Image(systemName: quietOpen ? "chevron.up" : "chevron.down").font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary).accessibilityHidden(true)
                }
                .frame(maxWidth: .infinity, minHeight: RecapStyle.minimumTapTarget, alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityValue(quietOpen ? "Shown" : "Folded")
            .accessibilityHint(quietOpen ? "Folds them again" : "Shows them")
            .accessibilityIdentifier("day.quiet")
            if quietOpen {
                ForEach(QuietConversations.details(quiet, shown: shownDetails)) { entry in quietRow(entry) }
            }
        }
        .padding(.horizontal, RecapSpacing.large).padding(.bottom, quietOpen ? RecapSpacing.small : 0)
    }

    /// One compact row under the opened quiet line: its title, then its key details, opening its recap.
    func quietRow(_ entry: QuietConversations.Entry) -> some View {
        let recap = entry.conversation
        return Button { open(recap) } label: {
            VStack(alignment: .leading, spacing: RecapSpacing.xSmall) {
                Text(recap.homeTitle).font(.footnote).foregroundStyle(.recapQuiet).fixedSize(horizontal: false, vertical: true)
                ForEach(entry.details, id: \.self) { detail in
                    Text(detail).font(.footnote).foregroundStyle(.recapQuiet).fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, minHeight: RecapStyle.minimumTapTarget, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(recap.accessibilityLabel)
        .accessibilityHint("Opens this recap")
        .accessibilityIdentifier("day.quietRow.\(recap.id)")
    }
}

/// "So far" on a day with nothing written yet: each ongoing conversation has a card with a live dot,
/// start time and duration, followed by its hourly sections, newest first. Built locally without AI and
/// replaced by the summary.
private struct DaySoFarSection: View {
    let soFar: DaySoFar
    let recaps: [RecapConversation]
    let openRecap: ((RecapConversation) -> Void)?
    @State private var expanded: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: RecapSpacing.headerToContent) {
            RecapSectionHeader("So far")
            ForEach(soFar.talks) { talk in card(talk) }
            Text("Provisional: built from what was recorded, with no AI. It goes once the day's summary is written.")
                .font(.footnote).foregroundStyle(.recapQuiet).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityIdentifier("day.soFar")
    }

    private func card(_ talk: DaySoFar.Talk) -> some View {
        let recap = recaps.first { $0.listKey == talk.id }
        let blocks = Array(talk.blocks.reversed())
        let open = expanded.contains(talk.id)
        let shown = DaySectionCap.shown(blocks.count, cap: DaySectionCap.soFarBlocks, expanded: open)
        return VStack(alignment: .leading, spacing: RecapSpacing.small) {
            Button { if let recap { openRecap?(recap) } } label: {
                HomeConversationRow(title: recap?.homeTitle ?? "In progress",
                                    meta: recap?.ongoingMeta(mainPlace: nil) ?? DayLine.length(minutes: talk.minutes) + " so far",
                                    gist: "", live: true)
            }
            .buttonStyle(.plain).disabled(recap == nil || openRecap == nil)
            .accessibilityHint("Opens this conversation")
            if shown > 0 { Divider() }
            ForEach(blocks.prefix(shown)) { block in
                HStack(alignment: .firstTextBaseline, spacing: RecapSpacing.medium) {
                    Text(Date(timeIntervalSince1970: Double(block.start) / 1000).formatted(date: .omitted, time: .shortened))
                        .font(.subheadline.weight(.semibold)).monospacedDigit()
                    Text(DaySoFar.detail(block)).font(.subheadline).foregroundStyle(.recapQuiet)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .accessibilityElement(children: .combine)
            }
            if shown < blocks.count {
                RecapShowAllButton(title: "Show all \(blocks.count) hours", section: "So far") {
                    withAnimation(.snappy) { _ = expanded.insert(talk.id) }
                }
            }
        }
        .padding(.horizontal, RecapSpacing.large).padding(.vertical, RecapSpacing.medium)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RecapSurface.plain.color, in: RoundedRectangle(cornerRadius: RecapStyle.cornerRadius, style: .continuous))
    }
}


/// Where Home gets the day page from: the stored rollup through the model, or the DEBUG sample.
@MainActor
enum DayPageSource {
    case stored(DayModel)
    case sample(DayPageContent, day: String)

    /// The key the line opens: today in the store's zone.
    var todayKey: String {
        switch self {
        case .stored(let model): return model.todayKey
        case .sample(_, let day): return day
        }
    }
    func key(for date: Date, timeZone: TimeZone = .current) -> String {
        DayLine.dayKey(for: date, timeZone: timeZone)
    }
    /// TRV1: hidden-reminder starts that add days to navigation (none for the sample).
    var reminderStarts: [Date] {
        switch self {
        case .stored(let model): return model.reminderStarts
        case .sample: return []
        }
    }
    /// LOC6: the sample day's places (screen tour); none on other days or outside debug builds.
    func samplePlaces(for day: String) -> [PlaceStore.DayStop] {
        #if DEBUG
        guard case .sample(_, let sampleDay) = self, day == sampleDay, !DemoLibrary.active else { return [] }
        return DaySample.places(day: day)
        #else
        return []
        #endif
    }
    /// People on Today: the sample day's people (screen tour); none on other days or outside debug builds.
    func samplePeople(for day: String) -> [DayPerson] {
        #if DEBUG
        guard case .sample(_, let sampleDay) = self, day == sampleDay else { return [] }
        return DemoLibrary.active ? DemoLibrary.dayPeople : DaySample.people
        #else
        return []
        #endif
    }
    /// Week look-back: the stored week, or (debug builds) the sample's running week for the screen tour.
    func week(_ key: String, conversations: [RecapConversation]) async -> WeekPageContent? {
        switch self {
        case .stored(let model): return await model.week(key)
        case .sample(let content, let day):
            #if DEBUG
            return DaySample.week(key, content: content, day: day, conversations: conversations)
            #else
            return nil
            #endif
        }
    }
    func sampleContent(for day: String, recaps: [RecapConversation] = []) -> DayPageContent? {
        guard case .sample(let content, let sampleDay) = self else { return nil }
        if day == sampleDay { return content }
        return DayPageContent.make(day: day, counts: DayLine.Counts(conversations: recaps.count, minutes: recaps.reduce(0) { $0 + $1.countedMinutes }, places: 0),
                                   rollup: nil, now: .now, timeZone: .current, locale: .current)
    }
}

/// The day page in Home's detail column. Its identity is the day: a new key builds a new page (its own
/// player, its own load), and the old one disappears, stopping its playback and its polling.
struct DayPageDetail: View {
    let source: DayPageSource
    let day: String
    let playback: (any DayMomentPlayback)?
    var conversations: [RecapConversation] = []
    var select: (String) -> Void = { _ in }
    var openRecap: ((RecapConversation) -> Void)? = nil
    /// Week look-back: opens a week from the day page; nil hides the row.
    var openWeek: ((String) -> Void)? = nil
    var quietConversationsOpen: Binding<Bool>? = nil
    /// A last-talk line's conversation, looked up among every conversation (it is usually from an earlier day).
    private var openConversation: ((Int64) -> Void)? {
        guard let openRecap else { return nil }
        return { id in
            if let conversation = conversations.first(where: { $0.conversationID == id }) { openRecap(conversation) }
        }
    }
    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let index = DayNavigation(conversations: conversations, reminderStarts: source.reminderStarts, now: context.date)
            let recaps = conversations.filter { (!$0.isAmbient || $0.importID != nil) && index.days.contains(day) && DayLine.dayKey(for: $0.start, timeZone: index.timeZone) == day }.sorted { $0.start > $1.start }
            let navigation = DayNavigationControls(day: day, index: index, select: select)
            switch source {
            case .stored(let model): StoredDayPage(model: model, day: day, playback: playback, navigation: navigation, recaps: recaps, openRecap: openRecap,
                                                   openWeek: openWeek, openConversation: openConversation, quietConversationsOpen: quietConversationsOpen).id(day)
            case .sample: DayPage(content: source.sampleContent(for: day, recaps: recaps), playback: playback, navigation: navigation, recaps: recaps, openRecap: openRecap,
                                  places: source.samplePlaces(for: day), openConversation: openConversation,
                                  people: source.samplePeople(for: day), openWeek: day == source.todayKey ? openWeek : nil,
                                  quietConversationsOpen: quietConversationsOpen).id(day)
            }
        }.appEntityIdentifier(EntityIdentifier(for: DayEntity.self, identifier: day))
        .userActivity(RecapIdentity.id("day"), element: day) { day, activity in
            activity.title = day
            activity.appEntityIdentifier = EntityIdentifier(for: DayEntity.self, identifier: day)
        }
        .onChange(of: day) { _, _ in playback?.stop() }
    }
}
private struct StoredDayPage: View {
    @ObservedObject var model: DayModel
    let day: String
    let playback: (any DayMomentPlayback)?
    let navigation: DayNavigationControls
    let recaps: [RecapConversation]
    let openRecap: ((RecapConversation) -> Void)?
    let openWeek: ((String) -> Void)?
    var openConversation: ((Int64) -> Void)? = nil
    let quietConversationsOpen: Binding<Bool>?
    @State private var places: [PlaceStore.DayStop] = []
    @State private var related: [RelatedLinks.Link] = []
    @State private var sleep: SleepWindow.Day?
    @State private var soFarFacts: DaySoFar.Facts = .empty
    @State private var people: [DayPerson] = []
    @Environment(\.openURL) private var openURL
    private var database: RecapDatabase? { if case .success(let storage) = RecapStorage.shared { return storage.database } else { return nil } }
    var body: some View {
        // Only content loaded for this key is drawn.
        DayPage(content: model.page(for: day), playback: playback, verify: { [model] in await model.verify($0) }, navigation: navigation, recaps: recaps, openRecap: openRecap,
                places: places, removeRemembered: { [model] in model.removeRemembered($0) },
                showRememberedInRecaps: { [model] line in
                    guard case .hiddenItem(let conversationID, _)? = line.cited?.proof else { return }
                    Task {
                        await ConversationFixer.shared.showInRecaps(conversationID: conversationID)
                        model.reload()
                    }
                }, openConversation: openConversation, related: related, openLink: { link in
                    openURL(link.url)
                    try? database?.queue.write { try RelatedLinks.recordTap($0, id: link.id) }
                }, dismissLink: { link in
                    try? database?.queue.write { [day] in try RelatedLinks.dismiss($0, day: day, url: link.url) }
                }, sleep: sleep, soFarFacts: soFarFacts, people: people, openWeek: openWeek, quietConversationsOpen: quietConversationsOpen)
            .modifier(DaySleepLoading(day: day, sleep: $sleep))
            .task(id: peopleKey) { await observePeople() }
            .task(id: soFarKey) { await loadSoFar() }
            .task(id: day) { await observeRelated() }
            .onAppear { model.showPage(day: day) }
            .onDisappear { model.hidePage(day: day) }
            .task(id: day) {
                await loadPlaces()
                _ = await PlacesService.shared?.refresh().value
                await loadPlaces()
            }
            .onReceive(NotificationCenter.default.publisher(for: PlaceStore.didChange)) { _ in Task { await loadPlaces() } }
    }
    private func observeRelated() async {
        guard let database else { related = []; return }
        let observation = ValueObservation.tracking { [day] db in
            let cost = HeatActivity.begin(); defer { HeatActivity.end("day_links_observer", cost, scheduleFlush: false) }
            return try RelatedLinks.links(db, day: day)
        }.removeDuplicates()
        var counted = false
        do {
            for try await links in observation.values(in: database.queue) {
                guard !Task.isCancelled else { return }
                related = links
                // REL2: once per opening, as the recap page counts it.
                if !counted, !links.isEmpty {
                    counted = true
                    try? await database.queue.write { try RelatedLinks.recordShown($0, links: links) }
                }
            }
        } catch { related = [] }
    }
    /// The day's shown conversations, which decide who is in the bubbles.
    private var peopleKey: [Int64] { recaps.flatMap(\.rowIDs).sorted() }
    /// Watches only what decides the bubbles (`DayPeople.signature`): a voice tagged, a person linked or renamed, a
    /// merge. Then the full read runs once, off the main actor. A speaker turn that changes nothing costs only the
    /// small signature query, so a talk recording on screen does not re-run the full read on every turn.
    private func observePeople() async {
        let ids = peopleKey
        guard let database, !ids.isEmpty else { people = []; return }
        let observation = ValueObservation.tracking { db in
            let cost = HeatActivity.begin(); defer { HeatActivity.end("day_people_observer", cost, scheduleFlush: false) }
            return try DayPeople.signature(db, conversations: ids)
        }.removeDuplicates()
        do {
            for try await _ in observation.values(in: database.queue) {
                guard !Task.isCancelled else { return }
                await loadPeople(ids, database: database)
            }
        } catch {
            // A new day's rows cancel this watch: keep the bubbles until the next watch reads them.
            guard !Task.isCancelled, !(error is CancellationError) else { return }
            people = []
        }
    }
    /// Read only, off the main actor: the day's people.
    private func loadPeople(_ ids: [Int64], database: RecapDatabase) async {
        let list = await Task.detached(priority: .utility) {
            (try? database.queue.read { try DayPeople.read($0, conversations: ids) }) ?? []
        }.value
        guard !Task.isCancelled else { return }
        if list != people { withAnimation(.snappy) { people = list } }
    }
    private func loadPlaces() async {
        let loaded = await PlacesService.shared?.day(day) ?? []
        if loaded != places { places = loaded }
    }
    /// "So far" reads again when a talk still going on gains a row or grows (the detail ticks every 30 seconds).
    private var soFarKey: [Int64] {
        let live = recaps.filter(\.isOngoing)
        return live.flatMap(\.rowIDs) + live.map(\.endMilliseconds)
    }
    /// Read only, off the main actor: the rows' places and events and who was heard. Nothing is written.
    private func loadSoFar() async {
        let ids = recaps.filter(\.isOngoing).flatMap(\.rowIDs)
        guard let database, !ids.isEmpty else { soFarFacts = .empty; return }
        let facts = await Task.detached(priority: .utility) {
            (try? database.queue.read { try DaySoFar.Facts.read($0, rowIDs: ids) }) ?? DaySoFar.Facts.empty
        }.value
        guard !Task.isCancelled else { return }
        if facts != soFarFacts { soFarFacts = facts }
    }
}

/// Home's hook: whenever its cards change (an import deleted, a recap added), the day line recounts, so it never
/// lags the cards. A modifier so a test can host the exact hook Home uses.
struct DayRecount<Value: Equatable>: ViewModifier {
    let value: Value
    let model: DayModel
    func body(content: Content) -> some View { content.onChange(of: value) { _, _ in model.reload() } }
}
extension View {
    func recountsDay<Value: Equatable>(when value: Value, model: DayModel) -> some View { modifier(DayRecount(value: value, model: model)) }
}

/// Home's rules for the day line, pure so tests can call them.
enum DayHeading {
    /// The line takes over today's "Today" heading (screen 1 has none above the cards).
    static func isReplaced(day: Date, dayLine: DayLine.Counts?, calendar: Calendar = .current, now: Date = .now) -> Bool {
        dayLine != nil && calendar.isDate(day, inSameDayAs: now)
    }
    /// Beside the list, the line is marked selected only while today's page is the open one.
    static func isLineSelected(sizeClass: UserInterfaceSizeClass?, dayOpen: String?, todayKey: String?) -> Bool {
        sizeClass == .regular && dayOpen != nil && dayOpen == todayKey
    }
    struct LineAccessibility: Equatable {
        let label: String
        let hint: String
        let isButton: Bool
        let isSelected: Bool
    }
    /// What VoiceOver reads for the line; the row takes its modifiers from this.
    static func lineAccessibility(text: String, selected: Bool) -> LineAccessibility {
        LineAccessibility(label: text, hint: "Opens today's recap", isButton: true, isSelected: selected)
    }
}

/// How Capture diagnostics words a mic-asleep duration.
enum MicSleepPresentation {
    static func duration(_ seconds: Double) -> String {
        let minutes = Int(max(0, seconds) / 60)
        if minutes == 0 { return "<1 min" }
        if minutes < 60 { return "\(minutes) min" }
        let hours = minutes / 60, remainder = minutes % 60
        return "\(hours) hr" + (remainder == 0 ? "" : " \(remainder) min")
    }
}

/// The split detail is a root view, so its return action clears Home's selection explicitly.
struct DayPageReturnControl: ViewModifier {
    let back: () -> Void
    func body(content: Content) -> some View {
        content.navigationBarBackButtonHidden(true)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(action: back) {
                        Label("Back to Recaps", systemImage: "chevron.backward")
                    }.accessibilityIdentifier("day.back")
                }
            }
    }
}
