import SwiftUI

/// Uses the approved B06 restore progress copy/layout and K3's existing page primitives.
struct AccountRestoreView: View {
    @ObservedObject var account: AccountCoordinator
    @ObservedObject var restore: ArchiveRestore
    @State private var anchor: UIWindow?
    var body: some View {
        RecoveryPage {
            Text(account.transferRequired ? "Use this iPhone for Recap" : "Bringing back your recaps")
                .font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
            if account.busy || restore.phase == .installed {
                ProgressView(progressText).frame(maxWidth: .infinity, alignment: .leading)
            } else if restore.phase == .readyToReopen {
                // Only when this iPhone already recorded before setup: those recordings are moved aside
                // safely while Recap starts, so this rare case still needs one fresh start. The app stays
                // gated until then, so nothing written meanwhile can be replaced by the restore.
                Label("Your recaps are ready", systemImage: "checkmark.circle")
                Text("To finish, close Recap from the app switcher and open it again. Recordings on this iPhone that your backup doesn’t have are kept and recapped again.")
                DisclosureGroup("Learn More") { Text("Then pair your pendant. You may need to re-enter provider keys and your Notion token. Audio comes back when its store is ready.") }
            } else {
                Text("Recordings on this iPhone are kept. Any your backup doesn’t have are recapped again.").foregroundStyle(.recapQuiet)
                DisclosureGroup("Learn More") {
                Text(account.transferRequired ? "Your copied recaps stay on this iPhone. Confirm your Apple Account to move backups here." : restoreDetail)
                if !account.transferRequired { Text("Bringing it back replaces edits made on this iPhone.") }
                Text("The old iPhone keeps backing up until your data is ready and this iPhone takes over.")
                }
            }
            if restore.lockedObjects > 0 { Text("Some older data is locked with an earlier key. Your old recovery code opens it.") }
            if let failure = restore.failure { Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.recapQuiet) }
            if let message = account.message { Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.recapQuiet) }
        } actions: {
            if restore.phase != .installed && restore.phase != .readyToReopen {
                Button(account.transferRequired ? "Use This iPhone" : "Bring Back My Recaps") {
                    Task { await account.restoreAccount(anchor: anchor) }
                }.buttonStyle(.borderedProminent).disabled(account.busy)
                if !account.busy {
                    Button("Set Up Later") { account.recordNow() }.buttonStyle(.bordered)
                } else if restore.phase == .checking || restore.phase == .staging {
                    Button("Cancel") { restore.cancel() }.buttonStyle(.bordered)
                }
            }
        }
        .buttonBorderShape(.capsule).controlSize(.large)
        .background(RecoveryWindowAnchor { anchor = $0 }.frame(width: 0, height: 0))
        // A restore the owner started that was closed or killed part-way starts again by itself, and a
        // staged one waiting from an earlier attempt finishes in place.
        // Re-runs when the coordinator goes idle (saved-account resumption holds it busy at launch).
        // The restore runs in its own task so this one being replaced never cancels it.
        .task(id: "\(anchor != nil)-\(account.busy)") {
            guard let anchor, !account.busy else { return }
            account.finishRestore()
            if account.restoreInterrupted { Task { await account.restoreAccount(anchor: anchor) } }
        }
        .onDisappear {
            if restore.phase == .checking || restore.phase == .staging { restore.cancel() }
        }
    }
    private var restoreDetail: String {
        "Recap brings back your transcripts, recaps, items, places and saved settings. Recordings on this iPhone that your backup doesn’t have are kept, then transcribed and recapped again."
    }
    private var progressText: String {
        switch restore.phase {
        case .checking: return "Checking your key"
        case .staging: return "Bringing back your recaps"
        case .claiming: return "Moving backups to this iPhone"
        case .journal: return "Applying your latest edits"
        case .readyToReopen, .installed: return "Finishing up"
        default: return "Bringing back your recaps"
        }
    }
}
