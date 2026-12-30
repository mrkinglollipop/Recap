import SwiftUI

struct AccountDeletionView: View {
    @ObservedObject var model: AccountDeletionModel
    @State private var anchor: UIWindow?
    @State private var acknowledged = false
    var body: some View {
        GeometryReader { geometry in
        ScrollView {
            VStack(alignment: model.stage == .erased ? .center : .leading, spacing: 24) {
                if model.stage == .erased {
                    Spacer(minLength: 32)
                    Image(systemName: "checkmark.circle.fill").font(.largeTitle).foregroundStyle(.green).accessibilityHidden(true)
                    heading("Deletion requested")
                    Text("Recap’s server deletes your account on \(model.date(model.pending?.scheduledFor)). Recap’s data is gone from this iPhone.")
                    Text("To cancel before then, open Recap on another iPhone that is signed in to this account.").foregroundStyle(.recapQuiet)
                    Spacer(minLength: 32)
                    if acknowledged {
                        Text("Close and reopen Recap to set up again.").foregroundStyle(.recapQuiet)
                    } else {
                        Button { acknowledged = true } label: { Text("Done").frame(maxWidth: .infinity) }
                            .buttonStyle(.borderedProminent)
                    }
                } else if model.stage == .localEraseFailed {
                    heading("Finish erasing this iPhone")
                    Label(model.message ?? "Deletion was requested.", systemImage: "exclamationmark.triangle")
                    Button("Try Erasing Again", role: .destructive) { Task { await model.retryLocalErase() } }.buttonStyle(.borderedProminent).disabled(model.busy)
                } else {
                    heading("Delete Account")
                    Text("Removes Recap’s data and saved keys from this iPhone; the server account is deleted in 7 days.").foregroundStyle(.recapQuiet)
                    DisclosureGroup("Learn More") {
                    VStack(alignment: .leading, spacing: RecapSpacing.large) {
                        Text("This deletes").font(.headline).accessibilityAddTraits(.isHeader)
                        row("Your Recap account", "Its sign-in methods, passkeys and signed-in iPhones")
                        Divider()
                        row("Your backup on Recap’s server", "Recaps, transcripts, places and settings")
                        Divider()
                        if model.audioStore() == "icloud", model.stage != .cloudUnavailable {
                            row("Your audio in iCloud", "Removed once Recap’s server accepts the deletion")
                            Divider()
                        }
                        row("Recap on this iPhone", "Recordings, recaps and your key, here and in iCloud Keychain")
                        Divider()
                        row("Keys saved by Recap", model.audioStore() == "r2" ? "AI provider, Notion and Cloudflare keys. Their synced copies go too." : "AI provider and Notion keys. Their synced copies go too.")
                    }.padding(20).background(Color(uiColor: .recapGroupedCard), in: RoundedRectangle(cornerRadius: RecapStyle.cornerRadius))
                    Text("Recap’s server deletes your account in 7 days. Until then, any of your signed-in iPhones can cancel.").foregroundStyle(.recapQuiet)
                    if model.audioStore() == "r2" {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Recap can’t delete").font(.headline).accessibilityAddTraits(.isHeader)
                            Text(Self.r2Wording)
                        }.padding(20).background(Color(uiColor: .recapGroupedCard), in: RoundedRectangle(cornerRadius: RecapStyle.cornerRadius))
                    }
                    }
                    if model.stage == .cloudUnavailable {
                        Label("Deletion was requested, but Recap can’t reach iCloud right now. \(AccountDeletionModel.cloudWarning). You can still finish erasing this iPhone.", systemImage: "exclamationmark.triangle")
                        Button("Try iCloud Again") { runDelete() }.buttonStyle(.bordered)
                    }
                    if !model.online, !model.deletionRequested { Label("Connect to the internet to delete your account.", systemImage: "exclamationmark.triangle").foregroundStyle(.recapQuiet) }
                    if let message = model.message { Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.recapQuiet).accessibilityAddTraits(.updatesFrequently) }
                    if model.busy || model.stage == .working { ProgressView("Deleting account…") }
                    else {
                        Button(role: .destructive) {
                            runDelete(continueWithoutCloud: model.stage == .cloudUnavailable)
                        } label: {
                            Text(model.stage == .cloudUnavailable ? "Continue Deleting Account" : "Delete Account").frame(maxWidth: .infinity)
                        }.buttonStyle(.bordered).disabled((!model.online && !model.deletionRequested) || anchor == nil)
                        if !model.deletionRequested { Text(Self.confirmWording(passkey: model.confirmsWithPasskey, apple: model.appleLinked)).font(.footnote).foregroundStyle(.recapQuiet) }
                    }
                }
            }.multilineTextAlignment(model.stage == .erased ? .center : .leading)
                .frame(maxWidth: 560).frame(minHeight: model.stage == .erased ? max(0, geometry.size.height - 48) : 0)
                .frame(maxWidth: .infinity, alignment: .center).padding(24)
        }.background(Color(uiColor: .recapGroupedBackground)).controlSize(.large).buttonBorderShape(.capsule)
            .background(DeletionWindowAnchor { anchor = $0 }.frame(width: 0, height: 0))
            .interactiveDismissDisabled(model.busy || model.stage == .localEraseFailed || model.deletionRequested)
        }
    }
    static var r2Wording: String { AccountDeletionModel.r2Warning }
    static func confirmWording(passkey: Bool, apple: Bool) -> String {
        guard passkey else { return "Next, confirm with Apple." }
        return apple ? "Next, confirm with your passkey, then with Apple." : "Next, confirm with your passkey."
    }
    private func heading(_ text: String) -> some View { Text(text).font(.title2.bold()).accessibilityAddTraits(.isHeader) }
    private func row(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: RecapSpacing.xSmall) { Text(title).font(.body.weight(.medium)); Text(detail).font(.subheadline).foregroundStyle(.recapQuiet) }
    }
    private func runDelete(continueWithoutCloud: Bool = false) {
        guard let anchor else { return }
        Task { await model.delete(anchor: anchor, continueWithoutCloud: continueWithoutCloud) }
    }
}

struct AccountDeletionBanner: View {
    @ObservedObject var model: AccountDeletionModel
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var confirm = false
    @State private var anchor: UIWindow?
    var body: some View {
        if let pending = model.pending, model.stage != .erased {
            if typeSize.isAccessibilitySize {
                ScrollView { banner(pending) }.frame(height: 300)
            } else { banner(pending) }
        }
    }
    private func banner(_ pending: AccountDeletionState) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Account deletion requested").font(.headline).accessibilityAddTraits(.isHeader)
            Text("\(model.date(pending.requestedAt))\(model.requestingDevice.map { " from " + $0 } ?? ""). Recap’s server deletes your account and backup on \(model.date(pending.scheduledFor)).")
            Button("Cancel Deletion") { confirm = true }.buttonStyle(.bordered).controlSize(.large).buttonBorderShape(.capsule)
                .disabled(model.busy || !model.online)
            if let message = model.message { Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.recapQuiet) }
        }.padding(16).frame(maxWidth: .infinity, alignment: .leading).background(Color.accentColor.opacity(0.12))
            .background(DeletionWindowAnchor { anchor = $0 }.frame(width: 0, height: 0))
            .sheet(isPresented: $confirm) { AccountDeletionCancelView(model: model) }
    }
}

private struct DeletionWindowAnchor: UIViewRepresentable {
    let found: (UIWindow?) -> Void
    func makeUIView(context: Context) -> Anchor { let view = Anchor(); view.found = found; return view }
    func updateUIView(_ view: Anchor, context: Context) { view.found = found }
    final class Anchor: UIView {
        var found: ((UIWindow?) -> Void)?
        override func didMoveToWindow() { super.didMoveToWindow(); DispatchQueue.main.async { self.found?(self.window) } }
    }
}

struct AccountDeletionSettingsRow: View {
    @ObservedObject var model: AccountDeletionModel
    @State private var show = false
    var body: some View {
        Button("Delete Account", role: .destructive) { show = true }
            .sheet(isPresented: $show) {
                NavigationStack { AccountDeletionView(model: model).toolbar {
                    // Once the server took the request, its session is gone: no way back to the app until this iPhone is erased.
                    if !model.busy, model.stage != .localEraseFailed, !model.deletionRequested {
                        ToolbarItem(placement: .cancellationAction) { Button("Close", systemImage: "xmark", role: .close) { show = false } }
                    }
                } }
            }
    }
}
struct AccountDeletionGate<Content: View>: View {
    @ObservedObject var model: AccountDeletionModel
    let content: () -> Content
    var body: some View {
        if model.stage == .erased || model.stage == .localEraseFailed || model.deletionRequested { AccountDeletionView(model: model) }
        else { content().safeAreaInset(edge: .top) { AccountDeletionBanner(model: model) } }
    }
}

struct AccountDeletionCancelView: View {
    @ObservedObject var model: AccountDeletionModel
    @Environment(\.dismiss) private var dismiss
    @State private var anchor: UIWindow?
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                Text("Cancel account deletion?").font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                Text("Your account and backup are kept.").foregroundStyle(.recapQuiet)
                DisclosureGroup("Learn More") {
                    Text("The iPhone that asked for deletion is already empty; sign in there again to get everything back. This needs a recent sign-in.")
                }
                if let message = model.message { Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.recapQuiet) }
                Button(model.confirmsWithPasskey ? "Continue with Passkey" : "Continue with Apple") {
                    guard let anchor else { return }
                    Task { await model.cancel(anchor: anchor); if model.pending == nil { dismiss() } }
                }.buttonStyle(.borderedProminent).disabled(model.busy || !model.online || anchor == nil)
                Button("Not Now") { dismiss() }.buttonStyle(.bordered).disabled(model.busy)
            }.frame(maxWidth: 560).frame(maxWidth: .infinity).padding(24)
        }.background(Color(uiColor: .recapGroupedBackground)).controlSize(.large).buttonBorderShape(.capsule)
            .background(DeletionWindowAnchor { anchor = $0 }.frame(width: 0, height: 0))
            .interactiveDismissDisabled(model.busy)
    }
}
