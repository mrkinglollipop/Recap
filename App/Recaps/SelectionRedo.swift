import SwiftUI

/// Redo the selected recaps with the chosen model: today and yesterday, or individual conversations across days.
/// The wand already on screen takes the selection. Unfolded with a recap open it is that recap's wand; with
/// none open (folded, or the day page beside the list) it sits where a recap's wand does, top trailing.
struct SelectionRedo {
    /// Checked conversations that can be redone.
    let count: Int
    /// A redo or library Improve is already running, so nothing new can start.
    let busy: Bool
    let select: (String) -> Void
}

/// The wand while selecting: "Redo N Recaps With" over the same models as a recap's Rewrite With (Improve With
/// first, then the owner's favorites). Picking one asks once with the count and cost (`SelectionRedoAsk`).
struct SelectionRedoWand: View {
    let redo: SelectionRedo

    static func models() -> [String] {
        let defaults = ProviderSettings.shared.defaults
        let usable = AIModels.usable(defaults: defaults, keys: ProviderSettings.shared.keys)
        return AIModels.wand(usable, improve: AIPreferences.model(defaults), defaults: defaults)
    }

    var body: some View {
        let defaults = ProviderSettings.shared.defaults
        let improve = AIPreferences.model(defaults)
        // Audit P4/F5: the default and the three used last, the rest under More Models.
        let split = ModelCatalog.shortMenu(Self.models(), keep: improve, recent: ModelCatalog.recent(defaults))
        Menu {
            Section {
                ForEach(split.top, id: \.self) { (model: String) in modelButton(model, improve: improve) }
                if !split.more.isEmpty {
                    Menu("More Models") {
                        ForEach(split.more, id: \.self) { (model: String) in modelButton(model, improve: improve) }
                    }
                }
            } header: {
                Text("Redo \(redo.count) \(redo.count == 1 ? "Recap" : "Recaps") With")
            }
        } label: {
            Label("Redo Selected Recaps", systemImage: "wand.and.stars")
                .accessibilityIdentifier("recaps.selection.redo")
        }
        .menuOrder(.fixed)
        .disabled(redo.count == 0 || redo.busy || ProviderSettings.shared.onDeviceOnly)
    }

    private func modelButton(_ model: String, improve: String) -> some View {
        Button {
            ModelCatalog.noteUse(model, ProviderSettings.shared.defaults)
            redo.select(model)
        } label: {
            Text(AIModels.title(model: model))
            if model == improve { Text("Improve Model · Default") }
        }
    }
}

/// The one confirm before a selection redo: how many recaps, on which model, and about what it costs. The plan is
/// made by Improve itself (scope `.conversations`, forced like the wand's Rewrite With), so the count and estimate
/// are the ones it will queue; each recap is written once, and the one it replaces goes into Versions.
@MainActor struct SelectionRedoAsk: Identifiable {
    let id = UUID()
    let model: String
    let spending: SpendingModel

    init(ids: [Int64], model: String) {
        let provider = ProviderSettings.shared
        self.model = model
        spending = SpendingModel(settings: provider, defaults: provider.defaults,
                                 improveScope: .conversations(ids), forceImprove: true, pickedModel: model)
        spending.refresh()
    }

    var count: Int { spending.plan?.extractCount ?? 0 }
    var title: String {
        "Redo \(count) \(count == 1 ? "recap" : "recaps") with \(AIModels.title(model: model))?"
    }
    var message: String {
        let cost = spending.plan?.estimateMicroUSD.map { "About \(SpendOverview.dollars($0))." } ?? "Cost not known yet."
        return cost + " Old versions stay in Versions."
    }
    /// Queues the redo; nothing is held by the spending limit, as with the wand.
    func start() { spending.beginImprove() }
}

/// The system prompt for `SelectionRedoAsk`, kept out of Home's body so it stays quick to type-check.
struct SelectionRedoConfirm: ViewModifier {
    @Binding var ask: SelectionRedoAsk?
    let started: () -> Void

    func body(content: Content) -> some View {
        content.alert(ask?.title ?? "", isPresented: Binding(get: { ask != nil }, set: { if !$0 { ask = nil } }), presenting: ask) { (shown: SelectionRedoAsk) in
            Button("Cancel", role: .cancel) {}
            Button("Redo") { shown.start(); started() }
                .keyboardShortcut(.defaultAction)
                .disabled(shown.count == 0)
                .accessibilityIdentifier("recaps.selection.redo.confirm")
        } message: { (shown: SelectionRedoAsk) in
            Text(shown.count == 0 ? "These are still being written." : shown.message)
        }
    }
}
