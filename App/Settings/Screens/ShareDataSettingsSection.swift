import SwiftUI

/// EXP1: the copy being prepared or shared. Owned by the screen, not the section: SwiftUI attaches a `Section`'s
/// modifiers to each of its rows, so a sheet hung on the section belonged to the transient "Preparing copy…" row
/// and was dismissed (and its file deleted) the moment that row went away, just as the copy was ready.
@MainActor final class ShareDataExportModel: ObservableObject {
    /// Cleanup is deliberately nonisolated so `deinit` can release files even though Swift 6
    /// does not allow a main-actor-isolated deinitializer to read the model's properties.
    private final class Cleanup: @unchecked Sendable {
        var work: Task<Void, Never>?
        var retained: SupportDataExport?

        func run() {
            work?.cancel()
            retained?.remove()
        }
    }

    @Published private(set) var preparing = false
    @Published var presented: SupportDataExport?
    @Published var failure: String?
    /// Kept on disk until the share sheet is gone (shared, cancelled or swiped away), then deleted.
    @Published private(set) var retained: SupportDataExport?
    private let cleanup = Cleanup()
    private let make: @Sendable () throws -> SupportDataExport

    init() { make = { try ShareDataExportModel.makeLive() } }

    init(make: @escaping @Sendable () throws -> SupportDataExport) { self.make = make }

    var busy: Bool { preparing || retained != nil }

    func start() {
        guard !busy else { return }
        preparing = true
        let make = make
        cleanup.work = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                do {
                    return Result<SupportDataExport, Error>.success(try make())
                } catch {
                    return Result<SupportDataExport, Error>.failure(error)
                }
            }.value
            guard let self, !Task.isCancelled else {
                if case .success(let copy) = result { copy.remove() }
                return
            }
            self.finishPreparing(result)
        }
    }

    /// The sheet's onDismiss: the copy is deleted once the share completes or is cancelled.
    func finishSharing() {
        presented = nil
        retained?.remove()
        retained = nil
        cleanup.retained = nil
    }

    private func finishPreparing(_ result: Result<SupportDataExport, Error>) {
        cleanup.work = nil
        // One update: the file exists before the sheet is asked for, and the progress row goes in the same pass.
        switch result {
        case .success(let copy):
            retained = copy
            cleanup.retained = copy
            presented = copy
        case .failure(let error):
            failure = error.localizedDescription
        }
        preparing = false
    }

    nonisolated static func makeLive() throws -> SupportDataExport {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-RecapSupportExportFixture") {
            return try SupportDataExport.create(database: RecapDatabase(path: ":memory:"))
        }
        #endif
        return try SupportDataExport.create(database: RecapStorage.shared.get().database)
    }

    deinit {
        // Settings closed mid-export or mid-share: nothing is left behind in the temporary folder.
        cleanup.run()
    }
}

/// The rows only. Their screen hosts the sheet and alert with `ShareDataExportPresentation`, on the list itself.
/// The system sheet receives a file URL so AirDrop and Save to Files are available.
struct ShareDataSettingsSection: View {
    @ObservedObject var model: ShareDataExportModel

    var body: some View {
        Section {
            // A plain row: Privacy & Data's rows carry no tiles.
            Button("Share a Copy of My Data") { model.start() }
            .foregroundStyle(.primary)
            .accessibilityIdentifier("settings.shareData")
            .disabled(model.busy)
            if model.preparing {
                HStack { ProgressView(); Text("Preparing copy…") }
                    .accessibilityElement(children: .combine)
            }
        } header: { Text("Data") } footer: {
            Text("Everything except audio.")
        }
    }
}

/// Apply to the `List` (a view that stays put while rows come and go), never to a `Section` or row.
struct ShareDataExportPresentation: ViewModifier {
    @ObservedObject var model: ShareDataExportModel

    func body(content: Content) -> some View {
        content
            .sheet(item: $model.presented, onDismiss: model.finishSharing) { copy in
                SupportDataShareSheet(url: copy.url)
            }
            .alert("Could not prepare data", isPresented: Binding(
                get: { model.failure != nil }, set: { if !$0 { model.failure = nil } }
            )) { Button("OK", role: .cancel) { model.failure = nil } }
                message: { Text(model.failure ?? "") }
    }
}
