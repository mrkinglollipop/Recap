import SwiftUI

/// LIVE1: every model chooser is one native list. Rows above the models (Default, Same as Recaps) come from `top`;
/// then Favorites, then each vendor's models available to the owner's key, built-in models first.
/// Swipe or hold a model to favorite it; pull down or tap Refresh to fetch each vendor's list again (a free list
/// call, never a model run). The list also refreshes itself once a day when opened. A model with no known price
/// says so, and choosing one asks once.
struct AIModelList<Top: View>: View {
    @ObservedObject var claude: ClaudeSettings
    let vendors: [ProcessingProvider]
    let selected: (String) -> Bool
    let detail: (String) -> String
    let choose: (String) -> Void
    var footer: String?
    @ViewBuilder var top: () -> Top
    // Key-scoped (AccountText): a write to any other setting does not re-render this list.
    @AccountText(ModelCatalog.favoritesKey) private var favoritesText = ""
    /// Models with no known price that the owner already confirmed, comma-separated.
    @AccountText("processing.unpricedOK") private var unpricedText = ""
    @State private var search = ""
    @State private var unpriced: String?

    var body: some View {
        let favorites = ModelCatalog.parse(favoritesText)
        let offered = vendors.flatMap { AIModels.models($0, defaults: claude.defaults) }
        let shownFavorites = favorites.filter { offered.contains($0) && matches($0) }
        List { RecapRows {
            if search.isEmpty { top() }
            if !shownFavorites.isEmpty {
                Section { ForEach(shownFavorites, id: \.self) { row($0, favorite: true) } } header: { Text("Favorites").textCase(nil) }
            }
            ForEach(vendors, id: \.self) { vendor in
                let ids = AIModels.models(vendor, defaults: claude.defaults).filter(matches)
                if !ids.isEmpty {
                    Section {
                        ForEach(ids, id: \.self) { row($0, favorite: favorites.contains($0)) }
                    } header: { Text(AIModels.name(vendor)).textCase(nil) } footer: {
                        if vendor == vendors.last { footerText }
                    }
                }
            }
        } }.recapGroupedList()
        .listStyle(.insetGrouped)
        .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "Search Models")
        .refreshable { await claude.refreshModels() }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if claude.refreshingModels { ProgressView() } else {
                    Button("Refresh", systemImage: "arrow.clockwise") { Task { await claude.refreshModels() } }
                        .accessibilityIdentifier("ai.models.refresh")
                }
            }
        }
        .task { await claude.refreshModels(olderThan: 86_400) }
        .alert("Price Not Known", isPresented: Binding(get: { unpriced != nil }, set: { if !$0 { unpriced = nil } }), presenting: unpriced) { id in
            Button("Use \(AIModels.title(model: id))") {
                unpricedText = ModelCatalog.joined(ModelCatalog.parse(unpricedText) + [id])
                choose(id)
            }
            Button("Cancel", role: .cancel) {}
        } message: { id in
            Text("Recap doesn’t know what \(AIModels.title(model: id)) costs, so Spending can only estimate it.")
        }
    }

    private var footerText: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let footer { Text(footer) }
            if let message = claude.modelsMessage { Text(message) }
            else if let updated = claude.modelsUpdated { Text("Updated \(updated.formatted(.relative(presentation: .named))).") }
        }
    }

    private func matches(_ id: String) -> Bool {
        search.isEmpty || AIModels.title(model: id).localizedCaseInsensitiveContains(search) || id.localizedCaseInsensitiveContains(search)
    }

    private func pick(_ id: String) {
        if AIModels.price(model: id) == nil && !ModelCatalog.parse(unpricedText).contains(id) { unpriced = id } else { choose(id) }
    }

    private func row(_ id: String, favorite: Bool) -> some View {
        AIModelChoiceRow(title: AIModels.title(model: id), detail: detail(id), selected: selected(id)) { pick(id) }
            .swipeActions(edge: .leading) {
                Button(favorite ? "Unfavorite" : "Favorite", systemImage: favorite ? "star.slash" : "star") { toggle(id) }.tint(.yellow)
            }
            .contextMenu {
                Button(favorite ? "Remove from Favorites" : "Add to Favorites", systemImage: favorite ? "star.slash" : "star") { toggle(id) }
            }
    }
    private func toggle(_ id: String) { favoritesText = ModelCatalog.toggled(id, in: favoritesText) }
}
