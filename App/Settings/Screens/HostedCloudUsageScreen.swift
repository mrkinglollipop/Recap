import SwiftUI

/// Supplied only by live enrollment. Ordinary app screens do not mount or load a hosted usage model.
struct HostedCloudSettingsContext {
    let usage: HostedCloudUsageModel
    let changeSetup: () -> Void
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
    enum State: Equatable { case loading, ready(HostedCloudUsage), unavailable }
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

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: RecapSpacing.small) {
                    Text("Recap Cloud").font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                    Text("Free test").foregroundStyle(.recapQuiet)
                }
                .listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
            }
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
        .listStyle(.insetGrouped).recapGroupedList()
        .navigationTitle("Recap Cloud").navigationBarTitleDisplayMode(.inline)
        .task { if model.state == .loading { await model.refresh() } }
        .onAppear { if refreshOnAppear { Task { await model.refresh() } } }
        .refreshable { await model.refresh() }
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
            if noUsage || usage.monthlyResetAt != nil {
                VStack(alignment: .leading, spacing: RecapSpacing.xSmall) {
                    if noUsage { Text("No usage yet.") }
                    if let reset = usage.monthlyResetAt { Text("Resets \(HostedCloudUsageWords.date(reset))") }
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
    let viewUsage: () -> Void

    var body: some View {
        if case .ready(let usage) = model.state, let notice = HostedCloudUsageNotice.make(from: usage) {
            Section { HostedCloudLimitNotice(notice: notice, viewUsage: viewUsage) }
        }
    }
}

struct HostedCloudUsageNotice {
    let title: String
    let detail: String

    static func make(from usage: HostedCloudUsage) -> Self? {
        let features = HostedCloudFeature.monthly + [.summary]
        if features.contains(where: { usage.status(for: $0) == .servicePaused }) {
            return Self(title: "Recap Cloud paused", detail: "Recording continues. Audio stays on this iPhone.")
        }
        for feature in features {
            if case .paused(let reset) = usage.status(for: feature) {
                let item = feature == .ask ? "Ask" : HostedCloudUsageWords.name(feature)
                return Self(title: "Cloud \(item) paused", detail: detail(reset: reset, paused: true))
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

private enum HostedCloudUsageWords {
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
        if value > 0 && value < 60_000 { return abbreviated ? "<1 min" : "Less than 1 minute" }
        if value > 0 && value < 3_600_000 {
            let minutes = value / 60_000
            return "\(minutes.formatted()) \(abbreviated ? "min" : minutes == 1 ? "minute" : "minutes")"
        }
        let hours = value / 3_600_000
        return "\(hours.formatted()) \(abbreviated ? "h" : hours == 1 ? "hour" : "hours")"
    }

    static func date(_ value: Int64) -> String {
        Date(timeIntervalSince1970: Double(value) / 1000).formatted(date: .abbreviated, time: .omitted)
    }
}
