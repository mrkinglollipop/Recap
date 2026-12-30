import SwiftUI
import CoreLocation

/// Settings › Sources › Places (MAP1 screen 6; moved from Privacy in the Settings redo, part 2): the one switch that
/// turns on places, with its binding unchanged, and a link to the places Recap knows.
struct RememberPlacesSection: View {
    private let source: BoundaryPlaceSource?
    private let service: PlacesService?
    @ObservedObject private var authorization = PlaceRuleAuthorization.shared
    @State private var enabled: Bool
    @State private var count: Int?

    init(source: BoundaryPlaceSource? = CaptureRuntime.shared.boundaryPlaces, service: PlacesService? = .shared) {
        self.source = source; self.service = service
        _enabled = State(initialValue: BoundaryPlaceSource.optedInSince() != nil)
    }

    var body: some View {
        Group {
            Toggle(isOn: Binding(get: { enabled }, set: { value in
                enabled = value
                source?.setEnabledByOwner(value)
            })) { SourceSwitchLabel("Remember Places", systemImage: "mappin.and.ellipse", blocked: false) }
                .disabled(source == nil)
                .accessibilityIdentifier("places.remember")
            if enabled, authorization.state.status != .authorizedAlways {
                Text("Allow Always location for Recap in Settings so it can remember places while it's closed.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            NavigationLink { PlacesSettingsScreen(service: service) } label: {
                LabeledContent("Your Places") {
                    if let count { Text(count, format: .number) }
                }
            }.accessibilityIdentifier("privacy.places")
        }
        .task { await load() }
        .onReceive(NotificationCenter.default.publisher(for: PlaceStore.didChange)) { _ in Task { await load() } }
        // LOC3: Remember places can turn itself on when iOS starts allowing Always; show it.
        .onReceive(authorization.$state) { _ in
            DispatchQueue.main.async { enabled = BoundaryPlaceSource.optedInSince() != nil }
        }
    }

    private func load() async {
        let saved = await service?.saved() ?? []
        count = saved.count
    }
}

/// Sources › Places › Your Places: the places Recap knows, and Forget All Places.
struct PlacesSettingsScreen: View {
    private let service: PlacesService?
    @State private var places: [PlaceStore.Saved] = []
    @State private var confirmForget = false
    @State private var error: String?

    init(service: PlacesService? = .shared) { self.service = service }

    var body: some View {
        List { RecapRows {
            if places.isEmpty {
                ContentUnavailableView("No Places Yet", systemImage: "mappin.and.ellipse")
                    .listRowBackground(Color.clear)
            } else {
                Section {
                    ForEach(places) { place in
                        NavigationLink {
                            PlaceEditScreen(place: place, service: service) { Task { await load() } }
                        } label: {
                            SettingsDataRow(place.name ?? "Unnamed place", value: place.ownerNamed ? "Named" : visits(place.visits))
                        }
                    }
                } footer: {
                    Text("Rename a place to call it what you call it. Delete one to forget it.")
                }
                Section {
                    Button("Forget All Places", role: .destructive) { confirmForget = true }
                        .accessibilityIdentifier("places.forgetAll")
                }
            }
            if let error { Section { Text(error).font(.footnote).foregroundStyle(.secondary) } }
        } }.recapGroupedList().listStyle(.insetGrouped).environment(\.defaultMinListRowHeight, 52)
            .navigationTitle("Your Places")
            .task { await load() }
            .onReceive(NotificationCenter.default.publisher(for: PlaceStore.didChange)) { _ in Task { await load() } }
            .confirmationDialog("Forget all places?", isPresented: $confirmForget, titleVisibility: .visible) {
                Button("Forget All Places", role: .destructive) {
                    Task {
                        do { try await service?.forgetAll(); error = nil } catch { self.error = "Couldn't forget places: \(error.localizedDescription)" }
                        await load()
                    }
                }
            } message: {
                Text("Every place, and where each conversation happened, is deleted from this iPhone. Your recaps stay.")
            }
    }

    private func load() async { places = await service?.saved() ?? [] }
    private func visits(_ count: Int) -> String { count == 1 ? "1 visit" : "\(count) visits" }
}

/// Rename one place, or delete it.
private struct PlaceEditScreen: View {
    let place: PlaceStore.Saved
    let service: PlacesService?
    let changed: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var confirmDelete = false
    @State private var error: String?

    init(place: PlaceStore.Saved, service: PlacesService?, changed: @escaping () -> Void) {
        self.place = place; self.service = service; self.changed = changed
        _name = State(initialValue: place.ownerNamed ? (place.name ?? "") : "")
    }

    var body: some View {
        List { RecapRows {
            Section {
                TextField(place.ownerNamed ? "Name" : (place.name ?? "Name"), text: $name)
                    .submitLabel(.done).onSubmit(save)
                    .accessibilityIdentifier("places.name")
            } footer: { Text("Leave it empty to use the name from Apple Maps.") }
            if let latitude = place.latitude, let longitude = place.longitude {
                PlaceTemplateSection(name: place.name ?? "Place", latitude: latitude, longitude: longitude)
            }
            Section {
                Button("Delete Place", role: .destructive) { confirmDelete = true }
            }
            if let error { Section { Text(error).font(.footnote).foregroundStyle(.secondary) } }
        } }.recapGroupedList().listStyle(.insetGrouped)
            .navigationTitle(place.name ?? "Place")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Save", systemImage: "checkmark", role: .confirm, action: save) } }
            .confirmationDialog("Delete this place?", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Delete Place", role: .destructive) {
                    Task {
                        do { try await service?.delete(place.id); changed(); dismiss() }
                        catch { self.error = "Couldn't delete: \(error.localizedDescription)" }
                    }
                }
            } message: { Text("Recap forgets this place and its visits. Your recaps stay.") }
    }

    private func save() {
        Task {
            do { try await service?.rename(place.id, to: name); changed(); dismiss() }
            catch { self.error = "Couldn't rename: \(error.localizedDescription)" }
        }
    }
}

/// Small additions F: "Conversations Here › Recap Template" on a place's page. It reads and writes the Place rule
/// Rules shows (`PlaceTemplateRule`), so the rule list stays the one source of truth.
private struct PlaceTemplateSection: View {
    let name: String
    let latitude: Double
    let longitude: Double
    @ObservedObject private var rules: RecordingRuleStore = .shared
    @ObservedObject private var locationAuthorization: PlaceRuleAuthorization = .shared
    @StateObject private var templates = RecapTemplatesModel()

    init(name: String, latitude: Double, longitude: Double) {
        self.name = name; self.latitude = latitude; self.longitude = longitude
    }

    var body: some View {
        Section {
            switch PlaceTemplateRule.state(rules.rules, latitude: latitude, longitude: longitude) {
            case .several(let count):
                // More than one rule sets a template here; the order in Rules decides, so edit them there.
                NavigationLink { RecordingRulesView(store: rules) } label: {
                    LabeledContent("Recap Template") { Text("\(count) rules") }
                }
                .accessibilityIdentifier("places.recapTemplate")
                .accessibilityHint("Opens Routines")
            case .disabled(_, let uid):
                NavigationLink { RecordingRulesView(store: rules) } label: {
                    LabeledContent("Recap Template") { Text("\(templateName(uid)) · Off") }
                }
                .accessibilityIdentifier("places.recapTemplate")
                .accessibilityHint("This routine is off. Opens Routines")
            default:
                NavigationLink {
                    RuleRecapTemplatePicker(selected: selection, model: templates, ruleTitle: name)
                } label: {
                    LabeledContent("Recap Template") { Text(chosenName) }
                }
                .accessibilityIdentifier("places.recapTemplate")
            }
        } header: { Text("Conversations Here") } footer: {
            Text(footerText)
        }
        .onAppear { templates.load() }
    }

    private var chosen: String {
        if case .one(_, let uid) = PlaceTemplateRule.state(rules.rules, latitude: latitude, longitude: longitude) { return uid }
        return ""
    }
    private var chosenName: String {
        templateName(chosen)
    }
    private var footerText: String {
        if case .disabled = PlaceTemplateRule.state(rules.rules, latitude: latitude, longitude: longitude) {
            return "This template rule is off. Turn it on in Routines to use it for conversations here."
        }
        return "Conversations that start here are written with this template. Saved in Routines."
    }
    private func templateName(_ uid: String) -> String {
        templates.templates.first { $0.role == nil && $0.uid == uid }?.name ?? "Use Conversation Default"
    }
    private var selection: Binding<String> {
        Binding(get: { chosen }, set: { uid in
            switch PlaceTemplateRule.choose(uid, in: rules.rules, name: name, latitude: latitude, longitude: longitude) {
            case .save(let rule):
                rules.save(rule)
                // As Rules does: a place rule needs Always location to know you arrived.
                if rule.enabled && !rule.watchedPlaces.isEmpty { locationAuthorization.requestForSavedPlace() }
            case .delete(let id): rules.delete(id)
            case .nothing: break
            }
        })
    }
}
