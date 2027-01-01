import SwiftUI
import OSLog

@main
struct RecapApp: App {
    @UIApplicationDelegateAdaptor(RecapAppDelegate.self) private var appDelegate
    @State private var recapSidebar = RecapSidebarState()
    init() {
        CrashReporting.start()
        RecapTheme.installAppearance()
        if NormalLaunch.allowed { KeychainStore().migrateMasterKeyToiCloud(); KeyStore().migrateToICloudKeychain() }
        HeatTelemetry.shared.start()
        EveningRecap.install(); SnapshotBackground.register(); PendantPullBackground.register()
        SmoothnessTelemetry.shared.start()
        // CTXI2: the processing queue reads photos through Core; it reads nothing without access.
        PhotoContext.shared.register(PhotosSource.shared)
    }
    var body: some Scene {
        WindowGroup {
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--nc1-sample") {
                NotConversationSample()
            } else if CTX2Sample.active {
                CTX2Sample.Screen()
            } else if let state = PendantIconFixtures.requestedState, !NormalLaunch.allowed {
                PendantIconFixtures.screen(state)
            } else if let state = UserDefaults.standard.string(forKey: "FW1State") {
                FirmwareFixtures.screen(state)
            } else {
                normalRoot
            }
            #else
            normalRoot
            #endif
        }
        // R7 due times (P8): one processing refresh, registered by SwiftUI before launch ends.
        // The action is awaited inside the task the system cancels at expiration.
        .backgroundTask(.appRefresh(ClaudeFeedRuntime.identifier)) {
            await HeatTelemetry.backgroundWake(.claude) { _ = await ClaudeFeedRuntime.wake() }
        }
        .backgroundTask(.appRefresh(ProcessingRefresh.identifier)) {
            await HeatTelemetry.backgroundWake(.processing, activity: "processing_refresh") {
                // BKG1: close conversations that went quiet while Recap was suspended, then send.
                await TranscriptsModel.shared.drainForBackgroundRefresh()
                // CTXI1: a launch straight into the background has not read contacts yet.
                await ContactsSource.shared.sync()
                await ProcessingRuntime.backgroundRefresh()
                await HeatTelemetry.shared.checkpointRollupFallback()
            }
        }
    }
    private var normalRoot: some View {
            AskRoot(sample: RecapLaunch.sampleDay || SearchLaunch.sampleTerm != nil, recapSidebar: $recapSidebar)
                .modifier(HostedAccountGate(context: HostedCloudModel.shared?.context))
                .modifier(ContactsFirstAskModifier())
                .modifier(ClaudeNoticeBanner())
                .modifier(ColdLaunchRevealModifier())
                .modifier(RecapThemeRoot())
                .task { await HostedCloudModel.shared?.applicationBecameActive() }
                .onOpenURL { url in
                    if HostedInvitationLink.open(url, cloud: HostedCloudModel.shared) { return }
                    if MCPRecapLink.open(url) { return }
                    if ReminderRecapLink.open(url) { return }
                    Logger(subsystem: RecapIdentity.logSubsystem, category: "FileHandoff").info("SwiftUI URL")
                    ImportURLRouter.shared.openFromSwiftUI(url)
                }
                .task { _ = ImportURLRouter.shared }
                .task { await EveningRecap.shared.observe() }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                    if NormalLaunch.allowed { KeychainStore().migrateMasterKeyToiCloud(); KeyStore().migrateToICloudKeychain() }
                    Task { await EveningRecap.shared.refresh() }
                    // SHR1: family, shares and what was shared with you; sends any shared recap that changed.
                    if NormalLaunch.allowed { Task { await RecapSharingModel.shared?.refresh() } }
                    // CTXI1: contacts and links follow iOS Settings and the Contacts app; off, it reads nothing.
                    if NormalLaunch.allowed { ContactsSource.shared.refresh() }
                    Task { await HostedCloudModel.shared?.applicationBecameActive() }
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
                    Task { await EveningRecap.shared.refresh() }
                }
        }
}
