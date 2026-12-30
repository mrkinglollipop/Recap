import SwiftUI

/// LOC6: Change Place, from a place on a day's summary. The businesses Apple Maps lists nearby (nearest first), a
/// search, and a name of your own. The choice is the owner's name for the place, so every later stop at the same
/// spot (within 150 m) shows it too.
struct PlaceChoiceSheet: View {
    let stop: PlaceStore.DayStop
    let service: PlacesService?
    @Environment(\.dismiss) private var dismiss
    @State private var nearby: [PlaceBusiness] = []
    @State private var loading = true
    @State private var query = ""
    @State private var found: [PlaceBusiness] = []
    @State private var custom = ""
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List { RecapRows {
                if !query.trimmingCharacters(in: .whitespaces).isEmpty {
                    Section("Results") {
                        if found.isEmpty { Text("No matches nearby.").foregroundStyle(.secondary) }
                        ForEach(found) { business in row(business) }
                    }
                } else {
                    Section {
                        if loading { HStack { ProgressView(); Text("Looking nearby…").foregroundStyle(.secondary) } }
                        else if nearby.isEmpty { Text("Apple Maps lists no businesses here.").foregroundStyle(.secondary) }
                        ForEach(nearby) { business in row(business) }
                    } header: { Text("Nearby") }
                    Section {
                        TextField("Name", text: $custom).submitLabel(.done).onSubmit { choose(custom) }
                            .accessibilityIdentifier("placeChoice.custom")
                    } header: { Text("Your own name") } footer: {
                        Text("Recap uses this name every time you're here. Names come from Apple Maps; only this spot is sent to Apple.")
                    }
                    if stop.name != nil {
                        Section {
                            Button("Use Apple Maps' Name") { choose("") }.accessibilityIdentifier("placeChoice.reset")
                        }
                    }
                }
                if let error { Section { Text(error).font(.footnote).foregroundStyle(.secondary) } }
            } }.recapGroupedList()
            .listStyle(.insetGrouped)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search Apple Maps")
            .task(id: query) {
                let text = query
                guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { found = []; return }
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled else { return }
                let results = await PlaceBusinessLookup.search(text, latitude: stop.latitude, longitude: stop.longitude)
                if text == query { found = results }
            }
            .task {
                let found = await PlaceBusinessLookup.businesses(latitude: stop.latitude, longitude: stop.longitude)
                nearby = found ?? []
                if found == nil { error = "Apple Maps couldn't be reached. Search or type a name instead." }
                loading = false
            }
            .navigationTitle("Change Place")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark", role: .cancel) { dismiss() }.accessibilityIdentifier("placeChoice.cancel") }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", systemImage: "checkmark", role: .confirm) { choose(custom) }
                        .disabled(custom.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private func row(_ business: PlaceBusiness) -> some View {
        Button { choose(business.name) } label: {
            HStack {
                Text(business.name).foregroundStyle(.primary)
                Spacer()
                Text(Self.distance(business.distance)).font(.footnote).foregroundStyle(.secondary).monospacedDigit()
                if business.name == stop.name { Image(systemName: "checkmark").foregroundStyle(.tint) }
            }
        }
        .accessibilityIdentifier("placeChoice.business")
    }

    static func distance(_ meters: Double) -> String {
        Measurement(value: meters.rounded(), unit: UnitLength.meters)
            .formatted(.measurement(width: .abbreviated, usage: .road, numberFormatStyle: .number.precision(.fractionLength(0))))
    }

    private func choose(_ name: String) {
        Task {
            do { try await service?.rename(stop.placeID, to: name); dismiss() }
            catch { self.error = "Couldn't change the place: \(error.localizedDescription)" }
        }
    }
}
