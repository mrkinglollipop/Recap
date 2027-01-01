import SwiftUI
import AuthenticationServices

struct AccountSetupView: View {
    @ObservedObject var account: AccountCoordinator
    var hostedInvitation: HostedInvitationView? = nil
    @Environment(\.hostedCloudSettings) private var hostedContext
    @Environment(\.horizontalSizeClass) private var widthClass
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    @State private var anchor: UIWindow?
    @State private var name = ""
    @State private var color = "Cyan"
    @State private var profileError: String?
    @State private var choosingServer = false
    private struct InvitationPresentation: Identifiable {
        let id = UUID()
        let view: HostedInvitationView
    }
    @State private var presentedInvitation: InvitationPresentation?
    private let colours: [(String, Color)] = [("Cyan", .cyan), ("Blue", .blue), ("Purple", .purple), ("Pink", .pink), ("Orange", .orange), ("Green", .green)]
    var body: some View {
        AccountSetupLayout(step: account.step) {
            Group {
                if account.step == .restoreRequired, let restore = account.restore {
                    AccountRestoreView(account: account, restore: restore)
                } else if account.step == .recoveryCode {
                    RecoveryCodeSetupScreen(account: account)
                } else { setupBody }
            }
        }
        .background(WindowAnchor { anchor = $0 }.frame(width: 0, height: 0))
        .sheet(isPresented: $choosingServer) { ServerAddressSheet(account: account) }
        .sheet(item: $presentedInvitation) { $0.view }
        .modifier(HostedInvitationLinkReceiver(model: hostedContext?.model, inSetup: true, present: present))
        .onDisappear { account.clearSignupsRefusal() }
        // A returning owner whose passkey is already on this iPhone signs in with it straight away.
        .task(id: anchor != nil && account.step == .signIn) {
            guard let anchor, account.step == .signIn else { return }
            await account.signInWithPasskey(anchor: anchor, quietly: true)
        }
    }
    private var setupBody: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: RecapSpacing.section) { content }
                .frame(maxWidth: 480).frame(maxWidth: .infinity).padding(RecapSpacing.section)
        }.background(Color(uiColor: .recapGroupedBackground))
            .buttonBorderShape(.capsule).controlSize(.large)
    }
    private var brand: some View {
        VStack(alignment: .leading, spacing: 16) {
            Image(systemName: "waveform").font(.largeTitle).accessibilityHidden(true)
            Text("Recap").font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
            Text("Your conversations, as recaps.").foregroundStyle(.recapQuiet)
        }
    }
    @ViewBuilder private var content: some View {
        if let failure = account.signInFailure {
            Text(failure == .signupsClosed ? "New accounts aren’t open here" : "Can’t Reach Recap")
                .font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
            Label(failure == .signupsClosed ? "You can use Recap without an account." : "Recording still works. Nothing is backed up yet.",
                  systemImage: "exclamationmark.triangle")
                .foregroundStyle(.recapQuiet)
            if failure == .serverUnavailable {
                Button("Try Again") { signIn() }.buttonStyle(.borderedProminent).disabled(account.busy)
                useWithoutAccount(primary: false)
            } else {
                useWithoutAccount()
            }
        } else {
            switch account.step {
            case .signIn:
                if widthClass != .regular { brand }
                if account.busy { ProgressView("Signing in") }
                else {
                    useWithoutAccount()
                    VStack(alignment: .leading, spacing: RecapSpacing.small) {
                        Divider().padding(.bottom, RecapSpacing.xSmall)
                        Text("Already have an account?").font(.subheadline.weight(.semibold)).foregroundStyle(.recapQuiet)
                        AppleContinueButton(style: scheme == .dark ? .white : .black) { signIn() }.frame(height: 50)
                        Text("Recap doesn’t ask for your name or email from Apple.").font(.footnote).foregroundStyle(.recapQuiet)
                        if account.passkeys != nil {
                            Button { guard let anchor else { return }; Task { await account.signInWithPasskey(anchor: anchor) } } label: {
                                Label("Sign In with a Passkey", systemImage: "key")
                            }.buttonStyle(.bordered).frame(minHeight: 44)
                        }
                    }
                    if !account.isHostedAccount { serverRow }
                    if let hostedInvitation {
                        HostedInvitationEntryButton { present(hostedInvitation) }
                    } else if let cloud = hostedContext?.model {
                        HostedInvitationEntry(cloud: cloud, present: present)
                    }
                }
            case .profileDetails:
                Text("Who uses this iPhone?").font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                Text("Only you see this.").foregroundStyle(.recapQuiet)
                TextField("Your name", text: $name).textContentType(.givenName).textFieldStyle(.roundedBorder).accessibilityLabel("Name")
                Text("Color").font(.headline).accessibilityAddTraits(.isHeader)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 64))], spacing: 12) {
                    ForEach(colours, id: \.0) { title, tint in
                        Button { color = title } label: {
                            Circle().fill(tint).frame(width: 44, height: 44)
                                .padding(4)
                                .overlay { Circle().strokeBorder(color == title ? Color.accentColor : .clear, lineWidth: 3) }
                                .frame(minWidth: 64, minHeight: 64)
                        }.accessibilityLabel(title).accessibilityAddTraits(color == title ? .isSelected : [])
                    }
                }
                if let profileError { Label(profileError, systemImage: "exclamationmark.triangle").foregroundStyle(.recapQuiet) }
                Button("Next") {
                    do { try account.saveProfile(name: name, color: color) }
                    catch { profileError = "Couldn’t save your profile. Check your name, unlock this iPhone and try again." }
                }.buttonStyle(.borderedProminent).disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            case .restoreRequired:
                Text("Recap found your account").font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                Text("Unlock this iPhone to bring back your recaps; recordings on this iPhone are kept.").foregroundStyle(.recapQuiet)
                recordNow
            case .keyAdoption:
                if let adoption = account.keyAdoption {
                    AccountKeySetupView(adoption: adoption) { await account.adoptKey() }
                } else {
                    Text("Finish setting up").font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                    Text("Encryption key setup is unavailable.")
                }
                recordNow
            case .recoveryCode:
                EmptyView() // The full-page recovery flow is mounted above, outside the setup ScrollView.
            case .ready:
                Text("Finish setting up").font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                Label("Sign in", systemImage: "checkmark.circle.fill")
                Label("Name and color", systemImage: "checkmark.circle.fill")
                Text("Encryption key setup will be available in a later update. Recording works. Nothing is backed up yet.").foregroundStyle(.recapQuiet)
                recordNow
            }
            if let message = account.message { Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.recapQuiet).accessibilityAddTraits(.updatesFrequently) }
        }
    }
    /// Someone running their own Recap server picks it here, before signing in. Signed in, it stays fixed.
    @ViewBuilder private var serverRow: some View {
        if let host = account.serverHost {
            HStack(spacing: RecapSpacing.small) {
                Label(host, systemImage: "server.rack").foregroundStyle(.recapQuiet).lineLimit(1).truncationMode(.middle)
                Button { choosingServer = true } label: { Text("Change").frame(minHeight: RecapStyle.minimumTapTarget).contentShape(.rect) }
                    .accessibilityLabel("Change server")
            }.font(.callout).frame(minHeight: 44).accessibilityIdentifier("account.server")
        } else {
            // A borderless button's tap area is its label, so the frame must be inside the label.
            Button { choosingServer = true } label: {
                Label("Use Your Own Server…", systemImage: "server.rack")
                    .frame(minHeight: RecapStyle.minimumTapTarget).contentShape(.rect)
            }
            .buttonStyle(.borderless).font(.callout).accessibilityIdentifier("account.ownServer")
        }
    }
    @ViewBuilder private func useWithoutAccount(primary: Bool = true) -> some View {
        if primary {
            Button { recordWithoutAccount() } label: {
                Text("Use Without an Account").multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, minHeight: 50).contentShape(.rect)
            }.buttonStyle(.borderedProminent)
        } else {
            Button("Use Without an Account") { recordWithoutAccount() }
                .buttonStyle(.bordered).frame(minHeight: 44)
        }
    }
    private func recordWithoutAccount() {
        let wasRefused = account.signInFailure == .signupsClosed
        let alreadyChosen = account.recordingWithoutSetup
        account.recordNow()
        if wasRefused || alreadyChosen { dismiss() }
    }
    private var recordNow: some View {
        Button("Set Up Later") {
            let wasRefused = account.signInFailure == .signupsClosed
            account.recordNow()
            if wasRefused { dismiss() }
        }.buttonStyle(.bordered).frame(minHeight: 44)
    }
    private func present(_ invitation: HostedInvitationView) {
        // Keep the invitation and its eligibility while signing in changes the underlying account.
        presentedInvitation = InvitationPresentation(view: invitation)
    }

    private func signIn() { guard let anchor else { return }; Task { await account.signIn(anchor: anchor) } }
}

/// "Use Your Own Server…": the address of a Recap server the person runs, checked before it is used.
/// Hosted invitation entry. It stays absent on ordinary builds and after enrollment.
private struct HostedInvitationEntryButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label("Have an invitation?", systemImage: "cloud")
                .frame(minHeight: RecapStyle.minimumTapTarget).contentShape(.rect)
        }
        .buttonStyle(.borderless).font(.callout).accessibilityIdentifier("account.hostedInvitation")
    }
}

private struct HostedInvitationEntry: View {
    @ObservedObject var cloud: HostedCloudModel
    let present: (HostedInvitationView) -> Void

    var body: some View {
        if cloud.membership == nil {
            HostedInvitationEntryButton {
                if let invitation = cloud.invitation() { present(invitation) }
            }
        }
    }
}

struct ServerAddressSheet: View {
    @ObservedObject var account: AccountCoordinator
    @Environment(\.dismiss) private var dismiss
    @State private var address: String
    @State private var checking = false
    @State private var problem: String?
    @FocusState private var focused: Bool
    init(account: AccountCoordinator) {
        self.account = account
        _address = State(initialValue: account.serverHost ?? "")
    }
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("recap.yourdomain.com", text: $address)
                        .keyboardType(.URL).textContentType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .submitLabel(.go).focused($focused).onSubmit(use)
                        .accessibilityLabel("Server address").accessibilityIdentifier("server.address")
                } header: { Text("Server Address") } footer: {
                    if let problem { Text(problem).foregroundStyle(.red).accessibilityIdentifier("server.problem") }
                    else { Text("Your sign-in, backups and recaps go to this server. Use one you run or trust. To change it later, sign out first.") }
                }
                if account.serverHost != nil {
                    Section { Button("Use Recap’s Usual Server") { account.useBuildServer(); dismiss() } }
                }
            }
            .navigationTitle("Your Server").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark", role: .close) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if checking { ProgressView().accessibilityLabel("Checking the server") }
                    else {
                        Button("Use", systemImage: "checkmark", role: .confirm, action: use)
                            .disabled(address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            .accessibilityIdentifier("server.use")
                    }
                }
            }
            .onAppear { focused = true }
            .onDisappear { account.abandonServerCheck() }
        }
    }
    private func use() {
        guard !checking else { return }
        checking = true; problem = nil
        Task {
            let result = await account.chooseServer(address)
            checking = false
            switch result {
            case .saved: dismiss()
            case .superseded: break
            case .notAnAddress: problem = "Enter an address like recap.yourdomain.com. It must use https."
            case .noAnswer: problem = "No Recap server answered at that address. Check the address and that the server is on."
            case .signedIn: problem = "Sign out of Recap before changing servers."
            case .notSaved: problem = "Couldn’t save the server. Unlock this iPhone and try again."
            }
        }
    }
}

struct AccountSetupLayout<Content: View>: View {
    let step: AccountSetupStep
    @ViewBuilder var content: Content
    @Environment(\.horizontalSizeClass) private var sizeClass
    var body: some View {
        let layout = sizeClass == .regular
            ? AnyLayout(HStackLayout(spacing: 0))
            : AnyLayout(VStackLayout(spacing: 0))
        layout {
            Group {
                if sizeClass == .regular {
                    HStack(spacing: 0) {
                        ScrollView {
                            VStack(alignment: .leading, spacing: RecapSpacing.section) {
                                Text("Recap").font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                                Text("Your conversations, as recaps.").foregroundStyle(.recapQuiet)
                                AccountSetupProgress(step: step, checklist: true)
                            }.padding(RecapSpacing.section)
                        }.frame(width: 320)
                        Divider()
                    }.fixedSize(horizontal: true, vertical: false)
                } else {
                    AccountSetupProgress(step: step).padding(RecapSpacing.large)
                }
            }
            // Keep this slot stable across Duo folds so recovery’s leave handler does not run.
            content.frame(maxWidth: .infinity)
        }.background(Color.recapGroupedBackground)
    }
}

struct AccountSetupProgress: View {
    let step: AccountSetupStep
    var checklist = false
    private let names = ["Sign in", "Name and color", "Encryption key", "Recovery code"]
    private var index: Int {
        switch step {
        case .signIn: 0
        case .profileDetails, .restoreRequired: 1
        case .keyAdoption: 2
        case .recoveryCode: 3
        case .ready: 4
        }
    }
    var body: some View {
        if checklist {
            VStack(alignment: .leading, spacing: RecapSpacing.large) {
                ForEach(names.indices, id: \.self) { position in
                    Label(names[position], systemImage: position < index ? "checkmark.circle.fill" : position == index ? "circle.inset.filled" : "circle")
                        .foregroundStyle(position <= index ? Color.accentColor : Color.recapQuiet)
                }
            }.accessibilityElement(children: .combine)
        } else {
            HStack(spacing: RecapSpacing.small) {
                ForEach(names.indices, id: \.self) { position in
                    Circle().fill(position <= index ? Color.accentColor : Color(uiColor: .tertiarySystemFill))
                        .frame(width: 8, height: 8)
                }
            }.accessibilityElement(children: .ignore)
                .accessibilityLabel("Step \(min(index + 1, 4)) of 4: \(names[min(index, 3)])")
        }
    }
}

/// Apple's own button keeps its 17 pt title. The app owns only its frame and action.
struct AppleContinueButton: UIViewRepresentable {
    let style: ASAuthorizationAppleIDButton.Style
    let action: () -> Void
    func makeCoordinator() -> Coordinator { Coordinator(action) }
    func makeUIView(context: Context) -> ASAuthorizationAppleIDButton {
        let button = ASAuthorizationAppleIDButton(type: .continue, style: style)
        button.addTarget(context.coordinator, action: #selector(Coordinator.tap), for: .touchUpInside)
        return button
    }
    func updateUIView(_ uiView: ASAuthorizationAppleIDButton, context: Context) { context.coordinator.action = action }
    final class Coordinator: NSObject {
        var action: () -> Void
        init(_ action: @escaping () -> Void) { self.action = action }
        @objc func tap() { action() }
    }
}
struct WindowAnchor: UIViewRepresentable {
    let found: (UIWindow?) -> Void
    func makeUIView(context: Context) -> AnchorView { let view = AnchorView(); view.found = found; return view }
    func updateUIView(_ uiView: AnchorView, context: Context) { uiView.found = found }
    final class AnchorView: UIView {
        var found: ((UIWindow?) -> Void)?
        override func didMoveToWindow() { super.didMoveToWindow(); DispatchQueue.main.async { self.found?(self.window) } }
    }
}

struct AccountSettingsSection: View {
    static func remaining(_ step: AccountSetupStep) -> String? {
        switch step {
        case .ready: return nil
        case .keyAdoption, .recoveryCode: return "Save your recovery code"
        case .restoreRequired: return "Restore your history"
        case .signIn, .profileDetails: return "Finish setting up"
        }
    }
    @ObservedObject var account: AccountCoordinator
    @State private var setup = false
    @State private var confirmSignOut = false
    @State private var showPhones = false
    @State private var showPasskeys = false
    var body: some View {
        Section("Account") {
            if let devices = account.devices, account.session != nil {
                AccountEventBanners(model: devices, openIPhones: { showPhones = true }, openPasskeys: { showPasskeys = true })
            }
            if account.session != nil {
                Label(account.session?.appleUser.isEmpty == true ? "Signed in with a passkey" : "Signed in with Apple", systemImage: "person.crop.circle")
                if let warning = account.credentialWarning {
                    Text(warning)
                    Button("Check Again") { Task { await account.checkCredential(force: true) } }
                }
                if let message = account.message { Text(message).foregroundStyle(.recapQuiet) }
                if let passkeys = account.passkeys { SettingsPageLink(.passkeys) { PasskeysView(model: passkeys) } label: { Text("Passkeys") } }
                if let devices = account.devices { SettingsPageLink(.devices) { SignedInIPhonesView(model: devices) } label: { Text("Signed-in iPhones") } }
                // Only while something is actually left, and say what it is.
                if let remaining = Self.remaining(account.step) { Button(remaining) { setup = true } }
                if let archive = account.archive { ArchiveStatusRow(archive: archive, account: account) }
                if !account.isHostedAccount {
                    RecoveryCodeSettingsRow(account: account)
                    if let deletion = account.deletion { AccountDeletionSettingsRow(model: deletion) }
                }
                Button("Sign out", role: .destructive) { confirmSignOut = true }.disabled(account.busy)
            } else { Button("Sign in to Recap") { setup = true } }
        }.onAppear { account.reloadStep() }.sheet(isPresented: $setup, onDismiss: { account.reloadStep() }) {
            NavigationStack { RecoveryLockGate(account: account) { AccountSetupView(account: account) }.toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close", systemImage: "xmark", role: .close) { setup = false } } } }
        }.sheet(isPresented: $showPhones) {
            if let devices = account.devices {
                NavigationStack { SignedInIPhonesView(model: devices).toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done", systemImage: "xmark", role: .close) { showPhones = false } }
                } }
            }
        }.sheet(isPresented: $showPasskeys) {
            if let passkeys = account.passkeys {
                NavigationStack { PasskeysView(model: passkeys).toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done", systemImage: "xmark", role: .close) { showPasskeys = false } }
                } }
            }
        }.confirmationDialog("Sign out of Recap?", isPresented: $confirmSignOut, titleVisibility: .visible) {
            Button("Sign out", role: .destructive) { Task { await account.signOut() } }
        } message: {
            Text(account.isHostedAccount ? "Your library stays on this iPhone. Sign in again to use Recap Cloud."
                 : "Your recordings, recaps and encryption keys stay on this iPhone. Backups pause until you sign in again.")
        }
    }
}

struct AccountLaunchGate: ViewModifier {
    @ObservedObject var account: AccountCoordinator
    @Environment(\.scenePhase) private var scenePhase
    private var newcomerOpening: Bool {
        scenePhase == .active && account.recordingWithoutSetup && account.step == .signIn && !account.busy && !account.transferRequired
    }
    func body(content: Content) -> some View {
        content.fullScreenCover(isPresented: Binding(get: { !account.recordingWithoutSetup && account.step != .ready }, set: { _ in })) {
            RecoveryLockGate(account: account) { AccountSetupView(account: account) }.interactiveDismissDisabled()
        }.background { if let devices = account.devices { ClaimOfferPresenter(model: devices) } }
            .background { if let passkeys = account.passkeys { PasskeyPromptPresenter(model: passkeys) } }
            .alert("Recaps Not Restored Yet", isPresented: Binding(get: { account.sweptRecapsProblem != nil }, set: { if !$0 { account.dismissSweptRecapsProblem() } }),
                   presenting: account.sweptRecapsProblem) { shown in
                if case .unmatched(0, _) = shown {
                    Button("Write Them") { Task { await account.rewriteHeldRecaps() } }
                } else {
                    Button("Rewrite With AI") { Task { await account.rewriteHeldRecaps() } }
                }
                if case .unmatched(let count, _) = shown, count > 0 {
                    Button("Keep As They Are") { Task { await account.keepHeldRecaps() } }
                }
                Button("Not Now", role: .cancel) { account.dismissSweptRecapsProblem() }
            } message: { problem in
                Text(problem.message)
            }
            .task(id: newcomerOpening) { if newcomerOpening { await ProviderSettings.offerNewcomerDefault() } }
            .task {
                account.reloadServerHost(); await account.checkCredential(); await account.resumeSavedAccount(); await account.adoptKey(); await account.recoverSweptRecaps(); await account.devices?.refreshEvents(); await account.deletion?.refresh(); await account.passkeys?.offerAfterSetup()
                while !Task.isCancelled {
                    if scenePhase == .active { await account.archive?.tick() }
                    do { try await Task.sleep(for: .seconds(10)) } catch { return }
                }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { Task { account.reloadServerHost(); await account.checkCredential(); await account.resumeSavedAccount(); await account.adoptKey(); await account.recoverSweptRecaps(); await account.devices?.refreshEvents(); await account.deletion?.refresh(); await account.passkeys?.offerAfterSetup() } }
            }
            .onChange(of: account.session?.token) { _, _ in Task { await account.devices?.refreshEvents(); await account.deletion?.refresh(); await account.passkeys?.offerAfterSetup() } }
            .onChange(of: account.step) { _, step in
                if step == .ready { Task { await account.passkeys?.offerAfterSetup() } }
            }
            .onReceive(NotificationCenter.default.publisher(for: ASAuthorizationAppleIDProvider.credentialRevokedNotification)) { _ in
                Task { await account.checkCredential(force: true) }
            }
    }
}
/// The account launch gate and its onboarding presentation inherit the hosted invitation context.
struct HostedAccountGate: ViewModifier {
    var account: AccountCoordinator? = nil
    let context: HostedCloudSettingsContext?
    @ViewBuilder func body(content: Content) -> some View {
        let gated = content.modifier(OptionalAccountGate(account: account))
            .environment(\.hostedCloudSettings, context)
        if let model = context?.model {
            gated.modifier(HostedInvitationLinkRootPresenter(model: model))
        } else { gated }
    }
}

struct OptionalAccountGate: ViewModifier {
    var account: AccountCoordinator? = nil
    @Environment(\.scenePhase) private var scenePhase
    func body(content: Content) -> some View {
        if let account = self.account ?? AccountCoordinator.shared {
            if let deletion = account.deletion {
                AccountDeletionGate(model: deletion) { content.modifier(AccountLaunchGate(account: account)).modifier(MirrorLifecycle(account: account)) }
                    // A deletion the server accepted before a kill finishes first (iCloud if owed, then the erase).
                    .task { await deletion.resumeInterruptedDeletion(); await deletion.refresh() }
            } else { content.modifier(AccountLaunchGate(account: account)).modifier(MirrorLifecycle(account: account)) }
        }
        else { content.task(id: scenePhase) { if scenePhase == .active, !AccountConfiguration.enabled { await ProviderSettings.offerNewcomerDefault() } } }
    }
}
