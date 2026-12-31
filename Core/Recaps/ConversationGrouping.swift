import Foundation

struct RecapImportLane: Equatable {
    let id: Int64
    let uid: String
    let start: Int64
    let duration: Int64
    let allSealed: Bool
    let timeKnown: Bool
    var fromClaude = false
    /// Claude's title for a From Claude import, else the title of the import's own recap once it is written.
    var claudeTitle: String? = nil
    /// The gist of the import's own recap, once it is written.
    var summaryGist: String? = nil
    var isText = false
    var estimated = false
}
struct RecapAudioSegment: Equatable {
    let id: Int64
    let startMilliseconds: Int64
    let endMilliseconds: Int64
}

struct RecapConversation: Identifiable, Equatable {
    let id: String
    let startMilliseconds: Int64
    let endMilliseconds: Int64
    let lines: [TranscriptChunk]
    var importID: Int64? = nil
    var allSealed = false
    var timeKnown = true
    var conversationID: Int64? = nil
    var aiTitle: String? = nil
    var aiGist: String? = nil
    var placeName: String? = nil
    var isAmbient = false
    var bookmarked = false
    var markedOnPendant = false
    /// Quiet Today: the recap rated itself low with high or medium confidence, or QT2's brief talk that kept nothing (`RecapSignal.quietSQL`). Read from the stored layout, never shown.
    var quietSignal = false
    /// Quiet Today: the key details available when a quiet recap's group is opened.
    var quietDetails: [QuietConversations.Detail] = []
    /// IMP1: the owner's importance mark (`ConversationImportance`), nil when unmarked. It wins over `quietSignal`.
    var ownerSignal: String? = nil
    /// Set by the repository snapshot (`TranscriptCut.canSeparate`): whether Separate has somewhere to cut.
    var canSeparate = false
    var bookmarkLabel: String { bookmarked ? "Remove bookmark" : "Bookmark" }
    /// R58: the owner combined or separated it and its title and summary are being made again.
    var isUpdating = false
    /// REDO1: a recap that already exists is being written again (Redo, Update recap, Redo All).
    /// The current recap stays readable until the new one replaces it.
    var isRewriting = false
    /// No recap yet and the newest request for it failed for good (`ProcessingStore.writer`'s `failure`): the row says
    /// so instead of "Writing recap…", and the wand on its page writes it again.
    var recapFailed = false
    var waitingOnRecapServer = false
    var waitingOnOwnModel = false
    /// Set when nothing can write the first recap right now (`RecapWait`): shown instead of "Writing recap…", with no spinner.
    var recapWait: String? = nil
    /// VF1: the person glyph on the row while the phone works out who spoke; nil when done.
    var voices: VoiceFill.Status? = nil
    /// TDY1: the builder row is still open (the talk has not settled yet, so no recap is being written).
    var isOpen = false
    /// TDY1: every builder row this card shows, earliest first, when Today folds an ongoing talk's parts.
    var foldedConversationIDs: [Int64] = []
    /// TDY1: the parts an ongoing talk's card holds, earliest first (empty unless two or more were folded).
    var ongoingParts: [OngoingPart] = []
    /// TDY1: the open chain (`ConversationRules.openChains`, keyed by its first row) this open row settles
    /// with. Rows of different chains are different talks (a confirmed cut or a place change) and never fold.
    var ongoingChain: Int64? = nil
    /// TDY1: the owner separated this row from the one before it, so Today keeps them apart.
    var ownerSplitBefore = false
    /// Derived from transcript runs when the repository reads this card. Never persisted.
    var draftSpans: [RecapDraftSpan] = []
    /// R173: why it is hidden (background, media, brief, alone); nil when the owner hid it.
    var hiddenReason: String? = nil
    var isText = false
    var estimated = false
    var fromClaude = false
    var importLabel: String { fromClaude ? "From Claude" : "Added from a file" }
    /// The Show hidden row's words: "TV or radio", or "Not a conversation" when the owner hid it.
    var hiddenLabel: String { ConversationRules.Reason.label(hiddenReason) }
    var timeLabel: String { timeKnown ? start.formatted(date: .omitted, time: .shortened) : "Time unknown" }
    /// "4:15 – 4:45 PM": when it started and ended, in the phone's locale. Falls back to the start time alone while
    /// the end is not known (still going on, or no length). A talk that crosses midnight names both times in full
    /// ("11:50 PM – 12:20 AM"), since the day is already in the heading.
    var timeRangeLabel: String {
        guard timeKnown, endMilliseconds > startMilliseconds, !isOngoing else { return timeLabel }
        let end = Date(timeIntervalSince1970: Double(endMilliseconds) / 1000)
        guard Calendar.current.isDate(start, inSameDayAs: end) else {
            return start.formatted(date: .omitted, time: .shortened) + " – " + end.formatted(date: .omitted, time: .shortened)
        }
        return CachedFormatters.interval(template: "hm").string(from: start, to: end)
    }
    var start: Date { Date(timeIntervalSince1970: Double(startMilliseconds) / 1000) }
    var length: TimeInterval { Double(max(0, endMilliseconds - startMilliseconds)) / 1000 }
    var presentedTitle: String { hasFinalRecap ? title : "Writing recap…" }
    var presentedSummary: String { hasFinalRecap ? preview : "" }
    /// Audio availability that can be decided from a loaded card without consulting storage.
    var hasStoredAudio: Bool {
        lines.contains { !$0.audioPath.isEmpty } || (importID != nil && !isText)
    }
    /// Audio that has no transcript yet.
    var isTranscribing: Bool { lines.isEmpty && !noSpeech }
    /// An import whose segments are all sealed with no words.
    var noSpeech: Bool { draftSpans.isEmpty && lines.isEmpty && importID != nil && allSealed }
    var accessibilityLabel: String {
        let bookmarkSuffix = bookmarked ? ", " + (markedOnPendant ? "Marked on pendant" : "Bookmarked") : ""
        if isAmbient { return (["Not a conversation"] + (hiddenReason == nil ? [] : [hiddenLabel]) + [timeLabel, DayLine.length(duration: length)]).joined(separator: ", ") + bookmarkSuffix }
        if isUpdating { return ["Updating", timeLabel, DayLine.length(duration: length)].joined(separator: ", ") + bookmarkSuffix + (draftNote.map { ", " + $0 } ?? "") }
        var parts = [homeTitle, estimated ? "Text" : timeLabel, estimated ? "" : DayLine.length(duration: length)]
        if bookmarked { parts.append(markedOnPendant ? "Marked on pendant" : "Bookmarked") }
        if importID != nil { parts.append(importLabel) }
        parts.append(isTranscribing ? "Transcribing" : noSpeech ? "No speech found" : hasFinalRecap ? preview : isOngoing ? ""
                     : recapFailed ? Self.recapFailedNote : waitingOnOwnModel ? Self.waitingForComputerNote : waitingOnRecapServer ? Self.waitingForServerNote : recapWait ?? "Writing recap")
        if let draftNote { parts.append(draftNote.replacingOccurrences(of: " · ", with: ", ").replacingOccurrences(of: "–", with: " to ")) }
        return parts.filter { !$0.isEmpty }.joined(separator: ", ")
    }
    /// Product invariant: transcript text is never presentation metadata. A card remains a calm
    /// time/length placeholder until its completed extraction has supplied both visible fields.
    var hasFinalRecap: Bool {
        (RecapTitle.meaningful(aiTitle) != nil || RecapTitle.fromContent(aiGist) != nil)
            && !(aiGist?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }
    var title: String {
        guard hasFinalRecap else { return "Writing recap…" }
        if let title = RecapTitle.meaningful(aiTitle) { return title }
        if let title = RecapTitle.fromContent(aiGist) { return title }
        return "Writing recap…"
    }
    var preview: String {
        if hasFinalRecap, let aiGist { return aiGist }
        return ""
    }
}

/// TDY1: one part of an ongoing talk's folded card: its span and its first line, which Home opens at.
struct OngoingPart: Equatable, Identifiable {
    let start: Int64
    let end: Int64
    let firstSegmentID: Int64?
    let firstLineStart: Int64
    /// The builder row, or nil for lines the builder has not drained yet.
    let conversationID: Int64?
    var id: Int64 { start }
    init(_ card: RecapConversation) {
        start = card.startMilliseconds; end = card.endMilliseconds; conversationID = card.conversationID
        firstSegmentID = card.lines.first?.segmentID
        firstLineStart = card.lines.first.map { Int64(($0.start * 1000).rounded()) } ?? card.startMilliseconds
    }
    var startDate: Date { Date(timeIntervalSince1970: Double(start) / 1000) }
    var length: TimeInterval { Double(max(0, end - start)) / 1000 }
}

extension RecapConversation {
    /// TDY1: a pendant talk that has not settled yet (its row is open, or its lines have no row yet),
    /// with no recap and no owner edit in flight.
    /// Quiet Today: a finished recap that is clearly noise, which Recaps and the day page fold into one quiet line.
    /// Never one that is bookmarked, hidden, still going on or being written; the validator already keeps low off any recap
    /// with a commitment, key detail, date or amount, and older recaps have no signal, so they never fold.
    /// IMP1: the owner's Not Important mark folds it and Matters never does, whatever the recap rated itself.
    var foldsAsQuiet: Bool {
        let quiet = ownerSignal.map { $0 == ConversationImportance.noise } ?? quietSignal
        return quiet && !bookmarked && !isAmbient && importID == nil && !isOpen && hasFinalRecap && !isUpdating && !isRewriting
    }
    var importanceTitle: String? {
        switch ownerSignal {
        case ConversationImportance.matters?: return "Matters"
        case ConversationImportance.noise?: return "Not Important"
        default: return nil
        }
    }
    var isOngoing: Bool {
        importID == nil && isOpen && !isAmbient && !hasFinalRecap && !isUpdating && !isRewriting
    }
    /// The one title Home's rows, the day page and the recap view give a conversation: the recap's, kept while it is
    /// written again; before the first recap a placeholder, never a state ("In progress" for a talk still going on,
    /// else "New conversation"). The state is `writingNote`, under it (home refinement: not a spinner as the title).
    var homeTitle: String {
        guard !hasFinalRecap else { return title }
        return isOngoing ? "In progress" : "New conversation"
    }
    static let waitingForComputerNote = "Waiting for your computer"
    static let writingRecapNote = "Writing recap…"
    static let waitingForServerNote = "Waiting for Recap server"
    /// A row's gist slot for a first recap that failed for good; the page says which model and why.
    static let recapFailedNote = "Recap couldn’t be written"
    /// The quiet line that says the recap is being written: under the recap view's title, and in a row's gist slot.
    /// Nil once the recap is written, for a talk still going on, and for audio with no words to write from yet. A Redo
    /// keeps the current recap readable, so it is not this state (REDO1).
    var writingNote: String? {
        if isUpdating { return Self.writingRecapNote }
        guard !hasFinalRecap, !isOngoing, !isTranscribing, !noSpeech else { return nil }
        if recapFailed { return Self.recapFailedNote }
        if waitingOnOwnModel { return Self.waitingForComputerNote }
        return waitingOnRecapServer ? Self.waitingForServerNote : recapWait ?? Self.writingRecapNote
    }
    /// A first recap that would otherwise read as being written.
    var needsFirstRecap: Bool {
        !hasFinalRecap && !isOngoing && !isTranscribing && !noSpeech && !isAmbient && !isUpdating && !isRewriting
            && !recapFailed && !waitingOnRecapServer && !waitingOnOwnModel
    }
    mutating func wait(for reason: String?) { recapWait = needsFirstRecap ? reason : nil }
    /// A row's third line (home refinement: title, time · length, gist): the gist, or while the recap is written, the
    /// note the recap view shows under its title.
    var homeGist: String { writingNote ?? presentedSummary }
    /// Every builder row the card stands for, earliest first: one, or each part of a folded ongoing talk.
    var rowIDs: [Int64] { foldedConversationIDs.isEmpty ? conversationID.map { [$0] } ?? [] : foldedConversationIDs }
    /// The row holding `time` (a line's start), so an action on a folded card reaches the part it means.
    func rowID(at time: Int64) -> Int64? {
        ongoingParts.last { $0.conversationID != nil && $0.start <= time }?.conversationID ?? conversationID
    }
    /// A key for list identity that survives the transcript upgrade replacing the first line's id.
    var listKey: String { conversationID.map { "conversation-\($0)" } ?? id }
}

enum ConversationGrouping {
    /// TDY1: Today shows one card for one ongoing talk. Until a talk settles the builder may hold it as
    /// several open rows (an audio pause or a quiet stretch split them), and lines the builder has not
    /// drained yet make a card of their own. Neighbouring ongoing cards less than the hard gap apart are
    /// one card: its id is the earliest part's, so selection and order stay put while parts arrive.
    /// Written and closed cards, imports, hidden rows and the owner's in-flight edits are never folded.
    /// Parts never fold across local midnight, where Today and the day pages group by start day.
    static func foldOngoing(_ conversations: [RecapConversation], calendar: Calendar = .current) -> [RecapConversation] {
        let ordered = conversations.sorted { ($0.startMilliseconds, $0.id) < ($1.startMilliseconds, $1.id) }
        var result: [RecapConversation] = []
        var lastShown: Int? = nil
        for card in ordered {
            if card.isAmbient { result.append(card); continue }
            if let index = lastShown, card.isOngoing, result[index].isOngoing,
               card.startMilliseconds - result[index].endMilliseconds < ConversationRules.hardGap,
               sameChain(result[index], card), !card.ownerSplitBefore, calendar.isDate(card.start, inSameDayAs: result[index].start) {
                var folded = result[index]
                let ids = (folded.foldedConversationIDs.isEmpty ? folded.conversationID.map { [$0] } ?? [] : folded.foldedConversationIDs)
                    + (card.foldedConversationIDs.isEmpty ? card.conversationID.map { [$0] } ?? [] : card.foldedConversationIDs)
                folded = RecapConversation(id: folded.id, startMilliseconds: folded.startMilliseconds,
                    endMilliseconds: max(folded.endMilliseconds, card.endMilliseconds),
                    lines: (folded.lines + card.lines).sorted { ($0.start, $0.id) < ($1.start, $1.id) },
                    // The talk is where the owner is now: the latest part with a place (display only; the recap reads
                    // each row's own place, `PlaceStops.covering`).
                    conversationID: folded.conversationID ?? card.conversationID, placeName: card.placeName ?? folded.placeName,
                    bookmarked: folded.bookmarked || card.bookmarked, markedOnPendant: folded.markedOnPendant || card.markedOnPendant)
                    .withFold(ids: ids, drafts: result[index].draftSpans + card.draftSpans,
                              parts: (result[index].ongoingParts.isEmpty ? [OngoingPart(result[index])] : result[index].ongoingParts) + [OngoingPart(card)])
                folded.ongoingChain = result[index].ongoingChain ?? card.ongoingChain
                // Separate has somewhere to cut once a fold holds two lines (or either part already did).
                folded.canSeparate = folded.lines.count > 1 || result[index].canSeparate || card.canSeparate
                result[index] = folded
                continue
            }
            result.append(card)
            lastShown = result.count - 1
        }
        return result
    }
    /// Lines the builder has not drained yet have no chain; they continue the talk just before them.
    private static func sameChain(_ left: RecapConversation, _ right: RecapConversation) -> Bool {
        guard let a = left.ongoingChain, let b = right.ongoingChain else { return true }
        return a == b
    }
    /// Kept in storage; callers opt in to background audio without reprocessing or deleting it.
    static func visible(_ conversations: [RecapConversation], showNotConversations: Bool = false, bookmarkedOnly: Bool = false) -> [RecapConversation] {
        conversations.filter { (showNotConversations || !$0.isAmbient) && (!bookmarkedOnly || $0.bookmarked) }
    }
    static func clip(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        let prefix = String(text.prefix(limit))
        if let boundary = prefix.lastIndex(where: \.isWhitespace) { return String(prefix[..<boundary]) }
        return prefix
    }
    /// Stored clocks are normalized once to integer milliseconds; an exact two-minute gap splits.
    static func group(chunks: [TranscriptChunk], audioWithoutText: [RecapAudioSegment] = [], imports: [RecapImportLane] = []) -> [RecapConversation] {
        struct Part { let id: String; let start: Int64; let end: Int64; let chunk: TranscriptChunk? }
        var parts = chunks.filter { $0.importID == nil }.map { Part(id: "text-\($0.id)", start: Int64(($0.start * 1000).rounded()), end: Int64(($0.end * 1000).rounded()), chunk: $0) }
        let audioParts = Dictionary(grouping: audioWithoutText, by: \.id)
        parts += audioWithoutText.map {
            let suffix = (audioParts[$0.id]?.count ?? 0) > 1 ? "-\($0.startMilliseconds)" : ""
            return Part(id: "audio-\($0.id)" + suffix, start: $0.startMilliseconds, end: $0.endMilliseconds, chunk: nil)
        }
        parts.sort { ($0.start, $0.id) < ($1.start, $1.id) }
        var result: [RecapConversation] = []
        for part in parts {
            if let last = result.last, part.start - last.endMilliseconds < 120_000 {
                result[result.count - 1] = RecapConversation(id: last.id, startMilliseconds: last.startMilliseconds,
                    endMilliseconds: max(last.endMilliseconds, part.end), lines: last.lines + (part.chunk.map { [$0] } ?? []))
            } else {
                result.append(RecapConversation(id: part.id, startMilliseconds: part.start, endMilliseconds: max(part.start, part.end), lines: part.chunk.map { [$0] } ?? []))
            }
        }
        result += imports.map { lane in
            RecapConversation(id: "import-" + lane.uid, startMilliseconds: lane.start, endMilliseconds: lane.start + lane.duration,
                lines: chunks.filter { $0.importID == lane.id }.sorted { ($0.start,$0.id) < ($1.start,$1.id) }, importID: lane.id, allSealed: lane.allSealed, timeKnown: lane.timeKnown, aiTitle:lane.claudeTitle, aiGist: lane.summaryGist, isText: lane.isText, estimated: lane.estimated, fromClaude:lane.fromClaude)
        }
        return result.sorted { ($0.startMilliseconds,$0.id) < ($1.startMilliseconds,$1.id) }
    }
    /// The day label is "Today", "Yesterday", or the weekday and date, with the year only when it is not this year.
    static func dayHeading(_ date: Date, now: Date = .now, calendar: Calendar = .current, locale: Locale = .current) -> String {
        relativeDay(date, now: now, calendar: calendar) ?? dayDate(date, now: now, calendar: calendar, locale: locale, weekday: true)
    }
    /// The readable day heading for a stored Gregorian `yyyy-MM-dd` day key, or "Day" when the key is invalid.
    static func dayHeading(_ key: String, now: Date = .now, calendar: Calendar = .current, locale: Locale = .current) -> String {
        let parts = key.split(separator: "-", omittingEmptySubsequences: false)
        var storageCalendar = Calendar(identifier: .gregorian)
        storageCalendar.timeZone = calendar.timeZone
        guard parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
              let date = storageCalendar.date(from: DateComponents(year: year, month: month, day: day)),
              storageCalendar.dateComponents([.year, .month, .day], from: date) == DateComponents(year: year, month: month, day: day)
        else { return "Day" }
        return dayHeading(date, now: now, calendar: calendar, locale: locale)
    }
    /// "Today" or "Yesterday"; nil for any other day.
    static func relativeDay(_ date: Date, now: Date = .now, calendar: Calendar = .current) -> String? {
        if calendar.isDate(date, inSameDayAs: now) { return "Today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) { return "Yesterday" }
        return nil
    }
    /// The weekday and date, or just the date when the weekday is omitted. Only add the year for dates outside `now`'s year.
    static func dayDate(_ date: Date, now: Date = .now, calendar: Calendar = .current, locale: Locale = .current, weekday: Bool) -> String {
        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
        return CachedFormatters.date(template: (weekday ? "EEEE" : "") + "MMMd" + (sameYear ? "" : "y"), calendar: calendar, locale: locale)
            .string(from: date)
    }
    /// A weekday name alone: "Monday".
    static func weekday(_ date: Date, calendar: Calendar = .current, locale: Locale = .current) -> String {
        CachedFormatters.date(template: "EEEE", calendar: calendar, locale: locale).string(from: date)
    }
}

/// Formatters shared across calls. Home builds these labels for every row on each redraw, and a new formatter loads
/// ICU resources each time (the main thread hung inside formatter creation). A key names everything
/// the formatter was set up with (the values themselves, user preferences such as 24-hour time included), so a changed
/// locale, time zone or calendar gets a new one. Cached formatters are never changed after creation; formatting with
/// them is thread-safe.
enum CachedFormatters {
    private struct Key: Hashable { let template: String; let calendar: Calendar; let timeZone: TimeZone; let locale: Locale }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var dates: [Key: DateFormatter] = [:]
    nonisolated(unsafe) private static var intervals: [Key: DateIntervalFormatter] = [:]

    /// A `DateFormatter` set from a localized template, using `calendar`'s time zone.
    static func date(template: String, calendar: Calendar = .current, locale: Locale = .current) -> DateFormatter {
        let key = Key(template: template, calendar: calendar, timeZone: calendar.timeZone, locale: locale)
        lock.lock(); defer { lock.unlock() }
        if let cached = dates[key] { return cached }
        let formatter = DateFormatter(); formatter.calendar = calendar; formatter.timeZone = calendar.timeZone; formatter.locale = locale
        formatter.setLocalizedDateFormatFromTemplate(template)
        dates[key] = formatter
        return formatter
    }
    /// A `DateIntervalFormatter` with the current calendar, time zone and locale, as a fresh one would have.
    static func interval(template: String) -> DateIntervalFormatter {
        let calendar = Calendar.current, timeZone = TimeZone.current, locale = Locale.current
        let key = Key(template: template, calendar: calendar, timeZone: timeZone, locale: locale)
        lock.lock(); defer { lock.unlock() }
        if let cached = intervals[key] { return cached }
        let formatter = DateIntervalFormatter(); formatter.calendar = calendar; formatter.timeZone = timeZone; formatter.locale = locale
        formatter.dateTemplate = template
        intervals[key] = formatter
        return formatter
    }
}

enum RecapLaunch {
    static var sampleDay: Bool {
        #if DEBUG
        // `-RecapSampleDay` or `-RecapSampleData YES`.
        (ProcessInfo.processInfo.arguments.contains("-RecapSampleDay") || ProcessInfo.processInfo.arguments.contains("-F5AskScenario")) || UserDefaults.standard.bool(forKey: "RecapSampleData")
        #else
        false
        #endif
    }
    #if DEBUG
    /// `-RecapImportScreen <state>` opens a DEBUG-only import fixture, without touching storage.
    static var importScreen: String? { UserDefaults.standard.string(forKey: "RecapImportScreen") }
    /// `-RecapSampleTranscribing YES` (or `drop`): sample day whose newest recap is still being transcribed.
    static var sampleTranscribing: String? { UserDefaults.standard.string(forKey: "RecapSampleTranscribing") }
    /// Screen-tour fixture: the pending sample recording has a persisted OpenRouter refusal.
    static var sampleCloudFailure: Bool { ProcessInfo.processInfo.arguments.contains("-RecapSampleCloudFailure") }
    /// Screen-tour fixture: the sample day also holds two finished quiet conversations, so Home and the day page fold them.
    static var sampleQuiet: Bool { ProcessInfo.processInfo.arguments.contains("-RecapSampleQuiet") }
    /// Screen-tour fixture: an account whose Recap server is ready, in Server only (the default), with no real server.
    static var sampleServerProcessing: ServerProcessingPresence? {
        guard ProcessInfo.processInfo.arguments.contains("-RecapSampleServerProcessing") else { return nil }
        return ServerProcessingPresence(choice: nil, mode: .serverOnly, available: true, state: .server, waiting: 0)
    }
    /// `-RecapSampleFirstRecaps YES` shows the first-recap controls in the server screen fixture.
    static var sampleFirstRecaps: Bool { UserDefaults.standard.bool(forKey: "RecapSampleFirstRecaps") }
    /// `-RecapSampleOpen N` opens the Nth sample conversation (newest first) at launch, for screenshots.
    static var sampleOpen: Int? {
        UserDefaults.standard.object(forKey: "RecapSampleOpen") == nil ? nil : UserDefaults.standard.integer(forKey: "RecapSampleOpen")
    }
    /// Screenshot-tour state for the First Recap wand: written, failed, or improving.
    static var wandFixture: String? { UserDefaults.standard.string(forKey: "RecapWandFixture") }
    #endif
}

private extension RecapConversation {
    func withFold(ids: [Int64], drafts: [RecapDraftSpan], parts: [OngoingPart]) -> RecapConversation {
        var card = self
        card.foldedConversationIDs = ids
        card.ongoingParts = parts
        card.isOpen = true
        card.draftSpans = drafts
        return card
    }
}

/// Folded processing: on Home, the conversations still being recorded, transcribed or written, together with Today's
/// queued audio, sit behind one quiet "Processing" row that opens them in place, so finished conversations lead the day.
/// Folding only changes what shows first; each row is unchanged once opened.
enum ProcessingConversations {
    /// One row in place of a single row saves nothing, so a lone item stays as it is (as Quiet Today does).
    static let minimum = 2
    /// The ring moves in 5% steps, so steady catch-up redraws the folded row a few times, not on every tick.
    static let step = 0.05

    /// Still on its way to a written recap: recording, waiting for its transcript, or its first recap being written.
    /// Never a hidden row, a recording with no speech, a recap being rewritten, or a conversation with a stopped
    /// transcription span, even if other parts are still working.
    static func isProcessing(_ card: RecapConversation) -> Bool {
        !card.isAmbient && !card.noSpeech && !card.hasFinalRecap && !card.isUpdating && !card.isRewriting && !card.recapFailed
            && !card.hasStoppedDraftSpans && card.recapWait == nil
    }

    /// The rows shown first and the processing ones behind the row, each in the order given. `queued`: Today's queued
    /// audio row, which folds with them; `keep`: ids that always show (the conversation open beside the list).
    static func split(_ rows: [RecapConversation], queued: Bool = false, keep: Set<String> = []) -> (shown: [RecapConversation], folded: [RecapConversation]) {
        let folded = rows.filter { isProcessing($0) && !keep.contains($0.id) }
        guard folded.count + (queued ? 1 : 0) >= minimum else { return (rows, []) }
        let ids = Set(folded.map(\.id))
        return (rows.filter { !ids.contains($0.id) }, folded)
    }

    /// The folded row's one ring: every listed fraction together, rounded down to `step`; nil when none has one.
    static func fraction(_ values: [TranscriptionProgress]) -> Double? {
        guard let combined = TranscriptionProgress.combined(values) else { return nil }
        return (combined.fraction / step).rounded(.down) * step
    }
}

/// Quiet Today: a day's clear-noise conversations, folded into one quiet line in place. Folding only changes what shows
/// first; search, Ask, the connector, audio and transcripts still see every conversation.
enum QuietConversations {
    /// One quiet line in place of a single row saves nothing, so a lone quiet conversation stays as it is.
    static let minimum = 2

    /// The rows shown first and the quiet ones behind the line, each in the order given. `keep`: ids that always show
    /// (the conversation open beside the list).
    static func split(_ rows: [RecapConversation], keep: Set<String> = []) -> (shown: [RecapConversation], quiet: [RecapConversation]) {
        let quiet = rows.filter { $0.foldsAsQuiet && !keep.contains($0.id) }
        // IMP1: one the owner marked Not Important folds even alone; that is what the mark asked for.
        guard quiet.count >= minimum || quiet.contains(where: { $0.ownerSignal == ConversationImportance.noise }) else { return (rows, []) }
        let folded = Set(quiet.map(\.id))
        return (rows.filter { !folded.contains($0.id) }, quiet)
    }

    static func label(_ count: Int) -> String { count == 1 ? "1 quieter conversation" : "\(count) quieter conversations" }

    /// A key detail a quiet recap holds: its item uid (to skip what the page already shows) and its sentence.
    struct Detail: Hashable {
        let uid: String
        let text: String
    }
    /// One compact row under the opened quiet line: the conversation it opens and the key details beneath its title.
    struct Entry: Identifiable {
        let conversation: RecapConversation
        let details: [String]
        var id: String { conversation.id }
    }
    /// Rows for an opened quiet line: each quiet conversation, in order, with its key details shown once across the group,
    /// minus details the page already shows (`shown`, item uids). Keep every title even when there are no details.
    /// Each recap already holds at most `ExtractionValidator.maxKeyDetails`. QTAP1: each entry opens its conversation.
    static func details(_ quiet: [RecapConversation], shown: Set<String> = []) -> [Entry] {
        var seen = Set<String>()
        return quiet.map { conversation -> Entry in
            seen.insert(conversation.homeTitle)
            let texts = conversation.quietDetails.filter { !shown.contains($0.uid) }.map(\.text)
            return Entry(conversation: conversation, details: texts.filter { !$0.isEmpty && seen.insert($0).inserted })
        }
    }
}
