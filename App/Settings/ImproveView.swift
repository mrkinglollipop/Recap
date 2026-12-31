import SwiftUI

/// Improve Recaps (mock 5h; SO-B links to it from AI). While it runs (SO-F part 3): a bar, the
/// conversation being improved now, the time left from the average time per recap so far, and the
/// credit spent against the estimate. The live route does not stream, so the bar steps per recap.
struct ImproveView: View {
    @ObservedObject var model: SpendingModel
    var refreshAutomatically = true
    var title = "Improve Recaps"
    /// The clock for "time left"; render tests pin it.
    var now: () -> Int64 = { SpendingModel.now }
    var body: some View {
        Form { RecapRows {
            if let progress = model.progress, progress.running {
                ImproveProgressSection(progress: progress, now: now())
                Section {
                    Button("Cancel") { Task { await model.cancelImprove() } }.buttonStyle(SpendButtonStyle(secondary: true)).disabled(model.busy || progress.cancelled)
                        .listRowBackground(Color.clear).listRowInsets(EdgeInsets())
                } footer: { Text("Finished recaps stay.") }
            } else if let plan = model.plan {
                if let progress = model.progress, progress.cancelled {
                    Section { Label("Stopped. \(progress.done) recaps improved.", systemImage: "checkmark.circle") }
                }
                if plan.extractCount == 0 && plan.rollupCount == 0 { Section { Label("Everything is up to date.", systemImage: "checkmark.circle") } }
                Section {
                    LabeledContent("Model", value: ImproveView.modelTitle(plan.settings))
                    if plan.extractCount > 0 { LabeledContent { Text(String(plan.extractCount)) } label: { SpendRowTitle(title: "Recaps to Improve", subtitle: model.reasons.line) } }
                    else if plan.rollupCount > 0 { LabeledContent { Text(String(plan.rollupCount)) } label: { SpendRowTitle(title: "Summaries to Rebuild", subtitle: "Made with an older model") } }
                } footer: { Text("Your edits stay.") }
                if plan.extractCount > 0 || plan.rollupCount > 0 {
                    Section {
                        Button { model.beginImprove() } label: {
                            VStack(spacing: 2) {
                                Text(plan.extractCount > 0 ? "Improve \(plan.extractCount) \(plan.extractCount == 1 ? "Recap" : "Recaps")" : "Rebuild \(plan.rollupCount) \(plan.rollupCount == 1 ? "Summary" : "Summaries")")
                                Text(estimate(plan)).font(.footnote.weight(.regular)).opacity(0.75)
                            }
                        }.buttonStyle(SpendButtonStyle()).disabled(model.busy || model.settings.onDeviceOnly || !model.canImprove(plan))
                            .listRowBackground(Color.clear).listRowInsets(EdgeInsets())
                    } footer: {
                        if model.settings.onDeviceOnly { Text("Turn off On-device only to improve recaps.") }
                        else if !model.canImprove(plan) { Text("Save your API key first.") }
                        else if plan.estimateMicroUSD == nil && plan.extractCount > 0 && !model.threshold.isNoLimit { Text("Updates wait while this runs.") }
                    }
                }
            }
            if let error = model.error { Section { Text(error) } }
        } }.recapGroupedList().navigationTitle(title).navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $model.confirming) { ImproveConfirmSheet(model: model) }
            .task {
                guard refreshAutomatically else { return }
                while !Task.isCancelled { model.refresh(); do { try await Task.sleep(for: .seconds(2)) } catch { break } }
            }
    }
    static func modelTitle(_ settings: ConversationBuilder.JobSettings) -> String {
        if settings.provider == ProcessingProvider.ownModel.rawValue { return "Your Own Model" }
        return AIModels.vendor(of: settings.model) == nil ? settings.model : AIModels.title(model: settings.model)
    }
    private func estimate(_ plan: ImprovePlan) -> String {
        if plan.settings.provider == ProcessingProvider.ownModel.rawValue { return "No paid key is used" }
        guard let cost = plan.estimateMicroUSD else { return plan.extractCount > 0 ? "Cost not known yet" : "" }
        return "About \(SpendOverview.dollars(cost))" + (plan.needsExtraConfirmation ? " · over your limit" : plan.route == "batch" && model.context.batchUsable ? " · about a day" : "")
    }
}

/// The running block: what Improve is doing now, and how far along it is.
struct ImproveProgressSection: View {
    let progress: ImproveProgress
    let now: Int64
    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                Text(progress.cancelled ? "Stopping. Finished recaps stay." : "Improving \(progress.total) \(progress.total == 1 ? "recap" : "recaps")")
                    .font(.headline)
                ProgressView(value: progress.fraction)
                    .accessibilityLabel("Recaps improved")
                    .accessibilityValue("\(progress.done) of \(progress.total)")
                Text("\(progress.done) of \(progress.total) done").font(.footnote).foregroundStyle(.secondary).monospacedDigit()
            }.padding(.vertical, 6)
            if let title = progress.currentTitle {
                LabeledContent {
                    if let start = progress.currentStart { Text(Self.when(start, now: now)) }
                } label: { SpendRowTitle(title: "Now", subtitle: title) }
            }
            LabeledContent("Time Left", value: timeLeft)
            LabeledContent("Credit", value: credit)
        }
    }
    private var timeLeft: String {
        if progress.route == "batch" { return "About a day" }
        guard let ms = progress.remainingMs(now: now) else { return "Estimating…" }
        let minutes = Int((Double(ms) / 60_000).rounded(.up))
        if minutes <= 1 { return "Under a minute" }
        if minutes < 60 { return "About \(minutes) min" }
        let hours = Double(minutes) / 60
        return "About \(hours < 10 ? String(format: "%.1f", hours) : String(Int(hours.rounded()))) h"
    }
    private var credit: String {
        let spent = SpendOverview.dollars(progress.spentMicroUSD)
        return progress.estimateMicroUSD.map { "\(spent) of about \(SpendOverview.dollars($0))" } ?? spent
    }
    static func when(_ start: Int64, now: Int64) -> String {
        let date = Date(timeIntervalSince1970: Double(start) / 1000)
        if Calendar.current.isDate(date, inSameDayAs: Date(timeIntervalSince1970: Double(now) / 1000)) { return date.formatted(date: .omitted, time: .shortened) }
        return date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute())
    }
}

struct ImproveConfirmSheet: View {
    @ObservedObject var model: SpendingModel
    var body: some View {
        NavigationStack {
            if let plan = model.plan {
                Form { RecapRows {
                    if model.changedPlan { Text("Now \(plan.extractCount) recaps. Review before starting.") }
                    Section {
                        LabeledContent("Cost", value: plan.settings.provider == ProcessingProvider.ownModel.rawValue ? "No paid key" :
                                       plan.estimateMicroUSD.map { "about \(SpendOverview.dollars($0))" } ?? "Not known")
                        if !plan.needsExtraConfirmation {
                            if plan.settings.provider == ProcessingProvider.ownModel.rawValue {
                                LabeledContent("Starts", value: "When your computer answers")
                            } else if plan.route == "batch" && model.context.batchUsable {
                                LabeledContent("Ready In", value: "About a Day")
                            } else {
                                LabeledContent { Text("Right away") } label: { SpendRowTitle(title: "Starts", subtitle: model.routeReason) }
                            }
                        }
                    }
                    if plan.needsExtraConfirmation { Label("You’re over your \(SpendUI.limit(model.threshold.microUSD)) limit.", systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                    else if plan.estimateMicroUSD == nil && !model.threshold.isNoLimit { Text("Updates wait while this runs.").foregroundStyle(.secondary) }
                    Section {
                        Button(plan.needsExtraConfirmation ? "Improve Anyway" : "Improve \(plan.extractCount) Recaps") { model.queueImprove(confirmed: true) }
                            .buttonStyle(SpendButtonStyle()).disabled(model.busy || model.settings.onDeviceOnly || !model.canImprove(plan))
                        Button("Cancel") { model.confirming = false }.buttonStyle(SpendButtonStyle(secondary: true))
                    }.listRowBackground(Color.clear).listRowInsets(EdgeInsets())
                    if let error = model.error { Text(error) }
                } }.scrollContentBackground(.hidden).navigationTitle("Improve \(plan.extractCount) Recaps?").navigationBarTitleDisplayMode(.inline)
            }
        }.presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
    }
}

/// Settings › AI › Redo All Recaps: every recap written again on the current model and prompt.
/// Library-wide, so it always shows the count and estimate before anything is queued.
struct RedoAllRecapsScreen: View {
    @StateObject private var spending: SpendingModel
    init(provider: ProviderSettings) {
        _spending = StateObject(wrappedValue: SpendingModel(settings: provider, defaults: provider.defaults,
                                                            improveScope: .everything, forceImprove: true))
    }
    var body: some View { ImproveView(model: spending, title: "Redo All Recaps") }
}
