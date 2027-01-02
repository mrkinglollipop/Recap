import SwiftUI

extension Notification.Name {
    static let hostedChangeSetupRequested = Notification.Name("recap.hosted.changeSetup")
}

/// Present only when this build has a hosted address. Ordinary builds mount no hosted surface or model.
struct HostedCloudSettingsContext {
    let model: HostedCloudModel
}

private struct HostedCloudSettingsKey: EnvironmentKey {
    static let defaultValue: HostedCloudSettingsContext? = nil
}

extension EnvironmentValues {
    var hostedCloudSettings: HostedCloudSettingsContext? {
        get { self[HostedCloudSettingsKey.self] }
        set { self[HostedCloudSettingsKey.self] = newValue }
    }
}

@MainActor final class HostedCloudUsageModel: ObservableObject {
    enum State: Equatable { case loading, ready(HostedCloudUsage), unavailable, signedOut }
    @Published private(set) var state: State
    private let load: () async throws -> HostedCloudUsage
    private var loading = false

    init(state: State = .loading, load: @escaping () async throws -> HostedCloudUsage) {
        self.state = state
        self.load = load
    }

    func refresh() async {
        guard !loading else { return }
        loading = true; defer { loading = false }
        state = .loading
        do {
            let result = try await load()
            try Task.checkCancellation()
            state = .ready(result)
        } catch is CancellationError {
            // No stale allowance from a cancelled request.
        } catch HostedCloudUsageClient.Failure.signedOut {
            if !Task.isCancelled { state = .signedOut }
        } catch {
            if !Task.isCancelled { state = .unavailable }
        }
    }
}

struct HostedCloudUsageScreen: View {
    @ObservedObject var model: HostedCloudUsageModel
    var changeSetup: (() -> Void)? = nil
    /// Render tests with captured snapshots turn this off; live visits always refresh.
    var refreshOnAppear = true
    @Environment(\.hostedCloudSettings) private var hostedContext
    @State private var window: UIWindow?
    @State private var confirmLeave = false
    @State private var confirmDeletion = false
    @State private var invitation: InvitationPresentation?

    private struct InvitationPresentation: Identifiable {
        let id = UUID()
        let view: HostedInvitationView
    }

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: RecapSpacing.small) {
                    Text("Recap Cloud").font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                    Text("Free test").foregroundStyle(.recapQuiet)
                }
                .padding(.horizontal, 16).listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
            }
            if let cloud = hostedContext?.model {
                HostedCloudUnlessDeleted(cloud: cloud) { usageAndSetup }
                HostedCloudManagementSection(cloud: cloud, window: window,
                                             confirmLeave: $confirmLeave, confirmDeletion: $confirmDeletion,
                                             turnOn: { present(cloud.turnOnInvitation()) },
                                             enterInvitation: { present(cloud.invitation()) })
            } else {
                usageAndSetup
            }
        }.sheet(item: $invitation) { $0.view }
        .background(WindowAnchor { window = $0 }.frame(width: 0, height: 0).accessibilityHidden(true))
        .listStyle(.insetGrouped).recapGroupedList()
        .navigationTitle("Recap Cloud").navigationBarTitleDisplayMode(.inline)
        .task { if model.state == .loading { await model.refresh() } }
        .onAppear {
            if refreshOnAppear, hostedContext?.model.isActive != false { Task { await model.refresh() } }
        }
        .refreshable { await model.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .hostedChangeSetupRequested)) { _ in
            if hostedContext?.model.isEnrolled == true { confirmLeave = true }
        }
        .confirmationDialog("Leave Recap Cloud?", isPresented: $confirmLeave, titleVisibility: .visible) {
            Button("Leave", role: .destructive) { hostedContext?.model.leave() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Hosted processing stops. Your recordings, recaps, existing setup and saved keys stay.")
        }
        .confirmationDialog("Delete hosted account and data?", isPresented: $confirmDeletion, titleVisibility: .visible) {
            Button("Delete Hosted Data", role: .destructive) {
                guard let cloud = hostedContext?.model, let window else { return }
                Task { await cloud.deletion.delete(anchor: window) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This deletes what Recap Cloud stored on its server. Your recordings, recaps, account and saved keys on this iPhone stay. You’ll confirm with Apple first.")
        }
    }

    @ViewBuilder private var usageAndSetup: some View {
        switch model.state {
        case .loading:
            Section("This Month") { RecapRows { ProgressView("Loading usage…") } }
        case .unavailable:
            Section("This Month") {
                RecapRows {
                    VStack(alignment: .leading, spacing: RecapSpacing.xSmall) {
                        Text("Couldn’t load usage")
                        Text("Recording still works.").font(.subheadline).foregroundStyle(.recapQuiet)
                    }
                    Button("Try Again") { Task { await model.refresh() } }
                }
            }
        case .signedOut:
            Section("This Month") {
                RecapRows {
                    VStack(alignment: .leading, spacing: RecapSpacing.xSmall) {
                        Text("Sign in again")
                        Text("Recap Cloud is paused until you sign in again on this iPhone.")
                            .font(.subheadline).foregroundStyle(.recapQuiet)
                    }
                    Button("Check Again") { Task { await model.refresh() } }
                }
            }
        case .ready(let usage):
            month(usage)
            if let notice = HostedCloudUsageNotice.make(from: usage) {
                Section { HostedCloudLimitNotice(notice: notice).listRowBackground(Color.clear) }
            }
        }
        if let changeSetup {
            Section {
                RecapRows {
                    Button(action: changeSetup) {
                        HStack {
                            Text("Change Setup")
                            Spacer()
                            Image(systemName: "chevron.right").font(.footnote).accessibilityHidden(true)
                        }
                        .frame(minHeight: RecapStyle.minimumTapTarget)
                    }
                }
            }
        }
    }

    private func present(_ view: HostedInvitationView?) {
        guard let view else { return }
        invitation = InvitationPresentation(view: view)
    }

    private func month(_ usage: HostedCloudUsage) -> some View {
        let features = HostedCloudFeature.monthly.filter { usage.allowance(for: $0) != nil }
        let noUsage = !features.isEmpty && features.allSatisfy {
            usage.allowance(for: $0)?.used == 0 && usage.allowance(for: $0)?.reserved == 0
        }
        return Section {
            RecapRows {
                if features.isEmpty { Text("Monthly usage isn’t available yet.").foregroundStyle(.recapQuiet) }
                ForEach(features, id: \.self) { feature in
                    if let row = usage.allowance(for: feature) {
                        HostedCloudAllowanceRow(feature: feature, allowance: row, status: usage.status(for: feature),
                                                showReset: usage.monthlyResetAt == nil)
                    }
                }
            }
        } header: { Text("This Month").textCase(nil) } footer: {
            if noUsage || usage.monthlyResetAt != nil || usage.membershipEndsAt != nil {
                VStack(alignment: .leading, spacing: RecapSpacing.xSmall) {
                    if noUsage { Text("No usage yet.") }
                    if let ends = usage.membershipEndsAt {
                        Text(usage.membershipEnded ? "Free month ended \(HostedCloudUsageWords.date(ends))"
                                                   : "Free month ends \(HostedCloudUsageWords.date(ends))")
                    } else if let reset = usage.monthlyResetAt {
                        Text("Resets \(HostedCloudUsageWords.date(reset))")
                    }
                }
            }
        }
    }
}

/// A completed deletion has neither a current allowance nor a setup to leave.
private struct HostedCloudUnlessDeleted<Content: View>: View {
    @ObservedObject var cloud: HostedCloudModel
    @ViewBuilder let content: () -> Content

    var body: some View {
        if !cloud.hasDeletedEnrollment { content() }
    }
}

/// Management lives with usage so leaving and erasure stay visibly separate from ordinary account deletion.
private struct HostedCloudManagementSection: View {
    @ObservedObject var cloud: HostedCloudModel
    let window: UIWindow?
    @Binding var confirmLeave: Bool
    @Binding var confirmDeletion: Bool
    let turnOn: () -> Void
    let enterInvitation: () -> Void
    @ObservedObject private var deletion: HostedDeletionModel

    init(cloud: HostedCloudModel, window: UIWindow?, confirmLeave: Binding<Bool>, confirmDeletion: Binding<Bool>,
         turnOn: @escaping () -> Void, enterInvitation: @escaping () -> Void) {
        self.cloud = cloud; self.window = window; self.turnOn = turnOn; self.enterInvitation = enterInvitation
        _confirmLeave = confirmLeave; _confirmDeletion = confirmDeletion
        _deletion = ObservedObject(wrappedValue: cloud.deletion)
    }

    var body: some View {
        Group {
            if cloud.isEnrolled || deletion.phase != .idle || deletion.hasStoredReceipt {
                Section {
                    RecapRows {
                        if cloud.isEnded {
                            Text("Your free month has ended. New recordings no longer go to Recap Cloud.")
                                .font(.subheadline).foregroundStyle(.recapQuiet)
                        } else if cloud.isActive {
                            Text("Hosted processing is on for new conversations.").font(.subheadline).foregroundStyle(.recapQuiet)
                        } else if cloud.isEnrolled {
                            Text("Recap Cloud is off. Hosted processing stops; your setup is unchanged.")
                                .font(.subheadline).foregroundStyle(.recapQuiet)
                        }
                        if hasUnverifiedRestore {
                            Text("Couldn’t verify an older restore’s recording deletions. Delete Hosted Data removes any recordings this account still has on the test server. Your iPhone library stays.")
                                .font(.subheadline).foregroundStyle(.recapQuiet)
                        }
                        status
                        if case .deleted = deletion.phase, cloud.hasDeletedEnrollment {
                            Button("Have an invitation?", action: enterInvitation)
                                .frame(minHeight: RecapStyle.minimumTapTarget)
                        }
                    }
                } header: { Text("Recap Cloud").textCase(nil) }
                if cloud.isEnrolled, deletion.phase == .idle || isFailure {
                    Section {
                        RecapRows {
                            Button("Delete Hosted Data…", role: .destructive) { confirmDeletion = true }
                                .frame(minHeight: RecapStyle.minimumTapTarget)
                            if cloud.isActive {
                                Button("Leave Recap Cloud") { confirmLeave = true }
                                    .frame(minHeight: RecapStyle.minimumTapTarget)
                            } else if deletion.phase == .idle, !cloud.isEnded {
                                Button("Turn Recap Cloud Back On", action: turnOn)
                                    .frame(minHeight: RecapStyle.minimumTapTarget)
                            }
                        }
                    } footer: {
                        Text("Leaving keeps your library and keys. Deleting hosted data is separate and never erases this iPhone or your ordinary account.")
                    }
                }
            }
        }.task { await deletion.refresh() }
        // Poll only while this screen is open and the receipt is still deleting; leaving cancels the task.
        .task(id: deletion.phase) {
            guard deletion.phase == .deleting else { return }
            await deletion.pollWhileDeleting()
        }
    }

    private var hasUnverifiedRestore: Bool {
        if case .deleted = deletion.phase { return false }
        guard let storage = try? RecapStorage.shared.get(),
              let folders = try? FileManager.default.contentsOfDirectory(atPath: ArchiveRestoreCutover.hostedRecoveryFolder(storage.root).path) else { return false }
        return !folders.isEmpty
    }

    private var isFailure: Bool {
        if case .failed = deletion.phase { return true }
        return deletion.phase == .expired
    }

    @ViewBuilder private var status: some View {
        switch deletion.phase {
        case .idle:
            EmptyView()
        case .working:
            ProgressView("Starting hosted deletion…").accessibilityLabel("Starting hosted deletion")
        case .needsProof:
            VStack(alignment: .leading, spacing: RecapSpacing.xSmall) {
                Text("Confirm with Apple to finish deleting hosted data.")
                Button("Confirm and Delete") {
                    guard let window else { return }
                    Task { await deletion.confirmStoredDeletion(anchor: window) }
                }.frame(minHeight: RecapStyle.minimumTapTarget)
            }
        case .deleting:
            VStack(alignment: .leading, spacing: RecapSpacing.xSmall) {
                Label("Deleting hosted data…", systemImage: "clock")
                Text("You can leave this screen. Your library stays on this iPhone.")
                    .font(.subheadline).foregroundStyle(.recapQuiet)
                Button("Check Status") { Task { await deletion.refresh() } }
                    .frame(minHeight: RecapStyle.minimumTapTarget)
            }.accessibilityElement(children: .combine)
        case .deleted:
            VStack(alignment: .leading, spacing: RecapSpacing.xSmall) {
                Label {
                    Text("Hosted data deleted").foregroundStyle(.primary)
                } icon: {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                }
                Text("Your recordings, recaps, account and saved keys on this iPhone stay.")
                    .font(.subheadline).foregroundStyle(.recapQuiet)
                Text("A new invitation is needed to use Recap Cloud again.")
                    .font(.subheadline).foregroundStyle(.recapQuiet)
            }.accessibilityElement(children: .combine)
        case .expired:
            VStack(alignment: .leading, spacing: RecapSpacing.xSmall) {
                Text("Couldn’t confirm hosted deletion within seven days. It won’t be sent again automatically.")
                Text("Your library on this iPhone is unchanged.").font(.subheadline).foregroundStyle(.recapQuiet)
            }
        case .failed(let message):
            VStack(alignment: .leading, spacing: RecapSpacing.xSmall) {
                Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.recapQuiet)
                    .accessibilityAddTraits(.updatesFrequently)
                if deletion.hasStoredReceipt {
                    Button("Check Status") { Task { await deletion.refresh() } }
                        .frame(minHeight: RecapStyle.minimumTapTarget)
                }
            }
        }
    }
}

private struct HostedCloudAllowanceRow: View {
    let feature: HostedCloudFeature
    let allowance: HostedCloudUsage.Allowance
    let status: HostedCloudUsage.Status
    let showReset: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(alignment: .leading, spacing: RecapSpacing.small) {
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: RecapSpacing.xSmall) { name; amounts }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack { name.fixedSize(); Spacer(minLength: RecapSpacing.small); amounts.fixedSize() }
                    VStack(alignment: .leading, spacing: RecapSpacing.xSmall) { name; amounts }
                }
            }
            ProgressView(value: allowance.fractionUsed)
                .tint(isLow ? .orange : Color.secondary)
                .accessibilityHidden(true)
            if showReset, let reset = allowance.resetAt {
                Text("Resets \(HostedCloudUsageWords.date(reset))").font(.footnote).foregroundStyle(.recapQuiet)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var name: some View { Text(HostedCloudUsageWords.label(feature)) }
    private var amounts: some View {
        HStack(spacing: RecapSpacing.xSmall) {
            Text("\(HostedCloudUsageWords.units(allowance.remaining, for: feature)) left").fontWeight(.semibold)
            Text("of \(HostedCloudUsageWords.units(allowance.limit, for: feature))").font(.footnote).foregroundStyle(.recapQuiet)
        }.monospacedDigit()
    }

    private var isLow: Bool {
        if case .paused = status { return true }
        return status == .near
    }
}

struct HostedCloudLimitNotice: View {
    let notice: HostedCloudUsageNotice
    var viewUsage: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: RecapSpacing.xSmall) {
            Label { Text(notice.title).font(.headline) } icon: {
                Image(systemName: "clock").foregroundStyle(.orange).accessibilityHidden(true)
            }
            Text(notice.detail).foregroundStyle(.recapQuiet)
            if let viewUsage { Button("View Usage", action: viewUsage).frame(minHeight: RecapStyle.minimumTapTarget) }
        }
    }
}

struct HostedCloudHomeNotice: View {
    @ObservedObject var model: HostedCloudUsageModel
    var audioWait: ServerProcessingEngine.HostedAudioWait? = nil
    let viewUsage: () -> Void

    var body: some View {
        if let audioWait, let notice = HostedCloudUsageNotice.make(from: audioWait) {
            Section { HostedCloudLimitNotice(notice: notice, viewUsage: viewUsage) }
        } else if case .ready(let usage) = model.state, let notice = HostedCloudUsageNotice.make(from: usage),
                  notice != .membershipEnded || HostedCloudUsageNotice.showsEndedOnHome(endsAt: usage.membershipEndsAt) {
            Section { HostedCloudLimitNotice(notice: notice, viewUsage: viewUsage) }
        } else if model.state == .signedOut {
            Section {
                HostedCloudLimitNotice(notice: .init(title: "Sign in again",
                    detail: "Recap Cloud is paused until you sign in again on this iPhone."), viewUsage: viewUsage)
            }
        }
    }
}

/// Observes membership so a home notice disappears on leaving or erasure without touching ordinary Home rows.
struct HostedCloudHomeNoticeSlot: View {
    @ObservedObject var cloud: HostedCloudModel
    let viewUsage: () -> Void
    @State private var audioWait: ServerProcessingEngine.HostedAudioWait?

    var body: some View {
        if cloud.isActive {
            Group {
                if cloud.showsEndedOnHome {
                    Section { HostedCloudLimitNotice(notice: .membershipEnded, viewUsage: viewUsage) }
                } else if !cloud.isEnded {
                    HostedCloudHomeNotice(model: cloud.usage, audioWait: audioWait, viewUsage: viewUsage)
                }
            }
            .task(id: cloud.isActive) {
                reloadAudioWait()
                await cloud.usage.refresh()
            }
            .onReceive(NotificationCenter.default.publisher(for: ServerProcessingEngine.hostedAudioChanged)) { _ in
                reloadAudioWait()
            }
        }
    }

    private func reloadAudioWait() {
        audioWait = try? ServerProcessingEngine.current?.hostedAudioWait()
    }
}

struct HostedCloudUsageNotice: Equatable {
    let title: String
    let detail: String

    /// The same pause wording the Usage screen shows, for one feature without having to read the others.
    static func paused(_ feature: HostedCloudFeature, resetAt: Int64?) -> Self {
        let item = feature == .ask ? "Ask" : HostedCloudUsageWords.name(feature)
        return Self(title: "Cloud \(item) paused", detail: detail(reset: resetAt, paused: true))
    }

    static func servicePaused() -> Self {
        Self(title: "Recap Cloud paused", detail: detail(reset: nil, paused: true))
    }

    static let membershipEnded = HostedCloudUsageNotice(
        title: "Your free month of Recap Cloud has ended",
        detail: "Your conversations are on this iPhone. Recordings stay on the test server until you delete them.")

    static let endedHomeWindowMs: Int64 = 7 * 24 * 60 * 60 * 1000

    /// Home shows the ended notice only for the first seven days; Settings keeps saying it.
    static func showsEndedOnHome(endsAt: Int64?, now: Int64 = HostedCloudMembership.nowMilliseconds()) -> Bool {
        guard let endsAt else { return true }
        return now < endsAt + endedHomeWindowMs
    }

    static func make(from wait: ServerProcessingEngine.HostedAudioWait) -> Self? {
        if wait.reason == "hosted-audio-too-long" {
            return Self(title: "Recording too long for Cloud transcription", detail: detail(reset: nil, paused: true))
        }
        let reason: String
        if wait.reason == "hosted-pause:membership-ended" { return membershipEnded }
        switch wait.reason {
        case "hosted-pause:quota-exceeded": reason = "Monthly transcription allowance used."
        case "hosted-pause:spending-paused": reason = "The test server’s processing budget is paused."
        case "hosted-pause:hosted-disabled": reason = "The test server has turned off transcription."
        default: return nil
        }
        let reset = wait.resetAt.map {
            let date = Date(timeIntervalSince1970: Double($0) / 1000).formatted(date: .abbreviated, time: .shortened)
            return "Resets \(date). "
        } ?? ""
        return Self(title: "Cloud transcription paused",
                    detail: reset + reason + " Recording continues. Audio stays on this iPhone.")
    }

    static func make(from usage: HostedCloudUsage) -> Self? {
        if usage.membershipEnded { return membershipEnded }
        let features = HostedCloudFeature.monthly + [.summary]
        if features.contains(where: { usage.status(for: $0) == .servicePaused }) {
            return servicePaused()
        }
        for feature in features {
            if case .paused(let reset) = usage.status(for: feature) {
                return paused(feature, resetAt: reset)
            }
        }
        for feature in HostedCloudFeature.monthly where usage.status(for: feature) == .near {
            if let allowance = usage.allowance(for: feature) {
                let remaining = HostedCloudUsageWords.units(allowance.remaining, for: feature, abbreviated: false)
                let item = HostedCloudUsageWords.name(feature)
                let title = feature == .audio ? "\(remaining) of Cloud transcription left" : "\(remaining) Cloud \(item) left"
                return Self(title: title, detail: detail(reset: allowance.resetAt, paused: false))
            }
        }
        return nil
    }

    private static func detail(reset: Int64?, paused: Bool) -> String {
        let safe = paused ? "Recording continues. Audio stays on this iPhone." : "Recording continues."
        return reset.map { "Resets \(HostedCloudUsageWords.date($0)). \(safe)" } ?? safe
    }
}

enum HostedCloudUsageWords {
    static func label(_ feature: HostedCloudFeature) -> String {
        switch feature {
        case .audio: return "Transcription"
        case .recap: return "Recaps"
        case .ask: return "Ask questions"
        case .summary: return "Background summaries"
        }
    }

    static func name(_ feature: HostedCloudFeature) -> String {
        feature == .ask ? "Ask questions" : label(feature).lowercased()
    }

    static func units(_ value: Int64, for feature: HostedCloudFeature, abbreviated: Bool = true) -> String {
        guard feature == .audio else { return value.formatted() }
        guard value > 0 else { return "0 \(abbreviated ? "h" : "hours")" }
        if value < 60_000 { return abbreviated ? "<1 min" : "Less than 1 minute" }
        let totalMinutes = value / 60_000
        let hours = totalMinutes / 60, minutes = totalMinutes % 60
        if hours == 0 {
            return "\(minutes.formatted()) \(abbreviated ? "min" : minutes == 1 ? "minute" : "minutes")"
        }
        if abbreviated {
            return minutes == 0 ? "\(hours.formatted()) h" : "\(hours.formatted()) h \(minutes.formatted()) min"
        }
        let hourText = "\(hours.formatted()) \(hours == 1 ? "hour" : "hours")"
        guard minutes > 0 else { return hourText }
        return hourText + " \(minutes.formatted()) \(minutes == 1 ? "minute" : "minutes")"
    }

    static func date(_ value: Int64) -> String {
        Date(timeIntervalSince1970: Double(value) / 1000).formatted(date: .abbreviated, time: .omitted)
    }
}
