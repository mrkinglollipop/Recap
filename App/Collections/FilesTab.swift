import SwiftUI

/// What the Files tab's list needs from the tab itself: the Made by Ask row.
struct FilesLibraryEntry {
    var madeByAskCount: Int?
    var openMadeByAsk: (() -> Void)?
    var resetRequest = 0
}

/// Organize part 1: the Files tab holds folders. Its list starts with Not in a Folder; what Ask made
/// is one row further down and opens the existing files screen, which returns here. Without a database (no folders to
/// show) the tab is Ask's files, as before.
struct FilesTab: View {
    @ObservedObject var model: AskCoordinator
    let sample: Bool
    @Environment(\.collections) private var collections
    @State private var madeByAsk = false
    /// The Files tab's own split-view state: hiding its list must not hide Home's.
    @State private var sidebar = RecapSidebarState()
    @State private var resetRequest = 0
    @ObservedObject private var opening = SiriOpening.shared
    var body: some View {
        Group {
            if collections == nil || madeByAsk {
                AskFilesView(model: model, onBack: collections == nil ? nil : { madeByAsk = false })
            } else {
                RecapsHomeView(sample: sample, sidebarState: $sidebar,
                               library: FilesLibraryEntry(madeByAskCount: model.files.count,
                                                          openMadeByAsk: { madeByAsk = true }, resetRequest: resetRequest))
            }
        }
        .onAppear { model.reload() }
        .task(id: opening.request) { openLink() }
    }
    /// Siri's Open Screen › Files lands on this tab's list. Ask's files screen consumes it itself while it is open.
    private func openLink() {
        guard case .screen(.files) = opening.destination, collections != nil, !madeByAsk else { return }
        resetRequest += 1
        opening.consumed()
    }
}
