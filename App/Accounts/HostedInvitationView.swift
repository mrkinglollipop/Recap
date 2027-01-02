import SwiftUI

/// One limit row shown before joining. Only features the server advertises are promised.
struct HostedInvitationLimit: Equatable {
    let title: String
    let value: String
}

enum HostedInvitationLimits {
    static let all: [HostedInvitationLimit] = [
        .init(title: "Transcription", value: "60 hours"),
        .init(title: "Recaps", value: "300"),
        .init(title: "Ask questions", value: "300")
    ]

    static func rows(for offers: Set<String>) -> [HostedInvitationLimit] {
        all.filter { row in
            switch row.title {
            case "Transcription": return offers.contains(HostedCloudFeature.audio.rawValue)
            case "Recaps": return offers.contains(HostedCloudFeature.recap.rawValue)
            case "Ask questions": return offers.contains(HostedCloudFeature.ask.rawValue)
            default: return false
            }
        }
    }
}

/// Collects consent before giving the code to the enrollment service. No recording, account setup,
/// or provider choice belongs to this view.
struct HostedInvitationView: View {
    enum Failure: Error, Equatable { case serverConnected, invalidInvitation, notEnrolled, differentAccount, unavailable, cancelled }
    enum Purpose: Equatable { case join, turnOn }
    private enum Page { case code, review, success }

    let configuration: HostedCloudConfiguration
    let eligible: Bool
    let purpose: Purpose
    let redeem: (String, UIWindow) async throws -> Void
    let finished: () -> Void
    let onDeviceOnlyAfterJoin: () -> Bool
    /// Reads the feature list the server advertises; nil keeps the printed preview limits without a request.
    let offers: (() async -> Set<String>?)?

    private enum OfferState { case checking, ready(Set<String>), unknown }
    @Environment(\.dismiss) private var dismiss
    @AccessibilityFocusState private var focusHeading: Bool
    @FocusState private var focusCode: Bool
    @State private var code: String
    @State private var page: Page
    @State private var window: UIWindow?
    @State private var busy = false
    @State private var issue: Failure?
    @State private var unavailable = false
    @State private var offerState: OfferState = .checking

    init(configuration: HostedCloudConfiguration, initialCode: String? = nil, purpose: Purpose = .join, eligible: Bool,
         redeem: @escaping (String, UIWindow) async throws -> Void, finished: @escaping () -> Void,
         onDeviceOnlyAfterJoin: @escaping () -> Bool = { false },
         offers: (() async -> Set<String>?)? = nil) {
        self.configuration = configuration
        self.eligible = eligible
        self.purpose = purpose
        self.redeem = redeem
        self.finished = finished
        self.onDeviceOnlyAfterJoin = onDeviceOnlyAfterJoin
        self.offers = offers
        let invite = purpose == .join ? initialCode.flatMap(HostedCloudConfiguration.invitationCode) : nil
        _code = State(initialValue: invite ?? "")
        _page = State(initialValue: purpose == .turnOn ? .review : (invite == nil ? .code : .review))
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
                if purpose == .join && eligible && issue != .serverConnected && page == .review {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Back", systemImage: "chevron.left", action: editCode).disabled(busy)
                    }
                }
                if page == .code || (purpose == .turnOn && page == .review) || !eligible || issue == .serverConnected {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close", systemImage: "xmark", role: .close) { dismiss() }.disabled(busy)
                    }
                }
            }
        }
        .background(WindowAnchor { window = $0 }.frame(width: 0, height: 0).accessibilityHidden(true))
        .interactiveDismissDisabled(busy || page == .success)
        .task(id: page == .review) {
            guard page == .review, let offers, case .checking = offerState else { return }
            let result = await offers()
            guard !Task.isCancelled else { return }
            offerState = result.map(OfferState.ready) ?? .unknown
        }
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
            intro(termsTitle, detail: "We do the processing for you. No server or AI keys to set up.")
            Section {
                RecapRows {
                    term("About one month free", detail: "Nothing is charged during the test. Recordings stay on the test server until you delete them.")
                    term("Your main phone", detail: "If you already use Recap on another phone, joining makes this one your main Recap Cloud phone.")
                    if purpose == .turnOn {
                        term("While it was off", detail: "Recordings made while Recap Cloud was off stay off it.")
                    }
                    term("After the free month", detail: "Recap Cloud ends and your library stays on this iPhone. Everything on the phone stays free.")
                    term("About $19 a month later", detail: "Only if you choose to subscribe.")
                }
            }
            Section {
                RecapRows {
                    if offers == nil {
                        ForEach(HostedInvitationLimits.all, id: \.title) { row in
                            LabeledContent(row.title, value: row.value)
                        }
                    } else {
                        switch offerState {
                        case .checking:
                            ProgressView("Checking what’s included…")
                        case .unknown:
                            Text("Limits are shown in Settings after you join.").foregroundStyle(.recapQuiet)
                        case .ready(let offered):
                            let rows = HostedInvitationLimits.rows(for: offered)
                            if rows.isEmpty {
                                Text("Limits are shown in Settings after you join.").foregroundStyle(.recapQuiet)
                            } else {
                                ForEach(rows, id: \.title) { row in
                                    LabeledContent(row.title, value: row.value)
                                }
                            }
                        }
                    }
                }
            } header: { Text("Monthly limits").textCase(nil) }
            Section {
                Text(configuration.processingDisclosure)
            } header: { Text("Where recordings are processed").textCase(nil) }
                .listRowBackground(Color.clear)
            if issue == .notEnrolled {
                Section {
                    Label("This account isn’t in the free test anymore. Ask for a new invitation.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.recapQuiet).accessibilityAddTraits(.updatesFrequently)
                }.listRowBackground(Color.clear)
            }
            if issue == .differentAccount {
                Section {
                    Label("Sign in with the Apple Account you used to join Recap Cloud.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.recapQuiet).accessibilityAddTraits(.updatesFrequently)
                }.listRowBackground(Color.clear)
            }
            if unavailable {
                Section {
                    Label(unavailableText, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.recapQuiet).accessibilityAddTraits(.updatesFrequently)
                }.listRowBackground(Color.clear)
            }
            if busy {
                Section { ProgressView(busyTitle) }.listRowBackground(Color.clear)
            } else {
                primary(primaryTitle, action: join).disabled(window == nil)
            }
        }
    }

    private var termsTitle: LocalizedStringKey { purpose == .turnOn ? "Turn Recap Cloud Back On" : "Try Recap Cloud" }
    private var primaryTitle: LocalizedStringKey { purpose == .turnOn ? "Turn Recap Cloud Back On" : "Join the Free Test" }
    private var busyTitle: LocalizedStringKey { purpose == .turnOn ? "Turning on Recap Cloud…" : "Joining the free test…" }
    private var unavailableText: LocalizedStringKey {
        purpose == .turnOn ? "Couldn’t turn on Recap Cloud. Try again when connected." : "Couldn’t join Recap Cloud. Try again when connected."
    }
    private var successTitle: LocalizedStringKey { purpose == .turnOn ? "You’re back in" : "You’re in" }

    private var serverConnected: some View {
        Group {
            intro("Keep using your server", detail: "This iPhone is already set up with a server. The free test is for new or phone-only setups. Your setup hasn’t changed.")
            primary("Done") { dismiss() }
        }
    }

    private var success: some View {
        Group {
            intro(successTitle, detail: Self.successDetail(onDeviceOnly: onDeviceOnlyAfterJoin()))
            primary("Done") { finished(); dismiss() }
        }
    }

    static func successDetail(onDeviceOnly: Bool) -> String {
        onDeviceOnly
            ? "Recap Cloud is on. On-Device Only is on in Settings, so new conversations stay on this iPhone until you turn it off."
            : "Recap Cloud is on. You won’t be charged during the test."
    }

    private func intro(_ title: LocalizedStringKey, detail: String) -> some View {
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
        guard eligible, !busy, let window else { return }
        let entered: String
        if purpose == .turnOn { entered = "" }
        else {
            guard let value = HostedCloudConfiguration.invitationCode(code) else { return }
            entered = value
        }
        issue = nil; unavailable = false; busy = true
        Task {
            defer { busy = false }
            do {
                try await redeem(entered, window)
                if purpose == .join { code = "" }
                page = .success; focusHeading = true
            } catch Failure.invalidInvitation {
                if purpose == .turnOn { issue = .notEnrolled }
                else { issue = .invalidInvitation; page = .code; focusCode = true }
            } catch Failure.notEnrolled {
                issue = .notEnrolled
            } catch Failure.differentAccount {
                issue = .differentAccount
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
