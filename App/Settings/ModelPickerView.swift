import SwiftUI

/// Shared by both pickers. Only model identifiers are saved, with the account's settings.
@MainActor final class ModelFavorites: ObservableObject {
    static let shared = ModelFavorites()
    @Published private(set) var ids: Set<String>
    private let defaults: AccountSettings
    private let key = "ask.favoriteModels"
    init(defaults: AccountSettings = .standard) {
        self.defaults = defaults
        ids = Set(defaults.object(forKey: key) as? [String] ?? [])
    }
    func reloadLocalPreferences() { ids = Set(defaults.object(forKey: key) as? [String] ?? []) }
    func toggle(_ id: String) {
        if !ids.insert(id).inserted { ids.remove(id) }
        defaults.set(ids.sorted(), forKey: key)
    }
}

extension ProviderModel {
    var maker: String { String(id.split(separator: "/").first ?? Substring(id)) }
    var pickerDetails: String {
        var parts = [maker]
        func perMillion(_ value: String?) -> String? {
            guard let value, let decimal = Decimal(string: value, locale: Locale(identifier: "en_US_POSIX")), decimal >= 0 else { return nil }
            return (decimal * 1_000_000).formatted(.currency(code: "USD").precision(.fractionLength(0...6)))
        }
        let rates = [perMillion(price.prompt).map { "\($0) in" },
                     perMillion(price.completion).map { "\($0) out" }].compactMap { $0 }
        if !rates.isEmpty { parts.append(rates.joined(separator: " · ") + " / 1M tokens") }
        if let contextLength { parts.append("\(contextLength.formatted()) token context") }
        return parts.joined(separator: " · ")
    }
    func matchesPickerSearch(_ query: String) -> Bool {
        let terms = query.split(whereSeparator: \.isWhitespace)
        return terms.allSatisfy { term in
            [name, id, maker].contains { $0.localizedStandardContains(String(term)) }
        }
    }
}

struct ModelPickerSections {
    let favorites: [ProviderModel]
    let others: [ProviderModel]
    init(models: [ProviderModel], favorites: Set<String>, query: String) {
        let matching = models.filter { $0.matchesPickerSearch(query) }.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
        self.favorites = matching.filter { favorites.contains($0.id) }
        others = matching.filter { !favorites.contains($0.id) }
    }
}

struct ModelPickerLink: View {
    var settingsPage: SettingsPage? = nil
    let title: String
    let current: String
    let snapshot: ProviderModel?
    let models: [ProviderModel]
    let loading: Bool
    let message: String?
    let onDeviceOnly: Bool
    let load: () async -> Void
    let select: (String) -> Void
    var body: some View {
        if let settingsPage {
            SettingsPageLink(settingsPage) { destination } label: { label }
        } else { NavigationLink { destination } label: { label } }
    }
    private var destination: some View {
        ModelPickerView(title: title, current: current, models: models, loading: loading,
            message: message, onDeviceOnly: onDeviceOnly, load: load, select: select)
    }
    private var label: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
            Text(models.first { $0.id == current }?.name ?? snapshot?.name ?? current)
                .foregroundStyle(.secondary)
        }
    }
}

struct ModelPickerView: View {
    let title: String
    let current: String
    let models: [ProviderModel]
    let loading: Bool
    let message: String?
    let onDeviceOnly: Bool
    let load: () async -> Void
    let select: (String) -> Void
    @ObservedObject var favorites: ModelFavorites = .shared
    @State var query = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let sections = ModelPickerSections(models: models, favorites: favorites.ids, query: query)
        List { RecapRows {
            if !sections.favorites.isEmpty {
                Section("Favorites") { rows(sections.favorites) }
            }
            if !sections.others.isEmpty {
                Section("Models") { rows(sections.others) }
            }
            if onDeviceOnly {
                Text("Turn off On-device only to load cloud models.").foregroundStyle(.secondary)
            } else if loading {
                ProgressView("Loading models…")
            } else if let message {
                Text(message).foregroundStyle(.secondary)
            } else if sections.favorites.isEmpty && sections.others.isEmpty {
                Text(query.isEmpty ? "No models available." : "No matches. Try another search.")
                    .foregroundStyle(.secondary)
            }
        } }.recapGroupedList()
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search models")
        .task { if !onDeviceOnly { await load() } }
    }

    private func rows(_ models: [ProviderModel]) -> some View {
        ForEach(models) { model in
            ZStack(alignment: .topTrailing) {
                Button {
                    select(model.id)
                    dismiss()
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(model.name).foregroundStyle(.primary)
                            if model.id == current {
                                Image(systemName: "checkmark").accessibilityHidden(true)
                            }
                        }.padding(.trailing, 52)
                        Text(model.pickerDetails).font(.footnote).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .contentShape(Rectangle())
                    .frame(minHeight: 44)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(model.id == current ? .isSelected : [])
                .accessibilityValue(model.id == current ? "Current model" : "")
                Button { favorites.toggle(model.id) } label: {
                    Image(systemName: favorites.ids.contains(model.id) ? "star.fill" : "star")
                        .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("\(favorites.ids.contains(model.id) ? "Unfavorite" : "Favorite") \(model.name)")
            }
            .swipeActions {
                Button(favorites.ids.contains(model.id) ? "Unfavorite" : "Favorite", systemImage: "star") {
                    favorites.toggle(model.id)
                }.tint(.orange)
            }
        }
    }
}
