import SwiftUI
import AuthenticationServices

/// Settings > Account > Signed-in iPhones (mock c08, S23), with the Claude connections beneath it.
struct SignedInIPhonesView: View {
    @Environment(\.askScreenHandoff) private var askHandoff
    @ObservedObject var model: AccountDevicesModel
    @Environment(\.dynamicTypeSize) private var type
    @State private var signingOut: AccountSessionInfo?
    @State private var revoking: AccountConnection?

    var body: some View {
        Form { RecapRows {
            if askHandoff { Button("Load signed-in iPhones") { Task { await model.load() } } }
            if let notice = model.notice {
                Section { Label(notice, systemImage: "checkmark.circle.fill").accessibilityAddTraits(.updatesFrequently) }
            }
            if let failure = model.failure {
                Section {
                    Text(failure).foregroundStyle(.recapQuiet)
                    Button("Try again") { Task { await model.load() } }
                }
            }
            if !model.loadedOnce {
                Section { ProgressView("Loading") }
            } else {
                Section {
                    ForEach(model.devices) { deviceRow($0) }
                } footer: {
                    Text("One iPhone backs up your recaps at a time. Every signed-in iPhone can read your backup, so sign out any iPhone that isn’t yours or is lost.")
                }
                Section {
                    if model.connections.isEmpty { Text("No Claude connections").foregroundStyle(.recapQuiet) }
                    ForEach(model.connections) { connectionRow($0) }
                } header: {
                    Text("Claude connections")
                } footer: {
                    Text("Claude can read and change your recaps while it is connected. Revoking cuts it off right away.")
                }
            }
        } }.recapGroupedList()
        .navigationTitle("Signed-in iPhones")
        .navigationBarTitleDisplayMode(.inline)
        .task { if !askHandoff { await model.load() } }
        .refreshable { await model.load() }
        .confirmationDialog("Sign out \(signingOut.map { model.text.name($0.deviceLabel) } ?? "this iPhone")?",
                            isPresented: Binding(get: { signingOut != nil }, set: { if !$0 { signingOut = nil } }),
                            titleVisibility: .visible, presenting: signingOut) { device in
            Button("Sign out \(model.text.name(device.deviceLabel))", role: .destructive) { Task { await model.request(.endSession(device)) } }
        } message: { _ in
            Text("It stops reading your backup and stops sending to it. Whatever is already on that iPhone stays there.")
        }
        .confirmationDialog("Revoke \(revoking?.clientName ?? "this connection")?",
                            isPresented: Binding(get: { revoking != nil }, set: { if !$0 { revoking = nil } }),
                            titleVisibility: .visible, presenting: revoking) { connection in
            Button("Revoke \(connection.clientName)", role: .destructive) { Task { await model.request(.revokeConnection(connection)) } }
        } message: { _ in
            Text("It stops reading and changing your recaps right away. You can connect it again from Claude.")
        }
        .modifier(FreshProofSheet(model: model))
    }

    @ViewBuilder private func row<Trailing: View>(symbol: String, title: String, tag: String? = nil, lines: [String],
                                                  @ViewBuilder trailing: () -> Trailing) -> some View {
        let text = VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: symbol).accessibilityHidden(true)
                Text(title).font(.headline)
                if let tag {
                    Text(tag).font(.caption.bold()).padding(.horizontal, 8).padding(.vertical, 2).background(.quaternary, in: Capsule())
                }
            }
            ForEach(Array(lines.enumerated()), id: \.offset) { Text($0.element).font(.subheadline).foregroundStyle(.recapQuiet) }
        }.accessibilityElement(children: .combine)
        if type.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 12) { text; trailing() }
        } else {
            HStack(alignment: .center) { text; Spacer(minLength: 8); trailing() }
        }
    }
    private func deviceRow(_ device: AccountSessionInfo) -> some View {
        row(symbol: "iphone", title: model.text.name(device.deviceLabel), tag: device.current ? "This iPhone" : nil,
            lines: model.text.lines(for: device)) {
            if !device.current {
                Button("Sign out") { signingOut = device }
                    .buttonStyle(.bordered).disabled(model.busy)
                    .accessibilityLabel("Sign out \(model.text.name(device.deviceLabel))")
            }
        }
    }
    private func connectionRow(_ connection: AccountConnection) -> some View {
        row(symbol: "link", title: connection.clientName, lines: model.text.lines(for: connection)) {
            Button("Revoke", role: .destructive) { revoking = connection }
                .buttonStyle(.bordered).disabled(model.busy)
                .accessibilityLabel("Revoke \(connection.clientName)")
        }
    }
}

/// "Confirm it's you": shown only when the server answered `proof-needed`. Apple or passkey fresh proof.
struct FreshProofSheet: ViewModifier {
    @ObservedObject var model: AccountDevicesModel
    func body(content: Content) -> some View {
        content.sheet(item: $model.proofFor) { action in ProofSheet(model: model, action: action) }
    }
}
struct ProofSheet: View {
    @ObservedObject var model: AccountDevicesModel
    let action: AccountDevicesModel.Action
    @Environment(\.colorScheme) private var scheme
    @State private var anchor: UIWindow?
    private var reason: String {
        switch action {
        case .revokeConnection(let c): return "Revoking \(c.clientName) needs a recent sign-in. Sign in again to go on. Nothing else changes."
        case .endSession, .signOutOthers: return "Signing out another iPhone needs a recent sign-in. Sign in again to go on. Nothing else changes."
        }
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Confirm it’s you").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Text(reason)
                if let message = model.proofMessage { Text(message).foregroundStyle(.recapQuiet).accessibilityAddTraits(.updatesFrequently) }
                if model.proving { ProgressView("Confirming") }
                else {
                    AppleContinueButton(style: scheme == .dark ? .white : .black) {
                        guard let anchor else { return }
                        Task { await model.confirmProof(anchor: anchor) }
                    }.frame(height: 50)
                }
                if model.canProveWithPasskey {
                    Button("Use passkey") { guard let anchor else { return }; Task { await model.confirmProof(anchor: anchor, usePasskey: true) } }
                        .buttonStyle(.bordered).disabled(model.proving)
                }
                Button("Cancel") { model.proofFor = nil }.buttonStyle(.bordered).frame(minHeight: 44)
            }.padding(24)
        }
        .background(Color.recapGroupedBackground)
        .presentationDetents([.medium, .large])
        .background(WindowAnchor { anchor = $0 }.frame(width: 0, height: 0))
    }
}

/// Account-event banners (mock c13): one at a time, "1 of N", each acknowledged by OK. The deletion banner is state, not an event.
struct AccountEventBanners: View {
    @ObservedObject var model: AccountDevicesModel
    let openIPhones: () -> Void
    var openPasskeys: (() -> Void)? = nil
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        VStack(spacing: 8) {
            if let state = model.deletion, let banner = model.text.deletionBanner(state) {
                card(banner, count: nil, danger: true, event: nil)
            }
            if let event = model.events.first {
                card(model.text.banner(for: event), count: model.events.count > 1 ? "1 of \(model.events.count)" : nil, danger: false, event: event)
            }
        }
    }
    private func card(_ banner: AccountDeviceText.Banner, count: String?, danger: Bool, event: AccountEvent?) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: banner.symbol).font(.title3).foregroundStyle(danger ? Color.recapQuiet : Color.primary).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                if let count { Text(count).font(.caption).foregroundStyle(.recapQuiet) }
                Text(banner.title).font(.headline)
                Text(banner.detail).font(.subheadline).foregroundStyle(.recapQuiet)
                if let event {
                    let buttons = Group {
                        if banner.opensIPhones {
                            Button("Signed-in iPhones") { Task { await model.dismiss(event) }; openIPhones() }
                        }
                        if event.kind.hasPrefix("passkey-"), let openPasskeys {
                            Button("Review passkeys") { Task { await model.dismiss(event) }; openPasskeys() }
                        }
                        Button("OK") { Task { await model.dismiss(event) } }
                    }
                    if type.isAccessibilitySize { VStack(alignment: .leading) { buttons }.buttonStyle(.bordered) }
                    else { HStack { buttons }.buttonStyle(.bordered) }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.recapQuiet.opacity(danger ? 0.6 : 0.3)))
        .accessibilityElement(children: .contain)
    }
}

/// Shown by the restore slice right after this iPhone claims the writer role (`presentClaimOffer`).
struct ClaimOfferView: View {
    @ObservedObject var model: AccountDevicesModel
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Recap backs up from this iPhone now").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Text("Your other iPhones can still read your backup. If one is lost or no longer yours, sign it out.")
                    .foregroundStyle(.recapQuiet)
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(model.otherDevices) { device in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(model.text.name(device.deviceLabel)).font(.headline)
                            Text("Last used " + model.text.day(device.lastUsedAt)).font(.subheadline).foregroundStyle(.recapQuiet)
                        }.accessibilityElement(children: .combine)
                    }
                }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(uiColor: .recapGroupedCard), in: RoundedRectangle(cornerRadius: 12))
                if let failure = model.failure { Text(failure).foregroundStyle(.recapQuiet) }
                Button("Sign out your other iPhones") { Task { await model.request(.signOutOthers) } }
                    .buttonStyle(.borderedProminent).disabled(model.busy)
                Button("Not now") { model.declineClaimOffer() }.buttonStyle(.bordered)
            }.controlSize(.large).padding(24).frame(maxWidth: 480).frame(maxWidth: .infinity)
        }
        .background(Color(uiColor: .recapGroupedBackground))
        .presentationDetents([.medium, .large])
        .modifier(FreshProofSheet(model: model))
    }
}
struct ClaimOfferPresenter: View {
    @ObservedObject var model: AccountDevicesModel
    var body: some View {
        Color.clear.frame(width: 0, height: 0).sheet(isPresented: Binding(get: { model.claimOfferVisible },
                                                                          set: { if !$0 { model.declineClaimOffer() } })) {
            ClaimOfferView(model: model)
        }
    }
}
