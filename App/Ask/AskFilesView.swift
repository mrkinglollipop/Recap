import SwiftUI
import QuickLook

/// Group on creation time in the owner's calendar; a rename never moves a file into Today.
enum AskFileSections {
    struct Group: Identifiable {
        let title: String
        let files: [AskStore.MadeItem]
        var id: String { title }
    }
    static func groups(_ files: [AskStore.MadeItem], now: Date = Date(), calendar: Calendar = .current) -> [Group] {
        let sorted = files.sorted { ($0.createdAt, $0.id) > ($1.createdAt, $1.id) }
        let today = sorted.filter { calendar.isDate(Date(timeIntervalSince1970: Double($0.createdAt) / 1000), inSameDayAs: now) }
        let earlier = sorted.filter { !calendar.isDate(Date(timeIntervalSince1970: Double($0.createdAt) / 1000), inSameDayAs: now) }
        return [Group(title: "Today", files: today), Group(title: "Earlier", files: earlier)].filter { !$0.files.isEmpty }
    }
    static func source(_ file: AskStore.MadeItem) -> AskStore.Source? { file.sources.first { $0.conversationID != nil } }
    static func sourceTitle(_ source: AskStore.Source) -> String {
        let title = source.conversationTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return title.isEmpty ? "Conversation" : title
    }
}

struct AskFilesView: View {
    @ObservedObject var model: AskCoordinator
    @State private var selection: String?
    @State private var compactColumn: NavigationSplitViewColumn = .sidebar
    @State private var search: String
    @ObservedObject private var opening = SiriOpening.shared
    /// Organize part 1: opened from the Files tab's Made by Ask row, this returns to that list.
    private let onBack: (() -> Void)?

    init(model: AskCoordinator, initialSelection: String? = nil, initialSearch: String = "", onBack: (() -> Void)? = nil) {
        self.model = model
        self.onBack = onBack
        _selection = State(initialValue: initialSelection)
        _compactColumn = State(initialValue: initialSelection == nil ? .sidebar : .detail)
        _search = State(initialValue: initialSearch)
    }

    private var files: [AskStore.MadeItem] {
        model.files.filter { search.isEmpty || $0.title.localizedCaseInsensitiveContains(search) }
    }

    /// Siri's Open Screen: back to the file list, away from any open file.
    private func openLink() {
        guard case .screen(.files) = opening.destination else { return }
        selection = nil; compactColumn = .sidebar; search = ""
        opening.consumed()
    }

    var body: some View {
        ToggleOnlySplitView(preferredCompactColumn: $compactColumn) {
            List { RecapRows {
                ForEach(AskFileSections.groups(files)) { group in
                    Section(group.title) {
                        ForEach(group.files, id: \.uid) { file in
                            AskFileCard(file: file, select: { selection = file.uid; compactColumn = .detail }, model: model)
                                .listRowBackground(selection == file.uid ? Color.accentColor.opacity(0.12) : Color(uiColor: .recapGroupedCard))
                        }
                    }
                }
            } }.recapGroupedList().listStyle(.insetGrouped)
                .overlay {
                    if !search.isEmpty, files.isEmpty {
                        SearchEmptyState(query: search)
                    } else if model.files.isEmpty {
                        ContentUnavailableView("No Files Yet", systemImage: "folder", description: Text("Charts, sheets and documents you ask for appear here."))
                    }
                }
                .navigationTitle(onBack == nil ? "Files" : "Made by Ask").navigationBarTitleDisplayMode(.large).askEntry()
                .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search files")
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .toolbar {
                    if let onBack {
                        ToolbarItem(placement: .topBarLeading) {
                            Button(action: onBack) { Label("Files", systemImage: "chevron.backward") }
                                .labelStyle(.titleAndIcon).accessibilityLabel("Files").accessibilityIdentifier("files.back")
                        }
                    }
                }
        } detail: {
            NavigationStack {
                if let file = model.files.first(where: { $0.uid == selection }) {
                    AskFileDetail(file: file, model: model).id(file.uid)
                } else {
                    ContentUnavailableView("Select a File", systemImage: "folder", description: Text("Choose a file to preview it.")).background(Color.recapBackground)
                }
            }
        }
            .onAppear { model.reload() }
            .task(id: opening.request) { openLink() }
            .onChange(of: opening.request) { _, _ in openLink() }
            .onChange(of: model.files) { _, files in
                if let selection, !files.contains(where: { $0.uid == selection }) {
                    self.selection = nil; compactColumn = .sidebar
                }
            }
    }
}

/// The same generated file as the existing Quick Look sheet, hosted beside the list when unfolded.
struct AskFileDetail: View {
    let file: AskStore.MadeItem
    @ObservedObject var model: AskCoordinator
    @State private var url: URL?
    @State private var failed = false
    var body: some View {
        VStack(alignment: .leading, spacing: RecapSpacing.medium) {
            Text(AskFileCard.kindLabel(file, pages: nil)).font(.footnote).foregroundStyle(.recapQuiet).padding(.horizontal, RecapSpacing.large)
            Text(file.title).font(.title2.bold()).padding(.horizontal, RecapSpacing.large)
            if file.kind == .diagram { AskDiagramPreview(file: file, model: model) }
            else if let url { InlineFilePreview(url: url) }
            else if failed {
                ContentUnavailableView {
                    Label("Preview Unavailable", systemImage: "doc")
                } description: { Text("The original file is kept.") } actions: {
                    Button("Open File") { model.openFile(file) }
                }
            } else { ProgressView("Preparing Preview").frame(maxWidth: .infinity, maxHeight: .infinity) }
            if let source = AskFileSections.source(file) {
                NavigationLink { AskFileSourceView(source: source, model: model) } label: {
                    Text("From \(AskFileSections.sourceTitle(source))").font(.subheadline)
                        .frame(minHeight: 44, alignment: .leading)
                }.padding(.horizontal, RecapSpacing.large)
            }
        }.navigationBarTitleDisplayMode(.inline).askEntry()
            .task(id: file.uid + "-" + file.title) {
                guard file.kind != .diagram else { return }
                url = nil; failed = false
                guard let files = model.madeFiles, let format = MadeFormat.formats(for: file.kind).first else { failed = true; return }
                do { url = try await files.file(uid: file.uid, format: format) }
                catch { failed = true }
            }
    }
}

private struct InlineFilePreview: UIViewControllerRepresentable {
    let url: URL
    func makeCoordinator() -> Coordinator { Coordinator(url: url) }
    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }
    func updateUIViewController(_ controller: QLPreviewController, context: Context) {
        guard context.coordinator.url != url else { return }
        context.coordinator.url = url; controller.reloadData()
    }
    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        var url: URL
        init(url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem { url as NSURL }
    }
}

struct AskFileSourceView: View {
    let source: AskStore.Source
    @ObservedObject var model: AskCoordinator
    @State private var conversation: RecapConversation?
    @State private var loaded = false
    var body: some View {
        Group {
            if let conversation {
                RecapView(conversation: conversation, playback: TranscriptsModel.shared.playback)
            } else if loaded {
                ContentUnavailableView("Conversation unavailable", systemImage: "waveform").background(Color.recapBackground)
            } else { ProgressView() }
        }.environment(\.askCoordinator, model)
            .task {
                let card = try? await model.sourceConversation(source)
                guard !Task.isCancelled else { return }
                conversation = card; loaded = true
            }
    }
}
