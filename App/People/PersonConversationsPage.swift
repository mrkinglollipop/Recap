import SwiftUI
import os

/// Person profile refinement, change 1: every conversation with one person, newest first, by month ("November · 6"),
/// with a search field for this person's conversations. Reached from "All N" under Recent.
struct PersonConversationsPage: View {
    @ObservedObject var model: PeopleTopicsModel
    let personID: Int64
    let name: String
    @State private var rows: [PeopleTopicsStore.ConversationRow] = []
    @State private var loaded = false
    @State private var failed = false
    @State private var search = ""
    @State private var request = 0
    @Environment(\.controlsAboveTabBar) private var aboveTabBar

    var body: some View {
        let months = PersonConversationMonth.group(rows, search: search)
        List { RecapRows {
            ForEach(months) { month in
                Section {
                    ForEach(month.rows) { ConversationLinkRow(row: $0, inCard: true) }
                } header: {
                    RecapSectionHeader(month.title, count: month.rows.count).textCase(nil)
                }
            }
        } }.recapGroupedList()
        .listStyle(.insetGrouped)
        .overlay {
            if failed && rows.isEmpty {
                ContentUnavailableView {
                    Label("Couldn’t Load Conversations", systemImage: "exclamationmark.triangle")
                } description: { Text("Recap couldn’t read this list. Your conversations and voice tags are still saved.") } actions: {
                    Button("Try Again") { Task { await load() } }
                }
            } else if loaded && !search.isEmpty && months.isEmpty {
                ContentUnavailableView.search(text: search)
            }
        }
        .navigationTitle("Conversations").navigationBarTitleDisplayMode(.inline)
        // The mockup's second title line, "Theo Marsh · 47": whose conversations, and how many in all (not the search's).
        .navigationSubtitle(loaded && !failed ? "\(name) · \(rows.count.formatted())" : name)
        .modifier(PersonConversationsSearch(text: $search, inBottomBar: !aboveTabBar, name: name))
        .askEntry(scope: .person(id: personID), hint: name, search: true)
        .task(id: model.revision) { await load() }
    }

    private func load() async {
        request += 1
        let current = request, store = model.store, id = personID
        let result: Result<[PeopleTopicsStore.ConversationRow], Error>
        do { result = .success(try await RecapSpeakers.background { try store?.conversations(person: id) ?? [] }) }
        catch { result = .failure(error) }
        guard current == request else { return }
        switch result {
        case .success(let value): rows = value; failed = false
        case .failure(let error):
            Self.log.error("person conversations failed: \(String(describing: error), privacy: .public)")
            failed = true
        }
        loaded = true
    }
    private static let log = Logger(subsystem: RecapIdentity.logSubsystem, category: "People")
}

/// The search field in the bottom bar (placed there by `askEntry(search:)`); where the tab bar runs along the bottom
/// it takes that row, so the field sits under the title instead.
private struct PersonConversationsSearch: ViewModifier {
    @Binding var text: String
    let inBottomBar: Bool
    let name: String
    @ViewBuilder func body(content: Content) -> some View {
        if inBottomBar {
            content.searchable(text: $text, placement: .toolbar, prompt: "Search conversations with \(name)")
        } else {
            content.searchable(text: $text, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search conversations with \(name)")
        }
    }
}
