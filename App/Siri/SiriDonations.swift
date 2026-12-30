import AppIntents

/// Tells the system what the owner just did in the app, so Siri can learn it (R163). Donating is
/// synchronous and best effort: it never throws, never waits and never changes what the app does.
enum SiriDonations {
    static func donate(_ intent: some AppIntent) {
        _ = IntentDonationManager.shared.donate(intent: intent)
    }
}
