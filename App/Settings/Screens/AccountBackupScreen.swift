import SwiftUI

struct AccountBackupScreen: View {
    @ObservedObject var account: AccountCoordinator
    var body: some View {
        Group {
            if let archive = account.archive {
                AccountBackupLiveForm(account: account, archive: archive)
            } else {
                AccountBackupForm(account: account, backup: AccountBackupState())
            }
        }
        .navigationTitle(account.isHostedAccount ? "Account" : "Account & Backup")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct AccountBackupState {
    var status: StoreStatus = .keyUnavailable
    var protectedThrough: Int64?
    var lastSnapshot: Int64?
    var size: Int64 = 0
    var usage: Int64 = 0
    var recodeNeeded = false
    var backingUp = false
    var notices: [ArchiveAccountEvent] = []
    var keyRecovery: ArchiveKeyRecoveryStatus?
    var result: ManualBackupResult?

    var warnings: [String] {
        warnings(at: Int64(Date().timeIntervalSince1970 * 1000))
    }
    func warnings(at now: Int64) -> [String] {
        var result: [String] = []
        if usage >= SnapshotBackup.budget * 4 / 5 { result.append("Storage Almost Full") }
        if let lastSnapshot, now - lastSnapshot > SnapshotBackup.day {
            result.append("Last snapshot is over a day old. Back up now.")
        }
        return result
    }
    static func date(_ ms: Int64?) -> String {
        guard let ms else { return "Not Yet" }
        let date = Date(timeIntervalSince1970: Double(ms) / 1000)
        let day = Calendar.current.isDateInToday(date) ? "Today" : date.formatted(date: .abbreviated, time: .omitted)
        return day + ", " + date.formatted(date: .omitted, time: .shortened)
    }
}

private struct AccountBackupLiveForm: View {
    @ObservedObject var account: AccountCoordinator
    @ObservedObject var archive: ArchiveRuntime
    var body: some View {
        AccountBackupForm(account: account, backup: AccountBackupState(status: archive.status,
            protectedThrough: archive.protectedThrough, lastSnapshot: archive.lastSnapshot,
            size: archive.snapshotSize, usage: archive.serverUsage, recodeNeeded: archive.recodeNeeded,
            backingUp: archive.backingUp, notices: archive.notices, result: archive.lastResult))
    }
}

/// Value presentation also lets render tests exercise warnings without a live backup connection.
struct AccountBackupForm: View {
    @ObservedObject var account: AccountCoordinator
    let backup: AccountBackupState
    @State private var setup = false
    @State private var signOut = false
    @State private var noticeError: String?
    @State private var keyRecovery: ArchiveKeyRecoveryStatus = .unavailable
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Form { RecapRows {
            Section {
                HStack(spacing: 14) {
                    Text(String(account.settingsName.prefix(1))).font(.title2.weight(.semibold))
                        .frame(width: 48, height: 48).background(.quaternary, in: Circle()).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(account.settingsName).font(.headline)
                        Text(account.session == nil ? "Signed Out" : account.session?.appleUser.isEmpty == true
                             ? "Signed in with a passkey" : "Signed in with Apple")
                            .font(.subheadline).foregroundStyle(.secondary)
                        // Only on a server chosen at sign-in; the usual server isn't named.
                        if let host = account.serverHost { Text(host).font(.subheadline).foregroundStyle(.secondary).lineLimit(1) }
                    }
                }.accessibilityElement(children: .combine)
                // Settings redo, part 2: Your Name lives with the account (still editable from Family).
                if account.ordinarySession != nil, let sharing = RecapSharingModel.shared { AccountNameRow(model: sharing) }
            }
            if let warning = account.credentialWarning {
                Section {
                    Text(warning)
                    Button("Check Again") { Task { await account.checkCredential(force: true) } }
                }
            }
            if account.ordinarySession != nil {
                if backup.status == .notWriter || backup.status == .proofRequired {
                    Section {
                        Button(backup.status == .notWriter ? "Use This iPhone for Recap" : "Confirm Your Apple Account") {
                            Task { await account.claimArchiveWriter(); await account.archive?.tick() }
                        }.disabled(account.busy)
                    }
                }
                if !backup.notices.isEmpty {
                    Section {
                        ForEach(backup.notices) { Text(ArchiveStatusRow.notice($0)) }
                        Button("Dismiss Account Notices") {
                            Task {
                                do { try await account.archive?.queue.acknowledgeNotices() }
                                catch { noticeError = "Couldn’t dismiss notices. Try again." }
                            }
                        }
                        if let noticeError { Text(noticeError).foregroundStyle(.red) }
                    }
                }
            }
            if let message = account.message { Section { Text(message).foregroundStyle(.red) } }
            if let remaining = AccountSettingsSection.remaining(account.step) {
                Section {
                    Button { setup = true } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(account.session == nil ? "Sign In" : "Finish Setting Up")
                            Text(remaining).font(.subheadline).foregroundStyle(.secondary)
                        }
                    }.accessibilityIdentifier("account.setup")
                }
            }
            if !account.isHostedAccount { ordinaryBackupSections }
            if account.session != nil || (!account.isHostedAccount && account.deletion != nil) {
                Section {
                    if account.session != nil { Button("Sign Out", role: .destructive) { signOut = true }.disabled(account.busy) }
                    if !account.isHostedAccount, let deletion = account.deletion {
                        NavigationLink { AccountDeletionView(model: deletion) } label: { Text("Delete Account").foregroundStyle(.red) }
                    }
                }
            }
        } }.recapGroupedList()
        .onAppear {
            account.reloadStep()
            guard !account.isHostedAccount else { return }
            account.backupCellular.reload()
            keyRecovery = account.keyRecoveryStatus
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, !account.isHostedAccount { keyRecovery = account.keyRecoveryStatus }
        }
        // Your Name goes to family links when this screen goes away, not when its row scrolls off.
        .sendsYourNameOnLeave(account.ordinarySession == nil ? nil : RecapSharingModel.shared)
        .sheet(isPresented: $setup, onDismiss: {
            account.reloadStep()
            if !account.isHostedAccount { keyRecovery = account.keyRecoveryStatus }
        }) {
            NavigationStack {
                RecoveryLockGate(account: account) { AccountSetupView(account: account) }
                    .scrollDismissesKeyboard(.interactively)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("Close", systemImage: "xmark") { dismissKeyboard(); setup = false } }
                        ToolbarItemGroup(placement: .keyboard) { Spacer(); Button("Done", action: dismissKeyboard) }
                    }
            }
        }
        .confirmationDialog("Sign Out of Recap?", isPresented: $signOut, titleVisibility: .visible) {
            Button("Sign Out", role: .destructive) { Task { await account.signOut() } }
        } message: {
            Text(account.isHostedAccount ? "Your library stays on this iPhone. Sign in again to use Recap Cloud."
                 : "Your data and keys stay on this iPhone. Backups pause until you sign in again.")
        }
    }

    @ViewBuilder private var ordinaryBackupSections: some View {
        Section {
            NavigationLink { backupDetail } label: {
                VStack(alignment: .leading, spacing: 6) {
                    LabeledContent("Backup", value: AccountBackupState.date(backup.lastSnapshot))
                }
            }
            // Short footnote lines, most serious first; an archive problem never hides a warning (#984 L2).
            ForEach(statusLines, id: \.text) { line in
                Text(line.text).font(.footnote).foregroundStyle(line.attention ? Color.orange : Color.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button { Task { await account.archive?.backUpNow() } } label: {
                ManualBackupButtonLabel(title: "Back Up Now", busyTitle: "Backing Up…", backingUp: backup.backingUp)
            }.disabled(account.session == nil || account.archive == nil || backup.backingUp)
            if let result = backup.result, case .failed = result, !backup.backingUp {
                ManualBackupResultText(result: result)
            }
        }
        Section {
            keyRecoveryContent
        } header: {
            Text("Key Recovery")
        } footer: {
            Text("If iCloud Keychain is off, use your recovery code.")
        }
        Section {
            BackupCellularToggle(setting: account.backupCellular)
            LabeledContent("Audio Archive", value: audioArchive)
        } footer: {
            Text("Uses mobile data for backups when Wi-Fi isn't available.")
        }
        Section {
            NavigationLink { RecoveryCodeSettingsScreen(account: account) } label: {
                if backup.recodeNeeded {
                    LabeledContent("Recovery Code") { Text("New Code Needed").foregroundStyle(.orange) }
                } else { Text("Recovery Code") }
            }.disabled(account.session == nil)
            if let passkeys = account.passkeys {
                AccountBackupPasskeysRow(model: passkeys)
            } else { Text("Passkeys").foregroundStyle(.secondary) }
            if let devices = account.devices {
                AccountBackupDevicesRow(model: devices)
            } else { Text("Signed-In iPhones").foregroundStyle(.secondary) }
        }
    }

    var backupDetail: some View {
        Form { RecapRows {
            Section("Key Recovery") { keyRecoveryContent }
            Section {
                ArchiveStatusContent(status: backup.status, protectedThrough: backup.protectedThrough, lastSnapshot: backup.lastSnapshot)
                SnapshotStatusContent(lastSnapshot: backup.lastSnapshot, size: backup.size, usage: backup.usage)
            }
        } }.recapGroupedList().navigationTitle("Backup").navigationBarTitleDisplayMode(.inline)
    }
    private var keyRecoveryContent: some View {
        Text((backup.keyRecovery ?? keyRecovery).message)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("backup.keyRecovery")
    }
    private var audioArchive: String {
        account.settingsAudioStore == "icloud" ? "iCloud" : account.settingsAudioStore == "r2" ? "Cloudflare R2" : "Not Set Up"
    }
    /// The backup section's lines: an archive problem first, then every warning, else a first-snapshot prompt.
    private var statusLines: [(text: String, attention: Bool)] {
        var lines: [(text: String, attention: Bool)] = []
        if account.session != nil, backup.status != .ready { lines.append((ArchiveRuntime.text(status: backup.status), true)) }
        lines += backup.warnings.map { ($0, true) }
        if lines.isEmpty, backup.lastSnapshot == nil { lines.append(("No snapshot yet. Back up to protect your data.", false)) }
        return lines
    }
    private func dismissKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
}

private struct BackupCellularToggle: View {
    @ObservedObject var setting: BackupCellularSetting
    var body: some View {
        Toggle("Back Up Over Cellular", isOn: Binding(get: { setting.isOn }, set: setting.set))
            .accessibilityIdentifier("backup.cellular")
    }
}

private struct AccountBackupPasskeysRow: View {
    @ObservedObject var model: PasskeysModel
    var body: some View {
        NavigationLink { PasskeysView(model: model) } label: {
            LabeledContent("Passkeys", value: model.loaded ? String(model.passkeys.count) : "")
        }.task { await model.load() }
    }
}

private struct AccountBackupDevicesRow: View {
    @ObservedObject var model: AccountDevicesModel
    var body: some View {
        NavigationLink { SignedInIPhonesView(model: model) } label: {
            LabeledContent("Signed-In iPhones", value: model.loadedOnce ? String(model.devices.count) : "")
        }.task { await model.load() }
    }
}

/// Account › Your Name: the same stored name, and the same save to family links (on Done and on leaving), as Family › Your Name.
private struct AccountNameRow: View {
    @ObservedObject var model: RecapSharingModel
    @State private var name = ""
    var body: some View {
        AIFieldRow("Name") {
            TextField("Your Name", text: $name)
                .textContentType(.givenName)
                .multilineTextAlignment(.trailing)
                .submitLabel(.done)
                .accessibilityLabel("Your Name")
                .accessibilityIdentifier("account.name")
        }
        .onAppear { name = model.yourName }
        .savesYourName(name, to: model)
    }
}
