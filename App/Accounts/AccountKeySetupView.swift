import SwiftUI

/// Approved S4 progress/error panel, kept separate from Settings and K3's locked page.
struct AccountKeySetupView: View {
    @ObservedObject var adoption: AccountKeyAdoption
    let retry: () async -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            Text(adoption.failure == .keychain ? "Recap couldn’t save your key" : "Making your key")
                .font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
            if adoption.failure == .keychain {
                Label("Your iPhone didn’t let Recap save or read your key. Try again. If it keeps failing, unlock or restart your iPhone.", systemImage: "exclamationmark.triangle")
                Button("Try Again") { Task { await retry() } }.buttonStyle(.borderedProminent).disabled(adoption.busy)
            } else if adoption.state == .waiting {
                Label(adoption.failure == .keyCheck ? "The key on this iPhone couldn’t open your Recap archive." : "Your key isn’t on this iPhone yet. If you use iCloud Keychain, give it a minute.", systemImage: "exclamationmark.triangle")
                Button("Check Again") { Task { await retry() } }.buttonStyle(.borderedProminent).disabled(adoption.busy)
            } else {
                Text("This key encrypts everything Recap saves. Recap’s server never gets it.").foregroundStyle(.recapQuiet)
                Label("Make the key on this iPhone", systemImage: adoption.state == .none ? "circle" : "checkmark.circle.fill")
                Label("Tell Recap’s server about it", systemImage: adoption.state == .usable ? "checkmark.circle.fill" : "circle")
                Label("Set up key recovery", systemImage: adoption.state == .usable ? "checkmark.circle.fill" : "circle")
                if adoption.failure == .connection {
                    Label("Waiting for a connection. Recap finishes this when you’re back online.", systemImage: "exclamationmark.triangle")
                    Button("Try Again") { Task { await retry() } }.buttonStyle(.borderedProminent).disabled(adoption.busy)
                } else { ProgressView("Setting up your key") }
            }
        }.controlSize(.large).buttonBorderShape(.capsule)
        .task { await retry() }
    }
}
