import SwiftUI

/// A routine editor a Routines screen asks a longer-lived view to present.
///
/// Settings is a split view. Folding or unfolding the Duo swaps it between one stack and two columns, and the
/// detail column's views are built again, so a sheet presented from the Routines screen was dismissed and everything
/// typed in it (the routine, its steps, an agent's address and key) was gone. The sheet is presented from the
/// Settings screen itself instead, which stays put, and the editor keeps its state because its sheet never closes.
struct RoutineEditRequest: Identifiable {
    let draft: RoutineDraft
    let store: RecordingRuleStore
    let calendarSource: RuleCalendarSource?
    let locationAuthorization: PlaceRuleAuthorization
    var id: UUID { draft.id }
}

@MainActor final class RoutineEditingHost: ObservableObject {
    @Published var request: RoutineEditRequest?
    func present(_ request: RoutineEditRequest) { self.request = request }
}

private struct RoutineEditingHostKey: EnvironmentKey { static let defaultValue: RoutineEditingHost? = nil }
extension EnvironmentValues {
    /// Set by a screen that outlives a fold or unfold; Routines screens present their editor through it.
    var routineEditingHost: RoutineEditingHost? {
        get { self[RoutineEditingHostKey.self] }
        set { self[RoutineEditingHostKey.self] = newValue }
    }
}

/// The routine editor sheet, for a request from the host or from a Routines screen outside one.
struct RoutineEditSheet: View {
    let request: RoutineEditRequest
    var body: some View {
        RoutineEditor(draft: request.draft, calendarSource: request.calendarSource, onSave: { routine in
            request.store.save(routine)
            if routine.enabled && routine.steps.contains(where: { !$0.watchedPlaces.isEmpty }) { request.locationAuthorization.requestForSavedPlace() }
            if routine.steps.contains(where: \.usesCalendar), let calendarSource = request.calendarSource { Task { _ = await calendarSource.requestAccess() } }
        }, onDelete: request.draft.isNew ? nil : { [store = request.store, id = request.draft.routine.id] in store.deleteRoutine(id) })
    }
}

/// Presents the host's routine editor and hands the host to the screens below.
struct RoutineEditingSheet: ViewModifier {
    @ObservedObject var host: RoutineEditingHost
    func body(content: Content) -> some View {
        content
            .environment(\.routineEditingHost, host)
            .sheet(item: $host.request) { RoutineEditSheet(request: $0) }
    }
}
