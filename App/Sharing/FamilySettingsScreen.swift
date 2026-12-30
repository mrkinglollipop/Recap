import SwiftUI

/// SHR1: Settings › Family. Invite someone with a one-time code, join with theirs, and remove family.
struct FamilySettingsScreen: View {
    @ObservedObject var model: RecapSharingModel
    @State private var name = ""
    @State private var invite: FamilyInvite?
    @State private var joining = false
    @State private var code = ""
    @State private var busy = false
    @State private var failure: String?
    @State private var removing: FamilyMember?

    var body: some View {
        Form { RecapRows {
            Section {
                TextField("Your Name", text: $name)
                    .textContentType(.givenName)
                    .submitLabel(.done)
                    .accessibilityIdentifier("family.name")
                    .savesYourName(name, to: model)
            } footer: {
                Text("Family sees this name on recaps you share.")
            }
            Section("Family") {
                if model.members.isEmpty {
                    Text(model.loaded ? "No one yet" : "Loading…").foregroundStyle(.secondary)
                }
                ForEach(model.members) { member in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(member.name)
                        Text("Since \(Date(timeIntervalSince1970: Double(member.since) / 1000).formatted(date: .abbreviated, time: .omitted))")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                    .swipeActions { Button("Remove", role: .destructive) { removing = member } }
                    .contextMenu { Button("Remove", systemImage: "person.badge.minus", role: .destructive) { removing = member } }
                }
            }
            Section {
                Button("Invite Family Member", systemImage: "person.badge.plus") { makeInvite() }
                    .disabled(busy || trimmedName.isEmpty)
                    .accessibilityIdentifier("family.invite")
                Button("Join with Code", systemImage: "number") { code = ""; joining = true }
                    .disabled(busy || trimmedName.isEmpty)
                    .accessibilityIdentifier("family.join")
            } footer: {
                Text("A code works once and lasts a day. You each choose which recaps to share.")
            }
            if let invite {
                Section {
                    Text(Self.spaced(invite.code))
                        .font(.title2.monospaced().weight(.semibold))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity)
                        .accessibilityLabel("Invite code \(invite.code.map(String.init).joined(separator: " "))")
                    ShareLink(item: inviteMessage(invite.code)) { Label("Send Invite", systemImage: "square.and.arrow.up") }
                } header: {
                    Text("Invite Code")
                } footer: {
                    Text("Expires \(Date(timeIntervalSince1970: Double(invite.expiresAt) / 1000).formatted(date: .omitted, time: .shortened)) tomorrow.")
                }
            }
        } }.recapGroupedList()
        .navigationTitle("Family")
        .navigationBarTitleDisplayMode(.inline)
        .disabled(!model.signedIn)
        .overlay { if !model.signedIn { ContentUnavailableView("Sign in to share recaps", systemImage: "person.crop.circle") } }
        .refreshable { await model.refresh() }
        .task { name = model.yourName; await model.refresh(); if name.isEmpty { name = model.yourName } }
        .sendsYourNameOnLeave(model)
        .alert("Join with Code", isPresented: $joining) {
            TextField("Code", text: $code)
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
            Button("Join") { join() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Enter the code from their invite.")
        }
        .alert("Couldn’t Finish", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(failure ?? "") }
        .confirmationDialog("Remove \(removing?.name ?? "")?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible, presenting: removing) { member in
            Button("Remove", role: .destructive) { remove(member) }
        } message: { _ in
            Text("Recaps you’ve shared with each other disappear from both iPhones.")
        }
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    static func spaced(_ code: String) -> String {
        code.count == 8 ? String(code.prefix(4)) + " " + String(code.suffix(4)) : code
    }

    private func inviteMessage(_ code: String) -> String {
        "Join my family in Recap so we can share recaps. Open Recap, go to Settings › Family › Join with Code, and enter \(Self.spaced(code))."
    }

    private func makeInvite() {
        busy = true
        Task {
            defer { busy = false }
            do { invite = try await model.invite() } catch { failure = "Check your connection and try again." }
        }
    }

    private func join() {
        let entered = code
        busy = true
        Task {
            defer { busy = false }
            do {
                _ = try await model.join(code: entered)
            } catch SharingError.inviteNotFound {
                failure = "That code didn’t work. Codes work once and last a day; ask for a new one."
            } catch SharingError.ownInvite {
                failure = "That’s your own code. Send it to the person you’re inviting."
            } catch SharingError.rejected {
                failure = "Check the code and try again."
            } catch {
                failure = "Check your connection and try again."
            }
        }
    }

    private func remove(_ member: FamilyMember) {
        busy = true
        Task {
            defer { busy = false }
            do { try await model.remove(member) } catch { failure = "Check your connection and try again." }
        }
    }
}

/// Your Name, in Family and in Account › Your Name: one rule for both. Every edit is stored at once; the name is sent
/// to family links when the field is submitted (Done) and, through `sendsYourNameOnLeave`, when its screen goes away,
/// so leaving without Done keeps it. Not when the row scrolls out of view: a List row disappears then too.
/// `saveName()` sends only a non-empty name that differs from the one family links already have.
private struct YourNameSaving: ViewModifier {
    let name: String
    @ObservedObject var model: RecapSharingModel
    func body(content: Content) -> some View {
        content
            .onChange(of: name) { _, value in model.yourName = value }
            .onSubmit { Task { await model.saveName() } }
    }
}

extension View {
    func savesYourName(_ name: String, to model: RecapSharingModel) -> some View { modifier(YourNameSaving(name: name, model: model)) }
    /// On the screen that holds a Your Name field (its Form), never on the row.
    func sendsYourNameOnLeave(_ model: RecapSharingModel?) -> some View {
        onDisappear { if let model { Task { await model.saveName() } } }
    }
}
