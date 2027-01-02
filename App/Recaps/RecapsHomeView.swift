import SwiftUI
import AppIntents
import Combine

extension ShapeStyle where Self == Color {
    /// Secondary text that stays at 4.5:1 or better in light and dark (asset catalog "RecapQuietText").
    static var recapQuiet: Color { Color("RecapQuietText") }
}

struct RecapsHomeView: View {
    let sample: Bool
    @Binding var sidebarState: RecapSidebarState
    /// The Files tab's copy of the list (Organize part 1): folders at the root instead of the days.
    var library: FilesLibraryEntry? = nil
    var body: some View {
        #if DEBUG
        if library == nil, let state = RecapLaunch.importScreen { ImportSampleRoot(state: state) }
        else if library == nil, let minutes = ImportBench.requestedMinutes { ImportBenchRoot(minutes: minutes) }
        else { content }
        #else
        content
        #endif
    }
    @ViewBuilder private var content: some View {
        if let library { libraryContent(library) }
        else { homeContent }
    }
    @ViewBuilder private func libraryContent(_ library: FilesLibraryEntry) -> some View {
        if sample {
            #if DEBUG
            if AskPreview.scenario == "orgb" { ORGBSampleHome(sidebarState: $sidebarState, library: library) }
            else if DemoLibrary.active { DemoLibraryHome(sidebarState: $sidebarState, library: library) }
            else {
                RecapsList(conversations: RecapSampleDay.conversations(), updatedAt: nil, playback: nil, sample: true,
                           sharedSidebarState: $sidebarState, library: library)
            }
            #endif
        } else { StoredLibrary(sidebarState: $sidebarState, library: library) }
    }
    @ViewBuilder private var homeContent: some View {
        if sample {
            #if DEBUG
            // PERF1/smoothness library (-F5AskScenario perf1): lost in a merge after bce690bb, which
            // left SmoothnessUITests and PERF1UITests waiting for cards that never appear.
            if PerformanceLibrary.requested {
                RecapsList(conversations: PerformanceLibrary.shared.conversations, updatedAt: nil, playback: nil, sample: true, sharedSidebarState: $sidebarState)
            }
            else if AskPreview.scenario == "orgb" { ORGBSampleHome(sidebarState: $sidebarState) }
            else if DemoLibrary.active { DemoLibraryHome(sidebarState: $sidebarState) }
            else if let fixture = SB5Fixtures.requested {
                RecapsList(conversations: [fixture.conversation], updatedAt: nil, playback: nil, sample: true,
                           speakerStore: fixture, sharedSidebarState: $sidebarState)
            }
            else if let fixture = SB4Fixtures.requested {
                RecapsList(conversations: [fixture.conversation], updatedAt: nil, playback: nil, sample: true,
                           processingPause: "Processing is paused. Review Settings.", speakerStore: fixture, sharedSidebarState: $sidebarState)
            }
            else if ProcessInfo.processInfo.arguments.contains("-DL1DeleteSample") { RecapDeletionSample() }
            else if let mode = RecapLaunch.sampleTranscribing { SampleTranscribingHome(drop: mode == "drop", sidebarState: $sidebarState) }
            else {
                let sampleDay = RecapSampleDay.conversations()
                let charging = ProcessInfo.processInfo.arguments.contains("-RecapTourCharging")
                RecapsList(conversations: sampleDay, updatedAt: nil, playback: nil, sample: true,
                           status: charging ? "Paused while charging" : "", dayPage: DaySample.source(sampleDay),
                           sharedSidebarState: $sidebarState)
            }
            #endif
        } else { StoredRecapsHome(sidebarState: $sidebarState) }
    }
}

#if DEBUG
/// `-RecapSampleTranscribing YES` starts with an audio-only "Transcribing" recap, then swaps in its
/// transcript after a few seconds, the way catch-up does. `drop` removes it instead.
private struct SampleTranscribingHome: View {
    let drop: Bool
    @Binding var sidebarState: RecapSidebarState
    @State private var conversations = RecapSampleDay.transcribing().before
    private var cloudFailure: Bool { RecapLaunch.sampleCloudFailure }
    private var progress: [SegmentTranscriptionProgress] {
        guard cloudFailure, let conversation = conversations.first else { return [] }
        return [.init(segmentID: -1, importID: nil, start: conversation.startMilliseconds,
                      end: conversation.endMilliseconds, progress: .init(completed: 35, total: 100), pending: true)]
    }
    var body: some View {
        RecapsList(conversations: conversations, updatedAt: nil, playback: nil, sample: true,
                   transcriptionProgress: progress, overallTranscription: progress.first?.progress,
                   transcriptionBusy: false,
                   transcriptionWaitReason: cloudFailure ? "OpenRouter is out of credit. Using this iPhone." : nil,
                   sharedSidebarState: $sidebarState)
            .task {
                guard !cloudFailure else { return }
                try? await Task.sleep(for: .seconds(10))
                conversations = drop ? RecapSampleDay.conversations() : RecapSampleDay.transcribing().after
            }
    }
}
#endif

private struct StoredRecapsHome: View {
    @Binding var sidebarState: RecapSidebarState
    @ObservedObject private var model = TranscriptsModel.shared
    @ObservedObject private var day = DayModel.shared
    @StateObject private var homeStatus = HomeStatusModel()
    @Environment(\.scenePhase) private var scenePhase
    var body: some View {
        RecapsList(conversations: model.conversations, updatedAt: model.updatedAt, playback: model.playback, sample: false,
                   status: HomeStatusWording.transcription(status: model.status, busy: model.busy, seconds: homeStatus.seconds) ?? "",
                   warning: model.recapWarning, processingPause: homeStatus.processingPause,
                   pendantProblem: homeStatus.pendantProblem, accountNotice: homeStatus.accountNotice,
                   needsRecapHelp: homeStatus.needsRecapHelp,
                   transcriptionProgress: model.transcriptionProgress, overallTranscription: model.overallTranscription, transcriptionBusy: model.transcriptionIsRunning, transcriptionWaitReason: model.transcriptionWaitReason, transcriptionAudioTime: model.transcriptionAudioTime,
                   dayPage: .stored(day), onDelete: { try await model.deleteRecap($0, ranges: $1) },
                   fixer: .shared, hiddenCount: model.hiddenCount, sharedSidebarState: $sidebarState, allConversations: model.allConversations)
            .task { model.reloadRecaps(); model.catchUp(); day.reload() }
            // Polls only while Recap is on screen: the pendant keeps it awake off screen, where
            // nobody sees the line. Coming back restarts the task, which refreshes at once.
            .task(id: scenePhase == .active ? model.busy : nil) {
                guard scenePhase == .active else { return }
                await homeStatus.refresh()
                while !Task.isCancelled {
                    let interval = HomeStatusRefreshPolicy.interval(transcriptionBusy: model.busy)
                    do { try await Task.sleep(for: .seconds(interval)) } catch { return }
                    await homeStatus.refresh()
                }
            }
            .modifier(HomeStatusSessionRefresh(homeStatus: homeStatus))
            .onReceive(NotificationCenter.default.publisher(for: .hostedMembershipChanged)) { _ in
                Task { await homeStatus.refresh() }
            }
            // Home's cards changed (an import deleted, a recap added): recount, so the line never lags them.
            .recountsDay(when: model.conversations, model: day)
    }
}

/// The Files tab's list over the same stored library as Home. Home owns catch-up and status; this only reads.
private struct StoredLibrary: View {
    @Binding var sidebarState: RecapSidebarState
    let library: FilesLibraryEntry
    @ObservedObject private var model = TranscriptsModel.shared
    var body: some View {
        RecapsList(conversations: model.conversations, updatedAt: model.updatedAt, playback: model.playback, sample: false,
                   transcriptionProgress: model.transcriptionProgress, transcriptionBusy: model.transcriptionIsRunning,
                   onDelete: { try await model.deleteRecap($0, ranges: $1) }, fixer: .shared, hiddenCount: model.hiddenCount,
                   sharedSidebarState: $sidebarState, allConversations: model.allConversations, library: library)
            .task { if model.allConversations.isEmpty { model.reloadRecaps() } }
    }
}

private struct HomeStatusSessionRefresh: ViewModifier {
    @ObservedObject var homeStatus: HomeStatusModel
    func body(content: Content) -> some View {
        // Keep Content's identity stable when capture starts. Switching between bare Content and
        // a stack of onReceive modifiers reset NavigationSplitView (including its List scroll).
        content
            .onReceive(stateChanges) { _ in Task { await homeStatus.refresh() } }
            .onReceive(warningChanges) { _ in Task { await homeStatus.refresh() } }
            .onReceive(batteryChanges) { _ in Task { await homeStatus.refresh() } }
            .onReceive(NotificationCenter.default.publisher(for: ProviderSettings.didChange)) { _ in Task { await homeStatus.refresh() } }
    }
    private var stateChanges: AnyPublisher<Void, Never> {
        CaptureRuntime.shared.session?.$state.dropFirst().map { _ in () }.eraseToAnyPublisher()
            ?? Empty().eraseToAnyPublisher()
    }
    private var warningChanges: AnyPublisher<Void, Never> {
        CaptureRuntime.shared.session?.$warning.dropFirst().map { _ in () }.eraseToAnyPublisher()
            ?? Empty().eraseToAnyPublisher()
    }
    private var batteryChanges: AnyPublisher<Void, Never> {
        CaptureRuntime.shared.session?.$battery.dropFirst().map { _ in () }.eraseToAnyPublisher()
            ?? Empty().eraseToAnyPublisher()
    }
}

/// Settings' presentation and its requested page travel as one value, so a cover's first build cannot see an old target.
private struct SettingsPresentation: Identifiable {
    let id = UUID()
    var target: SettingsTarget?
}

struct RecapsList: View {
    let conversations: [RecapConversation]
    let updatedAt: Date?
    let playback: TranscriptPlayback?
    let sample: Bool
    var status = ""
    var warning: String?
    var processingPause: String?
    var pendantProblem: String?
    var accountNotice: String?
    /// Empty Home's line on what recaps need, while no Apple model is ready and no AI key is saved.
    var needsRecapHelp = false
    var transcriptionProgress: [SegmentTranscriptionProgress] = []
    var overallTranscription: TranscriptionProgress?
    var transcriptionBusy = true
    var transcriptionWaitReason: String?
    var transcriptionAudioTime: String?
    /// Fixtures supply pairing state; production observes the capture session.
    var needsPairing: Bool? = nil
    var pendantPreview: PendantStatusModel? = nil
    /// Synthetic speaker stores also use the real split view in native simulator UI tests.
    var speakerStore: SpeakerTagging? = nil
    var dayPage: DayPageSource? = nil
    var onDelete: ((RecapConversation, [ForgetRange]?) async throws -> Void)? = nil
    /// PT1b: the owner’s fixes (hold menu, Combine with…, Not a conversation). Nil on fixtures without storage.
    var fixer: ConversationFixer? = nil
    var hiddenCount = 0
    /// The app owns the live session's choice above TabView and Settings; standalone render fixtures stay local.
    var sharedSidebarState: Binding<RecapSidebarState>? = nil
    var initialCollectionID: Int64? = nil
    /// Opens a Library place (Bookmarked, Hidden) at launch; render fixtures use it.
    var initialPage: CollectionsDestination? = nil
    /// Starts in Select mode. Render fixtures use it: Select sits in the ⋯ menu, which offscreen hosting cannot open.
    var initialSelecting = false
    var allConversations: [RecapConversation]? = nil
    var initialSelection: String? = nil
    /// Home always has a Today section. A list opened for one recap elsewhere (Ask's delete sheet) does not:
    /// it holds only that recap, so an empty Today there would claim nothing was recorded.
    var showsToday = true
    var initialSearch: String? = nil
    /// Organize part 1: the Files tab's copy of this list. Its root is the folders list (Not in a Folder, Bookmarked,
    /// Folders, Tags, Made by Ask) instead of the days; it opens recaps the same way. Nil on Home.
    var library: FilesLibraryEntry? = nil
    /// Folded processing: Home folds what is still being recorded, transcribed or written behind one "Processing" row.
    /// Nil folds on stored libraries only; the sample day (every card still "Writing recap…") keeps its rows for the
    /// tours, unless a fixture asks for the fold.
    var foldsProcessing: Bool? = nil
    /// Render fixtures: start with the Processing row open (offscreen hosting cannot tap it).
    var initialProcessingOpen = false
    @AccountFlag(TagRowSetting.key) private var showTagsOnRows = true
    @State private var selecting = false
    @State private var selectedConversations: Set<Int64> = []
    @State private var addingSelection = false
    @State private var appliedInitialDestination = false
    @State private var deleteTarget: RecapConversation?
    @State private var combineSource: RecapConversation?
    /// Select's Combine: the checked conversations, waiting for the small Combine / Cancel prompt.
    @State private var combineSelection: [RecapConversation]?
    /// Select's Redo: the model picked on the wand, waiting for its one confirm (count and cost).
    @State private var redoAsk: SelectionRedoAsk?
    @State private var combineDone = 0
    @State private var audioShare = AudioShareController()
    @Environment(\.peopleTopics) private var peopleTopics
    @Environment(\.collections) private var collections
    @State private var collectionPath: [CollectionsDestination] = []
    @State private var collectionTarget: RecapConversation?
    /// The Colour sheet, from the hold menu or the selection bar's Tag.
    @State private var tagTarget: TagTarget?
    @State private var topicTarget: RecapConversation?
    @State private var hideTarget: RecapConversation?
    /// Small additions A: the row whose Rename alert is open.
    @State private var renameTarget: RecapConversation?
    @State private var openMode: RecapOpenMode?
    /// Bumped by the hold menu so an already-open recap reopens in that mode.
    @State private var openRequest = 0
    @State private var deleting = false
    @State private var deleteError: String?
    /// HOM3: the open recap and the open day page. A recap opened over a day page returns to it.
    @State private var route = HomeRoute()
    /// Week look-back: the week opened from the day page; it shows in the day page's place until Back.
    @State private var weekOpen: String?
    // The key of the open day page. Its own value: `selection` is a conversation id and `syncSelection` would clear it.
    private var dayOpen: String? {
        get { route.dayOpen }
        nonmutating set { route.dayOpen = newValue }
    }
    @State private var pendant = false
    /// PAUSE1: the pendant button's menu chose Until… or Change End Time…, so the sheet opens on the picker.
    @State private var pendantPicker = false
    /// One item drives both Settings' presentation and the page it opens, so a tap cannot present an old target.
    @State private var settingsPresentation: SettingsPresentation?
    @State private var settingsRequest = 0
    @ObservedObject var siriOpening = SiriOpening.shared
    @ObservedObject private var homeTabReselect = HomeTabReselect.shared
    @ObservedObject private var importRouter = ImportURLRouter.shared
    // Selection lives above both layouts, so folding and unfolding keeps the open recap.
    private var selection: String? {
        get { route.selection }
        nonmutating set { route.selection = newValue }
    }
    @State private var compactColumn = NavigationSplitViewColumn.sidebar
    @State private var localSidebarState = RecapSidebarState()
    // Bumped when the open recap changes from outside the list (unfold, launch), so the list scrolls to it.
    @State private var scrollRequest = 0
    /// HOMETAB1: bumped by a Recaps-tab re-tap; the list and the day page beside it scroll to their tops.
    @State private var homeTopRequest = 0
    /// The list's scroll position, so a re-tap scrolls to the top edge under the bar (B9), never to a row that then
    /// rests behind the glass.
    @State private var listPosition = ScrollPosition(idType: String.self)
    // Where the open recap sits in time, so it can be found again when its id changes (audio-N to text-N).
    @State private var selectedSpan: RecapSelection.Span?
    // Scroll/mark focus stays silent. Only a play intent supplies a separate playback request.
    @State private var lineFocus: RecapLineFocus?
    @State private var playRequest: RecapPlayRequest?
    @State private var focusRequest = 0
    /// TDY1: ongoing talks whose parts are shown under their card, by list key.
    @State private var expandedOngoing: Set<String> = []
    /// Quiet Today: the days whose quieter conversations the owner opened in place.
    @State private var openQuietDays: Set<Date> = []
    /// Opening a recap replaces the day page in the detail column; keep its quiet group open on return.
    @State private var openDayPageQuietDays: Set<String> = []
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// QTAP1: the current recap, if opened from its compact row. While it is the one beside the list it
    /// keeps its place there, so the row the owner tapped never jumps to its time slot or takes the line with it.
    @State private var quietOpened: String?
    /// Folded processing: the days whose Processing row the owner toggled from how it starts.
    @State private var toggledProcessingDays: Set<Date> = []
    @State private var searching = false
    @State private var searchText = ""
    /// The Home query to bring back when Back returns from a recap opened from search (folded only).
    @State private var returnSearch: (query: String, page: Bool)?
    @State private var searchSubmit = 0
    /// Search inside a pushed Bookmarked or Hidden list, scoped to that list.
    @State private var pageSearching = false
    @State private var pageSearchText = ""
    @State private var pageSearchSubmit = 0
    /// The queued-audio row's waiting reason and failure details, shown on tap.
    @State private var queueDetails = false
    /// PERF1: rebuilt only when the supplied library changes; day sections consume these stable buckets.
    @State private var dayGroups: [RecapDayGroup] = []
    /// The list only needs a new date when the calendar day changes. A minute TimelineView rebuilt
    /// every lazy row and visibly disturbed the sidebar even when none of its content changed.
    @State private var sidebarDate = Date()
    /// The zone `dayGroups` were bucketed in, and a bump that restarts the midnight wait after a clock change.
    @State private var groupedZone = TimeZone.current
    @State private var clockChange = 0
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.controlsAboveTabBar) private var controlsAboveTabBar
    @Environment(\.hostedCloudSettings) private var hostedCloudSettings
    /// HDR2: the unfolded sidebar's ideal width. On the Duo the system gives it about 320 pt whatever this says.
    static let sidebarWidth: CGFloat = 420
    /// The split view, its sheets and alerts; `body` adds the observers (split so the type checker keeps up).
    private var chrome: some View {
        // One container for both widths: regular (unfolded) shows list and recap side by side;
        // compact (folded) collapses into the same push-and-back stack as before.
        // Home draws no title (the selected tab names it): the bar keeps only its two glass groups, on every pose.
        // The Home list places the Hide Sidebar button in its own header group; on a pushed Library page or while
        // selecting, that header is not shown, so the split view puts the button back itself.
        ToggleOnlySplitView(preferredCompactColumn: $compactColumn, idealPrimaryWidth: Self.sidebarWidth,
                            sidebarPlacesToggle: library == nil && collectionPath.isEmpty && !selecting) {
            NavigationStack(path: $collectionPath) {
                sidebar.navigationDestination(for: CollectionsDestination.self) { destination in
                    destinationPage(destination)
                }
            }
                // HOM3: unfolded, a slightly lifted sidebar and a hairline in the system separator color divide the columns.
                .background { if sizeClass == .regular { Color(uiColor: .recapSidebar).ignoresSafeArea() } }
                .overlay(alignment: .trailing) {
                    if sizeClass == .regular {
                        Rectangle().fill(Color(uiColor: .separator)).frame(width: 0.5).ignoresSafeArea().accessibilityHidden(true)
                    }
                }
                .navigationSplitViewColumnWidth(min: 320, ideal: Self.sidebarWidth, max: 420)
                // Home sharing starts in this list column. Keep its progress capsule and sheet
                // anchored here instead of allowing them to span an unfolded split view.
                .modifier(AudioShareHost(controller: audioShare))
        } detail: {
            // Unfolding moves the open recap out of the collapsed stack into the detail column's own navigation
            // controller, whose toolbar starts hidden; SwiftUI only re-applies visibility when the value changes.
            // The player is a safe-area inset; keep this size-class update for the Ask spark and selection actions.
            detail.toolbarVisibility(sizeClass == .regular ? .visible : .automatic, for: .bottomBar)
                .environment(\.homeScrollToTopRequest, homeTopRequest)
                .modifier(FixToastHost(toasts: collections?.toasts ?? fixer?.toasts ?? .shared,
                                       bottomPadding: 72, enabled: sizeClass == .regular))
        }
            // Folded, the split view collapses to one stack and the detail column is often not on screen
            // (Home, Collections, a collection page), so the Undo toast is hosted over the whole stack.
            .modifier(FixToastHost(toasts: collections?.toasts ?? fixer?.toasts ?? .shared,
                                   bottomPadding: 96, enabled: sizeClass != .regular))
            .sheet(item: $combineSource) { source in
                CombineWithSheet(conversation: source, candidates: allConversations ?? conversations) { other in
                    guard let fixer else { return }
                    Task { await fixer.combine(source, with: other) }
                }
            }
            // Select's Combine asks once, in a small system prompt (no new screen), and Undo follows in the toast.
            .alert(combineSelection.map { "Combine \($0.count) conversations?" } ?? "",
                   isPresented: Binding(get: { combineSelection != nil }, set: { if !$0 { combineSelection = nil } }),
                   presenting: combineSelection) { cards in
                Button("Cancel", role: .cancel) {}
                Button("Combine") {
                    guard let fixer else { return }
                    endSelection()
                    Task {
                        await fixer.combine(cards)
                        if fixer.toasts.current?.title == "Combined" { combineDone += 1 }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("combine.selection.confirm")
            } message: { cards in
                Text(CombineSelection.message(cards, listed: homeConversations))
            }
            .sensoryFeedback(.success, trigger: combineDone)
            .modifier(SelectionRedoConfirm(ask: $redoAsk, started: endSelection))
            .modifier(NotConversationReasonPicker(target: $hideTarget, fixer: fixer))
            .modifier(ConversationRenameAlert(target: $renameTarget, fixer: fixer))
            .sheet(item: $topicTarget) { target in
                if let peopleTopics, let id = target.conversationID {
                    ConversationTopicsSheet(model: peopleTopics, conversationID: id)
                }
            }
            .sheet(item: $collectionTarget) { target in
                if let collections, !target.rowIDs.isEmpty {
                    ConversationCollectionsSheet(model: collections, conversations: Set(target.rowIDs))
                }
            }
            .modifier(TagSheetHost(model: collections, target: $tagTarget))
            .sheet(isPresented: $addingSelection) {
                if let collections {
                    ConversationCollectionsSheet(model: collections, selectedConversations: selectedConversations, onAdded: endSelection)
                }
            }
            .sheet(isPresented: $pendant, onDismiss: { pendantPicker = false }) {
                PendantSheet(sample: sample, previewModel: pendantPreview, startOnPicker: pendantPicker)
            }
            .fullScreenCover(item: $settingsPresentation, onDismiss: {
                settingsPresentation = nil
                sidebarState.wrappedValue.closedSettings(regular: sizeClass == .regular)
            }) { presentation in
                ProviderSettingsView(initialPage: presentation.target?.page, target: presentation.target)
            }
            .alert(deleteTarget?.isText == true ? "Delete transcript?" : "Delete recording?", isPresented: Binding(get: { deleteTarget != nil }, set: { if !$0 { deleteTarget = nil } }), presenting: deleteTarget) { target in
                Button("Delete", role: .destructive) { deleteRecording(target) }
                Button("Cancel", role: .cancel) { deleteTarget = nil }
            } message: { _ in Text("This can’t be undone.") }
            .alert("Couldn’t delete", isPresented: Binding(get: { deleteError != nil }, set: { if !$0 { deleteError = nil } })) {
                Button("OK", role: .cancel) { deleteError = nil }
            } message: { Text(deleteError ?? "Try again.") }
    }
    var body: some View {
        chrome
            .onChange(of: searching) { _, active in if active { returnSearch = nil } else { searchText = "" } }
            .onChange(of: compactColumn) { _, column in
                // Back from a recap opened from search: the query and its results come back.
                guard column == .sidebar, let saved = returnSearch else { return }
                returnSearch = nil
                if saved.page { pageSearchText = saved.query; pageSearchSubmit += 1 } else { searchText = saved.query; searchSubmit += 1 }
            }
            .onAppear {
                if !appliedInitialDestination {
                    appliedInitialDestination = true
                    if let initialSearch { searchText = initialSearch }
                    if let initialCollectionID { collectionPath = [.collection(initialCollectionID)] }
                    if let initialPage { collectionPath = [initialPage] }
                    if initialSelecting, collections != nil { selecting = true }
                    if let card = (allConversations ?? conversations).first(where: { $0.id == initialSelection }) { open(card) }
                }
                openIncomingImport()
            }
            .onChange(of: importRouter.request) { _, _ in openIncomingImport() }
            .onChange(of: sizeClass, initial: true) { _, new in
                if new == .regular { sidebarState.wrappedValue.expanded(settingsPresented: settingsPresentation != nil) }
                // Folding with a recap open shows that recap, the last screen on the path.
                syncSelection()
                if new == .compact, selection != nil || dayOpen != nil { compactColumn = .detail }
                if new == .regular, selection != nil { scrollRequest += 1 }
            }
            .onChange(of: scenePhase, initial: true) { _, phase in
                if phase == .active { sidebarState.wrappedValue.becameActive(regular: sizeClass == .regular) }
                // A zone or day change while suspended may not have reached the observers below.
                if phase == .active, groupedZone != TimeZone.current || !Calendar.current.isDate(sidebarDate, inSameDayAs: Date()) {
                    clockChanged()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in clockChanged() }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in clockChanged() }
            .onChange(of: collectionPath) { _, _ in endSelection(); pageSearching = false; pageSearchText = "" }
            .onChange(of: homeTabReselect.request) { _, _ in resetForHomeTab() }
            .onChange(of: library?.resetRequest) { _, _ in resetForFilesTab() }
            .onChange(of: selecting ? selectableIDs : []) { _, ids in if selecting { selectedConversations.formIntersection(ids) } }
            .onChange(of: conversations) { _, _ in rebuildDayGroups(); syncSelection(); openSiriRequest(); refreshSearch() }
            .onChange(of: allConversations) { _, _ in rebuildDayGroups(); syncSelection(); refreshSearch() }
            .onAppear { rebuildDayGroups() }
            .onAppear { openSiriRequest() }
            .onChange(of: siriOpening.request) { _, _ in openSiriRequest() }
            #if DEBUG
            .task {
                if sample, SearchLaunch.sampleTerm != nil, !searching { searching = true }
            }
            .task {
                if sample, selection == nil, dayOpen == nil, DayLaunch.openDay { openDay() }
            }
            .task {
                if sample, selection == nil, let index = RecapLaunch.sampleOpen {
                    let ordered = conversations.sorted { $0.start > $1.start }
                    if ordered.indices.contains(index) { open(ordered[index]); scrollRequest += 1 }
                }
            }
            #endif
    }
    private var sidebarState: Binding<RecapSidebarState> { sharedSidebarState ?? $localSidebarState }
    private func openSettings() { presentSettings() }
    /// Settings without a target opens its list; a target while Settings is already open moves the open page.
    private func presentSettings(_ target: SettingsTarget? = nil) {
        sidebarState.wrappedValue.openingSettings()
        if var open = settingsPresentation {
            guard let target else { return }
            open.target = target
            settingsPresentation = open
        } else {
            settingsPresentation = SettingsPresentation(target: target)
        }
    }
    /// Settings redo, part 2: Home's menu opens the Imports page, which Siri and files from other apps also open.
    private func openImports() {
        settingsRequest += 1
        presentSettings(SettingsTarget(page: .imports, request: settingsRequest))
    }
    /// Empty Home's link opens AI Settings directly.
    private func openAISettings() {
        settingsRequest += 1
        presentSettings(SettingsTarget(page: .ai, request: settingsRequest))
    }
    private func openHostedUsage() {
        settingsRequest += 1
        presentSettings(SettingsTarget(page: .hostedUsage, request: settingsRequest))
    }
    private func openIncomingImport() {
        guard !sample, library == nil, sidebarState.wrappedValue.consumeImportRequest(importRouter.request) else { return }
        pendant = false
        openSettings()
    }
    private func openSiriRequest() {
        // Siri opens recaps on Home; the Files tab's copy of the list never consumes a request.
        guard !sample, library == nil, let destination = siriOpening.destination else { return }
        switch destination {
        case .conversation(let entity):
            guard let card = SiriOpening.conversation(entity, in: conversations) else { return }
            focusRequest += 1
            let focus = siriOpening.line.map { RecapLineFocus(segmentID: $0.segmentID, startMilliseconds: $0.startTime, request: focusRequest) }
            open(card, focus: focus); scrollRequest += 1
        case .playMoment(let start):
            guard let target = SiriOpening.moment(start: start, in: conversations) else { return }
            focusRequest += 1
            var focus = target.focus
            focus?.request = focusRequest
            open(target.conversation, focus: focus, play: RecapPlayRequest(offset: target.offset))
            searching = false; pendant = false; settingsPresentation = nil; scrollRequest += 1
        case .playConversation(let entity):
            guard let target = SiriOpening.playback(entity, in: conversations) else { return }
            open(target.conversation, play: RecapPlayRequest(offset: target.offset))
            searching = false; pendant = false; settingsPresentation = nil; scrollRequest += 1
        case .person, .topic: return
        case .screen(let screen):
            // People, Topics and Files consume their own screens.
            if screen == .today {
                guard let dayPage else { return }
                searching = false; pendant = false; settingsPresentation = nil
                openDay(dayPage.todayKey)
            } else if screen.opensSettings {
                searching = false; pendant = false
                settingsRequest += 1
                presentSettings(SettingsTarget(page: screen.settingsPage, request: settingsRequest))
            } else { return }
        case .day(let day):
            guard dayPage != nil else { return }
            // Like the other destinations, clear whatever covers the detail: an open week page, search, Pendant or
            // Settings kept the day page hidden behind it, so a tap on the evening recap alert looked like nothing.
            searching = false; pendant = false; settingsPresentation = nil
            openDay(day)
        }
        siriOpening.consumed()
    }
    /// HOM3: the open day page stays underneath, so closing the recap returns to it (it was cleared here before,
    /// which left the day page unreachable once a recap had been opened).
    private func open(_ conversation: RecapConversation, focus: RecapLineFocus? = nil, play: RecapPlayRequest? = nil, mode: RecapOpenMode? = nil,
                      fromQuietRow: Bool = false) {
        quietOpened = fromQuietRow ? conversation.id : nil
        openMode = mode
        if mode != nil { openRequest += 1 }
        route.openRecap(conversation.id)
        selectedSpan = RecapSelection.Span(conversation)
        lineFocus = focus
        playRequest = play
        compactColumn = .detail
    }
    /// The day line opens the day page; a card, a search hit or the launch argument closes it again.
    private func openDay(_ day: String? = nil) {
        guard dayPage != nil else { return }
        weekOpen = nil
        route.openDay(day ?? DayNavigation(conversations: allConversations ?? conversations, reminderStarts: dayPage?.reminderStarts ?? []).entry)
        selectedSpan = nil; lineFocus = nil; playRequest = nil
        compactColumn = .detail
    }

    /// Open results follow the library: a delete, Forget, edit, hide or new transcript re-runs the same query at once,
    /// so a forgotten or deleted line does not stay on screen as a card that no longer opens.
    /// Also refreshes results brought back by Back (shown from their query, with the field not active).
    private func refreshSearch() {
        if searching || !searchText.isEmpty { searchSubmit += 1 }
        if pageSearching || !pageSearchText.isEmpty { pageSearchSubmit += 1 }
    }
    /// Opens the Home recap that holds a search hit, at that line. False when no Home recap holds it.
    /// Matched against every conversation, not the filtered list: with Bookmarked on, a hit in an unbookmarked
    /// conversation still opens (the detail reads `allConversations` too).
    /// `play` (the result's time chip) also starts playback at that line; the quote opens it silently.
    private func openSearchHit(segmentID: Int64, startMilliseconds: Int64, importUID: String?, play: Bool = false) -> Bool {
        guard let conversation = SearchOpening.conversation(segmentID: segmentID, startMilliseconds: startMilliseconds, importUID: importUID, in: allConversations ?? conversations) else { return false }
        focusRequest += 1
        let request = play ? RecapPlayRequest(offset: Double(max(0, startMilliseconds - conversation.startMilliseconds)) / 1000) : nil
        open(conversation, focus: RecapLineFocus(segmentID: segmentID, startMilliseconds: startMilliseconds, request: focusRequest), play: request)
        scrollRequest += 1
        return true
    }
    /// Keeps the selection pointing at a conversation that exists. When it cannot be found, clear it and
    /// show the list: the folded screen must never be left on an empty detail with no Back control.
    /// The search focus survives a refresh of the list while the same recap stays open; it is dropped when the selection changes or goes.
    private func syncSelection() {
        guard selection != nil else { selectedSpan = nil; lineFocus = nil; playRequest = nil; return }
        let previous = selection
        if let current = RecapSelection.reconcile(id: selection, span: selectedSpan, in: allConversations ?? conversations) {
            selection = current.id
            selectedSpan = RecapSelection.Span(current)
            lineFocus = SearchOpening.focusAfterSync(lineFocus, previousID: previous, currentID: current.id)
            if previous != current.id { playRequest = nil }
        } else {
            selection = nil
            selectedSpan = nil
            lineFocus = nil
            playRequest = nil
            compactColumn = dayOpen != nil ? .detail : .sidebar
        }
    }
    /// The Files tab's root is the folders list; Home's is the days.
    @ViewBuilder private var sidebar: some View {
        if let library, let collections {
            CollectionsView(model: collections, open: { collectionPath = [.collection($0.id)] }, openBookmarks: { collectionPath = [.bookmarked] },
                            library: FilesLibraryRows(unfiledCount: unfiledCards(collections).count, openUnfiled: { collectionPath = [.unfiled] },
                                                      openTag: { collectionPath = [.tag($0)] }, editTags: { collectionPath = [.editTags] },
                                                      tags: collections.filing.tagCounts(shownCards.map(\.rowIDs)),
                                                      madeByAskCount: library.madeByAskCount, openMadeByAsk: library.openMadeByAsk))
                .askEntry()
        } else { homeSidebar }
    }
    /// The toggle is read here, inside the split view's sidebar column, where `recapSidebarToggle` is set.
    @ViewBuilder private var homeSidebar: some View {
        let list = RecapSidebarToggleReader { sidebarToggle in sidebarList(sidebarToggle: sidebarToggle) }
        if controlsAboveTabBar {
            // PROMAX1: the search bar hangs off a ZStack that always stays the same view. `sidebarList` is a Group whose
            // content switches from the list to the results as soon as the field is focused, and a modifier on a
            // Group is applied to each branch, so a bar placed there was a new UISearchBar after the switch and the
            // keystrokes typed meanwhile were lost ("cedar" became "ce").
            ZStack { list }
                .safeAreaBar(edge: .top) {
                    ListSearchBar(text: $searchText, isPresented: $searching, prompt: "Search recaps", identifier: "recaps.search",
                                  submit: { searchSubmit += 1 })
                        .padding(.horizontal, RecapSpacing.small)
                }
        } else {
            list
        }
    }
    private func sidebarList(sidebarToggle: RecapSidebarToggle?) -> some View {
        Group {
            if searching || !searchText.isEmpty {
                searchResults(query: $searchText, submit: searchSubmit, includeHidden: false, only: nil) { searching = false }
            } else {
                let plan = prepareSidebarList()
                ScrollViewReader { proxy in
                    List(selection: listSelection) { RecapRows {
                        if !selecting, emptyHomeStart {
                            Section {
                                HomeEmptyImportRow(open: openImports)
                            } footer: {
                                Text(HomeEmptyStart.noPendantNeed)
                            }
                        }
                        if !selecting, let notice = homeNotice {
                            Section {
                                HomeStatusRow(notice: notice, openPendant: { pendant = true }, openSettings: openSettings)
                                if let key = notice.keyGuidanceBesidePairing(processingPause ?? warning) {
                                    HomeStatusRow(notice: key, identifier: "recaps.status.add-key",
                                                  openPendant: { pendant = true }, openSettings: openSettings)
                                }
                            }
                        }
                        if !selecting, emptyHomeStart, needsRecapHelp {
                            Section {
                                HomeEmptyRecapHelp(openSettings: openAISettings)
                                    .listRowBackground(Color.clear)
                            }
                        }
                        if !selecting, !sample, showsToday, library == nil, let hostedCloudSettings {
                            HostedCloudHomeNoticeSlot(cloud: hostedCloudSettings.model, viewUsage: openHostedUsage)
                        }
                        // At accessibility sizes Library follows the days, so conversations show first.
                        if !typeSize.isAccessibilitySize { librarySection }
                        ForEach(plan.groups) { group in
                            daySection(group, listed: plan.listed, now: sidebarDate, home: true, selectable: plan.selectable)
                        }
                        if typeSize.isAccessibilitySize { librarySection }
                    } }
                    .homeListStyle(lifted: sizeClass == .regular)
                    .homeSelecting(selecting)
                    .scrollPosition($listPosition)
                    .onAppear { reveal(proxy) }
                    .onChange(of: scrollRequest) { _, _ in reveal(proxy) }
                    .onChange(of: homeTopRequest) { _, _ in scrollListToTop() }
                }
            }
        }
            // A permanently expanded navigation-bar drawer is laid over the first Library rows by
            // the unfolded split host. Toolbar placement reserves its own space on both layouts.
            // PROMAX1: where the tab bar runs along the bottom it covers the bottom bar, so the field sits at the top
            // of the list instead (the overhaul's search field at the top of each list); the Duo keeps the bottom bar.
            .modifier(HomeSystemSearch(enabled: !controlsAboveTabBar, text: $searchText, isPresented: $searching,
                                       submit: { searchSubmit += 1 }))
            .navigationTitle(selecting ? "\(selectedCards.count) Selected" : "Recaps")
            .toolbarTitleDisplayMode(.inline)
            // No "Recaps" title on any pose: the selected tab already says where you are, and a title row in the list
            // slid under the glass groups (B9). The navigation title stays for Back; selecting shows its count.
            .toolbar(removing: selecting ? nil : .title)
            // HDR4: the system search item is placed in Home's bottom bar on every Duo pose; unfolded it sits at the foot
            // of the sidebar column. Ask is a top-bar item in the side column (folded) or the day page's (unfolded).
            // PROMAX1: on a regular iPhone the tab bar takes the bottom row, so `askEntry` puts the spark in a row above it.
            // Left to automatic placement it was missing from folded Home, and unfolded the ~320 pt header row pushed
            // it and ⋯ into the system overflow menu. It stays while searching so the open field keeps its place;
            // selecting owns the bottom bar.
            .askEntry(enabled: sizeClass != .regular && !searching && !selecting, search: !selecting)
            .toolbar { selectionToolbar(collectionID: nil) }
            .hidesTabBarWhileSelecting(selecting)
            .headerRowToolbar {
                if !selecting {
                    // HDR1/HDR2: one glass group of [sidebar toggle (unfolded), pendant, ⋯] in the header row on every
                    // pose, never in the Duo's side bar. Bookmarked and Folders live in the Files tab.
                    if sizeClass == .regular {
                        // HDR5: the ~320 pt sidebar's bar gives trailing items only about 220 pt (it keeps a title slot
                        // at the leading edge even with the title removed). The group is one item here, which drops the
                        // per-item spacing so the system never moves the pendant and ⋯ into its overflow button.
                        ToolbarItem(placement: .topBarTrailing) {
                            HStack(spacing: 0) {
                                if let sidebarToggle {
                                    Button(action: sidebarToggle.hide) { Label("Hide Sidebar", systemImage: "sidebar.left") }
                                }
                                if hasPendant { chip.environment(\.pendantIconIsVisible, !pendant) }
                                moreMenu(accessibilityOnLabel: true)
                            }.labelStyle(.iconOnly)
                        }
                    } else {
                        // Folded and on a plain iPhone the system group fits beside the title; keep it.
                        ToolbarItemGroup(placement: .topBarTrailing) {
                            if let sidebarToggle {
                                Button(action: sidebarToggle.hide) { Label("Hide Sidebar", systemImage: "sidebar.left") }
                            }
                            if hasPendant { chip.environment(\.pendantIconIsVisible, !pendant) }
                            moreMenu(accessibilityOnLabel: false)
                        }
                    }
                }
            }
            .task(id: clockChange) { await refreshSidebarDateAtDayBoundaries() }
    }
    /// After a time-zone or clock change, regroup by the new local day and wait for the new local midnight.
    private func clockChanged() {
        sidebarDate = Date(); rebuildDayGroups(); clockChange += 1
    }
    private func refreshSidebarDateAtDayBoundaries() async {
        while !Task.isCancelled {
            let calendar = Calendar.current
            let next = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: Date())) ?? Date().addingTimeInterval(86_400)
            do { try await Task.sleep(for: .seconds(max(1, next.timeIntervalSinceNow))) }
            catch { return }
            sidebarDate = Date()
        }
    }
    /// HOM3: Select, Day Summaries and Settings share one ⋯ menu. HDR1: Hidden sits before Settings, with its count.
    /// HDR5: inside the unfolded header's single-item group the menu's own button carries no label or identifier, so
    /// there its label carries them for VoiceOver and UI tests.
    @ViewBuilder private func moreMenu(accessibilityOnLabel: Bool) -> some View {
        let menu = Menu {
            HomeMoreMenuItems(
                select: collections == nil ? nil : { searching = false; selecting = true; selectedConversations = [] },
                canSelect: hasSelectable,
                daySummaries: dayPage == nil ? nil : { openDay() },
                hiddenCount: hiddenTotal, hidden: { collectionPath = [.hidden] },
                imports: sample ? nil : openImports,
                settings: { openSettings() })
        } label: {
            if accessibilityOnLabel {
                Label("More", systemImage: "ellipsis.circle")
                    .accessibilityElement(children: .ignore).accessibilityLabel("More")
                    .accessibilityAddTraits(.isButton).accessibilityIdentifier("recaps.more")
            } else {
                Label("More", systemImage: "ellipsis.circle")
            }
        }
        if accessibilityOnLabel { menu } else { menu.accessibilityIdentifier("recaps.more") }
    }
    /// Home lists conversations only; hidden ones live in the Hidden list.
    private var homeConversations: [RecapConversation] {
        #if DEBUG
        HomeListScanMetrics.homeFilterCalls += 1
        #endif
        return conversations.filter { !$0.isAmbient }
    }
    private var everyConversation: [RecapConversation] { allConversations ?? conversations }
    /// Organize part 1: what Not in a Folder and the tag lists draw from, by Home's rule (hidden and merged left out).
    private var shownCards: [RecapConversation] { everyConversation.filter { !$0.isAmbient && $0.conversationID != nil } }
    private func unfiledCards(_ model: CollectionsModel) -> [RecapConversation] { model.filing.notInAFolder(shownCards) { $0.rowIDs } }
    private func taggedCards(_ tag: ColorTag, _ model: CollectionsModel) -> [RecapConversation] {
        shownCards.filter { model.filing.tags(rows: $0.rowIDs).contains(tag) }
    }
    /// The cards a pushed Files page lists (Not in a Folder, one tag), for selection.
    private func pageCards(_ destination: CollectionsDestination?) -> [RecapConversation]? {
        guard let collections else { return nil }
        switch destination {
        case .unfiled: return unfiledCards(collections)
        case .tag(let tag): return taggedCards(tag, collections)
        default: return nil
        }
    }
    private var bookmarkedConversations: [RecapConversation] { everyConversation.filter { $0.bookmarked && !$0.isAmbient } }
    private var hiddenConversations: [RecapConversation] { everyConversation.filter(\.isAmbient) }
    /// Hidden's count in the ⋯ menu: the stored count, or the loaded hidden cards when that is larger.
    private var hiddenTotal: Int { max(hiddenCount, hiddenConversations.count) }
    /// Empty Home's direct import entry and recap guidance belong only to Home with no conversations at all, after a
    /// successful load (updatedAt is set by the first successful load, even an empty one).
    private var emptyHomeStart: Bool { library == nil && showsToday && (sample || updatedAt != nil) && everyConversation.isEmpty }
    /// Pairing, processing and account notices share one row; the pendant's own state is on its button (HDR1),
    /// and transcription is shown in the rows themselves.
    private var homeNotice: HomeStatusNotice? {
        HomeStatusNotice.choose(task: nil, pendant: pendantProblem ?? previewPendantProblem,
                                processing: processingPause ?? warning, account: accountNotice)
    }
    /// The Library rows above the days. Today has no row of its own: its day header opens it, and a re-tap of the
    /// Recaps tab returns to it.
    @ViewBuilder private var librarySection: some View {
        // SHR1: recaps family shared with you, once there are any.
        if !selecting, let sharing = RecapSharingModel.shared {
            SharedWithYouSection(model: sharing) { collectionPath.append(.shared) }
        }
    }
    /// One day: its header (on Home, the button that opens the day's page), then the rows. No totals: they do not help
    /// find a conversation, and the day page's stat line is the one place for them.
    private func daySection(_ group: RecapDayGroup, listed cards: [RecapConversation], now: Date, home: Bool, collectionID: Int64? = nil, selectable: Set<Int64>) -> some View {
        let day = group.id
        let isToday = Calendar.current.isDate(day, inSameDayAs: now)
        #if DEBUG
        if home && isToday { HomeListScanMetrics.todayQueuePasses += 1 }
        #endif
        // Quiet Today: on Home, clear-noise conversations fold into one quiet line at the day's end (never while selecting,
        // and never the one open beside the list).
        // QTAP1: one opened from its row under the quiet line stays there (`quietOpened`).
        var quietKeep: Set<String> = []
        if let current = selection, current != quietOpened { quietKeep.insert(current) }
        let split: (shown: [RecapConversation], quiet: [RecapConversation]) = home && !selecting ? QuietConversations.split(group.conversations, keep: quietKeep)
            : (shown: group.conversations, quiet: [])
        let quietOpen = openQuietDays.contains(day)
        let rows = split.shown
        let queued = home && isToday ? queuedAudio(listed: cards) : nil
        // Folded processing: what is still on its way to a recap folds behind one row at the top of the day, so the
        // finished conversations lead. A queued row that is only a notice (a pause, an error) stays in view.
        let folds = home && !selecting && (foldsProcessing ?? !sample)
        let queuedFolds = queued.map { $0.progress != nil } ?? false
        let processingOpen = toggledProcessingDays.contains(day) != initialProcessingOpen
        // The open conversation stays out of the fold only while the fold is closed. When the fold is open, every row
        // keeps its place so tapping one never moves it below the others.
        let keep: Set<String> = processingOpen ? [] : Set(selection.map { [$0] } ?? [])
        let processing: (shown: [RecapConversation], folded: [RecapConversation]) = folds
            ? ProcessingConversations.split(rows, queued: queuedFolds, keep: keep) : (shown: rows, folded: [])
        let processingCount: Int = processing.folded.count + (queuedFolds ? 1 : 0)
        let foldedQueue = processingCount >= ProcessingConversations.minimum && queuedFolds
        let quietDetailEntries = quietEntries(split.quiet, open: quietOpen)
        return Section {
            if processingCount >= ProcessingConversations.minimum {
                processingRow(day, count: processingCount, fraction: processingFraction(processing.folded, queued: foldedQueue ? queued : nil), open: processingOpen)
                if processingOpen {
                    if foldedQueue { queuedRow(queued) }
                    conversationRows(processing.folded, mainPlace: group.mainPlace, collectionID: collectionID)
                }
            }
            if home, isToday, !foldedQueue { queuedRow(queued) }
            // Pending audio is this day's content. Do not put the empty-day card underneath its
            // progress row while the first conversation is still being transcribed.
            if home, isToday, group.conversations.isEmpty, queued == nil { emptyToday(listed: cards).selectionDisabled() }
            // TDY1: rows keep their place while the first line's transcript is upgraded underneath them.
            conversationRows(processing.shown, mainPlace: group.mainPlace, collectionID: collectionID)
            if !split.quiet.isEmpty { quietRow(day, count: split.quiet.count, entries: quietDetailEntries, open: quietOpen) }
        } header: {
            dayHeading(day, now: now, opens: home, rows: selecting ? group.conversations.flatMap(\.rowIDs) : [], selectable: selectable)
        }
    }
    /// A List builds only the rows on screen when each ForEach element is exactly one view. An element that may
    /// produce different numbers of rows forces SwiftUI to build the whole list to count them (WWDC23,
    /// "Demystify SwiftUI performance").
    /// Give an open conversation's parts their own rows in the data. Each row is one stack that carries the list's
    /// row modifiers (tag, selection, swipe, highlight), so only the rows in view are built.
    private func conversationRows(_ rows: [RecapConversation], mainPlace: String?, collectionID: Int64?) -> some View {
        ForEach(HomeListRow.rows(rows, expanded: selecting ? [] : expandedOngoing)) { row in
            listRow(row, mainPlace: mainPlace, collectionID: collectionID)
        }
    }
    private func listRow(_ row: HomeListRow, mainPlace: String?, collectionID: Int64?) -> some View {
        let conversation = row.conversation
        let isPart = row.part != nil
        // The open recap is marked only beside the list (a hidden row keeps its mark while selecting, as before).
        let highlighted = !isPart && sizeClass == .regular && selection == conversation.id && (conversation.isAmbient || !selecting)
        return VStack(alignment: .leading, spacing: 0) {
            HomeListRowContent { rowContent(row, mainPlace: mainPlace, collectionID: collectionID) }
        }
            .homeSelectedRow(highlighted)
            .tag(row.tag)
            .selectionDisabled(isPart || conversation.isAmbient || conversation.conversationID == nil)
            .swipeActions(edge: .trailing, allowsFullSwipe: false) { if !isPart { swipeAction(conversation) } }
    }
    @ViewBuilder private func rowContent(_ row: HomeListRow, mainPlace: String?, collectionID: Int64?) -> some View {
        if let part = row.part { partRow(row.conversation, part) }
        else if row.conversation.isAmbient { ambientRow(row.conversation).disabled(selecting) }
        else if row.conversation.ongoingParts.count > 1 { ongoingCard(row.conversation, mainPlace: mainPlace, collectionID: collectionID) }
        else { card(row.conversation, mainPlace: mainPlace, collectionID: collectionID) }
    }
    @ViewBuilder private func swipeAction(_ conversation: RecapConversation) -> some View {
        if conversation.isAmbient {
            if canFix(conversation), let fixer {
                Button { Task { await fixer.markNotConversation(conversation, false) } } label: { Label("Show in Recaps", systemImage: "eye") }
                    .tint(.accentColor)
            }
        } else if !selecting, canFix(conversation) {
            Button { hideTarget = conversation } label: { Label("Not a Conversation", systemImage: "eye.slash") }
                .accessibilityLabel("Not a Conversation")
                .accessibilityIdentifier("conversation.hide-reason")
                .tint(.gray)
        }
    }
    /// Folded processing: one ring for everything behind the row, in 5% steps; nil when nothing has a percentage yet.
    private func processingFraction(_ folded: [RecapConversation], queued: QueuedAudio?) -> Double? {
        let cards: [TranscriptionProgress] = folded.compactMap { HomeTranscription.cardProgress($0, transcriptionProgress) }
        return ProcessingConversations.fraction(cards + [queued?.progress].compactMap { $0 })
    }
    /// Folded processing: "Processing  3", one quiet row with one ring that opens the rows in place, and closes them.
    private func processingRow(_ day: Date, count: Int, fraction: Double?, open: Bool) -> some View {
        let items: String = count == 1 ? "1 item" : "\(count) items"
        let percent: [String] = fraction.map { ["\(Int(($0 * 100).rounded()))%"] } ?? []
        let value: String = ([items] + percent + [open ? "Shown" : "Folded"]).joined(separator: ", ")
        return Button {
            withAnimation(.snappy) {
                if toggledProcessingDays.contains(day) { toggledProcessingDays.remove(day) } else { toggledProcessingDays.insert(day) }
            }
        } label: {
            HStack(spacing: RecapSpacing.medium) {
                Text("Processing").font(.subheadline.weight(.semibold)).foregroundStyle(.recapQuiet)
                Text(count, format: .number).font(.subheadline).monospacedDigit().foregroundStyle(.tertiary)
                Spacer(minLength: 0)
                if let fraction { HomeProgressRing(fraction: fraction) }
                Image(systemName: open ? "chevron.up" : "chevron.down").font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary).accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity, minHeight: RecapStyle.minimumTapTarget, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Processing")
        .accessibilityValue(value)
        .accessibilityHint(open ? "Folds them again" : "Shows them")
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("recaps.processing.\(Int(day.timeIntervalSince1970))")
        .selectionDisabled()
    }
    /// Quiet Today: the count alone when folded. Open, each compact row shows its title and key details and opens its recap.
    /// One List row with plain buttons so each button takes only its own taps (QTAP1).
    private func quietRow(_ day: Date, count: Int, entries: [QuietConversations.Entry], open: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(reduceMotion ? nil : .snappy) { if open { openQuietDays.remove(day) } else { openQuietDays.insert(day) } }
            } label: {
                HStack {
                    Text(QuietConversations.label(count)).font(.subheadline).foregroundStyle(.recapQuiet)
                    Spacer(minLength: 0)
                    Image(systemName: open ? "chevron.up" : "chevron.down").font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary).accessibilityHidden(true)
                }
                .frame(maxWidth: .infinity, minHeight: RecapStyle.minimumTapTarget, alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityValue(open ? "Shown" : "Folded")
            .accessibilityHint(open ? "Folds them again" : "Shows them")
            .accessibilityIdentifier("recaps.quiet.\(Int(day.timeIntervalSince1970))")
            if open {
                ForEach(entries) { entry in quietConversationRow(entry) }
            }
        }
        .selectionDisabled()
    }
    /// One compact row under the opened quiet line: its title, then its key details, opening its recap.
    private func quietConversationRow(_ entry: QuietConversations.Entry) -> some View {
        let conversation = entry.conversation
        // Unfolded, the recap open beside the list is tinted here as its card would be.
        let selected = sizeClass == .regular && selection == conversation.id
        let traits: AccessibilityTraits = selected ? [.isButton, .isSelected] : .isButton
        let identifier: String = "recaps.quietRow.\(conversation.conversationID.map(String.init) ?? conversation.id)"
        return Button {
            open(conversation, fromQuietRow: true)
        } label: {
            VStack(alignment: .leading, spacing: RecapSpacing.xSmall) {
                Text(conversation.homeTitle).font(.footnote).foregroundStyle(.recapQuiet).fixedSize(horizontal: false, vertical: true)
                ForEach(entry.details, id: \.self) { detail in
                    Text(detail).font(.footnote).foregroundStyle(.recapQuiet).fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, minHeight: RecapStyle.minimumTapTarget, alignment: .leading)
            .contentShape(.rect)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 12, style: .continuous).fill(HomeSidebarStyle.selectedBackground).padding(.horizontal, -RecapSpacing.small)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(conversation.accessibilityLabel)
        .accessibilityHint("Opens this recap")
        .accessibilityAddTraits(traits)
        .accessibilityIdentifier(identifier)
    }
    /// "Yesterday  Wednesday, Nov 18  ›". On Home the whole header is the button to the day's page, tinted while that
    /// page is the one beside the list. Elsewhere (Bookmarked, a collection) it is a plain heading.
    /// `rows`: while selecting, the day's conversations, for the heading's Select / Deselect (as in Photos).
    @ViewBuilder private func dayHeading(_ day: Date, now: Date, opens: Bool, rows: [Int64] = [], selectable: Set<Int64>) -> some View {
        let heading = HomeDayHeading(day: day, now: now)
        let dayRows = daySelectableRows(rows: rows, selectable: selectable)
        if !dayRows.isEmpty {
            let all = dayRows.isSubset(of: selectedConversations)
            HStack(spacing: RecapSpacing.small) {
                HomeDayHeaderLabel(heading: heading, opens: false, shown: false)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(heading.title)
                    .accessibilityValue(heading.date)
                    .accessibilityAddTraits(.isHeader)
                Button(all ? "Deselect" : "Select") {
                    if all { selectedConversations.subtract(dayRows) } else { selectedConversations.formUnion(dayRows) }
                }
                .font(.subheadline)
                .buttonStyle(.borderless)
                .accessibilityLabel(all ? "Deselect \(heading.title)" : "Select \(heading.title)")
                .accessibilityIdentifier("recaps.day.select.\(Int(day.timeIntervalSince1970))")
            }
        } else if opens, !selecting, let dayPage {
            let key = dayPage.key(for: day)
            let shown = route.shownDay(regular: sizeClass == .regular, todayKey: dayPage.todayKey) == key
            Button { openDay(key) } label: { HomeDayHeaderLabel(heading: heading, opens: true, shown: shown) }
                .buttonStyle(.plain)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(heading.title)
                .accessibilityValue(heading.date)
                .accessibilityHint("Opens this day's summary")
                .accessibilityAddTraits(shown ? [.isHeader, .isButton, .isSelected] : [.isHeader, .isButton])
                .accessibilityIdentifier("recaps.day.\(key)")
                .accessibilityAction { openDay(key) }
        } else {
            HomeDayHeaderLabel(heading: heading, opens: false, shown: false)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(heading.title)
                .accessibilityValue(heading.date)
                .accessibilityAddTraits(.isHeader)
        }
    }
    /// Queued audio that no conversation row holds yet: one slim row at the top of Today. Tap for why it waits.
    @ViewBuilder private func queuedRow(_ queued: QueuedAudio?) -> some View {
        if let queued {
            Button { queueDetails.toggle() } label: { queuedLabel(queued) }
                .buttonStyle(.plain)
                .selectionDisabled()
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(queued.title)
                .accessibilityValue(queued.value)
                .accessibilityHint(queueDetails ? "" : "Shows why it is waiting")
                .accessibilityAddTraits(.isButton)
                .accessibilityIdentifier("recaps.status")
                .accessibilityAction { queueDetails.toggle() }
        }
    }
    private struct QueuedAudio {
        let title: String
        let line: String
        let value: String
        let fraction: Double?
        let details: [String]
        /// Folded processing: the queue's progress, which the Processing row's one ring counts in.
        var progress: TranscriptionProgress?
    }
    private func queuedAudio(listed: [RecapConversation]) -> QueuedAudio? {
        #if DEBUG
        HomeListScanMetrics.queuedAudioCalls += 1
        #endif
        let unlisted = HomeTranscription.unlisted(transcriptionProgress, conversations: listed)
        let rowsShowProgress = listed.contains { HomeTranscription.cardProgress($0, transcriptionProgress) != nil }
        // TDY2: audio an ongoing talk is still recording is that talk's card, not a "Transcription waiting" row.
        let held = HomeTranscription.heldByOngoing(transcriptionProgress, conversations: listed)
        // Its busy wording ("Transcribing 1 min of new audio") is that card's too; errors and pauses still show.
        let statusShows = !status.isEmpty && !(held && HomeTranscription.isBusyStatus(status))
        guard !unlisted.isEmpty || (!rowsShowProgress && ((overallTranscription != nil && !held) || statusShows)) else { return nil }
        let progress: TranscriptionProgress? = unlisted.isEmpty ? overallTranscription : TranscriptionProgress.combined(unlisted.map(\.progress))
        let title: String
        if progress == nil && !status.isEmpty { title = status }
        else { title = HomeTranscription.queuedTitle(count: unlisted.count, busy: transcriptionBusy, waiting: transcriptionWaitReason != nil) }
        let audioTime: String? = transcriptionAudioTime ?? pendingAudioTime
        let shown: [String?] = [progress.map { HomeTranscription.detail($0, busy: transcriptionBusy, waitReason: nil) }, audioTime]
        let spoken: [String?] = [progress.map { HomeTranscription.detail($0, busy: transcriptionBusy, waitReason: transcriptionWaitReason) }, audioTime]
        let details: [String] = [transcriptionWaitReason].compactMap { $0 } + transcriptionProgress.failureReasons()
        let value = (spoken.compactMap { $0 } + (queueDetails ? details : [])).joined(separator: ", ")
        return QueuedAudio(title: title, line: shown.compactMap { $0 }.joined(separator: " · "), value: value,
                           fraction: progress?.fraction, details: details, progress: progress)
    }
    private func queuedLabel(_ queued: QueuedAudio) -> some View {
        HStack(spacing: RecapSpacing.medium) {
            VStack(alignment: .leading, spacing: 2) {
                Text(queued.title).font(.subheadline.weight(.semibold)).foregroundStyle(.recapQuiet)
                if !queued.line.isEmpty {
                    Text(queued.line).font(.footnote).foregroundStyle(.recapQuiet).monospacedDigit()
                }
                if queueDetails {
                    ForEach(queued.details, id: \.self) { Text($0) }.font(.caption).foregroundStyle(.recapQuiet)
                }
            }.fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if let fraction = queued.fraction { HomeProgressRing(fraction: fraction) }
        }.frame(maxWidth: .infinity, minHeight: RecapStyle.minimumTapTarget, alignment: .leading).contentShape(.rect)
    }
    /// HDR2: no pendant button while there is no paired pendant; the "Pair your pendant" row opens the sheet then.
    /// Without a capture session there is no pairing row either, so the button stays as the way in.
    private var hasPendant: Bool { (pendantProblem ?? previewPendantProblem) == nil }
    private var previewPendantProblem: String? {
        if needsPairing == true { return HomeStatusNotice.pendant(paired: false) }
        guard let model = pendantPreview else { return nil }
        return HomeStatusNotice.pendant(paired: model.paired)
    }
    private func emptyToday(listed: [RecapConversation]) -> some View {
        VStack(alignment: .leading, spacing: RecapSpacing.xSmall) {
            Text("Nothing recorded yet today").font(.body).foregroundStyle(.recapQuiet)
            if overallTranscription != nil, HomeTranscription.unlisted(transcriptionProgress, conversations: listed).isEmpty {
                Text("Your recorded audio is being transcribed.").font(.footnote).foregroundStyle(.recapQuiet)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, minHeight: RecapStyle.minimumTapTarget, alignment: .leading)
        .accessibilityIdentifier("recaps.today.empty")
    }
    /// Search results in place of a list. `only` scopes them to Bookmarked or Hidden.
    /// Folded, opening a result closes search so the recap has the screen. Back restores the query and its results.
    private func openFromSearch(query: String, page: Bool, close: () -> Void, open: () -> Bool) -> Bool {
        let opened = open()
        if opened && sizeClass != .regular { returnSearch = (query, page); close() }
        return opened
    }
    @ViewBuilder private func searchResults(query: Binding<String>, submit: Int, includeHidden: Bool, only: Set<Int64>?, close: @escaping () -> Void) -> some View {
        if let search = SearchLaunch.keywordSearch(sample: sample) {
            SearchScreen(search: search, query: query, submitRequest: submit, sample: sample,
                         includeHidden: includeHidden, only: only,
                         // Search by meaning on the main search only (audit F2), not inside Bookmarked or Hidden.
                         meaning: only == nil && !sample ? SearchMeaning.live(search: search) : nil, canPlay: { importUID in
                // An import plays only when it kept its audio; a recording always can.
                guard let importUID else { return true }
                return SearchOpening.conversation(segmentID: nil, startMilliseconds: 0, importUID: importUID,
                                                  in: allConversations ?? conversations)?.hasStoredAudio ?? false
            }, onPlay: { segmentID, startMilliseconds, importUID in
                openFromSearch(query: query.wrappedValue, page: only != nil, close: close) {
                    openSearchHit(segmentID: segmentID, startMilliseconds: startMilliseconds, importUID: importUID, play: true)
                }
            }) { segmentID, startMilliseconds, importUID in
                openFromSearch(query: query.wrappedValue, page: only != nil, close: close) {
                    openSearchHit(segmentID: segmentID, startMilliseconds: startMilliseconds, importUID: importUID)
                }
            }
            // The model captures the scope once; a changed set (a newly bookmarked conversation) needs a new one.
            .id(only)
        } else {
            ContentUnavailableView {
                Label("Search Unavailable", systemImage: "magnifyingglass")
            } description: { Text("Your recaps are kept. Try again later.") }
        }
    }
    /// HOM3: Bookmarked and Hidden are places, not filters on Home. Search inside them stays inside them.
    private var bookmarkedPage: some View {
        conversationPage("Bookmarked", cards: bookmarkedConversations, includeHidden: false, prompt: "Search bookmarks") {
            ContentUnavailableView {
                Label("No bookmarked conversations", systemImage: "bookmark")
            } description: { Text("Bookmark a conversation from its menu.") }
        }
    }
    private var hiddenPage: some View {
        conversationPage("Hidden", cards: hiddenConversations, includeHidden: true, prompt: "Search hidden") {
            ContentUnavailableView {
                Label("No hidden conversations", systemImage: "eye.slash")
            } description: { Text("Conversations you mark Not a conversation are kept here.") }
        }
    }
    private func conversationPage<Empty: View>(_ title: String, cards: [RecapConversation], includeHidden: Bool, prompt: String,
                                               @ViewBuilder empty: () -> Empty) -> some View {
        let groups = groups(containing: cards)
        return Group {
            if pageSearching || !pageSearchText.isEmpty {
                searchResults(query: $pageSearchText, submit: pageSearchSubmit, includeHidden: includeHidden,
                              only: Set(cards.flatMap(\.rowIDs))) { pageSearching = false }
            } else if cards.isEmpty {
                empty()
            } else {
                let selectable = buildSelectableIDs(when: selecting)
                List(selection: listSelection) { RecapRows {
                    ForEach(groups) { group in daySection(group, listed: cards, now: .now, home: false, selectable: selectable) }
                } }.homeListStyle(lifted: sizeClass == .regular).homeSelecting(selecting)
            }
        }
        // The iOS 27 split navigation host does not consistently give a pushed navigation title
        // header semantics. Own the title view so Bookmarked and Hidden remain named headings.
        .navigationTitle("").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            }
        }
        .searchable(text: $pageSearchText, isPresented: $pageSearching, prompt: prompt)
        .textInputAutocapitalization(.never).autocorrectionDisabled()
        .onSubmit(of: .search) { pageSearchSubmit += 1 }
    }
    private func reveal(_ proxy: ScrollViewProxy) {
        guard sizeClass == .regular, let selection else { return }
        proxy.scrollTo(selection, anchor: .center)
    }
    /// HOMETAB1: one re-tap of the selected Recaps tab lands on Today: any open recap, day, Library page, search or
    /// selection closes, Today's page is the detail (unfolded), and the list and the day page both scroll to the top.
    private func resetForHomeTab() {
        guard library == nil else { return }
        route.returnToToday(); collectionPath = []; returnSearch = nil
        searching = false; searchText = ""; pageSearching = false; pageSearchText = ""
        endSelection(); compactColumn = .sidebar
        if sizeClass == .regular { sidebarState.wrappedValue.changed(.all, regular: true) }
        selectedSpan = nil; lineFocus = nil; playRequest = nil; openMode = nil
        homeTopRequest += 1
    }
    /// Siri's Open Screen › Files always returns to the Files root, even when this copy of the library was left in a
    /// folder or recap. The Files tab consumes the request only after incrementing `resetRequest`.
    private func resetForFilesTab() {
        guard library != nil else { return }
        route.returnToToday(); collectionPath = []; returnSearch = nil
        searching = false; searchText = ""; pageSearching = false; pageSearchText = ""
        endSelection(); compactColumn = .sidebar
        selectedSpan = nil; lineFocus = nil; playRequest = nil; openMode = nil
    }
    /// B9: the top edge, which rests under the bar's bottom edge, rather than a row id: a row scrolled to `.top` landed
    /// at the frame top with its day header behind the glass. The position is cleared first, so a second re-tap is a new
    /// value even when the list did not report the scroll in between.
    private func scrollListToTop() {
        listPosition = ScrollPosition(idType: String.self)
        Task { @MainActor in withAnimation { listPosition.scrollTo(edge: .top) } }
    }
    private func card(_ conversation: RecapConversation, mainPlace: String? = nil, collectionID: Int64? = nil) -> some View {
        #if DEBUG
        HomeListRow.cardsBuilt.insert(conversation.id)
        #endif
        // The open recap is marked only beside the list; folded, the list is a plain list of rows.
        // Selecting, the List draws its own check circles; the card marks only the recap open beside the list.
        let selected = !selecting && sizeClass == .regular && selection == conversation.id
        // TDY1: selecting a folded ongoing talk selects every part.
        let rows = conversation.rowIDs
        let highlighted = !selecting && selected
        let progress = conversation.isUpdating ? nil : HomeTranscription.cardProgress(conversation, transcriptionProgress)
        // TDY1: a talk still going on is live, not loading: a red dot and "so far", with no spinner.
        let live = conversation.isOngoing
        let writingRecap = progress == nil && !live && !conversation.isUpdating && !conversation.isTranscribing && !conversation.noSpeech && !conversation.hasFinalRecap
            && !conversation.recapFailed && conversation.recapWait == nil
        // The recap view's title for the same conversation; its state is the row's gist slot ("Writing recap…") or the
        // ring with its words in the meta line, never the title (home refinement).
        let title: String = conversation.homeTitle
        // HOM3: progress is shown once, in the conversation's own row: a ring and "95%, about 1 min left".
        let liveMeta = live && progress == nil
        let baseMeta: String = liveMeta ? conversation.ongoingMeta(mainPlace: mainPlace) : conversation.homeMeta(mainPlace: mainPlace)
        let progressDetail: String? = progress.map { HomeTranscription.detail($0, busy: transcriptionBusy,
                                                                             waitReason: HomeTranscription.cardWaitReason(conversation, transcriptionWaitReason),
                                                                             card: true) }
        let meta: String = ([baseMeta] + (progressDetail.map { [$0] } ?? [])).joined(separator: " · ")
        // Read the live row as shown: in progress, start time and elapsed time, not a stored duration.
        var liveWords: [String] = [title, meta.replacingOccurrences(of: " · ", with: ", ")]
        if conversation.bookmarked { liveWords.append("Bookmarked") }
        if liveMeta, conversation.hasStoppedDraftSpans, let note = conversation.draftNote { liveWords.append(note) }
        // Organize part 1: "Tagged Work, in 2 folders". Inside a folder its own folder is left out; the Show Tags on Rows
        // switch hides the dots on Recaps only.
        let filing: RowSignal = collections?.filing.signal(rows: rows, excluding: collectionID, showTags: library != nil || showTagsOnRows) ?? .none
        let filingWords: String = collections.flatMap { filing.spoken($0.names) }.map { ", " + $0 } ?? ""
        // VF1: the person glyph's state is read with the row.
        let voicesWords: String = conversation.voices.map { ", " + VoiceFill.accessibilityLabel($0) } ?? ""
        let rowWords: String = liveMeta ? liveWords.joined(separator: ", ")
            : conversation.accessibilityLabel + (conversation.placeName.map { ", " + $0 } ?? "")
        let spoken: String = rowWords + voicesWords + filingWords
        let gist: String = progress != nil ? "" : cardGist(conversation)
        // CTX1: work the queue will do but cannot now says why, without a stuck percentage.
        let note: String? = conversation.draftNote ?? (conversation.isUpdating || progress != nil ? nil : transcriptionProgress.blockedReason(for: conversation))
        let noteSymbol: String = conversation.draftSpans.isEmpty ? "clock" : conversation.draftSymbol
        let rowView = HomeConversationRow(
            title: title, meta: meta, gist: gist, isBookmarked: conversation.bookmarked, selected: highlighted,
            live: live, progress: progress?.fraction,
            note: note, noteSymbol: noteSymbol, writingRecap: writingRecap || conversation.isUpdating || conversation.isRewriting,
            filing: filing, voices: conversation.voices)
        let hint: String = selecting ? "Toggles selection" : conversation.isText ? "Opens transcript" : "Opens transcript and audio playback"
        let value: String = transcriptionValue(conversation)
        let identifier: String = "recaps.card.\(conversation.conversationID.map(String.init) ?? conversation.id)"
        // Selecting, the List's check is read as the card's selected state, and activating the card ticks it.
        let checked = selecting && !rows.isEmpty && rows.allSatisfy(selectedConversations.contains)
        let traits: AccessibilityTraits = selected || checked ? [.isButton, .isSelected] : .isButton
        return Group {
            // Selecting, a tap is the List's own: it ticks the row (no button in the way).
            if selecting {
                rowView.contentShape(.rect).accessibilityAction {
                    if checked { selectedConversations.subtract(rows) } else { selectedConversations.formUnion(Set(rows).intersection(selectableIDs)) }
                }
            }
            else { Button { open(conversation) } label: { rowView }.buttonStyle(.plain) }
        }
        // The row's highlight, tag, selection, id and swipe action are on its List row (`listRow`).
        .accessibilityLabel(spoken)
        .accessibilityHint(hint)
        .accessibilityAddTraits(traits)
        .accessibilityValue(value)
        .accessibilityIdentifier(identifier)
        .contextMenu { if !selecting { holdMenu(conversation, collectionID: collectionID) } } preview: { ConversationHoldPreview(conversation: conversation) }
        .accessibilityActions { rowActions(conversation, rows: Set(rows), collectionID: collectionID) }
    }
    /// The row's VoiceOver actions, split out of `card` so Xcode Cloud's compiler can type-check each piece.
    @ViewBuilder private func rowActions(_ conversation: RecapConversation, rows: Set<Int64>, collectionID: Int64?) -> some View {
        if !selecting {
            if let fixer, conversation.conversationID != nil {
                Button(conversation.bookmarkLabel) { Task { await fixer.bookmark(conversation) } }
                if conversation.importID == nil {
                    importanceAction("Matters", mark: ConversationImportance.matters, conversation, fixer: fixer)
                    importanceAction("Not Important", mark: ConversationImportance.noise, conversation, fixer: fixer)
                }
            }
            if let model = collections, conversation.conversationID != nil {
                Button("Add to Folder…") { collectionTarget = conversation }
                if let collectionID { Button("Remove from Folder") { model.remove(rows, from: collectionID) } }
                // VoiceOver reaches each colour from the row itself, without opening the Colour sheet.
                ForEach(ColorTag.allCases) { tag in tagAction(tag, model: model, rows: rows) }
            }
            if canFix(conversation) {
                Button("Combine with…") { combineSource = conversation }
                Button("Not a Conversation") { hideTarget = conversation }
            }
            if onDelete != nil { Button("Delete", role: .destructive) { deleteTarget = conversation } }
        }
    }
    /// IMP1: VoiceOver reaches each importance mark from the row, as it does each colour.
    private func importanceAction(_ title: String, mark: String, _ conversation: RecapConversation, fixer: ConversationFixer) -> some View {
        let name: String = conversation.ownerSignal == mark ? "Remove Mark \(title)" : "Mark as \(title)"
        return Button(name) { Task { await fixer.setImportance(conversation, mark) } }
    }
    private func tagAction(_ tag: ColorTag, model: CollectionsModel, rows: Set<Int64>) -> some View {
        let has: Bool = model.filing.coverage(tag, rows) == .all
        let name: String = model.tagName(tag)
        let title: String = has ? "Remove Tag \(name)" : "Tag \(name)"
        return Button(title) { model.toggle(tag, on: rows) }
    }
    /// TDY1: an ongoing talk held as several parts is one card; its chevron shows the parts underneath,
    /// each opening the talk at its first line.
    private func ongoingCard(_ conversation: RecapConversation, mainPlace: String?, collectionID: Int64?) -> some View {
        let expanded = expandedOngoing.contains(conversation.listKey) && !selecting
        return HStack(spacing: RecapSpacing.small) {
            card(conversation, mainPlace: mainPlace, collectionID: collectionID)
            if !selecting {
                Button {
                    withAnimation(.snappy) {
                        if expanded { expandedOngoing.remove(conversation.listKey) } else { expandedOngoing.insert(conversation.listKey) }
                    }
                } label: {
                    Image(systemName: "chevron.down").font(.footnote.weight(.semibold)).foregroundStyle(.recapQuiet)
                        .rotationEffect(.degrees(expanded ? 180 : 0))
                        .frame(minWidth: RecapStyle.minimumTapTarget, minHeight: RecapStyle.minimumTapTarget).contentShape(.rect)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(expanded ? "Hide parts" : "Show \(conversation.ongoingParts.count) parts")
                .accessibilityIdentifier("recaps.ongoing.parts")
            }
        }
    }
    /// TDY1: one part of an open ongoing talk, a List row of its own under the talk's card (`HomeListRow`).
    private func partRow(_ conversation: RecapConversation, _ part: OngoingPart) -> some View {
        Button {
            focusRequest += 1
            open(conversation, focus: RecapLineFocus(segmentID: part.firstSegmentID, startMilliseconds: part.firstLineStart, request: focusRequest))
        } label: {
            HStack(spacing: RecapSpacing.medium) {
                Text(HomeTranscription.partMeta(part)).font(.subheadline).monospacedDigit().foregroundStyle(.recapQuiet)
                Spacer(minLength: 0)
                HomeChevron()
            }
            .padding(.leading, RecapSpacing.medium)
            .frame(maxWidth: .infinity, minHeight: RecapStyle.minimumTapTarget, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Part, " + HomeTranscription.partMeta(part))
        .accessibilityHint("Opens the conversation at this part")
    }
    private var pendingAudioTime: String? {
        guard let item = transcriptionProgress.filter(\.pending).min(by: { $0.start < $1.start }) else { return nil }
        guard item.timeKnown else { return "Recording time unknown" }
        return "Audio from \(Date(timeIntervalSince1970: Double(item.start) / 1000).formatted(date: .abbreviated, time: .shortened))"
    }
    private func transcriptionValue(_ conversation: RecapConversation) -> String {
        guard conversation.draftSpans.isEmpty else { return "" }
        guard let value = HomeTranscription.cardProgress(conversation, transcriptionProgress) else { return "" }
        let wait = HomeTranscription.cardWaitReason(conversation, transcriptionWaitReason).flatMap { HomeTranscription.worksAround($0) ? nil : $0 }
        return [wait ?? (transcriptionBusy ? "Transcribing" : "Transcription paused"),value.percent,transcriptionBusy && wait == nil ? value.timeLeft : nil].compactMap { $0 }.joined(separator: ", ")
    }
    private func canFix(_ conversation: RecapConversation) -> Bool {
        fixer != nil && conversation.conversationID != nil && conversation.importID == nil && !conversation.isText
    }
    /// pt08: Fix, Organize, then Delete alone and last.
    @ViewBuilder func holdMenu(_ conversation: RecapConversation, collectionID: Int64? = nil,
                               collectionsModel: CollectionsModel? = nil, topicsModel: PeopleTopicsModel? = nil) -> some View {
        let collectionModel = collectionsModel ?? collections
        let topicModel = topicsModel ?? peopleTopics
        // Keep the common organization actions in one compact row, then Colour (its sheet holds the seven dots), so
        // the folded context menu stays on one page.
        ConversationOrganizeItems(conversation: conversation, fixer: fixer, collections: collectionModel, topics: topicModel,
                                  addToFolder: { collectionTarget = conversation }, moveToTopic: { topicTarget = conversation },
                                  colour: { tagTarget = TagTarget(conversations: Set(conversation.rowIDs)) })
        if let fixer, conversation.conversationID != nil {
            Section {
                if fixer.canRename(conversation) { ConversationRenameButton(title: "Rename…") { renameTarget = conversation } }
            }
        }
        if canFix(conversation) {
            Section {
                Button { combineSource = conversation } label: { Label("Combine With…", systemImage: "arrow.triangle.merge") }
                if conversation.canSeparate {
                    Button { open(conversation, mode: .separate) } label: { Label("Separate…", systemImage: "scissors") }
                }
                Button { hideTarget = conversation } label: { Label("Not a Conversation", systemImage: "eye.slash") }
            }
        }
        if conversation.conversationID != nil {
            Section {
                if let collections = collectionModel, let collectionID {
                    Button { collections.remove(Set(conversation.rowIDs), from: collectionID) } label: { Label("Remove from Folder", systemImage: "folder.badge.minus") }
                }
                if canFix(conversation), !conversation.lines.isEmpty {
                    Button { open(conversation, mode: .transcript) } label: { Label("Tag People", systemImage: "person") }
                }
                if canFix(conversation) {
                    HomeConversationShareActions(conversation: conversation, controller: audioShare)
                }
            }
        }
        Section { deleteMenu(conversation) }
    }
    private func ambientRow(_ conversation: RecapConversation) -> some View {
        let selected = sizeClass == .regular && selection == conversation.id
        return Button { open(conversation) } label: {
            HomeConversationRow(title: conversation.hiddenLabel, meta: conversation.homeMeta,
                                gist: "", isBookmarked: conversation.bookmarked, selected: selected)
        }.buttonStyle(.plain)
        .accessibilityLabel(conversation.accessibilityLabel + (conversation.placeName.map { ", " + $0 } ?? ""))
        .accessibilityHint("Opens transcript and audio playback")
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .contextMenu {
            if let fixer, conversation.conversationID != nil { ConversationBookmarkButton(conversation: conversation, fixer: fixer) }
            if canFix(conversation), let fixer {
                Button { Task { await fixer.markNotConversation(conversation, false) } } label: { Label("Show in Recaps", systemImage: "eye") }
            }
            deleteMenu(conversation)
        }
        .accessibilityActions {
            if let fixer, conversation.conversationID != nil {
                Button(conversation.bookmarkLabel) { Task { await fixer.bookmark(conversation) } }
            }
            if canFix(conversation), let fixer { Button("Show in Recaps") { Task { await fixer.markNotConversation(conversation, false) } } }
            if onDelete != nil { Button("Delete", role: .destructive) { deleteTarget = conversation } }
        }
    }
    @ViewBuilder private func deleteMenu(_ conversation: RecapConversation) -> some View {
        if onDelete != nil {
            Button(role: .destructive) { deleteTarget = conversation } label: { Label("Delete", systemImage: "trash") }
                .disabled(deleting)
        }
    }
    private func deleteRecording(_ conversation: RecapConversation) {
        guard !deleting, let onDelete else { return }
        deleting = true
        Task {
            defer { deleting = false }
            do { try await onDelete(conversation, nil) }
            catch let error as ImportLaneError { deleteError = error.message }
            catch ForgetError.separatedLine { deleteError = ForgetError.separatedLineMessage }
            catch { deleteError = "Try again." }
        }
    }
    /// "Today", "Yesterday" or the date, for a day key.
    static func dayTitle(_ key: String, now: Date = .now, calendar: Calendar = .current, locale: Locale = .current) -> String {
        ConversationGrouping.dayHeading(key, now: now, calendar: calendar, locale: locale)
    }
    private func cardGist(_ conversation: RecapConversation) -> String {
        conversation.isTranscribing ? "" : conversation.homeGist
    }
    /// Leaving a recap for a collection or tag drops the search it came from, including a query Back restored.
    private func leaveSearch() { returnSearch = nil; searching = false; searchText = ""; pageSearching = false; pageSearchText = "" }
    @ViewBuilder private var detail: some View {
        let regular = sizeClass == .regular
        if let conversation = everyConversation.first(where: { $0.id == selection }) {
            RecapView(conversation: conversation, playback: playback, transcriptionProgress: transcriptionProgress.progress(for: conversation), transcriptionPaused: !transcriptionBusy, transcriptionWaitReason: transcriptionWaitReason, focus: lineFocus, playRequest: playRequest,
                      onPlayConsumed: { playRequest = nil }, onDelete: onDelete.map { action in { try await action(conversation, $0) } },
                      openMode: openMode, openToken: openRequest, onOpenConsumed: { openMode = nil },
                      speakerStore: speakerStore,
                      fixer: canFix(conversation) ? fixer : nil, combineCandidates: allConversations ?? conversations,
                      onDeleteConversation: onDelete == nil ? nil : { deleteTarget = conversation },
                      onOpenCollection: { leaveSearch(); collectionPath = [.collection($0.id)]; compactColumn = .sidebar },
                      onOpenTag: { leaveSearch(); collectionPath = [.tag($0)]; compactColumn = .sidebar },
                      selectionRedo: selectionRedo)
                .modifier(SiriConversationScreen(conversation: conversation, conversations: conversations))
                .modifier(RecapDayReturn(day: regular ? nil : dayOpen.map { Self.dayTitle($0) }) { route.closeRecap() })
                .id(conversation.id)
        } else if let week = weekOpen, let dayPage {
            let index = DayNavigation(conversations: everyConversation, reminderStarts: dayPage.reminderStarts)
            let all = everyConversation
            WeekPageView(initialKey: week, load: { await dayPage.week($0, conversations: all) },
                         newestWeek: WeekPage.week(ofDay: index.today, timeZone: index.timeZone),
                         oldestWeek: index.days.first.flatMap { WeekPage.week(ofDay: $0, timeZone: index.timeZone) },
                         timeZone: index.timeZone, openDay: { openDay($0) })
                .modifier(WeekReturnControl { weekOpen = nil })
        } else if let dayPage, let day = route.day(regular: regular, todayKey: dayPage.todayKey) {
            // Unfolded with nothing open, today's page is the detail (HOM3).
            DayPageDetail(source: dayPage, day: day, playback: playback, conversations: everyConversation, select: { openDay($0) }, openRecap: { open($0) },
                          openWeek: { weekOpen = $0 }, quietConversationsOpen: dayPageQuietBinding(day))
                .askEntry(hint: Self.dayTitle(day), contextHint: day)
                .modifier(HomeDayPageReturn(shown: !regular) {
                    route.closeDay()
                    compactColumn = .sidebar
                })
        } else {
            ContentUnavailableView("Select a recap", systemImage: "waveform")
                .background(Color(uiColor: .recapBackground)).askEntry()
        }
    }
    private func dayPageQuietBinding(_ day: String) -> Binding<Bool> {
        Binding(get: { openDayPageQuietDays.contains(day) }, set: { open in
            if open { openDayPageQuietDays.insert(day) } else { openDayPageQuietDays.remove(day) }
        })
    }
    @ViewBuilder private func collectionPage(_ id: Int64, model: CollectionsModel) -> some View {
        if let collection = model.collections.first(where: { $0.id == id }) {
            CollectionPage(model: model, collection: collection, onDeleted: { collectionPath.removeLast() }, selectionCount: selecting ? selectedConversations.count : nil) {
                collectionCards(id, model: model)
            }.navigationBarBackButtonHidden(selecting)
                .toolbar { selectionToolbar(collectionID: id) }
                .hidesTabBarWhileSelecting(selecting)
        } else { ContentUnavailableView("Folder deleted", systemImage: "folder") }
    }
    /// A folder holds what was filed by hand and what carries its colour now (`FilingIndex`).
    private func collectionCards(_ id: Int64, model: CollectionsModel) -> some View {
        let cards = (allConversations ?? conversations).filter { (!$0.isAmbient || $0.importID != nil) && model.filing.contains(rows: $0.rowIDs, in: id) }
        let groups = groups(containing: cards)
        let color = model.collection(id)?.color
        return Group {
            if cards.isEmpty {
                ContentUnavailableView("No conversations", systemImage: "folder",
                                       description: Text(color.map { "Add a conversation from its menu, or tag one \(model.tagName($0))." } ?? "Add a conversation from its menu."))
            } else {
                let selectable = buildSelectableIDs(when: selecting)
                List(selection: listSelection) { RecapRows {
                    ForEach(groups) { group in daySection(group, listed: cards, now: .now, home: false, collectionID: id, selectable: selectable) }
                } }.homeListStyle(lifted: sizeClass == .regular).homeSelecting(selecting)
            }
        }
    }
    @ViewBuilder private func destinationPage(_ destination: CollectionsDestination) -> some View {
        switch destination {
        case .list:
            if let collections {
                CollectionsView(model: collections, open: { collectionPath.append(.collection($0.id)) }, openBookmarks: { collectionPath = [.bookmarked] })
            }
        case .collection(let id):
            if let collections { collectionPage(id, model: collections) }
        case .bookmarked: bookmarkedPage
        case .hidden: hiddenPage
        case .shared:
            if let sharing = RecapSharingModel.shared { SharedRecapsView(model: sharing) }
        case .unfiled:
            if let collections {
                filesPage("Not in a Folder", cards: unfiledCards(collections)) {
                    ContentUnavailableView {
                        Label("Everything Is Filed", systemImage: "checkmark.circle")
                    } description: { Text("New conversations show up here until you put them in a folder.") }
                }
            }
        case .tag(let tag):
            if let collections {
                filesPage(collections.tagName(tag), cards: taggedCards(tag, collections)) {
                    ContentUnavailableView {
                        Label("Nothing Tagged \(collections.tagName(tag))", systemImage: "circle")
                    } description: { Text("Tag a conversation from its menu.") }
                }
            }
        case .editTags:
            if let collections { EditTagsView(model: collections, shown: shownCards.map(\.rowIDs)) }
        }
    }
    /// Not in a Folder and a tag's list: the same cards as Home, with Select › Add to Folder or Tag. Filed rows leave
    /// Not in a Folder at once (it is derived), and the toast offers Undo.
    private func filesPage<Empty: View>(_ title: String, cards: [RecapConversation], @ViewBuilder empty: () -> Empty) -> some View {
        let groups = groups(containing: cards)
        return Group {
            if cards.isEmpty { empty() } else {
                let selectable = buildSelectableIDs(when: selecting)
                List(selection: listSelection) { RecapRows {
                    ForEach(groups) { group in daySection(group, listed: cards, now: .now, home: false, selectable: selectable) }
                } }.homeListStyle(lifted: sizeClass == .regular).homeSelecting(selecting)
                    .animation(.default, value: cards.map(\.id))
            }
        }
        .navigationTitle(selecting ? "\(selectedCards.count) Selected" : title).navigationBarTitleDisplayMode(.inline)
        .navigationSubtitle(selecting ? "" : conversationCount(cards.count))
        .navigationBarBackButtonHidden(selecting)
        .toolbar { selectionToolbar(collectionID: nil, page: true) }
        .hidesTabBarWhileSelecting(selecting)
    }

    private func rebuildDayGroups() {
        groupedZone = TimeZone.current
        dayGroups = RecapDayGroup.make(everyConversation)
    }
    private func groups(containing cards: [RecapConversation]) -> [RecapDayGroup] {
        let ids = Set(cards.map(\.id))
        return dayGroups.compactMap { group in
            let conversations = group.conversations.filter { ids.contains($0.id) }
            return conversations.isEmpty ? nil : RecapDayGroup(id: group.id, conversations: conversations, mainPlace: group.mainPlace)
        }
    }
    private func prepareSidebarList() -> (listed: [RecapConversation], groups: [RecapDayGroup], selectable: Set<Int64>) {
        #if DEBUG
        HomeListScanMetrics.sidebarListPasses += 1
        #endif
        let listed = homeConversations
        return (listed: listed, groups: homeGroups(now: sidebarDate, listed: listed), selectable: buildSelectableIDs(when: selecting))
    }
    private func homeGroups(now: Date, listed: [RecapConversation]) -> [RecapDayGroup] {
        return HomeListScanPlan.homeGroups(from: dayGroups, listed: listed, now: now, showsToday: showsToday)
    }
    private func buildSelectableIDs(when active: Bool) -> Set<Int64> {
        guard active else { return [] }
        #if DEBUG
        HomeListScanMetrics.listSelectableBuilds += 1
        #endif
        return selectableIDs
    }
    private func daySelectableRows(rows: [Int64], selectable: Set<Int64>) -> Set<Int64> {
        #if DEBUG
        HomeListScanMetrics.dayHeadingCalls += 1
        #endif
        return HomeListScanPlan.selectableDayRows(rows: rows, selecting: selecting) { selectable }
    }
    private func quietEntries(_ quiet: [RecapConversation], open: Bool) -> [QuietConversations.Entry] {
        #if DEBUG
        if !open, !quiet.isEmpty { HomeListScanMetrics.quietClosedSections += 1 }
        #endif
        return HomeListScanPlan.quietEntries(quiet, open: open) { items in
            #if DEBUG
            HomeListScanMetrics.quietDetailsCalls += 1
            #endif
            return QuietConversations.details(items)
        }
    }
    private var activeCollectionID: Int64? {
        if case .collection(let id) = collectionPath.last { return id }
        return nil
    }
    private var hasSelectable: Bool {
        if let cards = pageCards(collectionPath.last) { return cards.contains { !$0.rowIDs.isEmpty } }
        let cards = activeCollectionID == nil ? conversations : (allConversations ?? conversations)
        return cards.contains { card in
            guard !card.isAmbient, card.conversationID != nil, !card.rowIDs.isEmpty else { return false }
            return activeCollectionID.map { collections?.filing.contains(rows: card.rowIDs, in: $0) == true } ?? true
        }
    }
    private var selectableIDs: Set<Int64> {
        #if DEBUG
        HomeListScanMetrics.selectableIDsCalls += 1
        #endif
        if let cards = pageCards(collectionPath.last) { return Set(cards.flatMap(\.rowIDs)) }
        let cards = activeCollectionID == nil ? conversations : (allConversations ?? conversations)
        return Set(cards.filter { card in
            guard !card.isAmbient, card.conversationID != nil else { return false }
            return activeCollectionID.map { collections?.filing.contains(rows: card.rowIDs, in: $0) == true } ?? true
        }.flatMap(\.rowIDs))
    }
    private func endSelection() { selecting = false; selectedConversations = [] }
    /// Select's Redo: every checked conversation, across days. Nil when not selecting or where Select is not offered.
    private var selectionRedo: SelectionRedo? {
        guard selecting, collections != nil else { return nil }
        let ids = selectedConversations.sorted()
        // Sample data shows the wand for the screen tour but never redoes recaps: its IDs are not live conversation IDs.
        return SelectionRedo(count: ids.count, busy: sample || redoAsk != nil) { model in
            guard !sample else { return }
            redoAsk = SelectionRedoAsk(ids: ids, model: model)
        }
    }
    /// Unfolded with a recap open beside the list: that recap's wand is the one that redoes the selection.
    private var recapBesideList: Bool { sizeClass == .regular && everyConversation.contains { $0.id == selection } }
    /// Select uses the List's own multiple selection: rows slide over and a check circle shows on each.
    /// Rows are keyed by `listKey`; actions (Add to Folder, Tag, Combine) work on conversation rows.
    private var listSelection: Binding<Set<String>>? {
        guard selecting else { return nil }
        return Binding(get: { Set(selectedCards.map(\.listKey)) }, set: { keys in
            selectedConversations = Set(everyConversation.filter { keys.contains($0.listKey) }.flatMap(\.rowIDs)).intersection(selectableIDs)
        })
    }
    /// The cards whose rows are all selected, oldest first.
    private var selectedCards: [RecapConversation] {
        guard !selectedConversations.isEmpty else { return [] }
        return everyConversation.filter { !$0.rowIDs.isEmpty && $0.rowIDs.allSatisfy(selectedConversations.contains) }
            .sorted { $0.startMilliseconds < $1.startMilliseconds }
    }
    /// Combine needs two or more conversations the owner can fix (no imports or notes).
    private var combinableSelection: [RecapConversation]? {
        let cards = selectedCards
        return fixer != nil && cards.count > 1 && cards.allSatisfy(canFix) ? cards : nil
    }
    /// `page`: a pushed Files list (Not in a Folder, a tag) that offers Select like a folder does.
    @ToolbarContentBuilder private func selectionToolbar(collectionID: Int64?, page: Bool = false) -> some ToolbarContent {
        if let model = collections {
            if selecting {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel", action: endSelection).accessibilityIdentifier("recaps.selection.cancel")
                }
                // Redo uses the open recap's wand when it is beside the list, otherwise the same wand in the same corner here.
                if let selectionRedo, !recapBesideList {
                    ToolbarItem(placement: .topBarTrailing) { SelectionRedoWand(redo: selectionRedo) }
                }
                ToolbarItemGroup(placement: .bottomBar) {
                    Spacer()
                    Button {
                        if let collectionID, let collection = model.collection(collectionID) {
                            if model.remove(selectedConversations, from: collection) { endSelection() }
                        } else { addingSelection = true }
                    } label: {
                        let title = collectionID == nil ? "Add to Folder" : "Remove from Folder"
                        if typeSize.isAccessibilitySize {
                            // At accessibility text sizes, show an icon so Add or Remove, Combine and Tag all fit in the bar.
                            Label(title, systemImage: collectionID == nil ? "folder.badge.plus" : "folder.badge.minus")
                                .labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
                        } else {
                            Text(title)
                                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true).frame(minHeight: 44)
                        }
                    }.disabled(selectedConversations.isEmpty).accessibilityIdentifier("recaps.selection.action")
                    Spacer()
                    // Several at once, in one combine (see `ConversationFixer.combine(_:)`).
                    // Combine and Tag are icons, as in Photos and Files, so all three fit beside the list when unfolded
                    // (as words, Tag moved into an overflow menu over the open recap).
                    Button { combineSelection = combinableSelection } label: {
                        Label("Combine", systemImage: "arrow.triangle.merge").labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
                    }.disabled(combinableSelection == nil).accessibilityIdentifier("recaps.selection.combine")
                    Spacer()
                    // Organize part 1: Tag for many at once, in the same Colour sheet; a dash marks a colour only some
                    // of them have.
                    Button { tagTarget = TagTarget(conversations: selectedConversations) } label: {
                        Label("Tag", systemImage: "tag").labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
                    }.disabled(selectedConversations.isEmpty).accessibilityIdentifier("recaps.selection.tag")
                    Spacer()
                }
            } else if collectionID != nil || page {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { searching = false; selecting = true; selectedConversations = [] } label: { Label("Select", systemImage: "checkmark.circle") }
                        .disabled(!hasSelectable).accessibilityIdentifier("recaps.select")
                }
            }
        }
    }
    @ViewBuilder private var chip: some View {
        if let model = pendantPreview {
            PendantChip(presentation: .sample, iconState: model.iconState, action: { pendant = true })
        } else if sample { PendantChip(presentation: .sample, action: { pendant = true }) }
        else { LivePendantChip(action: { pendant = true }, openPicker: { pendantPicker = true; pendant = true }) }
    }
}

/// A grouped List can ask for the first row of off-screen sections to discover their structure.
/// Keep constructing the card (including its progress, accessibility and menu) in the row's body.
private struct HomeListRowContent<Content: View>: View {
    let makeContent: () -> Content
    var body: some View { makeContent() }
}

struct PendantChip: View {
    let presentation: PendantPresentation
    var iconState: PendantIconState? = nil
    /// PAUSE1: press and hold for the pause choices; nil shows no menu.
    var menu: PendantQuickMenu? = nil
    var onMenu: (PendantQuickMenu.Item) -> Void = { _ in }
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Label {
                Text(presentation.text == "Not paired" ? "Not paired" : "Pendant")
            } icon: {
                PendantIcon(state: iconState ?? .live(state: "", connected: false))
                    .frame(width: 30, height: 30).accessibilityHidden(true)
            }.labelStyle(.iconOnly).frame(width: 44, height: 44).contentShape(Rectangle())
        }.buttonStyle(.plain)
            .accessibilityElement(children: .ignore).accessibilityAddTraits(.isButton)
            .accessibilityLabel(accessibilityLabel).accessibilityAction { action() }
            .contextMenu {
                if let menu {
                    Section(menu.header) {
                        ForEach(menu.items, id: \.self) { item in
                            Button { onMenu(item) } label: {
                                Label(PendantQuickMenu.title(item), systemImage: PendantQuickMenu.symbol(item))
                            }
                        }
                    }
                }
            }
    }
    private var accessibilityLabel: String {
        guard let iconState else { return presentation.accessibilityLabel }
        if iconState.status == .paused && presentation.text == "Paused" { return presentation.accessibilityLabel }
        return iconState.accessibilityLabel + (presentation.battery.map { ", battery \($0) percent" } ?? "")
    }
}
private struct LivePendantChip: View {
    let action: () -> Void
    let openPicker: () -> Void
    var body: some View {
        if let session = CaptureRuntime.shared.session { SessionPendantChip(session: session, action: action, openPicker: openPicker) }
        else { PendantChip(presentation: .unavailable, action: action) }
    }
}
private struct SessionPendantChip: View {
    @ObservedObject var session: CaptureSession
    @ObservedObject private var updater = FirmwareRuntime.shared
    let action: () -> Void
    let openPicker: () -> Void
    var body: some View {
        if let rules = session.rules { RuleAwarePendantChip(rules: rules, content: status).id(ObjectIdentifier(rules)) }
        else { status(nil) }
    }
    private func status(_ ruleReason: RuleDisplayReason?) -> some View {
        // The minute entry keeps rule-based pause wording current; the nested explicit timeline
        // still renders the three-second recording transition and finite pause deadline precisely.
        TimelineView(.periodic(from: .now, by: PendantRefreshDates.idleCadence)) { _ in
            TimelineView(.explicit(PendantRefreshDates.home(session: session, now: Date()))) { context in
                let _ = session.pauseRevision
                let now = UInt64(max(0, context.date.timeIntervalSince1970 * 1000))
                let pause = session.pauseStatus(at: now, fromView: true)
                let presentation = PendantPresentation.live(connected: session.connected,
                    secondsSinceLastAudio: session.lastPacket.map { context.date.timeIntervalSince1970 - Double($0) / 1000 },
                    battery: session.battery,
                    paused: pause?.isPaused == true,
                    paired: session.device != nil,
                    pauseReason: ruleReason?.reason(for: session.rulesOpenPause(at: now)?.id)?.text(now: context.date),
                    recentWindow: session.recentAudioWindow)
                PendantChip(presentation: presentation, iconState: PendantIconState(session: session, at: context.date, firmwareState: updater.state),
                            menu: PendantQuickMenu.make(pause: pause, connected: session.connected, paired: session.device != nil, now: context.date),
                            onMenu: choose, action: action)
            }
        }
    }
    private func choose(_ item: PendantQuickMenu.Item) {
        switch item {
        case .length(let length): session.perform(.length(length))
        case .resumeNow: session.resume(source: .app)
        case .clearEnd: session.perform(.changeEnd(nil))
        case .until, .changeEnd: openPicker()
        }
    }
}

private struct RuleAwarePendantChip<Content: View>: View {
    private struct Request: Equatable {
        var revision: Int
        var phase: ScenePhase
        var clock: Int
    }
    @ObservedObject var rules: RecordingRuleController
    @Environment(\.scenePhase) private var phase
    @State private var clock = 0
    @State private var resolved: RuleDisplayReason?
    let content: (RuleDisplayReason?) -> Content

    var body: some View {
        let request = Request(revision: rules.revision, phase: phase, clock: clock)
        // Keep the settled reason during a refresh. The chip matches it to the open pause at its display time.
        content(resolved)
            .task(id: request) {
                guard request.phase == .active else { return }
                let now = UInt64(max(0, Date.now.timeIntervalSince1970 * 1000))
                let reason = await rules.displayReason(at: now)
                guard !Task.isCancelled, request.revision == rules.revision, request.clock == clock else { return }
                resolved = reason
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
                clock += 1
            }
    }
}

/// A recap opened over a folded day page goes back to that page.
private struct RecapDayReturn: ViewModifier {
    let day: String?
    let back: () -> Void
    func body(content: Content) -> some View {
        if let day {
            content.navigationBarBackButtonHidden(true)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(action: back) { Label(day, systemImage: "chevron.backward").labelStyle(.titleAndIcon) }
                            .accessibilityLabel("Back to \(day)").accessibilityIdentifier("recap.backToDay")
                    }
                }
        } else { content }
    }
}

private extension View {
    /// Select: the List's own edit mode, so the rows slide over for their check circles.
    func homeSelecting(_ selecting: Bool) -> some View {
        environment(\.editMode, .constant(selecting ? .active : .inactive))
            .animation(.snappy, value: selecting)
    }
    /// HOM3: Home's lists are inset-grouped; unfolded they sit on the sidebar's lifted background, folded on the paper.
    func homeListStyle(lifted: Bool) -> some View {
        listStyle(.insetGrouped)
            // Keep independently sized cards visually separate, including on the folded Duo.
            .listRowSpacing(8)
            .scrollContentBackground(.hidden)
            // The ShapeStyle form reaches under the bars; folded, the paper runs to the top edge.
            .background(Color.recapGroupedBackground.opacity(lifted ? 0 : 1))
            // B10: rows pass under the glass groups at the top and the search field at the bottom with the soft edge
            // (blurred and faded), so text never shows sharp behind glass, also on the lifted sidebar.
            .scrollEdgeEffectStyle(.soft, for: .vertical)
            // The last row rests clear of the bottom search field rather than flush against its glass.
            .modifier(HomeListFootClearance(sidebar: lifted))
    }
}

/// In the unfolded sidebar the bottom-bar search field floats over the list without adding to its safe area.
/// A field-high margin, scaled with the text size, lets the last card scroll clear of it. Folded, the bar is
/// already in the safe area and a small gap is enough.
private struct HomeListFootClearance: ViewModifier {
    let sidebar: Bool
    @ScaledMetric(relativeTo: .body) private var fieldClearance: CGFloat = 64
    func body(content: Content) -> some View {
        content.contentMargins(.bottom, sidebar ? fieldClearance : RecapSpacing.medium, for: .scrollContent)
    }
}

/// PROMAX1: Home's system search item, placed in the bottom bar by `askEntry(search:)` on the Duo (and wherever the
/// bottom bar is free). Where the tab bar runs along the bottom it takes that row, and the navigation-bar drawer is not
/// an option: Home's list is the root of a NavigationStack inside the split view's sidebar column, and on a compact
/// iPhone that drawer never appeared (not even with the placement fixed to it). There `sidebar` shows `ListSearchBar`
/// at the top of the list instead, and this adds nothing.
private struct HomeSystemSearch: ViewModifier {
    let enabled: Bool
    @Binding var text: String
    @Binding var isPresented: Bool
    let submit: () -> Void
    @ViewBuilder func body(content: Content) -> some View {
        if enabled {
            content.searchable(text: $text, isPresented: $isPresented, placement: .toolbar, prompt: "Search recaps")
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .onSubmit(of: .search, submit)
        } else {
            content
        }
    }
}

/// Folded, the day page has its own way back to the list; unfolded the list is beside it.
private struct HomeDayPageReturn: ViewModifier {
    let shown: Bool
    let back: () -> Void
    func body(content: Content) -> some View {
        if shown { content.modifier(DayPageReturnControl(back: back)) } else { content }
    }
}

extension View {
    /// HDR2: Home's header items. On iPhone Duo the system moves toolbar items into the vertical side bar
    /// (folded, and some unfolded columns), but leaves custom views such as the pendant button in the top bar,
    /// which split the header apart. Keeping these items horizontal keeps both groups in the header row beside
    /// the title, as on every other iPhone. Other bars on the screen (Ask, search, Back) keep the system placement.
    @ViewBuilder func headerRowToolbar<Items: ToolbarContent>(@ToolbarContentBuilder _ items: () -> Items) -> some View {
        let content = items()
        if #available(iOS 27.1, *) {
            toolbar { content.axisBehavior(.horizontalOnly) }
        } else {
            toolbar { content }
        }
    }
}

/// SHR1: one Library row on Home for recaps family shared with you. Hidden until something is shared.
private struct SharedWithYouSection: View {
    @ObservedObject var model: RecapSharingModel
    let open: () -> Void
    var body: some View {
        Group {
            if !model.incoming.isEmpty {
                Section {
                    Button(action: open) {
                        HomeLibraryRow(title: "Shared with You", systemImage: "person.2", count: model.incoming.count)
                    }.buttonStyle(.plain)
                        .accessibilityIdentifier("recaps.shared")
                }
            }
        }
        .task { await model.refresh() }
    }
}
