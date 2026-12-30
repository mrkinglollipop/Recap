import SwiftUI

/// CTXI1 follow-up: once setup is done, Recap requests Contacts access once. If access is allowed,
/// "Use my contacts" turns on; the owner can still turn it off in Rules. An existing choice in Rules is
/// left alone, and a denial is never asked again.
enum ContactsFirstAsk {
    static let askedKey = "contacts.askedAfterSetup"

    @MainActor static func runIfNeeded(settings: AccountSettings = .standard, access: ContactsAccess = ContactsSource.shared,
                                       onChange: () -> Void = { ContactsSource.shared.refresh() }) async {
        guard !settings.bool(forKey: askedKey) else { return }
        // Recorded before the prompt, so an interrupted prompt never leads to a second ask.
        settings.set(true, forKey: askedKey)
        guard settings.object(forKey: ContactsPreferences.enabledKey) == nil else { return }
        switch access.state {
        case .denied: return
        case .granted: settings.set(true, forKey: ContactsPreferences.enabledKey)
        case .notDetermined: settings.set(await access.request(), forKey: ContactsPreferences.enabledKey)
        }
        onChange()
    }

    /// Screenshot tours and UI tests launch with arguments; a system prompt there would cover their screens.
    static var allowedHere: Bool {
        guard NormalLaunch.allowed, !RecapLaunch.sampleDay else { return false }
        #if DEBUG
        return ProcessInfo.processInfo.arguments.count <= 1
        #else
        return true
        #endif
    }
}

/// Runs the one-time Contacts ask when the app is active and setup is finished (or skipped).
struct ContactsFirstAskModifier: ViewModifier {
    func body(content: Content) -> some View {
        if let account = AccountCoordinator.shared {
            content.modifier(AfterSetup(account: account))
        } else {
            content.task { if ContactsFirstAsk.allowedHere { await ContactsFirstAsk.runIfNeeded() } }
        }
    }

    private struct AfterSetup: ViewModifier {
        @ObservedObject var account: AccountCoordinator
        @Environment(\.scenePhase) private var scenePhase
        private var setUp: Bool { account.recordingWithoutSetup || account.step == .ready }
        func body(content: Content) -> some View {
            // Keyed on the scene too: backgrounded during the wait, the ask runs again when the app comes back.
            content.task(id: setUp && scenePhase == .active) {
                guard setUp, scenePhase == .active, ContactsFirstAsk.allowedHere else { return }
                // Let the setup sheet finish closing before the system prompt appears.
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, UIApplication.shared.applicationState == .active else { return }
                await ContactsFirstAsk.runIfNeeded()
            }
        }
    }
}
