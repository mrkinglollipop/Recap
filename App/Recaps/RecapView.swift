import SwiftUI
import AppIntents
import GRDB

enum TranscriptCloudImprovement {
    static func isAvailable(hasOnDeviceText: Bool, choice: TranscriberChoice, onDeviceOnly: Bool) -> Bool {
        hasOnDeviceText && choice == .cloud && !onDeviceOnly
    }
}

struct RecapView: View {
    @Environment(\.askScreenHandoff) private var askHandoff
    enum Page: String, CaseIterable { case summary = "Summary", transcript = "Transcript", files = "Files" }
    let conversation: RecapConversation
    /// Display-only names read from a text import's line prefixes; nil for recordings, Claude, and unlabelled text.
    private let importedDisplay: ImportedSpeakerDisplay?
    let transcriptionProgress: TranscriptionProgress?
    let transcriptionPaused: Bool
    let transcriptionWaitReason: String?
    @ObservedObject private var transcription = TranscriptsModel.shared
    private var currentTranscriptionProgress: TranscriptionProgress? {
        transcriptionProgress ?? transcription.transcriptionProgress.progress(for: conversation)
    }
    @Environment(\.askCoordinator) private var asks
    @Environment(\.controlsAboveTabBar) private var controlsAboveTabBar
    @Environment(\.peopleTopics) private var peopleTopics
    @Environment(\.collections) private var collections
    @State private var collectionsOpen = false
    /// Scroll position for the Sections menu. The page's other jumps use the ScrollViewReader.
    @State private var sectionScroll = ScrollPosition(idType: Int64.self)
    @State private var openedCollection: CollectionsStore.Collection?
    private let onOpenCollection: ((CollectionsStore.Collection) -> Void)?
    private let onOpenTag: ((ColorTag) -> Void)?
    @State private var topicsOpen = false
    /// The Colour sheet (the ⋯ menu's Colour row): one row of the seven dots that scrolls sideways.
    @State private var tagTarget: TagTarget?
    @State private var page: Page
    @State private var detail = ProcessingStore.RecapDetail()
    @State private var detailLoaded = false
    @State private var libraryImproveRunning = false
    /// A run over many conversations is going; only that holds this page's wand (`ImproveProgress.blocksOtherWrites`).
    @State private var improveBlocksWand = false
    @State private var audioShare = AudioShareController()
    @State private var retryingTranscription = false
    @State private var transcriptionRetryError: String?
    @State private var loadError: String?
    /// CTX1: which engine wrote this transcript ("Transcribed by Cloud · Grok Speech to Text").
    @State private var transcribedBy: String?
    @State private var hasOnDeviceTranscript = false
    @State private var improvingTranscript = false
    private let onDelete: (([ForgetRange]) async throws -> Void)?
    @State private var lineSelection: RecapLineSelection?
    @State private var confirmDelete = false
    @State private var deleting = false
    @State private var deleteError: String?
    private struct CorrectionRequest: Identifiable {
        let line: TranscriptChunk
        let words: String?
        var id: String { "\(line.id):\(words ?? line.text)" }
    }
    @State private var correcting: CorrectionRequest?
    @StateObject private var player: RecapPlayer
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    // PT1b: speaker labels, voice tagging and the owner's fixes.
    @StateObject private var speakers = RecapSpeakers()
    private let speakerStore: SpeakerTagging?
    private let fixer: ConversationFixer?
    private let combineCandidates: [RecapConversation]
    private let onDeleteConversation: (() -> Void)?
    private let clipPlayback: SpeakerClipPlayback?
    private let openMode: RecapOpenMode?
    private let openToken: Int
    private let onOpenConsumed: () -> Void
    @State private var whoIsThis: SpeakerSheetItem?
    /// LT1: "Who Said This?" on one line of a mixed voice.
    @State private var lineSpeaker: LineSpeakerItem?
    @State private var openedPerson: ConversationPersonItem?
    @State private var reviewingVoices = false
    @State private var voicesReviewModel: UnknownVoicesModel?
    @State private var separating = false
    /// Where Separate cuts, in time order: lines, or in a word-timed line the sentences the owner tapped (same id, their
    /// `firstWord`). SEP3: several cuts make several conversations in one Separate.
    @State private var cuts: [TranscriptChunk] = []
    /// SEP4: Separate's places, landmarks, suggested cuts and Jump To targets, for the rows it shows.
    @State private var separateLayout = SeparateLayout()
    @State private var jumpRequest: SeparateJumpRequest?
    /// Unfolded (the page at least 760 pt wide): Separate shows its outline beside the transcript.
    @State private var wideDetail = false
    /// Separate mode's rows: each word-timed line as its sentences, keyed by chunk id (`TranscriptCut.sentences`).
    @State private var sentences: [TranscriptChunk.ID: [TranscriptChunk]] = [:]
    private let presetCut: TranscriptChunk.ID?
    @State private var joins: [ConversationOperations.Join] = []
    @State private var hideReasonTarget: RecapConversation?
    @State private var combining = false
    @State private var showingVersions = false
    @State private var confirmingRedo = false
    /// A rewrite with a picked model waiting on its one confirm; `.some(nil)` is Improve With.
    @State private var pendingRewrite: String??
    @State private var pendingAmbiguousRetryModel: String?
    /// The wand's "Choose in Settings…" opens Settings › AI over the recap.
    @State private var aiSettingsOpen = false
    /// The wand's "Manage Templates…" opens Settings › Templates over the recap.
    @State private var templatesSettingsOpen = false
    /// Small additions A: the conversation whose Rename alert is open, and the owner's title Redo's confirmation names.
    @State private var renaming: RecapConversation?
    @State private var redoOwnerTitle: String?
    /// TPL2: the templates the wand's Write with Template section lists, and the open sheet.
    @State private var templates: [RecapTemplate] = []
    @State private var defaultWriteTemplate: RecapTemplate? = nil
    @State private var templateSheet: TemplateResultModel?
    /// The recap's titled sections, for the Sections menu on the Summary / Transcript row.
    @State private var sectionIndex = RecapSectionIndex()
    /// MAP1: where this conversation happened; nil shows no row.
    @State private var place: PlaceStore.ConversationPlace?
    /// CTX2: when no stop covers most of the conversation, the one stop part of it happened at.
    @State private var partialPlace: PlaceStore.ConversationPlace?
    @State private var relatedLinks: [RelatedLinks.Link] = []
    /// CTXI2: photos taken during the conversation, by `localIdentifier`; empty shows no row.
    @State private var photos: [String] = []
    @Environment(\.openURL) private var openLink
    /// The line a search hit opened this recap at: scrolled to and marked, never played.
    let focus: RecapLineFocus?
    let playRequest: RecapPlayRequest?
    /// While Home is selecting: the wand redoes the checked conversations instead of this one (`SelectionRedo`).
    private let selectionRedo: SelectionRedo?
    private let onPlayConsumed: () -> Void
    /// The focus this recap is marking. It follows `focus` on every open, and clears when the user taps a line or audio starts.
    @State private var marked: RecapLineFocus?
    private var focusedLine: TranscriptChunk.ID? { SearchOpening.focusedLine(in: conversation.lines, focus: marked) }
    private func emphasis(of line: TranscriptChunk) -> RecapLineEmphasis {
        .of(isPlaying: player.currentLine == line.id, isMarked: focusedLine == line.id)
    }
    init(conversation: RecapConversation, playback: (any RecapAudioPlayback)?, transcriptionProgress: TranscriptionProgress? = nil, transcriptionPaused: Bool = false, transcriptionWaitReason: String? = nil, focus: RecapLineFocus? = nil, playRequest: RecapPlayRequest? = nil,
         onPlayConsumed: @escaping () -> Void = {}, onDelete: (([ForgetRange]) async throws -> Void)? = nil,
         openMode: RecapOpenMode? = nil, openToken: Int = 0, onOpenConsumed: @escaping () -> Void = {},
         speakerStore: SpeakerTagging? = nil, fixer: ConversationFixer? = nil,
         combineCandidates: [RecapConversation] = [], onDeleteConversation: (() -> Void)? = nil,
         onOpenCollection: ((CollectionsStore.Collection) -> Void)? = nil, onOpenTag: ((ColorTag) -> Void)? = nil,
         clipPlayback: SpeakerClipPlayback? = nil, initialSpeakers: RecapSpeakers? = nil, previewCutLine: TranscriptChunk.ID? = nil,
         initialTranscriptionError: String? = nil, selectionRedo: SelectionRedo? = nil) {
        self.selectionRedo = selectionRedo
        self.importedDisplay = ImportedSpeakerDisplay(conversation: conversation)
        self.conversation = conversation; self.transcriptionProgress = transcriptionProgress; self.transcriptionPaused = transcriptionPaused; self.transcriptionWaitReason = transcriptionWaitReason; self.focus = focus; self.playRequest = playRequest
        self.onPlayConsumed = onPlayConsumed
        self.onDelete = onDelete
        self.speakerStore = speakerStore; self.fixer = fixer; self.combineCandidates = combineCandidates
        self.openMode = openMode; self.openToken = openToken; self.onOpenConsumed = onOpenConsumed
        self.onDeleteConversation = onDeleteConversation
        self.onOpenCollection = onOpenCollection
        self.onOpenTag = onOpenTag
        self.clipPlayback = clipPlayback ?? (playback as? SpeakerClipPlayback)
        if let initialSpeakers { _speakers = StateObject(wrappedValue: initialSpeakers) }
        _separating = State(initialValue: openMode == .separate)
        _cuts = State(initialValue: previewCutLine.flatMap { id in conversation.lines.first { $0.id == id } }.map { [$0] } ?? [])
        presetCut = previewCutLine
        // With nothing to write the recap the summary is empty, so the conversation opens on its words.
        _page = State(initialValue: focus == nil && openMode == nil && conversation.recapWait == nil ? .summary : .transcript)
        _marked = State(initialValue: focus)
        _transcriptionRetryError = State(initialValue: initialTranscriptionError)
        _player = StateObject(wrappedValue: RecapPlayer(conversation: conversation, playback: playback))
    }
    /// The header with its rename alert, settings sheets and the recap-ready tap, kept out of `body`
    /// so the type checker handles it on its own.
    private var headerWithSheets: some View {
        header.modifier(ConversationRenameAlert(target: $renaming, fixer: fixer))
            // F8: a success tap when the recap you are looking at finishes writing (not on open or switch).
            .sensoryFeedback(.success, trigger: recapReadyKey, condition: RecapReadyKey.justWritten)
            .sheet(isPresented: $aiSettingsOpen) { RecapAISettingsSheet() }
            .sheet(isPresented: $templatesSettingsOpen, onDismiss: reloadTemplates) { RecapTemplatesSettingsSheet() }
    }
    private var recapReadyKey: RecapReadyKey {
        RecapReadyKey(id: conversation.id, loaded: detailLoaded, written: wandHasRecap)
    }
    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                HStack(spacing: 0) {
                // SEP4: unfolded, Separate's outline of places and cuts stays beside the transcript.
                if separating && wideDetail {
                    SeparateOutline(layout: separateLayout, cutRows: cutRows, jump: jump).frame(width: 300)
                    Divider()
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: RecapSpacing.section) {
                        headerWithSheets
                        if !conversation.draftSpans.isEmpty {
                            DraftRecapNotice(conversation: conversation, retrying: retryingTranscription, retry: retryTranscription)
                            if let transcriptionRetryError { Text(transcriptionRetryError).font(.caption).foregroundStyle(.recapQuiet) }
                        } else if let value = currentTranscriptionProgress { TranscriptionProgressView(progress: value, isPaused: transcriptionProgress != nil ? transcriptionPaused : !transcription.transcriptionIsRunning, audioTime: conversation.timeKnown ? "Audio from \(conversation.timeLabel)" : "Recording time unknown", waitingReason: transcriptionWaitReason ?? transcription.transcriptionWaitReason,
                            failureDetails: transcription.transcriptionProgress.failureReasons(for: conversation)) }
                        else if let reason = transcription.transcriptionProgress.blockedReason(for: conversation) {
                            if reason == TranscriptionRetry.stoppedMessage {
                                Button(action: retryTranscription) {
                                    Label(reason, systemImage: "arrow.clockwise")
                                        .frame(minHeight: 44, alignment: .leading).contentShape(Rectangle())
                                }
                                    .disabled(retryingTranscription)
                                    .accessibilityIdentifier("transcription.retry")
                            } else {
                                Label(reason, systemImage: "clock").font(.caption).foregroundStyle(.recapQuiet)
                                    .frame(maxWidth: .infinity, alignment: .leading).accessibilityIdentifier("transcription.blocked")
                            }
                            if let transcriptionRetryError { Text(transcriptionRetryError).font(.caption).foregroundStyle(.recapQuiet) }
                        }
                        if !separating { pageSwitch }
                        switch page {
                        case .summary: summaryContent.environment(\.recapSectionIndex, sectionsOnPageRow ? sectionIndex : nil)
                        case .transcript: transcriptContent
                        case .files:
                            if let asks {
                                VStack(spacing: RecapSpacing.large) {
                                    ForEach(detail.files, id: \.uid) { AskFileCard(file: $0, model: asks) }
                                }
                            }
                        }
                        if let loadError { Text(loadError).font(.footnote).foregroundStyle(.recapQuiet) }
                        if let error = player.error { Text(error).font(.footnote).foregroundStyle(.recapQuiet) }
                    }.padding(.horizontal, RecapSpacing.page).padding(.top, RecapSpacing.medium).padding(.bottom, RecapSpacing.large)
                        .coordinateSpace(.named(RecapSummary.scrollSpace))
                }
                // The transcript passes under the player and the top bar with the soft edge (blurred and faded), as
                // Home's lists do (B10), so its text never reads sharp through the glass.
                .scrollEdgeEffectStyle(.soft, for: .vertical)
                .scrollPosition($sectionScroll)
                .environment(\.recapJumpToSection, { (top: CGFloat) in scrollToSection(top) })
                .task(id: focus) {
                    // Opened from a search hit: bring that line into view, every time the hit is opened (the focus carries a
                    // request number). The rows are lazy; each carries its id, so the reader finds one not yet built. Playback does not start.
                    marked = focus
                    if focus != nil { page = .transcript; await Task.yield() }
                    guard let line = SearchOpening.focusedLine(in: conversation.lines, focus: focus) else { return }
                    proxy.scrollTo(line, anchor: .center)
                }.task {
                    // A preset cut (screenshots) is brought into view; a tapped cut is already on screen.
                    guard let presetCut else { return }
                    await Task.yield(); proxy.scrollTo(presetCut, anchor: .center)
                }.onChange(of: player.currentLine) { _, line in
                    if line != nil { marked = nil }
                    if page == .transcript, player.isPlaying, let line {
                        if reduceMotion { proxy.scrollTo(line, anchor: .center) }
                        else { withAnimation { proxy.scrollTo(line, anchor: .center) } }
                    }
                }.onChange(of: page) { _, new in
                    if new == .transcript, let line = player.currentLine ?? focusedLine { proxy.scrollTo(line, anchor: .center) }
                }.onChange(of: speakers.numbers) { _, _ in
                    // Loading speaker assignments merges placeholder turns and changes their heights.
                    // Keep a search-opened line visible; a tap/play has already cleared the mark.
                    if page == .transcript, let line = focusedLine { proxy.scrollTo(line, anchor: .center) }
                }.modifier(SeparateJumpScroll(request: jumpRequest, proxy: proxy))
                }.onGeometryChange(for: Bool.self, of: { $0.size.width >= 760 }) { wideDetail = $0 }
            }
        }.background(Color(uiColor: .recapBackground))
            // SEP6: Separate's hint and buttons sit in the bottom bar too, on the page's own background with a hairline
            // above, so rows never show through the hint or run under the buttons.
            .modifier(AudioShareHost(controller: audioShare))
            // A bar, not an inset: the scroll view under it gets the soft scroll edge behind the player's glass.
            .safeAreaBar(edge: .bottom, spacing: 0) {
                VStack(spacing: 0) {
                    if separating {
                        separateBar.padding(.horizontal, 22).padding(.top, RecapSpacing.medium).padding(.bottom, 12)
                            .frame(maxWidth: .infinity)
                            .background { Color(uiColor: .recapBackground).ignoresSafeArea(edges: .bottom) }
                            .overlay(alignment: .top) { Divider() }
                    }
                    if showsPlayer && !controlsAboveTabBar {
                        // Ask is a top-bar item in the side column, so the capsule spans the column (audit 3.11).
                        playerRow.padding(.horizontal, RecapSpacing.large).padding(.vertical, RecapSpacing.small)
                    }
                }
            }
            .navigationTitle(conversation.homeTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(removing: .title)
            // Ask joins Share and ⋯ in the top bar (the Duo's side column). PROMAX1: when the tab bar runs along the
            // bottom, the player and the spark share one row above it.
            .askEntry(scope: .conversation(start: conversation.startMilliseconds, end: conversation.endMilliseconds), hint: conversation.presentedTitle,
                      foldedConversationIDs: foldedAskConversationIDs) {
                if showsPlayer { playerRow }
            }
            .hidesTabBarWhileSelecting(lineSelection != nil)
            .toolbar {
                if lineSelection != nil {
                    ToolbarItem(placement: .bottomBar) {
                        Button(role: .destructive) { confirmDelete = true } label: { Label("Delete selected lines", systemImage: "trash") }
                            .accessibilityValue("\(selectedLines.count) lines").disabled(deleting || selectedLines.isEmpty)
                    }
                }
            }
            .toolbar {
                if separating {
                    ToolbarItem(placement: .topBarTrailing) { SeparateJumpMenu(layout: separateLayout, jump: jump) }
                } else {
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        if canShare { shareLink }
                        // Write with Template lives in the wand, not in a pill on the page.
                        if let selectionRedo {
                            SelectionRedoWand(redo: SelectionRedo(count: selectionRedo.count, busy: selectionRedo.busy || libraryImproveRunning,
                                                                  select: selectionRedo.select))
                        } else if showsWand || canWriteWithTemplate { StableMenu(key: menuKey) { wandMenu }.equatable() }
                        if hasMoreMenu { StableMenu(key: menuKey) { moreMenu }.equatable() }
                    }
                }
            }
            .sheet(isPresented: $topicsOpen) {
                if let peopleTopics, let id = conversation.conversationID { ConversationTopicsSheet(model: peopleTopics, conversationID: id) }
            }
            .sheet(isPresented: $collectionsOpen) {
                if let collections, !conversation.rowIDs.isEmpty {
                    ConversationCollectionsSheet(model: collections, conversations: Set(conversation.rowIDs))
                }
            }
            .modifier(TagSheetHost(model: collections, target: $tagTarget))
            .sheet(isPresented: $showingVersions) {
                if let database = asks?.database, let id = conversation.conversationID {
                    RecapVersionsView(database: database, conversationID: id)
                }
            }
            .sheet(item: $correcting) { request in
                if let database = asks?.database,
                   let conversationID = conversation.rowID(at: Int64((request.line.start * 1_000).rounded())) {
                    TranscriptCorrectionSheet(line: request.line, selectedWords: request.words, displayText: displayText(for: request.line),
                                              conversation: conversationID, database: database,
                                              speaker: correctionSpeaker(for: request.line),
                                              time: TranscriptTimestamp.label(for: request.line, in: conversation),
                                              play: {
                                                  player.play(from: request.line.start - conversation.start.timeIntervalSince1970)
                                              }) {
                        correcting = nil
                        transcription.reloadRecaps()
                    }
                }
            }
            .confirmationDialog("Redo this recap?", isPresented: $confirmingRedo, titleVisibility: .visible) {
                Button("Redo Recap") { redoRecap() }
                Button("Cancel", role: .cancel) {}
            } message: { Text(RecapRedoWording.message(ownerTitle: redoOwnerTitle)) }
            .confirmationDialog(RecapRedoWording.rewriteTitle(model: pendingRewriteTitle), isPresented: rewriteConfirming,
                                titleVisibility: .visible) {
                Button(RecapRedoWording.rewriteButton(model: pendingRewriteTitle)) {
                    if let pending = pendingRewrite { pendingRewrite = nil; write(with: pending) }
                }.accessibilityIdentifier("recap.rewrite.confirm")
                Button("Cancel", role: .cancel) { pendingRewrite = nil }
            } message: { Text(RecapRedoWording.rewriteMessage(ownerTitle: redoOwnerTitle)) }
            .confirmationDialog("Retry this recap?", isPresented: ambiguousRetryConfirming, titleVisibility: .visible) {
                Button("Retry Recap") {
                    guard let model = pendingAmbiguousRetryModel else { return }
                    pendingAmbiguousRetryModel = nil
                    write(with: model, confirmedAmbiguousRetry: true)
                }.accessibilityIdentifier("recap.retry.confirm")
                Button("Cancel", role: .cancel) { pendingAmbiguousRetryModel = nil }
            } message: { Text(RecapWriter.ambiguousRetryNotice) }
            .navigationDestination(item: $openedCollection) { collection in
                RecapsList(conversations: transcription.conversations, updatedAt: transcription.updatedAt, playback: transcription.playback, sample: false,
                           onDelete: { try await transcription.deleteRecap($0, ranges: $1) }, fixer: .shared,
                           hiddenCount: transcription.hiddenCount, initialCollectionID: collection.id,
                           allConversations: transcription.allConversations)
                    .task { transcription.reloadRecaps() }
            }
            .alert("Delete \(selectedLines.count) \(selectedLines.count == 1 ? "line" : "lines")?", isPresented: $confirmDelete) {
                Button("Delete", role: .destructive) { deleteSelection() }
                Button("Cancel", role: .cancel) { }
            } message: { Text("This also deletes the audio for these lines.") }
            .alert("Couldn’t delete", isPresented: Binding(get: { deleteError != nil }, set: { if !$0 { deleteError = nil } })) {
                Button("OK", role: .cancel) { deleteError = nil }
            } message: { Text(deleteError ?? "Try again.") }
            .onChange(of: page) { _, newPage in if !deleting, newPage != .transcript { lineSelection = nil } }
            .onChange(of: conversation.lines) { _, _ in lineSelection = nil }
            // The player follows the refreshed lines (a no-op when nothing changed). Kept inside this task:
            // another modifier here makes the chain too long to type-check.
            .task(id: conversation) { player.update(conversation); await observeDetail() }
            .task(id: conversation) { await loadFixes() }
            .task(id: conversation) {
                let ids = conversation.lines.map(\.id)
                guard !ids.isEmpty, let database = try? RecapStorage.shared.get().database else { transcribedBy = nil; return }
                let labels = (try? await Task.detached(priority: .utility) { try TranscriptRepository.engineLabels(chunkIDs: ids, database: database) }.value) ?? []
                transcribedBy = labels.isEmpty ? nil : "Transcribed by " + labels.joined(separator: " and ")
                hasOnDeviceTranscript = labels.contains { $0.hasSuffix("on this iPhone") }
            }
            .onAppear { if openMode != nil { onOpenConsumed() } }
            .onChange(of: openToken) { _, _ in
                guard let openMode else { return }
                page = .transcript; lineSelection = nil
                if openMode == .separate { cuts = []; separating = true }
                onOpenConsumed()
            }
            .sheet(isPresented: $reviewingVoices) {
                if let voicesReviewModel {
                    UnknownVoicesPage(model: voicesReviewModel, playback: clipPlayback, onClose: { reviewingVoices = false })
                        .onDisappear { Task { await speakers.reload() } }
                }
            }
            .sheet(item: $whoIsThis) { item in
                WhoIsThisSheet(speaker: item.speaker, model: speakers, playback: clipPlayback)
                    .presentationDetents([.large])
            }
            .sheet(item: $lineSpeaker) { item in LineSpeakerSheet(line: item.line, model: speakers) }
            .sheet(isPresented: $combining) {
                if let fixer {
                    CombineWithSheet(conversation: conversation, candidates: combineCandidates) { other in
                        Task { await fixer.combine(conversation, with: other) }
                    }
                }
            }
            .modifier(NotConversationReasonPicker(target: $hideReasonTarget, fixer: fixer))
            .sheet(item: $templateSheet) { model in
                TemplateResultSheet(model: model, subtitle: [conversation.presentedTitle, conversation.estimated ? nil : DayLine.length(duration: conversation.length)].compactMap { $0 }.joined(separator: " · "),
                                    start: conversation.isText ? nil : conversation.startMilliseconds) { offset in
                    templateSheet = nil; marked = nil
                    player.play(from: offset)
                }
            }
            .task(id: conversation.conversationID) { reloadTemplates() }
            // CTXI2: photos load with the place, and refresh in one modifier (the chain is at its type-check limit).
            .task(id: conversation.conversationID) { await loadPlace(); await loadPhotos() }
            .modifier(RecapPhotosRefresh { await loadPhotos() })
            .modifier(ConversationPersonSheetModifier(item: $openedPerson, ask: asks))
            .task(id: separating ? conversation.lines : []) { await loadSentences() }
            .task(id: conversation.conversationID) { await observeRelated() }
            .onReceive(NotificationCenter.default.publisher(for: PlaceStore.didChange)) { _ in Task { await loadPlace() } }
            .onDisappear { player.pause() }
            .task(id: playRequest) { playWhenActive() }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active { player.pause() }
                else { playWhenActive() }
            }
    }

    private func displaySpeaker(for line: TranscriptChunk) -> ConversationSpeaker? {
        if let importedDisplay { return importedDisplay.speaker(for: line) }
        return speakers.speaker(for: line)
    }
    private func displayText(for line: TranscriptChunk) -> String { importedDisplay?.lines[line.id]?.text ?? line.text }
    private func startsTurn(_ line: TranscriptChunk, joinLines: Set<TranscriptChunk.ID>) -> Bool {
        if let importedDisplay { return importedDisplay.starts.contains(line.id) || joinLines.contains(line.id) }
        return speakers.runStarts.contains(line.id) || speakers.speaker(for: line) == nil || joinLines.contains(line.id)
    }
    private func correctionSpeaker(for line: TranscriptChunk) -> String? {
        if let importedDisplay {
            guard let speaker = importedDisplay.speaker(for: line) else { return nil }
            return speaker.isOwner ? "Me" : speaker.personName
        }
        guard let speaker = speakers.speaker(for: line) else { return nil }
        if speaker.isOwner { return "Me" }
        return speaker.personName ?? "Speaker \(speaker.number)"
    }
    private var canSelect: Bool { onDelete != nil && conversation.importID == nil && !conversation.lines.isEmpty }
    private var selectedLines: Set<TranscriptChunk.ID> { Set(lineSelection?.lines(in: conversation.lines).map(\.id) ?? []) }
    private func selectLine(_ line: TranscriptChunk) {
        player.pause(); marked = nil
        page = .transcript
        lineSelection = RecapLineSelection(anchor: line.id, end: line.id)
    }
    private func tapLine(_ line: TranscriptChunk) {
        if separating { toggleCut(line); return }
        if lineSelection != nil { lineSelection?.end = line.id; return }
        marked = nil
        if !conversation.isText {
            player.tap(line)
            SiriDonations.donate(PlayMomentIntent(moment: MomentEntity(line: line, conversationTitle: conversation.presentedTitle)))
        }
    }
    private func deleteSelection() {
        guard !deleting, let onDelete, let selection = lineSelection else { return }
        let ranges = selection.ranges(in: conversation.lines)
        guard !ranges.isEmpty else { return }
        player.pause(); deleting = true
        Task {
            defer { deleting = false }
            do { try await onDelete(ranges); lineSelection = nil }
            catch ForgetError.separatedLine { deleteError = ForgetError.separatedLineMessage }
            catch { deleteError = "Try again." }
        }
    }
    private var pages: [Page] {
        return detail.files.isEmpty ? [.summary, .transcript] : Page.allCases
    }
    private var pageChoice: Binding<Page> { $page }
    private func pageTitle(_ choice: Page) -> String { choice.rawValue }
    private var summaryContent: some View {
        Group {
            if conversation.hasFinalRecap {
                let content = RecapSummaryContent(detail: detail, conversation: conversation)
                // CTX2: each link once, under the point it explains while that point is on screen, else in Related.
                let placement = RelatedLinks.placement(separating ? [] : relatedLinks, visibleItems: content.pointIDs)
                VStack(alignment: .leading, spacing: RecapSpacing.medium) {
                    if let correction = detail.ownerCorrection {
                        VStack(alignment: .leading, spacing: RecapSpacing.small) {
                            Text("Recap out of date").font(.headline)
                            Text(correction.count == 1
                                 ? "You corrected \"\(correction.oldWords)\" to \"\(correction.newWords)\" in the transcript. The recap still says the old words."
                                 : "You made \(correction.count) transcript corrections. The recap still has the old words.")
                                .font(.subheadline).foregroundStyle(.recapQuiet)
                            if !detail.deviceUpdateFailed {
                                Button("Update") { updateRecap() }.buttonStyle(.borderedProminent)
                            }
                        }
                        .padding(RecapSpacing.medium)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.secondary.opacity(0.08), in: .rect(cornerRadius: RecapStyle.cornerRadius))
                        .accessibilityIdentifier("recap.update")
                    }
                    RecapSummary(content: content, emptyText: summaryEmptyText) { moment in
                        marked = nil
                        player.play(from: moment.offset)
                    }
                    .context(links: placement.inline, place: separating ? nil : partialPlace, placeSection: partialPlaceSection(content),
                             open: openRelated, dismiss: dismissRelated)
                    .photos(photosInHeader || separating ? nil : photoStrip)
                    // FIXL1: once the recap is written, hold a line to fix or remove it (not while choosing a cut).
                    .editable(conversationID: !separating && ConversationFixer.shared.canRename(conversation) ? conversation.conversationID : nil)
                    // NAME1: tap a "someone" or a name to say who it is.
                    .nameFixing(RecapNameContext(conversation: conversation, speakers: speakers, player: player))
                    if !placement.related.isEmpty {
                        RecapRelatedSection(links: placement.related, cap: DaySectionCap.related, open: openRelated, dismiss: dismissRelated)
                            .padding(.top, RecapSpacing.medium)
                    }
                    if let note = detail.updateNote, detail.ownerCorrection == nil, !detail.deviceUpdateFailed {
                        Button(note + " · Update recap") { updateRecap() }
                            .font(.subheadline).foregroundStyle(.recapQuiet).buttonStyle(.plain)
                            .accessibilityIdentifier("recap.update")
                    }
                    // Show who wrote the recap as plain text, like the transcript's credit.
                    if let line = improvingText ?? displayedWrittenBy {
                        Text(line).font(.caption).foregroundStyle(.recapQuiet)
                            .frame(maxWidth: .infinity, alignment: .leading).accessibilityIdentifier("recap.writtenBy")
                    }
                }
            } else if !conversation.noSpeech && !summaryStopped && conversation.recapWait == nil {
                // With no recap yet, its state is the footnote under the title (audit 3.12). The summary keeps its place
                // with a quiet outline of the paragraph to come, so the tab never reads as broken.
                SummaryPendingPlaceholder(ongoing: conversation.isOngoing)
            }
        }
    }
    private var transcriptContent: some View {
        VStack(alignment: .leading, spacing: RecapSpacing.section) {
            if let transcribedBy {
                HStack(spacing: 4) {
                    Text(transcribedBy + (conversation.draftTranscriptCredit.map { ", " + $0 } ?? ""))
                    if canImproveTranscript {
                        Text("·")
                        Button(improvingTranscript ? "Improving…" : "Improve with \(cloudModelName) · sends affected recordings") { improveTranscript() }
                            .buttonStyle(.plain).disabled(improvingTranscript)
                    }
                }.font(.caption).foregroundStyle(.recapQuiet)
                    .frame(maxWidth: .infinity, alignment: .leading).accessibilityIdentifier("transcript.engine")
            }
            // An explicit Improve is available on completed transcripts, where the draft/progress
            // notices above are absent. Keep its one-shot failure beside the action that caused it.
            if let transcriptionRetryError {
                Text(transcriptionRetryError).font(.caption).foregroundStyle(.recapQuiet)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("transcript.improve.failure")
            }
            if conversation.lines.isEmpty {
                Text(conversation.noSpeech ? "No speech found" : conversation.importID != nil ? "Transcribing. Words appear as the audio is processed." : "Transcribing")
                    .foregroundStyle(.recapQuiet).frame(maxWidth: .infinity, alignment: .leading)
            }
            // SEP1: lazy, one item per row, so a three-hour transcript builds only what is on screen.
            let joinsByLine = joinsByLine
            // SEP4: in Separate, the places, landmarks and suggested cuts laid out for these rows.
            let guide: SeparateCues.Guide? = separating ? separateLayout.guide(rowCount: separateRowCount) : nil
            let rows = transcriptRows(joinLines: Set(joinsByLine.keys), guide: guide)
            let current = player.currentLine
            let context = TranscriptRowContext(
                currentLine: current, focusedLine: focusedLine,
                playingTurn: current.flatMap { id in rows.first { $0.line.id == id }?.turn },
                corrections: Dictionary(detail.transcriptCorrections.map { ($0.chunkID, $0) }, uniquingKeysWith: { _, last in last }),
                joins: joinsByLine, selectedIDs: selectedLines)
            transcriptStack(rows: rows, context: context, guide: guide)
        }
    }
    private var summaryEmptyText: String {
        if conversation.noSpeech { return "No speech found" }
        return conversation.lines.isEmpty ? "Transcribing" : "No summary yet. Read the transcript."
    }
    /// The Sections menu's pick, after the menu has closed: a scroll started while it dismisses is dropped.
    /// A little above the heading, so it is not tight under the bar.
    private func scrollToSection(_ top: CGFloat) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            let y = max(0, top - RecapSpacing.medium)
            // A point position does not follow later scrolling, so the same pick again would be no change: start fresh.
            // The fresh position must commit before the scroll, or SwiftUI sees only the final, unchanged value
            // (as Home's list reset does).
            sectionScroll = ScrollPosition(idType: Int64.self)
            Task { @MainActor in
                if reduceMotion { sectionScroll.scrollTo(y: y) } else { withAnimation { sectionScroll.scrollTo(y: y) } }
            }
        }
    }
    /// Sections sits on the Summary / Transcript row, not on a band of its own. It appears only when the row
    /// is the segmented control (not at accessibility sizes) and the page shows one column.
    private var sectionsOnPageRow: Bool { !typeSize.isAccessibilitySize }
    private var sectionsMenu: some View {
        Menu {
            ForEach(sectionIndex.entries) { (entry: RecapSectionIndex.Entry) in
                Button(entry.title) {
                    if let top: CGFloat = sectionIndex.tops[entry.id] { scrollToSection(top) }
                }
            }
        } label: {
            Label("Sections", systemImage: "chevron.down").labelStyle(SectionsMenuLabelStyle()).font(.subheadline)
                .frame(minHeight: RecapStyle.minimumTapTarget).contentShape(.rect)
        }
        .fixedSize()
        .accessibilityLabel("Sections")
        .accessibilityHint("Jumps to a section of this recap")
        .accessibilityIdentifier("recap.sections")
    }
    @ViewBuilder private var pageSwitch: some View {
        if typeSize.isAccessibilitySize {
            VStack(spacing: 4) {
                ForEach(pages, id: \.self) { choice in
                    Button { pageChoice.wrappedValue = choice } label: {
                        HStack {
                            Text(pageTitle(choice))
                            Spacer()
                            if pageChoice.wrappedValue == choice { Image(systemName: "checkmark").accessibilityHidden(true) }
                        }.frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
                    }.buttonStyle(.bordered).accessibilityAddTraits(pageChoice.wrappedValue == choice ? .isSelected : [])
                }
            }.accessibilityIdentifier("recap.pages")
        } else {
            HStack(spacing: RecapSpacing.medium) {
                Picker("Recap view", selection: pageChoice) {
                    ForEach(pages, id: \.self) { Text(pageTitle($0)).tag($0) }
                }.pickerStyle(.segmented).frame(minHeight: 44).accessibilityIdentifier("recap.pages")
                if sectionsOnPageRow, page == .summary, !sectionIndex.entries.isEmpty { sectionsMenu }
            }
        }
    }
    private func observeDetail() async {
        typealias DetailState = (ProcessingStore.RecapDetail, Bool, Bool)
        #if DEBUG
        if CTX2Sample.active { detail = CTX2Sample.detail; detailLoaded = true; return }
        if let demo = DemoLibrary.detail(for: conversation.conversationID) { detail = demo; detailLoaded = true; return }
        #endif
        guard let database = asks?.database else { return }
        let store = ProcessingStore(database: database)
        let card = conversation
        let fetchDetail: (Database) throws -> DetailState = { (db: Database) throws -> DetailState in
            let cost = HeatActivity.begin(); defer { HeatActivity.end("recap_observer", cost, scheduleFlush: false) }
            let detail: ProcessingStore.RecapDetail = try store.recapDetail(
                db, conversationID: card.conversationID, importID: card.importID,
                startTime: card.startMilliseconds, endTime: card.endMilliseconds
            )
            let progress: ImproveProgress? = try Improve.progress(db)
            let improveRunning: Bool = progress?.running == true
            return (detail, improveRunning, progress?.blocksOtherWrites == true)
        }
        let tracked = ValueObservation.tracking(fetchDetail)
        let sameState: (DetailState, DetailState) -> Bool = {
            (previous: DetailState, current: DetailState) -> Bool in
            let sameDetail: Bool = previous.0 == current.0
            let sameProgress: Bool = previous.1 == current.1 && previous.2 == current.2
            return sameDetail && sameProgress
        }
        let observation = tracked.removeDuplicates(by: sameState)
        do {
            for try await value in observation.values(in: database.queue) {
                guard !Task.isCancelled else { return }
                let cost = HeatActivity.begin(); defer { HeatActivity.end("recap_observer_delivery", cost, scheduleFlush: false) }
                detail = value.0; detailLoaded = true; libraryImproveRunning = value.1; improveBlocksWand = value.2
                speakers.inviteAttendees = value.0.calendar?.attendees ?? []; loadError = nil
                if page == .files && value.0.files.isEmpty { page = .summary }
                // VF1: a voice named or corrected while this recap is open fills its names in now (a write of its own,
                // never inside the voice edit). Writes nothing when nothing changed, so this observation settles.
                if value.0.followsVoices, let id = card.conversationID { fillVoices(database: database, conversationID: id) }
            }
        } catch is CancellationError { }
        catch { loadError = "Couldn’t load this recap." }
    }
    private func fillVoices(database: RecapDatabase, conversationID: Int64) {
        Task.detached(priority: .utility) {
            try? await database.queue.write { db in
                try VoiceFill.refresh(db, speakers: SpeakerStore(database: database), conversationID: conversationID)
            }
        }
    }
    private func updateRecap() {
        guard let database = asks?.database, let id = conversation.conversationID,
              let defaults = try? AccountSettings(database: database) else { return }
        let settings = ConversationBuilder.JobSettings.current(defaults: defaults)
        try? database.queue.write { db in try ExtractionJobs.queueOwnerUpdate(db, conversation: id, settings: settings, now: SpendingModel.now) }
        ProcessingRuntime.shared()?.kick()
    }
    private func unlinkCalendar() {
        guard let database = asks?.database, let id = conversation.conversationID else { return }
        Task {
            do {
                let settings = ConversationBuilder.JobSettings.current(defaults: try AccountSettings(database: database))
                try await RecapSpeakers.background {
                    try ConversationOperations(store: ProcessingStore(database: database), settings: { settings }).unlinkCalendar(id)
                }
                ProcessingRuntime.shared()?.kick()
            } catch { loadError = "Couldn’t unlink this calendar event." }
        }
    }
    private func playWhenActive() {
        if player.playOnOpen(playRequest, isActive: scenePhase == .active) {
            marked = nil
            onPlayConsumed()
        }
    }
    private func retryTranscription() {
        guard !retryingTranscription else { return }
        retryingTranscription = true; transcriptionRetryError = nil
        let ids = TranscriptionRetry.stoppedSegmentIDs(for: conversation, progress: transcription.transcriptionProgress)
        Task {
            defer { retryingTranscription = false }
            do { try await transcription.reTranscribeOldConversations(segmentIDs: ids) }
            catch { transcriptionRetryError = "Couldn't retry transcription. Try again." }
        }
    }
    private func observeRelated() async {
        #if DEBUG
        if CTX2Sample.active { relatedLinks = CTX2Sample.links; return }
        if DemoLibrary.active { relatedLinks = []; return }
        #endif
        guard let database = asks?.database, let id = conversation.conversationID else { relatedLinks = []; return }
        let observation = ValueObservation.tracking { db in
            let cost = HeatActivity.begin(); defer { HeatActivity.end("recap_links_observer", cost, scheduleFlush: false) }
            return try RelatedLinks.links(db, conversationID: id)
        }.removeDuplicates()
        var counted = false
        do {
            for try await links in observation.values(in: database.queue) {
                guard !Task.isCancelled else { return }
                relatedLinks = links
                // REL2: once per opening, so taps can be set against how often links were on screen.
                if !counted, !links.isEmpty {
                    counted = true
                    try? await database.queue.write { try RelatedLinks.recordShown($0, links: links) }
                }
            }
        } catch { relatedLinks = [] }
    }
    private func openRelated(_ link: RelatedLinks.Link) {
        player.pause()
        openLink(link.url)
        try? asks?.database?.queue.write { try RelatedLinks.recordTap($0, id: link.id) }
    }
    private func dismissRelated(_ link: RelatedLinks.Link) {
        try? asks?.database?.queue.write { try RelatedLinks.dismiss($0, id: link.id) }
    }
    private func loadPlace() async {
        #if DEBUG
        if CTX2Sample.active { place = nil; partialPlace = CTX2Sample.partialPlace; return }
        if DemoLibrary.active { place = nil; partialPlace = nil; return }
        #endif
        guard let id = conversation.conversationID, conversation.importID == nil else { place = nil; return }
        let loaded = await PlacesService.shared?.conversation(id)
        if loaded != place { place = loaded }
        let partial = loaded == nil ? await PlacesService.shared?.partialVisit(id) : nil
        if partial != partialPlace { partialPlace = partial }
    }
    /// CTXI2: photos for every recap, old ones too, while "Show photos in recaps" is on and access is granted.
    private func loadPhotos() async {
        #if DEBUG
        // The demo library is for public screenshots: never show the device's own Camera Roll in it.
        if DemoLibrary.active { if !photos.isEmpty { photos = [] }; return }
        #endif
        guard let database = asks?.database, let id = conversation.conversationID, conversation.importID == nil,
              AccountSettings.standard.bool(forKey: PhotoPreferences.showKey), PhotosSource.shared.canRead else {
            if !photos.isEmpty { photos = [] }
            return
        }
        let library = PhotosSource.shared
        // Keep the database read and the Photos fetch separate. A slow fetch must not hold a database connection
        // or occupy a Swift shared worker thread.
        let input: ConversationPhotos.MatchInput?
        do { input = try await database.queue.read { db in try ConversationPhotos.matchInput(db, conversation: id) } } catch { input = nil }
        guard let input, !Task.isCancelled else {
            if input == nil, !photos.isEmpty { photos = [] }
            return
        }
        let candidates = await library.loadCandidates(from: input.window.lowerBound, to: input.window.upperBound)
        guard !Task.isCancelled else { return }
        let loaded = input.photos(from: candidates).map(\.id)
        if loaded != photos { photos = loaded }
    }
    /// CTXI2: Hide from Recap keeps the photo in the library and off this recap, for good. Offered only once a
    /// recap exists (the choice is kept on its row); the tile goes only when the choice was saved.
    private func hidePhoto(_ photo: String) {
        guard let id = conversation.conversationID else { return }
        let saved = (try? asks?.database?.queue.write { db in
            try ConversationPhotos.hide(db, conversation: id, photo: photo)
        }) ?? false
        if saved { photos.removeAll { $0 == photo } }
    }
    /// CTXI2: 72 pt tiles folded, 96 pt unfolded (the strip reads the size class).
    private var photoStrip: RecapPhotoStrip? {
        photos.isEmpty ? nil : RecapPhotoStrip(photos: photos, hide: detail.gist == nil ? nil : hidePhoto)
    }
    /// The row sits under the place card when there is one, else under the gist.
    private var photosInHeader: Bool { headerPlace != nil && !separating }
    /// CTX2: the section a partial stop's map sits under; nil leaves it in the header.
    private func partialPlaceSection(_ content: RecapSummaryContent) -> String? {
        partialPlace.flatMap { RecapSummaryContent.section(during: $0.stay, in: content.sections) }
    }
    /// The map under the chips: the conversation's place, or a partial stop no section can take.
    private var headerPlace: PlaceStore.ConversationPlace? {
        if let place { return place }
        guard let partialPlace else { return nil }
        if conversation.hasFinalRecap, partialPlaceSection(RecapSummaryContent(detail: detail, conversation: conversation)) != nil { return nil }
        return partialPlace
    }
    private var header: some View {
        VStack(alignment: .leading, spacing: RecapSpacing.small) {
            HStack(alignment: .top, spacing: RecapSpacing.small) {
                metaLine.font(.footnote).foregroundStyle(.recapQuiet).monospacedDigit()
                    .frame(maxWidth: .infinity, alignment: .leading)
                // Show the bookmark mark only once set. Toggle it in ⋯ or the hold menu.
                if let fixer, conversation.bookmarked, conversation.conversationID != nil, !separating {
                    ConversationBookmarkButton(conversation: conversation, fixer: fixer, inHeader: true)
                        .labelStyle(.iconOnly).buttonStyle(.plain)
                } else if conversation.bookmarked {
                    Image(systemName: "bookmark.fill").foregroundStyle(Color.accentColor)
                        .accessibilityLabel(conversation.markedOnPendant ? "Marked on pendant" : "Bookmarked")
                }
            }
            // Audit 3.12: a page title is never a spinner. With no recap yet the title is a placeholder and the state is a
            // footnote row under it; a recap being written again keeps its title.
            Text(Self.title(conversation)).font(.title2.bold()).foregroundStyle(conversation.hasFinalRecap ? Color.primary : Color.recapQuiet)
                .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
            if detail.waitingOnOwnModel && !ProviderSettings.shared.onDeviceOnly {
                OwnModelRecapWaitNotice()
            } else if let failure = recapFailure,
               (detail.ownModelFailed || detail.deviceUpdateFailed || wandFixture == "failure" || wandFixture == "server-failure" || !conversation.hasFinalRecap),
               !conversation.isUpdating {
                // No other model takes over automatically. The line says why writing stopped, and the wand (with its dot) retries.
                Text(failure).font(.footnote).foregroundStyle(.recapQuiet)
                    .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("recap.failure")
                // B2: say what happens next, so a failed recap never reads as one still loading.
                if detail.deviceUpdateFailed {
                    Button("Retry Recap", action: updateRecap).buttonStyle(.borderless)
                        .accessibilityIdentifier("recap.retry")
                } else if let next = recapFailureNextStep {
                    Text(next).font(.footnote).foregroundStyle(.recapQuiet)
                        .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("recap.failure.next")
                    if detail.ownModelFailed {
                        NavigationLink("Choose Another Model") {
                            OwnModelSetupScreen(provider: .shared, selection: OwnModelSelection(defaults: ProviderSettings.shared.defaults))
                        }.buttonStyle(.borderless)
                    }
                }
            } else if let state = Self.writingState(conversation, detail: detailLoaded ? detail : nil,
                                                     waitingOnRecapServer: detailLoaded && wandFixture == "server-waiting" ? true : nil) {
                HStack(spacing: RecapSpacing.small) {
                    if state != RecapConversation.waitingForServerNote && state != conversation.recapWait && (!conversation.isOngoing || conversation.isUpdating) {
                        ProgressView().controlSize(.small)
                    }
                    Text(state)
                }.font(.footnote).foregroundStyle(.recapQuiet)
                    .accessibilityElement(children: .combine).accessibilityIdentifier("recap.writing")
            } else {
                // REDO1: the current recap stays readable while Claude writes the new one.
                if isRewriting || wandFixture == "improving" {
                    HStack(spacing: RecapSpacing.small) {
                        ProgressView().controlSize(.small)
                        Text(improvingText ?? "Rewriting recap…")
                        Spacer(minLength: RecapSpacing.small)
                        // A rewrite can be stopped without changing the recap already shown.
                        Button("Cancel", action: cancelRewrite).buttonStyle(.borderless)
                            .accessibilityIdentifier("recap.rewriting.cancel")
                    }.font(.subheadline).foregroundStyle(.recapQuiet)
                        .accessibilityElement(children: .contain).accessibilityIdentifier("recap.rewriting")
                }
            }
            // Organize part 1: one "filed" line under the title, folders then tags. Unfiled and untagged: nothing at all.
            if let collections, !separating, !conversation.rowIDs.isEmpty {
                RecapFiledLine(model: collections, conversations: conversation.rowIDs, openFolder: { collection in
                    if let onOpenCollection { onOpenCollection(collection) }
                    else { openedCollection = collection }
                }, openTag: onOpenTag)
            }
            // CALS3: the linked invite, with Unlink, under the title.
            if let event = detail.calendar {
                RecapCalendarLine(title: event.title) { unlinkCalendar() }
            }
            HStack(alignment: .top, spacing: RecapSpacing.small) {
                // Show the same people bubbles as Today, in place of the name and voice chips.
                ConversationPeopleRow(summary: separating || lineSelection != nil ? ConversationPeopleSummary([]) : speakers.peopleSummary,
                                      justNamed: speakers.justNamed, updating: speakers.updating,
                                      disabled: speakers.store == nil,
                                      showsVoices: !separating && lineSelection == nil,
                                      voices: separating || lineSelection != nil ? nil : detail.voices,
                                      openPerson: { speaker in
                    player.pause()
                    if asks != nil, let id = speaker.personID { openedPerson = ConversationPersonItem(id: id) }
                    else { whoIsThis = SpeakerSheetItem(speaker: speaker) }
                }, check: { speaker in
                    player.pause(); whoIsThis = SpeakerSheetItem(speaker: speaker)
                }, openVoices: { player.pause(); openVoiceReview() },
                suppress: speakers.canEditDisposition ? { speaker, reason in
                    Task { await speakers.suppress(speaker, reason: reason) }
                } : nil, suppressUnknowns: speakers.canEditDisposition ? { reason in
                    Task { await speakers.suppress(speakers.peopleSummary.unknownVoices, reason: reason) }
                } : nil, database: asks?.database, conversationIDs: conversation.rowIDs, openLinked: { id in
                    player.pause(); openedPerson = ConversationPersonItem(id: id)
                })
                if conversation.importID != nil { Chip(conversation.importLabel, systemImage: "doc") }
            }
            if let headerPlace, !separating { RecapPlaceRow(place: headerPlace).padding(.top, RecapSpacing.xSmall) }
            if photosInHeader, let photoStrip { photoStrip.padding(.top, RecapSpacing.xSmall) }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The page title: the same words as the conversation's row on Home (`homeTitle`), never a state.
    static func title(_ conversation: RecapConversation) -> String { conversation.homeTitle }
    /// The footnote under the title while the recap is written (the row's gist slot says the same), or while the talk
    /// is still going on; nil otherwise.
    static func writingState(_ conversation: RecapConversation, detail: ProcessingStore.RecapDetail? = nil,
                             waitingOnRecapServer: Bool? = nil) -> String? {
        // The page's failure line comes from its own live read (`detail.failure`); when that has cleared, a write has
        // started again, so a list snapshot still marked failed reads as being written.
        var current = conversation
        if let detail { detail.applyUnwrittenRecapStatus(to: &current) }
        if let waitingOnRecapServer { current.waitingOnRecapServer = waitingOnRecapServer }
        if let note = current.writingNote {
            return current.recapFailed ? RecapConversation.writingRecapNote : note
        }
        if current.isOngoing { return "Still going on. The recap is written once it ends." }
        return nil
    }
    /// The place in the meta line, only when the place row (MAP1) isn't showing it.
    private var metaPlace: String? { place == nil ? detail.placeName : nil }
    /// Metadata can wrap at large type without clipping the place or the time.
    private var metaLine: some View {
        let day = ConversationGrouping.dayHeading(conversation.start)
        let time = conversation.estimated ? nil : conversation.timeRangeLabel
        // B6: the one duration format ("7 h 14 min"), not "434min".
        let length = conversation.estimated ? "Text" : DayLine.length(duration: conversation.length)
        return ViewThatFits(in: .horizontal) {
            Text([day, time, length, metaPlace].compactMap { $0 }.joined(separator: " · ")).lineLimit(1)
            VStack(alignment: .leading, spacing: RecapSpacing.xSmall) {
                Text(day)
                if let time { Text(time) }
                Text(length)
                if let metaPlace { Text(metaPlace) }
            }.fixedSize(horizontal: false, vertical: true)
        }
    }
    // MARK: PT1b

    /// SEP1: one row of the transcript. Consecutive chunks from one speaker share a turn: its first row carries the
    /// header (and a cut or join marker), and the turn's rows share one playing tint. The stack loads rows lazily,
    /// not whole turns, so it can render a long stretch from one speaker as it scrolls into view.
    private struct TranscriptRow: Identifiable {
        let line: TranscriptChunk
        /// The turn's first row: the speaker and the playing tint are the turn's.
        let turnFirst: TranscriptChunk
        let turn: Int
        /// Its place in the transcript's rows (Separate's guide counts rows the same way).
        let index: Int
        let startsTurn: Bool
        var endsTurn: Bool
        /// The scroll target: the chunk id for the row that leads its line, else the sentence's key.
        let id: AnyHashable
    }
    /// What every row reads, worked out once per update instead of once per row (SEP1: per-row scans of every line
    /// made a long transcript slow to build and jittery to scroll).
    private struct TranscriptRowContext {
        let currentLine: TranscriptChunk.ID?
        let focusedLine: TranscriptChunk.ID?
        let playingTurn: Int?
        let corrections: [TranscriptChunk.ID: TranscriptCorrections.History]
        let joins: [TranscriptChunk.ID: ConversationOperations.Join]
        let selectedIDs: Set<TranscriptChunk.ID>
    }
    /// In Separate mode a word-timed line is one row per sentence; elsewhere every line is one row.
    private func rows(of line: TranscriptChunk) -> [TranscriptChunk] { separating ? sentences[line.id] ?? [line] : [line] }
    private func startsConversation(_ row: TranscriptChunk) -> Bool {
        row.id == conversation.lines.first?.id && row.firstWord == conversation.lines.first?.firstWord
    }
    private func isCut(_ row: TranscriptChunk) -> Bool { separating && cuts.contains { $0.id == row.id && $0.firstWord == row.firstWord } }
    /// Jump To and the outline: scroll the transcript to a row.
    private func jump(_ row: AnyHashable) {
        jumpRequest = SeparateJumpRequest(row: row, number: (jumpRequest?.number ?? 0) + 1)
    }
    /// Tapping a line adds a cut there; tapping a cut again takes it away. The first line starts the conversation already.
    private func toggleCut(_ row: TranscriptChunk) {
        if let index = cuts.firstIndex(where: { $0.id == row.id && $0.firstWord == row.firstWord }) { cuts.remove(at: index); return }
        guard !startsConversation(row) else { return }
        cuts.append(row)
        cuts.sort { ($0.start, $0.firstWord) < ($1.start, $1.firstWord) }
    }
    /// The chunk each Combine join starts at, in one pass over the lines.
    private var joinsByLine: [TranscriptChunk.ID: ConversationOperations.Join] {
        guard !joins.isEmpty else { return [:] }
        var result: [TranscriptChunk.ID: ConversationOperations.Join] = [:]
        for join in joins {
            if let line = joinLine(join), result[line] == nil { result[line] = join }
        }
        return result
    }
    private func transcriptRows(joinLines: Set<TranscriptChunk.ID>, guide: SeparateCues.Guide? = nil) -> [TranscriptRow] {
        var result: [TranscriptRow] = []
        result.reserveCapacity(conversation.lines.count)
        var turn = -1
        var turnFirst: TranscriptChunk?
        for line in conversation.lines {
            let lineRows = rows(of: line)
            for (index, row) in lineRows.enumerated() {
                let lead = row.firstWord == line.firstWord
                let opens = turnFirst == nil || (lead && startsTurn(line, joinLines: joinLines)) || isCut(row)
                    || guide?.opensTurn(result.count) == true
                if opens {
                    if !result.isEmpty { result[result.count - 1].endsTurn = true }
                    turn += 1; turnFirst = row
                }
                let leads = !separating || index == 0
                result.append(TranscriptRow(line: row, turnFirst: turnFirst ?? row, turn: turn, index: result.count, startsTurn: opens, endsTurn: false,
                                            id: leads ? AnyHashable(row.id) : AnyHashable(row.rowKey)))
            }
        }
        if !result.isEmpty { result[result.count - 1].endsTurn = true }
        return result
    }

    /// SEP1: lazy, one item per row; in Separate each place is a section whose header stays pinned while its rows scroll.
    /// Split out of `transcriptContent` so each part type-checks quickly.
    private func transcriptStack(rows: [TranscriptRow], context: TranscriptRowContext, guide: SeparateCues.Guide?) -> some View {
        let sections: [SeparateCues.Guide.Section] = guide?.sections ?? []
        let pinned: PinnedScrollableViews = sections.isEmpty ? [] : .sectionHeaders
        return LazyVStack(alignment: .leading, spacing: 0, pinnedViews: pinned) {
            if sections.isEmpty {
                transcriptRowList(rows[...], all: rows, context: context, guide: guide)
            } else if let guide {
                ForEach(sections) { (section: SeparateCues.Guide.Section) in
                    Section {
                        transcriptRowList(Self.sectionRows(rows, in: section), all: rows, context: context, guide: guide)
                    } header: { placeHeader(section, rows: rows, guide: guide) }
                }
            }
        }.padding(.horizontal, -RecapSpacing.medium)
    }
    private func transcriptRowList(_ slice: ArraySlice<TranscriptRow>, all rows: [TranscriptRow], context: TranscriptRowContext,
                                   guide: SeparateCues.Guide?) -> some View {
        let firstID: TranscriptRow.ID? = rows.first?.id
        return ForEach(slice) { (row: TranscriptRow) in
            transcriptRow(row, context: context, first: row.id == firstID, guide: guide)
        }
    }
    /// Sentence rows in Separate mode, for the layout's row count.
    private var separateRowCount: Int {
        var count = 0
        for line in conversation.lines { count += rows(of: line).count }
        return count
    }
    private static func sectionRows(_ rows: [TranscriptRow], in section: SeparateCues.Guide.Section) -> ArraySlice<TranscriptRow> {
        guard !rows.isEmpty else { return [] }
        let first = min(section.first, rows.count - 1)
        let last = max(first, min(section.last, rows.count - 1))
        return rows[first...last]
    }
    @ViewBuilder private func placeHeader(_ section: SeparateCues.Guide.Section, rows: [TranscriptRow], guide: SeparateCues.Guide) -> some View {
        if let name = section.name, section.first < rows.count {
            let line = rows[section.first].line, last = rows[min(section.last, rows.count - 1)].line
            let suggested = section.first > 0 && guide.suggested.contains(section.first) && !isCut(line)
            SeparatePlaceHeader(name: name, range: SeparateLayout.range(Int64((line.start * 1000).rounded()), Int64((last.end * 1000).rounded())),
                                cutHere: suggested ? { toggleCut(line) } : nil)
        } else {
            Color.clear.frame(height: 0)
        }
    }

    /// LT1: lines of an unnamed voice whose every turn was set aside as mixed. Imported names are headings, not voices.
    static func offersLineVoice(speaker: ConversationSpeaker?, imported: Bool) -> Bool {
        guard !imported, let speaker else { return false }
        return speaker.personID == nil && speaker.nonPersonReason == nil && !speaker.hasCleanClip
    }
    private func namesLine(_ speaker: ConversationSpeaker?) -> Bool {
        guard let speaker, speakers.store != nil, conversation.conversationID != nil, !separating, lineSelection == nil else { return false }
        return Self.offersLineVoice(speaker: speaker, imported: importedDisplay != nil)
    }
    private func transcriptRow(_ row: TranscriptRow, context: TranscriptRowContext, first: Bool, guide: SeparateCues.Guide?) -> some View {
        let line = row.line
        let speaker = displaySpeaker(for: row.turnFirst)
        let color = speakerColor(personID: speaker?.personID, isMe: speaker?.isOwner ?? false)
        let playing = context.playingTurn == row.turn
        let correction = context.corrections[line.id]
        let emphasis = RecapLineEmphasis.of(isPlaying: context.currentLine == line.id, isMarked: context.focusedLine == line.id)
        let leads = row.id == AnyHashable(line.id)
        let radius = RecapStyle.cornerRadius
        return VStack(alignment: .leading, spacing: RecapSpacing.xSmall) {
            if row.startsTurn {
                if let guide, guide.suggested.contains(row.index), guide.section(startingAt: row.index) == nil, !isCut(line) {
                    SeparateSuggestedCut { toggleCut(line) }
                }
                lineExtras(line, join: context.joins[line.id])
                TranscriptTurnHeader(speaker: speaker, time: TranscriptTimestamp.label(for: line, in: conversation),
                                     justNamed: speaker != nil && speakers.justNamed == speaker?.number,
                                     updating: speaker != nil && speakers.updating == speaker?.number,
                                     canEdit: importedDisplay == nil && speakers.store != nil && !separating && lineSelection == nil, line: line.id) {
                    guard let speaker else { return }
                    player.pause(); whoIsThis = SpeakerSheetItem(speaker: speaker)
                }
            }
            Button { tapLine(line) } label: {
                VStack(alignment: .leading, spacing: RecapSpacing.xSmall) {
                    if lineSelection != nil {
                        Image(systemName: context.selectedIDs.contains(line.id) ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(Color.accentColor).accessibilityHidden(true)
                    }
                    // Plain Text, as before #369: a selectable UITextView here took the line's tap and hold. "Correct…"
                    // is in the hold menu; a corrected line keeps its faint dotted underline.
                    Text(displayText(for: line)).underline(correction != nil, pattern: .dot, color: .secondary)
                        .font(.body).foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let correction {
                        HStack(spacing: RecapSpacing.xSmall) {
                            Text("Corrected from \"\(correction.oldWords)\"")
                                .font(.caption).foregroundStyle(.recapQuiet)
                            Button("Undo") { undo(correction) }.font(.caption.weight(.semibold))
                        }
                    }
                }.frame(minHeight: RecapStyle.minimumTapTarget, alignment: .leading)
                    .background(emphasis == .marked ? Color.accentColor.opacity(0.18) : .clear,
                                in: .rect(cornerRadius: radius))
                    .contentShape(.rect)
            }.buttonStyle(.plain)
                .accessibilityIdentifier(leads ? "recap.line.\(line.id)" : "recap.line.\(line.rowKey)")
                .accessibilityLabel([TranscriptTimestamp.label(for: line, in: conversation), displayText(for: line)].compactMap { $0 }.joined(separator: ", "))
                .accessibilityHint(separating ? (startsConversation(line) ? "" : "Starts the next conversation here") : lineSelection != nil ? "Extends the selection to this line" : conversation.isText ? "" : context.currentLine == line.id ? "Pauses audio" : player.pausedLine == line.id ? "Resumes audio" : "Plays audio from this line")
                .accessibilityAddTraits(context.selectedIDs.contains(line.id) || emphasis != .none ? .isSelected : [])
                .disabled(deleting)
                .contextMenu {
                    if conversation.conversationID != nil, !separating, lineSelection == nil {
                        Button("Correct…", systemImage: "pencil") {
                            player.pause(); correcting = CorrectionRequest(line: line, words: nil)
                        }
                    }
                    if canSelect { Button { selectLine(line) } label: { Label("Select lines", systemImage: "checkmark.circle") } }
                    // LT1: a mixed diarizer voice, such as speech and TV, cannot be named as a whole. Its lines can.
                    if namesLine(displaySpeaker(for: line)) {
                        Button("Who Said This?", systemImage: "person.crop.circle.badge.questionmark") {
                            player.pause(); lineSpeaker = LineSpeakerItem(line: line)
                        }
                    }
                }
                .accessibilityActions {
                    if canSelect { Button("Select Lines") { selectLine(line) } }
                    if let correction { Button("Undo Correction") { undo(correction) } }
                }
                .appEntityIdentifier(EntityIdentifier(for: MomentEntity(line: line, conversationTitle: conversation.presentedTitle)))
        }
        // A turn reads as one card: its rows' padding meets with no gap, so the tint is one shape with round outer corners.
        .padding(.horizontal, RecapSpacing.medium)
        .padding(.top, row.startsTurn ? RecapSpacing.medium : RecapSpacing.xSmall)
        .padding(.bottom, row.endsTurn ? RecapSpacing.medium : 0)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(playing ? color.opacity(0.12) : .clear,
                    in: UnevenRoundedRectangle(topLeadingRadius: row.startsTurn ? radius : 0, bottomLeadingRadius: row.endsTurn ? radius : 0,
                                               bottomTrailingRadius: row.endsTurn ? radius : 0, topTrailingRadius: row.startsTurn ? radius : 0))
        .padding(.top, row.startsTurn && !first ? RecapSpacing.small : 0)
        .modifier(SeparateNotesBelow(notes: guide?.notesAfter[row.index] ?? []))
        .id(row.id)
    }

    @ViewBuilder private func lineExtras(_ line: TranscriptChunk, join: ConversationOperations.Join?) -> some View {
        if isCut(line) {
            HStack(spacing: RecapSpacing.small) {
                Image(systemName: "scissors").accessibilityHidden(true)
                Text("New conversation").font(.footnote.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                Rectangle().fill(Color.accentColor).frame(height: 2).accessibilityHidden(true)
            }.accessibilityElement(children: .combine)
        }
        if !separating, line.firstWord == 0, let join {
            HStack(spacing: RecapSpacing.small) {
                Text("Combined here · \(Date(timeIntervalSince1970: Double(join.at) / 1000).formatted(date: .omitted, time: .shortened))")
                    .font(.footnote).foregroundStyle(.recapQuiet).fixedSize(horizontal: false, vertical: true)
                Rectangle().fill(Color.recapQuiet.opacity(0.4)).frame(height: 1).accessibilityHidden(true)
            }.accessibilityElement(children: .combine)
        }
    }
    private func correction(for line: TranscriptChunk) -> TranscriptCorrections.History? {
        detail.transcriptCorrections.last { $0.chunkID == line.id }
    }
    private func undo(_ correction: TranscriptCorrections.History) {
        guard let database = asks?.database else { return }
        do {
            try database.queue.write { try TranscriptCorrections.undo($0, correctionID: correction.id) }
            transcription.reloadRecaps()
        } catch { loadError = "Couldn’t undo this correction." }
    }
    private func joinLine(_ join: ConversationOperations.Join) -> TranscriptChunk.ID? {
        conversation.lines.first { Int64(($0.start * 1000).rounded()) >= join.at }?.id
    }
    /// The Separate button: the one cut's time, or how many conversations the cuts make.
    private var separateTitle: String {
        switch cuts.count {
        case 0: return "Separate"
        case 1: return cuts.first.flatMap { TranscriptTimestamp.label(for: $0, in: conversation) }.map { "Separate at \($0)" } ?? "Separate"
        default: return "Separate into \(cuts.count + 1)"
        }
    }
    private var separateHint: String {
        switch cuts.count {
        case 0: return "Tap a line where a new conversation starts."
        case 1: return "Tap lines to add or remove cuts."
        default: return "\(cuts.count) cuts · \(cuts.count + 1) conversations"
        }
    }
    private func loadSentences() async {
        guard separating, let database = asks?.database else { sentences = [:]; separateLayout = SeparateLayout(); return }
        let lines = conversation.lines, start = conversation.startMilliseconds, end = conversation.endMilliseconds
        let loaded = try? await RecapSpeakers.background {
            try database.queue.read { db in try (TranscriptCut.sentences(db, lines: lines), SeparateCues.load(db, from: start, to: end)) }
        }
        guard !Task.isCancelled else { return }
        let split = loaded?.0 ?? [:]
        sentences = split
        // SEP4: the same rows the transcript draws (each line, or its sentences), with the ids it scrolls to.
        var layout = SeparateLayout()
        var timed: [SeparateCues.Line] = []
        for line in lines {
            for (index, row) in (split[line.id] ?? [line]).enumerated() {
                layout.rowIDs.append(index == 0 ? AnyHashable(row.id) : AnyHashable(row.rowKey))
                timed.append(.init(start: Int64((row.start * 1000).rounded()), end: Int64((row.end * 1000).rounded())))
            }
        }
        layout.rowStarts = timed.map(\.start)
        layout.guide = SeparateCues.guide(lines: timed, stays: loaded?.1.stays ?? [], events: loaded?.1.events ?? [])
        separateLayout = layout
    }
    /// Where each chosen cut is in the layout's rows, for the outline.
    private var cutRows: [Int] {
        guard !cuts.isEmpty else { return [] }
        let leads = Dictionary(conversation.lines.map { ($0.id, $0.firstWord) }, uniquingKeysWith: { first, _ in first })
        let keys = Set(cuts.map { leads[$0.id] == $0.firstWord ? AnyHashable($0.id) : AnyHashable($0.rowKey) })
        return separateLayout.rowIDs.indices.filter { keys.contains(separateLayout.rowIDs[$0]) }
    }
    private var separateBar: some View {
        VStack(spacing: 10) {
            Text(separateHint).font(.subheadline).foregroundStyle(.recapQuiet).accessibilityIdentifier("separate.hint")
            let buttons = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 12))
            buttons {
                Button { separating = false; cuts = [] } label: {
                    Text("Cancel").font(.headline).frame(maxWidth: .infinity, minHeight: 50)
                }.buttonStyle(.bordered).buttonBorderShape(.capsule)
                Button {
                    guard let fixer, !cuts.isEmpty else { return }
                    let chosen = cuts
                    separating = false; cuts = []
                    Task { await fixer.separate(conversation, at: chosen) }
                } label: {
                    // SEP6: the button stays on one line. If the time does not fit, the button says "Separate" and
                    // the cut row above shows the time.
                    ViewThatFits(in: .horizontal) {
                        Text(separateTitle).lineLimit(1)
                        Text("Separate").lineLimit(1)
                    }.font(.headline).frame(maxWidth: .infinity, minHeight: 50)
                }.buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
                    .accessibilityLabel(separateTitle)
                    .disabled(cuts.isEmpty || fixer == nil)
                    .accessibilityIdentifier("separate.confirm")
            }
        }
    }
    /// #56: the exact builder rows of a folded ongoing card, so Your Own Model Ask stays on its parts.
    /// A single conversation keeps the existing start/end scope with no folded IDs.
    private var foldedAskConversationIDs: [Int64] {
        let folded = conversation.foldedConversationIDs
        if !folded.isEmpty { return folded }
        // A card whose fold IDs were not populated can still identify its builder rows from its ongoing parts.
        guard conversation.ongoingParts.count > 1 else { return [] }
        return conversation.ongoingParts.compactMap(\.conversationID)
    }
    private var canWriteWithTemplate: Bool {
        asks?.database != nil && conversation.conversationID != nil && !conversation.lines.isEmpty && !separating && lineSelection == nil
            // TDY1: a template reads one row; a folded ongoing talk gets it once its parts are written.
            && conversation.foldedConversationIDs.count < 2
    }
    /// The templates the wand lists; read again when Manage Templates closes, so a new or renamed one shows at once.
    private func reloadTemplates() {
        guard let database = asks?.database, conversation.conversationID != nil else { templates = []; return }
        let store = RecapTemplateStore(database: database)
        templates = ((try? store.all()) ?? []).filter { $0.role != .day }
        defaultWriteTemplate = try? store.writeDefault()
    }
    private func openTemplate(_ template: RecapTemplate) {
        guard let database = asks?.database, let id = conversation.conversationID else { return }
        player.pause()
        templateSheet = TemplateResultModel(service: TemplateResultServices.service(for: database), conversationID: id, template: template,
                                            modelTitle: TemplateResultServices.modelTitle(database))
    }
    private var canFix: Bool { fixer != nil && conversation.conversationID != nil && conversation.importID == nil }
    private var canShare: Bool { !conversation.lines.isEmpty || detail.gist != nil }
    private var hasMoreMenu: Bool {
        canImproveTranscript || canFix || canSelect || canShare || speakers.store != nil || onDeleteConversation != nil
            || (conversation.conversationID != nil && (asks?.database != nil || fixer != nil || collections != nil || peopleTopics != nil))
    }
    private var cloudModelName: String {
        TranscriberRoute.modelName(TranscriberSettings.shared.model, catalog: TranscriberSettings.shared.models)
    }
    private var canImproveTranscript: Bool {
        TranscriptCloudImprovement.isAvailable(hasOnDeviceText: hasOnDeviceTranscript,
                                               choice: TranscriberSettings.shared.choice,
                                               onDeviceOnly: ProviderSettings.shared.onDeviceOnly)
    }
    private func improveTranscript() {
        guard !improvingTranscript else { return }
        improvingTranscript = true; transcriptionRetryError = nil
        Task {
            defer { improvingTranscript = false }
            do { try await transcription.improveOnDeviceTranscript(chunkIDs: conversation.lines.map(\.id)) }
            catch { transcriptionRetryError = TranscriptsModel.failureMessage(error) }
        }
    }
    /// The owner's explicit Redo of this one recap (write-once allows only owner rewrites).
    private var canRedo: Bool {
        let canRetry = detail.serverRecapFailed && showsWand && !detail.serverRecapPurchaseHeld
        return asks?.database != nil && conversation.conversationID != nil
            && (detail.gist != nil || canRetry) && !ProviderSettings.shared.onDeviceOnly
    }
    private var isRewriting: Bool { detail.isRewriting || conversation.isRewriting }

    /// Redo keeps a title the owner set, and its confirmation says so (read when asked, a one-row read).
    private func confirmRedo() {
        redoOwnerTitle = nil
        if let database = asks?.database, let id = conversation.conversationID {
            redoOwnerTitle = try? database.queue.read { db in try ConversationRename.ownerTitle(db, conversationID: id) }
        }
        confirmingRedo = true
    }
    private func redoRecap() {
        guard let database = asks?.database, let id = conversation.conversationID else { return }
        let provider = ProviderSettings.shared
        let model = SpendingModel(settings: provider, defaults: provider.defaults, database: { database },
                                  improveScope: .conversation(id), forceImprove: true)
        model.beginImprove()
        transcription.reloadRecaps()
    }
    private var shareLink: some View {
        ConversationShareMenu(conversation: conversation, detail: detail, controller: audioShare)
    }
    private var moreMenu: some View {
        Menu {
            // MENU1: the full menu was taller than the unfolded Duo's ~669 pt screen, so the system made it scroll, and
            // its glass refracted the rows sliding under its edges (the "kaleidoscope" on hold-and-drag). Filing
            // actions share one compact row, as Apple's menus do, and Share is not repeated here: its own button sits
            // right beside ⋯. The menu now fits on every pose and stays still under a drag. Organize part 1: the
            // same items as the hold menu, Bookmark · Folder · Topic, then Colour.
            ConversationOrganizeItems(conversation: conversation, fixer: fixer, collections: collections, topics: peopleTopics,
                                      addToFolder: { collectionsOpen = true }, moveToTopic: { topicsOpen = true },
                                      colour: { tagTarget = TagTarget(conversations: Set(conversation.rowIDs)) })
            Section {
                // MENU2: Rename · Versions · Voices share one compact row, like Bookmark · Folder · Topic above,
                // so the full menu fits the folded Duo without scrolling during a hold-and-drag.
                let canVersions = asks?.database != nil && conversation.conversationID != nil
                let canRename = fixer?.canRename(conversation) == true
                if canRename || canVersions || speakers.store != nil {
                    ControlGroup {
                        if canRename { ConversationRenameButton(title: "Rename") { renaming = conversation } }
                        if canVersions {
                            Button { showingVersions = true } label: { Label("Versions", systemImage: "clock.arrow.circlepath") }
                        }
                        if speakers.store != nil {
                            Button { player.pause(); openVoiceReview() } label: { Label("Voices", systemImage: "waveform") }
                                .accessibilityLabel("Voices in This Conversation")
                        }
                    }
                }
                if canImproveTranscript {
                    Button(action: improveTranscript) {
                        Label(improvingTranscript ? "Improving Transcript…" : "Improve with \(cloudModelName) (sends affected recordings)", systemImage: "waveform.badge.magnifyingglass")
                    }.disabled(improvingTranscript)
                }
                // REDO2: the wand's first row rewrites with the model that wrote the recap, even when it is not Improve With.
                // The ⋯ menu offers a same-model rewrite only when there is no wand.
                if canRedo, !showsWand {
                    if let improveModel = improveShortcutModel {
                        // One tap; the first recap goes into Versions, so nothing is lost.
                        Button { askRewrite(nil) } label: { Label("Improve With \(AIModels.title(model: improveModel))", systemImage: "wand.and.stars") }
                            .disabled(isRewriting).accessibilityIdentifier("recap.improve")
                    } else {
                        Button { confirmRedo() } label: { Label("Redo Recap", systemImage: "arrow.clockwise") }
                            .disabled(detail.serverRecapFailed ? wandBusy : isRewriting)
                    }
                }
            }
            // The four fixes share a native submenu so the menu fits the unfolded Duo without scrolling on hold and drag.
            // MENU2: Select Lines shares Fix's section to save a divider. The tour uses the full production menu.
            if canSelect || canFix {
                Section {
                    if canSelect {
                        if lineSelection != nil {
                            Button { lineSelection = nil } label: { Label("Cancel Selection", systemImage: "xmark") }.disabled(deleting)
                        } else {
                            Button { page = .transcript; if let line = conversation.lines.first { selectLine(line) } } label: {
                                Label("Select Lines", systemImage: "checkmark.circle")
                            }
                        }
                    }
                    if canFix {
                        Menu {
                            Button { combining = true } label: { Label("Combine With…", systemImage: "arrow.triangle.merge") }
                            if conversation.canSeparate {
                                Button { page = .transcript; cuts = []; separating = true } label: { Label("Separate…", systemImage: "rectangle.split.2x1") }
                            }
                            if let join = joins.last, let fixer {
                                Button { Task { await fixer.separateAgain(join) } } label: { Label("Separate Again", systemImage: "arrow.triangle.branch") }
                            }
                            if conversation.isAmbient, let fixer {
                                Button { Task { await fixer.markNotConversation(conversation, false) } } label: { Label("Show in Recaps", systemImage: "eye") }
                            } else {
                                Button { hideReasonTarget = conversation } label: { Label("Not a Conversation", systemImage: "eye.slash") }
                            }
                        } label: { Label("Fix", systemImage: "wrench.and.screwdriver") }
                            .accessibilityIdentifier("recap.fix")
                    }
                }
            }
            if let onDeleteConversation {
                Section { Button(role: .destructive, action: onDeleteConversation) { Label("Delete", systemImage: "trash") } }
            }
        } label: { Label("More", systemImage: "ellipsis") }
            .menuOrder(.fixed).accessibilityIdentifier("recap.more")
    }
    private func openVoiceReview() {
        let review = UnknownVoicesModel(store: speakers.store as? VoiceGroupEditing, conversationID: conversation.conversationID, toasts: speakers.toasts)
        review.onChange = { [speakers] in await speakers.reload() }
        voicesReviewModel = review
        reviewingVoices = true
    }
    private func loadFixes() async {
        speakers.configure(store: speakerStore ?? asks?.database.map { SpeakerStore(database: $0) }, conversation: conversation)
        await speakers.reload()
        if let fixer { joins = await fixer.joins(of: conversation) }
    }

    private var showsPlayer: Bool { !conversation.isText && !conversation.lines.isEmpty && !separating }
    private var playerRow: some View {
        HStack(spacing: RecapSpacing.small) {
            Button { player.toggle() } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.body).foregroundStyle(Color.accentColor)
                    .frame(minWidth: RecapStyle.minimumTapTarget, minHeight: RecapStyle.minimumTapTarget)
                    .contentShape(.rect)
            }.buttonStyle(.plain)
                .accessibilityLabel(player.isPlaying ? "Pause audio" : "Play audio")
                .accessibilityIdentifier("recap.playback.toggle")
            Text(recapClock(player.elapsed)).monospacedDigit().fixedSize()
                .accessibilityIdentifier("recap.playback.elapsed")
            scrubberSlider
            Text(recapClock(conversation.length)).foregroundStyle(.recapQuiet).monospacedDigit().fixedSize()
                .accessibilityIdentifier("recap.playback.total")
            Menu {
                Picker("Playback speed", selection: Binding(get: { player.speed }, set: { player.setSpeed($0) })) {
                    ForEach([1.0, 1.5, 2.0], id: \.self) { speed in
                        Text("\(speed.formatted())×").tag(speed)
                    }
                }
            } label: {
                // B14 (H1a): a symbol menu, not a "1×" text item; the chosen speed is its value.
                Label("Speed", systemImage: "gauge.with.dots.needle.33percent").labelStyle(.iconOnly)
                    .foregroundStyle(Color.accentColor)
                    .frame(minWidth: RecapStyle.minimumTapTarget, minHeight: RecapStyle.minimumTapTarget)
                    .contentShape(.rect)
            }.accessibilityLabel("Playback speed").accessibilityValue("\(player.speed.formatted()) times")
                .accessibilityIdentifier("recap.playback.speed")
        }.font(.footnote)
            // Keep the transport in one row at AX5, with all controls at least 44 points.
            // Transcript text continues to use the user's full Dynamic Type size.
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .padding(.horizontal, RecapSpacing.small).padding(.vertical, RecapSpacing.xSmall)
            // Audit 3.10: Liquid Glass alone, with no material under it.
            .glassEffect(.regular, in: .capsule)
    }
    private var scrubberSlider: some View {
        Slider(value: Binding(get: { player.elapsed }, set: { player.seek($0) }), in: 0...max(1, conversation.length))
            .frame(minHeight: 44)
            .accessibilityLabel("Playback position").accessibilityValue(recapClock(player.elapsed))
    }
}

/// First recap and the wand.
extension RecapView {

    private var wandFixture: String? {
        #if DEBUG
        RecapLaunch.wandFixture
        #else
        nil
        #endif
    }

    /// The failure tour represents the state before a first recap exists. The sample conversation
    /// itself remains fully populated so the rest of the detail screen is deterministic.
    private var wandHasRecap: Bool {
        if wandFixture == "failure" || wandFixture == "server-failure" { return false }
        // The "written" fixture stands for a stored recap (its credit line says so); the sample has no stored gist.
        if wandFixture == "written" { return true }
        return detail.gist != nil
    }
    /// B2: show the paragraph skeleton only while loading. For a failed recap or a waiting or stopped transcript,
    /// the status lines above say what happens next instead.
    private var summaryStopped: Bool {
        if detail.waitingOnOwnModel || (recapFailure != nil && !conversation.isUpdating) { return true }
        guard conversation.draftSpans.isEmpty else { return false }
        if currentTranscriptionProgress != nil { return (transcriptionWaitReason ?? transcription.transcriptionWaitReason) != nil }
        return transcription.transcriptionProgress.blockedReason(for: conversation) != nil
    }
    private var recapFailureNextStep: String? {
        if wandFixture == "failure" { return RecapWriter.nextStep("incomplete", laterRetryLeft: true) }
        if wandFixture == "server-failure" { return nil }
        return detail.failureNextStep
    }
    private var recapFailure: String? {
        if wandFixture == "failure" { return "Claude Sonnet 5.5 couldn’t write this recap after 5 tries: the reply was cut off." }
        if wandFixture == "server-failure" {
            return RecapWriter.failure(model: "claude-sonnet-5-5", attempts: 1, error: ServerFirstRecapHandoff.Failure.unconfirmed.rawValue)
        }
        return detail.failure
    }
    private var displayedWrittenBy: String? {
        if wandFixture == "written" { return "Written by Claude Sonnet 5.5" }
        if wandFixture == "failure" { return nil }
        // The credit line names the template so it is clear which one wrote the recap.
        guard let template = detail.recapTemplate, let writtenBy = detail.writtenBy else { return detail.writtenBy }
        return "\(writtenBy) in \(template)"
    }

    /// Improve With (AI settings): the wand lists it first, and the ⋯ shortcut uses it.
    private var improveModel: String { ConversationBuilder.JobSettings.current(defaults: ProviderSettings.shared.defaults).model }
    /// The ⋯ menu's "Improve With <model>": only when another model wrote the recap.
    private var improveShortcutModel: String? {
        guard detail.gist != nil, !detail.keptPrivate, let writer = detail.writerModel, writer != improveModel else { return nil }
        return improveModel
    }
    /// "Improving with Opus 5.5…" while a recap is written again, when its model is known.
    private var improvingText: String? {
        if wandFixture == "improving" { return "Improving with Opus 5.5…" }
        guard isRewriting, detail.workingPicked, let model = detail.workingModel, AIModels.vendor(of: model) != nil else { return nil }
        return "Improving with \(AIModels.title(model: model))…"
    }
    /// The wand writes or rewrites this recap with a cloud model the owner picks. Never for a conversation kept
    /// private or under On-device Only, and only once there is a transcript to write from.
    private var showsWand: Bool {
        // The screen tour's sample conversations have no stored row (no conversation id, no detail query), so a
        // wand fixture stands in for that storage state; it never reaches a release build (`wandFixture` is nil).
        let stored: Bool = wandFixture != nil
            || (detailLoaded && asks?.database != nil && conversation.conversationID != nil && !ProviderSettings.shared.onDeviceOnly)
        guard stored, !detail.keptPrivate, !separating, !conversation.isOngoing else { return false }
        return wandHasRecap || (!conversation.lines.isEmpty && !conversation.noSpeech)
    }
    /// Every model currently available to the owner (all of them in the tour fixture).
    private var sendableModels: [String] {
        guard wandFixture == nil else { return AIModels.all }
        let provider = ProviderSettings.shared
        let existing = AIModels.usable(defaults: provider.defaults, keys: provider.keys)
        guard let current = OwnModelSelection(defaults: provider.defaults).id else { return existing }
        return [OwnModelSelection.modelID(current)] + existing
    }
    /// REDO2: the model the wand's top row rewrites with, the one that wrote this recap; nil hides the row.
    private var sameModel: String? {
        guard wandHasRecap else { return nil }
        let writer: String? = wandFixture == "written" ? "claude-sonnet-5-5" : detail.writerModel
        return RecapRedoWording.sameModel(writer: writer, usable: sendableModels)
    }
    /// The models the wand lists: Improve With first, then the owner's favorite models.
    private var wandModels: [String] {
        let usable: [String]
        if wandFixture == nil {
            // Only the owner's favorites, after the Improve With model; the rest are in Settings › AI.
            let models = AIModels.wand(sendableModels, improve: improveModel, defaults: ProviderSettings.shared.defaults)
            usable = OwnModelSelection.isModelID(improveModel) && !models.contains(improveModel) ? [improveModel] + models : models
        } else {
            usable = AIModels.all
        }
        guard usable.contains(improveModel) else { return usable }
        var ordered: [String] = [improveModel]
        for model: String in usable where model != improveModel {
            ordered.append(model)
        }
        return ordered
    }
    /// Audit P4/F5: the default and the three most recently used models; other favorites wait under More Models.
    private var wandSplit: (top: [String], more: [String]) {
        // The writer's own row moved to the top (REDO2), so it is not listed twice.
        ModelCatalog.shortMenu(wandModels.filter { $0 != sameModel }, keep: improveModel,
                               recent: ModelCatalog.recent(ProviderSettings.shared.defaults))
    }
    private func wandOptions(_ models: [String]) -> [ImproveModelMenu.Option] {
        ImproveModelMenu.makeOptions(
            models: models,
            writerModel: wandHasRecap ? detail.writerModel : nil,
            improveModel: improveModel,
            actionsDisabled: wandBusy
        )
    }
    /// The templates the wand lists under Write with Template: the default first; empty hides the section.
    private var wandTemplates: [ImproveModelMenu.TemplateOption] {
        guard canWriteWithTemplate else { return [] }
        let defaultID: String? = defaultWriteTemplate?.uid
        let ordered: [RecapTemplate] = templates.filter { $0.uid == defaultID } + templates.filter { $0.uid != defaultID }
        return ordered.map { (template: RecapTemplate) -> ImproveModelMenu.TemplateOption in
            ImproveModelMenu.TemplateOption(id: template.uid, name: template.name, isDefault: template.uid == defaultID,
                                            isInRecap: wandHasRecap && template.name == detail.recapTemplate)
        }
    }
    private var wandMenu: some View {
        let title: String = wandHasRecap ? "Rewrite With" : "Write With"
        let failed: Bool = recapFailure != nil
        let split = showsWand ? wandSplit : (top: [], more: [])
        return ImproveModelMenu(
            title: title,
            options: wandOptions(split.top),
            moreOptions: wandOptions(split.more),
            sameModel: showsWand ? sameModel.map { (model: String) -> ImproveModelMenu.Option in
                ImproveModelMenu.Option(model: model, title: "Rewrite with \(AIModels.fullTitle(model: model))",
                                        detail: "Wrote This One", disabled: wandBusy)
            } : nil,
            showsFailure: failed && showsWand,
            select: { model in
                ModelCatalog.noteUse(model, ProviderSettings.shared.defaults)
                if wandHasRecap { askRewrite(model) }
                else if detail.serverRecapPurchaseHeld { pendingAmbiguousRetryModel = model }
                else { write(with: model) }
            },
            openSettings: { () -> Void in aiSettingsOpen = true },
            templates: wandTemplates,
            pickTemplate: { (id: String) -> Void in
                if let template: RecapTemplate = templates.first(where: { $0.uid == id }) { openTemplate(template) }
            },
            manageTemplates: canWriteWithTemplate ? { () -> Void in player.pause(); templatesSettingsOpen = true } : nil
        )
    }
    /// What the toolbar menus show; they redraw only when it changes (MENU3).
    private var menuKey: RecapMenuKey {
        RecapMenuKey(conversation: conversation, detail: detail, detailLoaded: detailLoaded, improveBlocksWand: improveBlocksWand,
                     improvingTranscript: improvingTranscript, hasOnDeviceTranscript: hasOnDeviceTranscript,
                     selecting: lineSelection != nil, deleting: deleting, lastJoin: joins.last, hasDatabase: asks?.database != nil,
                     improveTranscript: canImproveTranscript ? cloudModelName : nil, hasVoices: speakers.store != nil,
                     separating: separating, onDeviceOnly: ProviderSettings.shared.onDeviceOnly, improveModel: improveModel,
                     models: showsWand ? wandModels + [sameModel ?? ""] : [],
                     templates: templates.map { "\($0.uid)\u{1F}\($0.name)" } + [defaultWriteTemplate?.uid ?? ""])
    }
    /// The model a pending rewrite names in its confirm.
    private var pendingRewriteTitle: String { AIModels.title(model: (pendingRewrite ?? nil) ?? improveModel) }
    private var rewriteConfirming: Binding<Bool> {
        Binding(get: { pendingRewrite != nil }, set: { (shown: Bool) -> Void in if !shown { pendingRewrite = nil } })
    }
    /// Rewriting an existing recap with a picked model asks once, naming the model.
    /// Writing a recap that failed or is missing stays one tap.
    private func askRewrite(_ model: String?) {
        guard !wandBusy else { return }
        redoOwnerTitle = nil
        if let database = asks?.database, let id = conversation.conversationID {
            redoOwnerTitle = try? database.queue.read { db in try ConversationRename.ownerTitle(db, conversationID: id) }
        }
        pendingRewrite = .some(model)
    }
    /// Stops this card's rewrite; nothing of it applies, so the current recap stays as it is.
    private func cancelRewrite() {
        guard let database = asks?.database, let id = conversation.conversationID else { return }
        let stamp = Int64(Date().timeIntervalSince1970 * 1000)
        _ = try? database.queue.write { db in try Improve.cancelRewrite(db, conversation: id, now: stamp) }
        transcription.reloadRecaps()
    }
    /// A picked-model write is already queued or running for this conversation.
    private var wandBusy: Bool { isRewriting || detail.workingPicked || improveBlocksWand }
    /// One owner extraction (reason `improve`) on `model`, at the improve effort; nil is Improve With.
    /// The current recap, if any, goes into Versions first. Never held by the spend limit.
    private var ambiguousRetryConfirming: Binding<Bool> {
        Binding(get: { pendingAmbiguousRetryModel != nil }, set: { if !$0 { pendingAmbiguousRetryModel = nil } })
    }

    private func write(with model: String?, confirmedAmbiguousRetry: Bool = false) {
        guard let database = asks?.database, let id = conversation.conversationID, !wandBusy,
              confirmedAmbiguousRetry == detail.serverRecapPurchaseHeld else { return }
        let provider = ProviderSettings.shared
        let spending = SpendingModel(settings: provider, defaults: provider.defaults,
                                     database: { () -> RecapDatabase in database },
                                     improveScope: .conversation(id), forceImprove: true, pickedModel: model,
                                     confirmedAmbiguousRetry: confirmedAmbiguousRetry)
        spending.beginImprove()
        transcription.reloadRecaps()
    }
}

/// MENU3: `TranscriptsModel.shared` publishes on pendant sync, transcription and library reload.
/// Those updates rerun the body and hand the toolbar fresh closures. SwiftUI cannot compare them,
/// so UIKit can replace an open menu and collapse its submenu. The toolbar menus rerun only when
/// what they show changes (`RecapMenuKey`); actions read the current page state at tap time.
struct RecapMenuKey: Equatable {
    var conversation: RecapConversation
    var detail: ProcessingStore.RecapDetail
    var detailLoaded: Bool
    var improveBlocksWand: Bool
    var improvingTranscript: Bool
    var hasOnDeviceTranscript: Bool
    var selecting: Bool
    var deleting: Bool
    var lastJoin: ConversationOperations.Join?
    var hasDatabase: Bool
    var improveTranscript: String?
    var hasVoices: Bool
    var separating: Bool
    var onDeviceOnly: Bool
    var improveModel: String
    var models: [String]
    var templates: [String]
}

private struct StableMenu<Content: View>: View, Equatable {
    let key: RecapMenuKey
    @ViewBuilder let content: () -> Content
    nonisolated static func == (lhs: StableMenu, rhs: StableMenu) -> Bool { lhs.key == rhs.key }
    var body: some View { content() }
}

/// The wand's model choices are isolated from the recap page so SwiftUI only type-checks a small menu.
private struct ImproveModelMenu: View {
    struct Option: Identifiable {
        let model: String
        let title: String
        let detail: String?
        let disabled: Bool

        var id: String { model }
    }
    /// A template the wand can write this conversation in (TPL2); picking one opens `TemplateResultSheet`.
    struct TemplateOption: Identifiable {
        let id: String
        let name: String
        let isDefault: Bool
        /// The recap on the page is already written in this template.
        var isInRecap = false
    }

    let title: String
    let options: [Option]
    /// Audit P4/F5: the rest of the owner's models, in a More Models submenu.
    var moreOptions: [Option] = []
    /// REDO2: "Rewrite with <the model that wrote it>", above the other models; nil shows none.
    var sameModel: Option?
    let showsFailure: Bool
    let select: (String) -> Void
    let openSettings: () -> Void
    var templates: [TemplateOption] = []
    var pickTemplate: (String) -> Void = { (_: String) -> Void in }
    /// Opens Settings › Templates to add or edit one; nil hides the item.
    var manageTemplates: (() -> Void)?
    /// With no model to pick (kept private, On-device Only), the wand holds only the templates.
    private var label: String { options.isEmpty && sameModel == nil ? "Write with Template" : title }

    static func makeOptions(
        models: [String], writerModel: String?, improveModel: String, actionsDisabled: Bool
    ) -> [Option] {
        var result: [Option] = []
        for model: String in models {
            let wroteIt: Bool = writerModel == model
            let optionDetail: String?
            if wroteIt {
                optionDetail = "Wrote This One"
            } else if model == improveModel {
                optionDetail = "Improve Model · Default"
            } else {
                optionDetail = nil
            }
            let option = Option(
                model: model,
                title: AIModels.title(model: model),
                detail: optionDetail,
                disabled: wroteIt || actionsDisabled
            )
            result.append(option)
        }
        return result
    }

    private var failureAccessibilityValue: String {
        showsFailure ? "Couldn’t write the recap" : ""
    }

    var body: some View {
        Menu {
            if let sameModel {
                Section {
                    Button(action: { () -> Void in select(sameModel.model) }) {
                        Label(sameModel.title, systemImage: "arrow.clockwise")
                        if let detail: String = sameModel.detail { Text(detail) }
                    }
                    .disabled(sameModel.disabled).accessibilityIdentifier("recap.rewrite.same")
                }
            }
            if !options.isEmpty { modelSection }
            if !templates.isEmpty || manageTemplates != nil {
                Section {
                    ForEach(templates) { (template: TemplateOption) in
                        Button(action: { () -> Void in pickTemplate(template.id) }) {
                            if template.isInRecap { Label(template.name, systemImage: "checkmark") } else { Text(template.name) }
                            if template.isInRecap { Text("This recap uses it") } else if template.isDefault { Text("Default") }
                        }
                    }
                    if let manageTemplates {
                        Button(action: manageTemplates) {
                            Label("Manage Templates…", systemImage: "square.and.pencil")
                        }
                    }
                } header: {
                    Text("Write with Template")
                }
            }
            if !options.isEmpty || sameModel != nil {
                Section {
                    Button(action: openSettings) {
                        Label("Choose in Settings…", systemImage: "gearshape")
                    }
                }
            }
        } label: {
            Label(label, systemImage: "wand.and.stars")
                // Keep the identifier on the toolbar's actual label. An identifier on `Menu`
                // does not reliably reach the synthesized button in the accessibility tree.
                .accessibilityIdentifier("recap.wand")
                .overlay(alignment: .topTrailing) {
                    if showsFailure {
                        Circle().fill(Color.orange).frame(width: 7, height: 7)
                            .offset(x: 3, y: -2).accessibilityHidden(true)
                    }
                }
        }
        .menuOrder(.fixed)
        .accessibilityValue(failureAccessibilityValue)
    }

    private var modelSection: some View {
        Section {
            ForEach(options) { (option: Option) in
                Button(action: { () -> Void in select(option.model) }) {
                    Text(option.title)
                    if let detail: String = option.detail {
                        Text(detail)
                    }
                }
                .disabled(option.disabled)
            }
            if !moreOptions.isEmpty {
                Menu("More Models") {
                    ForEach(moreOptions) { (option: Option) in
                        Button(action: { () -> Void in select(option.model) }) {
                            Text(option.title)
                            if let detail: String = option.detail { Text(detail) }
                        }
                        .disabled(option.disabled)
                    }
                }.accessibilityIdentifier("recap.wand.more")
            }
        } header: {
            Text(title)
        }
    }
}

/// Invite context stays separate from the people who actually spoke.
struct RecapCalendarLine: View {
    let title: String
    let unlink: () -> Void
    var body: some View {
        Menu {
            Button("Unlink", action: unlink)
        } label: {
            Label("From calendar: \(title.isEmpty ? "Untitled event" : title)", systemImage: "calendar")
                .font(.subheadline).multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
        }.accessibilityIdentifier("recap.calendar")
            .accessibilityHint("Opens calendar event actions, including Unlink")
    }
}

private extension TranscriptChunk {
    /// A row's identity: its chunk and where it starts in the chunk's words (a sentence in Separate mode, or a cut part).
    var rowKey: String { "\(id).\(firstWord)" }
}

/// CTXI2: reloads a recap's photos when the app comes back or a setting changes.
private struct RecapPhotosRefresh: ViewModifier {
    let reload: @MainActor () async -> Void
    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in Task { await reload() } }
            .onReceive(AccountSettings.standard.objectWillChange) { _ in Task { await reload() } }
    }
}

/// The Summary tab before the first recap: three faint lines where the paragraph will be, in the footnote's grey.
/// While the recap is being written the line under the title already says so, so no sentence repeats it; a
/// conversation still going on gets one quiet sentence saying when the summary comes.
private struct SummaryPendingPlaceholder: View {
    let ongoing: Bool
    @Environment(\.dynamicTypeSize) private var typeSize
    private var sentence: String? { ongoing ? "The summary is written here once the conversation ends." : nil }
    var body: some View {
        VStack(alignment: .leading, spacing: RecapSpacing.medium) {
            if !typeSize.isAccessibilitySize || sentence == nil {
                VStack(alignment: .leading, spacing: RecapSpacing.small) {
                    // Full, nearly full, then a short last line, as a paragraph ends.
                    ForEach([0, 28, 120], id: \.self) { shortBy in
                        Capsule().fill(Color.recapQuiet.opacity(0.14)).frame(maxWidth: .infinity).frame(height: 10)
                            .padding(.trailing, CGFloat(shortBy))
                    }
                }.accessibilityHidden(true)
            }
            if let sentence {
                Text(sentence).font(.subheadline).foregroundStyle(.recapQuiet).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(["Summary not written yet.", sentence].compactMap { $0 }.joined(separator: " "))
        .accessibilityIdentifier("recap.summary.pending")
    }
}

/// What the recap-ready haptic watches: the same conversation, loaded, going from no recap to a recap.
private struct RecapReadyKey: Equatable {
    let id: String
    let loaded: Bool
    let written: Bool

    /// True only when the same conversation, already loaded, goes from no recap to a written one.
    static func justWritten(_ old: RecapReadyKey, _ new: RecapReadyKey) -> Bool {
        old.id == new.id && old.loaded && !old.written && new.written
    }
}


struct OwnModelRecapWaitNotice: View {
    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 3) {
                Text("Waiting for your computer").fontWeight(.semibold)
                Text("Recap will write this when your computer answers.")
                Text("Your model receives text, not recordings. No paid key is used.")
            }
        } icon: { Image(systemName: "clock").accessibilityHidden(true) }
        .font(.footnote).foregroundStyle(.recapQuiet)
        .accessibilityElement(children: .combine).accessibilityIdentifier("recap.ownModel.waiting")
    }
}
