import SwiftUI
import QuickLook
import GRDB

struct AskRoot: View {
    let sample: Bool
    @Binding private var recapSidebar: RecapSidebarState
    @StateObject private var model: AskCoordinator
    @StateObject private var edits: PeopleTopicsModel
    init(sample: Bool, recapSidebar: Binding<RecapSidebarState>) {
        self.sample = sample
        _recapSidebar = recapSidebar
        #if DEBUG
        let coordinator = AskPreview.makeIfRequested() ?? AskCoordinator.live()
        if AskPreview.showsMergeCaptureSheet {
            _selectedTab = State(initialValue: 1)
        }
        #else
        let coordinator = AskCoordinator.live()
        #endif
        _model = StateObject(wrappedValue: coordinator)
        _edits = StateObject(wrappedValue: PeopleTopicsModel(database: coordinator.database))
        // Every recap presentation is below AskRoot: Home/Today, Files, People, search,
        // Ask sheets, and both columns of the Duo layout. Build this environment value
        // synchronously with the coordinator so a recap can never render one frame with
        // the organization actions missing while an on-appearance task catches up.
        _collections = State(initialValue: Self.makeCollectionsModel(database: coordinator.database))
    }
    @State private var collections: CollectionsModel?
    @State private var selectedTab = 0
    @State private var tabBarAlongBottom = false
    @Environment(\.horizontalSizeClass) private var sizeClass
    @ObservedObject private var opening = SiriOpening.shared
    @ObservedObject private var homeTabReselect = HomeTabReselect.shared
    private func selectLinkTab() {
        if opening.request > 0 { selectedTab = opening.tab }
    }
    var body: some View {
        TabView(selection: Binding(get: { selectedTab }, set: selectTab)) {
            Tab("Recaps", systemImage: "waveform", value: 0) { RecapsHomeView(sample: sample, sidebarState: $recapSidebar) }
            Tab("People", systemImage: "person.2", value: 1) { PeopleView(model: edits, ask: model) }
            Tab("Topics", systemImage: "tag", value: 2) { TopicsView(model: edits, ask: model) }
            // Organize part 1: folders live here, with Not in a Folder first; Ask's files are one row further down.
            Tab("Files", systemImage: "folder", value: 3) {
                FilesTab(model: model, sample: sample)
            }
        }.onAppear { selectLinkTab() }
            .onChange(of: opening.request) { _, _ in selectLinkTab() }
            // PROMAX1: on a regular iPhone the tab bar takes the bottom toolbar's row, so Search and Ask move clear of it.
            .background(TabBarPlacementReader(runsAlongBottom: $tabBarAlongBottom))
            .environment(\.controlsAboveTabBar, tabBarAlongBottom && sizeClass == .compact)
            .environment(\.askCoordinator, model)
            .task {
                await collections?.observe()
            }
            .modifier(SiriQuestionDelivery(model: model, inbox: .shared))
            .sheet(isPresented: Binding(get: { model.presented && model.presenter == nil }, set: { model.presented = $0 })) { AskSheet(model: model) }
            .quickLookPreview(Binding(get: { model.presented ? nil : model.preview }, set: { model.preview = $0 }))
            .sheet(item: Binding(get: { model.presented ? nil : model.sourcePreview }, set: { model.sourcePreview = $0 })) { AskSourceView(source: $0) }
            // Outside the sheets above: a sheet's content inherits only the environment set outside its own modifier,
            // so a recap opened from the Ask sheet ("Open recap") had no Folder, Topic or colour tags in its ⋯ menu.
            .environment(\.peopleTopics, edits)
            .environment(\.collections, collections)
            .onReceive(NotificationCenter.default.publisher(for: AskCoordinator.peopleTopicsChanged)) { _ in edits.reload() }
            .onReceive(NotificationCenter.default.publisher(for: ProviderSettings.didChange)) { notification in
                if notification.userInfo?["change"] as? String == "onDeviceOnly" { model.cancel() }
            }
            #if DEBUG
            .preferredColorScheme(AskPreview.mergeCaptureColorScheme)
            .task { await AskPreview.startIfRequested(model) }
            #endif
    }
    private func selectTab(_ tab: Int) {
        if tab == 0, selectedTab == 0 { homeTabReselect.send() }
        else if tab == 1, selectedTab == 1 { PeopleTabReselect.shared.send() }
        else { selectedTab = tab }
    }

    static func makeCollectionsModel(database: RecapDatabase?) -> CollectionsModel? {
        database.map { CollectionsModel(database: $0) }
    }
}
