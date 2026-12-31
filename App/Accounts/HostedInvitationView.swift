import SwiftUI

/// Collects consent before giving the code to the enrollment service. No recording, account setup,
/// or provider choice belongs to this view.
struct HostedInvitationView: View {
    enum Failure: Error, Equatable { case serverConnected, invalidInvitation, cancelled }
    private enum Page { case code, review, success }

    let configuration: HostedCloudConfiguration
    let eligible: Bool
    let redeem: (String, UIWindow) async throws -> Void
    let finished: () -> Void
    let onDeviceOnlyAfterJoin: () -> Bool

    @Environment(\.dismiss) private var dismiss
    @AccessibilityFocusState private var focusHeading: Bool
    @FocusState private var focusCode: Bool
    @State private var code: String
    @State private var page: Page
    @State private var window: UIWindow?
    @State private var busy = false
    @State private var issue: Failure?
    @State private var unavailable = false

    init(configuration: HostedCloudConfiguration, initialCode: String? = nil, eligible: Bool,
         redeem: @escaping (String, UIWindow) async throws -> Void, finished: @escaping () -> Void,
         onDeviceOnlyAfterJoin: @escaping () -> Bool = { false }) {
        self.configuration = configuration
        self.eligible = eligible
        self.redeem = redeem
        self.finished = finished
        self.onDeviceOnlyAfterJoin = onDeviceOnlyAfterJoin
        let invite = initialCode.flatMap(HostedCloudConfiguration.invitationCode)
        _code = State(initialValue: invite ?? "")
        _page = State(initialValue: invite == nil ? .code : .review)
    }

    var body: some View {
        NavigationStack {
            Form {
                if !eligible || issue == .serverConnected { serverConnected }
                else {
                    switch page {
                    case .code: codeEntry
                    case .review: terms
                    case .success: success
                    }
                }
            }
            .recapGroupedList()
            .listStyle(.insetGrouped)
            .navigationTitle("Recap Cloud")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if eligible && issue != .serverConnected && page == .review {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Back", systemImage: "chevron.left", action: editCode).disabled(busy)
                    }
                }
                if page == .code || !eligible || issue == .serverConnected {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close", systemImage: "xmark", role: .close) { dismiss() }.disabled(busy)
                    }
                }
            }
        }
        .background(WindowAnchor { window = $0 }.frame(width: 0, height: 0).accessibilityHidden(true))
        .interactiveDismissDisabled(busy || page == .success)
    }

    private var codeEntry: some View {
        Group {
            intro("Enter your invitation", detail: "Use the code you were sent, or open the link in your invitation.")
            Section {
                RecapRows {
                    TextField("Invitation code", text: $code)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .focused($focusCode).submitLabel(.continue).onSubmit(continueToTerms)
                        .accessibilityIdentifier("hosted.invitation.code")
                }
            } footer: {
                if issue == .invalidInvitation {
                    Text("That invitation isn’t valid. Check the code, or ask for a new invitation.")
                        .foregroundStyle(.red).accessibilityAddTraits(.updatesFrequently)
                }
            }
            primary("Continue", action: continueToTerms)
                .disabled(HostedCloudConfiguration.invitationCode(code) == nil)
        }
    }

    private var terms: some View {
        Group {
            intro("Try Recap Cloud", detail: "We do the processing for you. No server or AI keys to set up.")
            Section {
                RecapRows {
                    term("About one month free", detail: "Nothing is charged during the test.")
                    term("Your main phone", detail: "If you already use Recap on another phone, joining makes this one your main Recap Cloud phone.")
                    term("About $19 a month later", detail: "Only if you choose to subscribe.")
                }
            }
            Section {
                RecapRows {
                    LabeledContent("Transcription", value: "60 hours")
                    LabeledContent("Recaps", value: "300")
                    LabeledContent("Ask questions", value: "300")
                }
            } header: { Text("Monthly limits").textCase(nil) }
            Section {
                Text(configuration.processingDisclosure)
            } header: { Text("Where recordings are processed").textCase(nil) }
                .listRowBackground(Color.clear)
            if unavailable {
                Section {
                    Label("Couldn’t join Recap Cloud. Try again when connected.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.recapQuiet).accessibilityAddTraits(.updatesFrequently)
                }.listRowBackground(Color.clear)
            }
            if busy {
                Section { ProgressView("Joining the free test…") }.listRowBackground(Color.clear)
            } else {
                primary("Join the Free Test", action: join).disabled(window == nil)
            }
        }
    }

    private var serverConnected: some View {
        Group {
            intro("Keep using your server", detail: "This iPhone is already set up with a server. The free test is for new or phone-only setups. Your setup hasn’t changed.")
            primary("Done") { dismiss() }
        }
    }

    private var success: some View {
        Group {
            intro("You’re in", detail: Self.successDetail(onDeviceOnly: onDeviceOnlyAfterJoin()))
            primary("Done") { finished(); dismiss() }
        }
    }

    static func successDetail(onDeviceOnly: Bool) -> String {
        onDeviceOnly
            ? "Recap Cloud is on. On-Device Only is on in Settings, so new conversations stay on this iPhone until you turn it off."
            : "Recap Cloud is on. You won’t be charged during the test."
    }

    private func intro(_ title: String, detail: String) -> some View {
        Section {
            VStack(alignment: .leading, spacing: RecapSpacing.small) {
                if page == .success {
                    Image(systemName: "checkmark.circle.fill").font(.largeTitle)
                        .foregroundStyle(Color.accentColor).accessibilityHidden(true)
                }
                Text(title).font(.largeTitle.bold()).accessibilityAddTraits(.isHeader).accessibilityFocused($focusHeading)
                Text(detail).foregroundStyle(.recapQuiet)
            }
            .padding(.horizontal, 16)
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
        }
    }

    private func term(_ title: LocalizedStringKey, detail: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: RecapSpacing.xSmall) {
            Text(title)
            Text(detail).font(.subheadline).foregroundStyle(.recapQuiet)
        }.accessibilityElement(children: .combine)
    }

    private func primary(_ title: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Section {
            Button(action: action) {
                Text(title).frame(maxWidth: .infinity, minHeight: RecapStyle.minimumTapTarget).foregroundStyle(.white)
            }
                .buttonStyle(.borderedProminent).buttonBorderShape(.capsule).controlSize(.large)
                // Keep the white label legible against the fill in both appearances.
                .tint(Color(red: 0, green: 0.36, blue: 0.77))
                .listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
        }
    }

    private func continueToTerms() {
        guard let entered = HostedCloudConfiguration.invitationCode(code) else { return }
        code = entered; issue = nil; unavailable = false; focusCode = false
        page = .review; focusHeading = true
    }

    private func editCode() {
        issue = nil; unavailable = false; page = .code; focusCode = true
    }

    private func join() {
        guard eligible, !busy, let window, let entered = HostedCloudConfiguration.invitationCode(code) else { return }
        unavailable = false; busy = true
        Task {
            defer { busy = false }
            do {
                try await redeem(entered, window)
                code = ""; page = .success; focusHeading = true
            } catch Failure.invalidInvitation {
                issue = .invalidInvitation; page = .code; focusCode = true
            } catch Failure.serverConnected {
                issue = .serverConnected; focusHeading = true
            } catch Failure.cancelled {
                // Nothing changed; the same reviewed terms are still visible.
            } catch {
                unavailable = true
            }
        }
    }
}
