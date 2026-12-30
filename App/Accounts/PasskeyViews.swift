import SwiftUI

/// Approved S12 / c07: list, editable name, remove, empty and added states.
struct PasskeysView: View {
    @Environment(\.askScreenHandoff) private var askHandoff
    @ObservedObject var model: PasskeysModel
    @State private var anchor: UIWindow?
    var body: some View {
        Form { RecapRows {
            if askHandoff { Button("Load passkeys") { Task { await model.load() } } }
            Section {
                Text("A passkey signs you in the way you unlock your iPhone, with Face ID or your passcode. It reaches your other iPhones through iCloud Keychain.")
            }
            if let notice = model.notice { Section { Label(notice, systemImage: "checkmark.circle").accessibilityAddTraits(.updatesFrequently) } }
            if let message = model.message {
                Section { Text(message).foregroundStyle(.recapQuiet); Button("Try again") { Task { await model.load() } }.disabled(model.busy) }
            }
            if !model.loaded { Section { ProgressView("Loading passkeys") } }
            if !model.passkeys.isEmpty {
                Section("Passkeys") {
                    ForEach(model.passkeys) { key in
                        NavigationLink {
                            PasskeyDetailView(model: model, key: key)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Label(key.name, systemImage: "key").font(.headline)
                                Text(passkeyDates(key)).font(.subheadline).foregroundStyle(.recapQuiet)
                            }
                        }
                    }
                }
            }
            Section {
                Button(model.passkeys.isEmpty ? "Add a passkey" : "Add another passkey") {
                    guard let anchor else { return }; Task { await model.add(anchor: anchor) }
                }.disabled(model.busy || model.passkeys.count >= 10)
            } footer: {
                Text(model.passkeys.count >= 10 ? "You have 10 passkeys, the most an account can have. Remove one to add another." : "Recap’s server keeps only the public half of a passkey. It can’t sign in as you with it.")
            }
        } }.recapGroupedList()
        .navigationTitle("Passkeys").navigationBarTitleDisplayMode(.inline)
        .background(WindowAnchor { anchor = $0 }.frame(width: 0, height: 0))
        .task { if !askHandoff { await model.load() } }.refreshable { await model.load() }
        .modifier(PasskeyProofPresenter(model: model))
    }
}
private func passkeyDates(_ key: AccountPasskey) -> String {
    let text = AccountDeviceText()
    return (key.lastUsedAt.map { "Last used " + text.day($0) } ?? "Not used yet") + ", added " + text.day(key.addedAt)
}
struct PasskeyDetailView: View {
    @ObservedObject var model: PasskeysModel
    let key: AccountPasskey
    @State private var name: String
    @State private var confirmRemove = false
    @Environment(\.dismiss) private var dismiss
    init(model: PasskeysModel, key: AccountPasskey) { self.model = model; self.key = key; _name = State(initialValue: key.name) }
    var body: some View {
        Form { RecapRows {
            Section {
                TextField("Name", text: $name).accessibilityLabel("Passkey name")
                Button("Save name") { Task { await model.rename(key, name: name) } }.disabled(model.busy)
            } footer: { Text("Only you see this name.") }
            Section { Text(passkeyDates(key)).foregroundStyle(.recapQuiet) }
            if let notice = model.notice { Section { Text(notice) } }
            if let message = model.message { Section { Text(message).foregroundStyle(.recapQuiet) } }
            Section { Button("Remove this passkey", role: .destructive) { confirmRemove = true }.disabled(model.busy) }
        } }.recapGroupedList()
        .navigationTitle(key.name).navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Remove this passkey?", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("Remove passkey", role: .destructive) {
                Task { await model.remove(key); if !model.passkeys.contains(where: { $0.id == key.id }) { dismiss() } }
            }
        } message: { Text("You won’t be able to sign in with this passkey. Your recaps and other sign-in methods stay as they are.") }
    }
}
struct PasskeyPromptView: View {
    @ObservedObject var model: PasskeysModel
    @State private var anchor: UIWindow?
    var body: some View {
        RecoveryPage {
            Spacer(minLength: 24)
            VStack(spacing: 16) {
                Image(systemName: "key.fill").font(.largeTitle).accessibilityHidden(true)
                Text("Sign in faster next time").font(.title.bold()).accessibilityAddTraits(.isHeader)
                Text("A passkey lets you sign in the way you unlock your iPhone. Continue with Apple keeps working too.")
                Text("A passkey only signs you in. The key to your recaps stays in your Keychain.").font(.footnote).foregroundStyle(.recapQuiet)
                if let message = model.message { Text(message).foregroundStyle(.recapQuiet) }
                if model.busy { ProgressView("Adding passkey") }
            }.multilineTextAlignment(.center).frame(maxWidth: .infinity)
        } actions: {
            Button("Add a passkey") { guard let anchor else { return }; Task { await model.add(anchor: anchor) } }
                .buttonStyle(.borderedProminent).disabled(model.busy)
            Button("Not now") { model.dismissPrompt() }.buttonStyle(.bordered).disabled(model.busy)
        }
        .background(WindowAnchor { anchor = $0 }.frame(width: 0, height: 0))
        .modifier(PasskeyProofPresenter(model: model))
    }
}
private struct PasskeyProofPresenter: ViewModifier {
    @ObservedObject var model: PasskeysModel
    func body(content: Content) -> some View {
        content.sheet(isPresented: $model.needsProof) { PasskeyAddProofView(model: model).interactiveDismissDisabled(model.busy) }
    }
}
struct PasskeyAddProofView: View {
    @ObservedObject var model: PasskeysModel
    @State private var anchor: UIWindow?
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        RecoveryPage {
            Text("Confirm it’s you").font(.title2.bold()).accessibilityAddTraits(.isHeader)
            Text("Adding a passkey needs a recent sign-in. Confirm it’s you to go on.")
            if let message = model.message { Text(message).foregroundStyle(.recapQuiet) }
            if model.busy { ProgressView("Confirming") }
        } actions: {
            AppleContinueButton(style: scheme == .dark ? .white : .black) { confirm(false) }.frame(height: 50).disabled(model.busy)
            Button("Use passkey") { confirm(true) }.buttonStyle(.bordered).disabled(model.busy)
            Button("Cancel") { model.needsProof = false }.buttonStyle(.bordered).disabled(model.busy)
        }.background(WindowAnchor { anchor = $0 }.frame(width: 0, height: 0))
    }
    private func confirm(_ passkey: Bool) { guard let anchor else { return }; Task { await model.confirmProof(anchor: anchor, usePasskey: passkey) } }
}
struct PasskeyPromptPresenter: View {
    @ObservedObject var model: PasskeysModel
    var body: some View { Color.clear.frame(width: 0, height: 0).sheet(isPresented: $model.showingPrompt) { PasskeyPromptView(model: model) } }
}
