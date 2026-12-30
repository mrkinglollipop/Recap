import SwiftUI

/// Spending (SO-F, mock 7): the month's spend, bar, limit and reset date, with Monthly Limit in
/// the same card; the over-limit block only when over; Claude Accounts, one row per account;
/// OpenRouter (Credit Left, Warn Me Below) only when a key is saved; then Details. With No Limit
/// there is no limit line, no bar cap and no over-limit block; the spend and breakdown still show.
/// Cheaper Route and Improve Recaps moved to AI (SO-B links to them).
struct SpendingView: View {
    @Environment(\.askScreenHandoff) private var askHandoff
    @ObservedObject var model: SpendingModel
    @ObservedObject var balance: OpenRouterBalance = .shared
    var refreshOnAppear = true
    @State private var limit = false
    @State private var warning = false
    @State private var updates = false
    @State private var details = false
    var body: some View {
        Form { RecapRows {
            if let overview = model.overview {
                let noLimit = overview.thresholdMicroUSD == SpendThreshold.noLimit
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Spent this month").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                        Text(SpendOverview.dollars(overview.month.totalMicroUSD)).font(.system(.largeTitle, design: .rounded).weight(.bold))
                            .foregroundStyle(overview.over ? .orange : .primary).monospacedDigit()
                        if overview.month.unreportedMicroUSD >= 5_000 {
                            Text("Plus about \(SpendOverview.dollars(overview.month.unreportedMicroUSD)) not reported").font(.footnote).foregroundStyle(.secondary)
                        }
                        if !noLimit {
                            ProgressView(value: min(Double(overview.month.totalMicroUSD), Double(overview.thresholdMicroUSD)), total: Double(overview.thresholdMicroUSD))
                                .tint(overview.month.totalMicroUSD >= overview.thresholdMicroUSD / 10 * 8 ? .orange : .primary)
                                .accessibilityLabel("Spent this month against your limit")
                                .accessibilityValue("\(SpendOverview.dollars(overview.month.totalMicroUSD)) of \(SpendOverview.dollars(overview.thresholdMicroUSD))")
                        }
                        Group {
                            if noLimit { Text("Resets \(model.resetDate)") }
                            else {
                                ViewThatFits(in: .horizontal) {
                                    HStack { Text("\(SpendUI.limit(overview.thresholdMicroUSD)) limit"); Spacer(); Text("Resets \(model.resetDate)") }
                                    VStack(alignment: .leading) { Text("\(SpendUI.limit(overview.thresholdMicroUSD)) limit"); Text("Resets \(model.resetDate)") }
                                }
                            }
                        }.font(.footnote).foregroundStyle(.secondary)
                        if !noLimit && !overview.over && !model.held.isEmpty && model.holdStatus?.noEstimate != true {
                            Text("\(model.held.count) updates wait: running work could pass your limit.").font(.footnote).foregroundStyle(.orange)
                        }
                    }.padding(.vertical, 8)
                    Button { limit = true } label: { SpendLinkRow(title: "Monthly Limit", value: SpendUI.limit(overview.thresholdMicroUSD)) }
                        .foregroundStyle(.primary)
                }
                if !noLimit && (overview.over || (!model.held.isEmpty && model.holdStatus?.noEstimate == true)) {
                    Section {
                        VStack(alignment: .leading, spacing: 14) {
                            Label {
                                if model.holdStatus?.noEstimate == true && !overview.over {
                                    Text("\(model.held.count) updates wait until running work has a price.")
                                } else {
                                    Text("**Over your \(SpendUI.limit(overview.thresholdMicroUSD)) limit.** Updates wait until \(model.resetDate). Questions and new conversations still go through.")
                                }
                            } icon: { Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange) }
                            if !model.held.isEmpty { Button("See the \(model.held.count) Waiting") { updates = true }.buttonStyle(.borderedProminent) }
                        }.padding(.vertical, 4)
                    }
                }
                let accounts = model.claudeAccounts
                if !accounts.isEmpty {
                    Section("Claude Accounts") {
                        ForEach(accounts, id: \.id) { account in
                            LabeledContent(account.name, value: SpendOverview.dollars(overview.month.claudeAccounts[account.id] ?? 0))
                        }
                    }
                }
                if balance.hasKey {
                    Section {
                        if let billed = balance.monthUsage { LabeledContent("Billed This Month", value: SpendOverview.dollars(billed)) }
                        LabeledContent("Credit Left") { Text(balance.remaining.map(SpendOverview.dollars) ?? (balance.loading ? "Refreshing…" : "Not available")) }
                        Button { warning = true } label: { SpendLinkRow(title: "Warn Me Below", value: SpendUI.limit(balance.warningMicroUSD)) }.foregroundStyle(.primary)
                    } header: { Text("OpenRouter") } footer: {
                        let billedNote: String? = balance.monthUsage == nil ? nil : "Billed is OpenRouter’s own total for this key, the Recap server’s transcription included."
                        let notes: [String] = [billedNote, balance.message].compactMap { $0 }
                        if !notes.isEmpty { Text(notes.joined(separator: " ")) }
                    }
                }
                Section { Button { details = true } label: { SpendLinkRow(title: "Details", value: "") }.foregroundStyle(.primary) }
            } else if model.error == nil { ProgressView("Loading spending") }
            if let error = model.error { Section { Text(error); Button("Try Again") { model.refresh() } } }
        } }.recapGroupedList()
        .navigationTitle("Spending").navigationBarTitleDisplayMode(.inline)
        .navigationDestination(isPresented: $updates) { UpdatesWaitingView(model: model) }
        .navigationDestination(isPresented: $details) { SpendingDetailsView(model: model, refreshOnAppear: refreshOnAppear) }
        .hostedSheet(isPresented: $limit) { MonthlyLimitSheet(current: model.threshold.microUSD, spent: model.overview?.month.totalMicroUSD ?? 0, save: model.saveLimit) }
        .hostedSheet(isPresented: $warning) { WarningAmountSheet(balance: balance) }
        .task { if refreshOnAppear { model.refresh(); if !askHandoff { await balance.refresh(screenOpen: true) } } }
        .refreshable { model.refresh(); await balance.refresh(screenOpen: true) }
    }
}

/// Spending › Details (mock 7a): this month's breakdown, only the providers used this month
/// (R152), "Ask" labelled Questions (R159), and Not Sent Yet.
struct SpendingDetailsView: View {
    @ObservedObject var model: SpendingModel
    var refreshOnAppear = true
    var body: some View {
        Form { RecapRows {
            if let overview = model.overview {
                let month = overview.month
                Section("This Month") {
                    let used = model.recapProviders
                    if used.count <= 1 {
                        LabeledContent("Recaps", value: SpendOverview.dollars(month.claudeMicroUSD + month.openAIMicroUSD + month.googleMicroUSD + month.xaiMicroUSD + month.openRouterMicroUSD))
                    } else {
                        ForEach(used, id: \.self) { provider in
                            LabeledContent { Text(SpendOverview.dollars(SpendingModel.recapSpend(month, provider))) } label: {
                                SpendRowTitle(title: "Recaps", subtitle: provider.title)
                            }
                        }
                    }
                    LabeledContent { Text(SpendOverview.dollars(month.askMicroUSD)) } label: {
                        SpendRowTitle(title: "Questions", subtitle: "\(month.askCalls) \(month.askCalls == 1 ? "request" : "requests")")
                    }
                    if month.keyTestCalls > 0 { LabeledContent("Key Checks", value: SpendOverview.dollars(month.keyTestMicroUSD)) }
                    LabeledContent("Requests", value: String(month.calls))
                    LabeledContent {
                        Text(String(month.unknownCost))
                    } label: {
                        SpendRowTitle(title: "Cost Not Reported", subtitle: SpendUI.unreported(month))
                    }
                }
                if !model.kinds.isEmpty {
                    Section {
                        ForEach(model.kinds) { kind in
                            LabeledContent {
                                Text("\(SpendOverview.dollars(kind.today)) · \(SpendOverview.dollars(kind.month))").monospacedDigit()
                            } label: {
                                SpendRowTitle(title: kind.id, subtitle: kind.todayDetail)
                            }
                        }
                    } header: {
                        // Plain column labels over the two amounts.
                        HStack { Text("Use"); Spacer(); Text("Today · Month") }
                    }
                }
                Section {
                    LabeledContent { Text("\(month.queued) \(month.queued == 1 ? "request" : "requests")") } label: {
                        SpendRowTitle(title: "Waiting to Be Sent", subtitle: month.estimateMicroUSD.map { "About \(SpendOverview.dollars($0))" } ?? "No estimate yet")
                    }
                    if overview.thresholdMicroUSD != SpendThreshold.noLimit {
                        NavigationLink { UpdatesWaitingView(model: model) } label: { LabeledContent("Updates Waiting", value: String(model.held.count)) }
                    }
                    if model.holdStatus?.reconciling == true { Text("Checking a batch submission. Updates wait while its cost is unknown.").font(.footnote).foregroundStyle(.secondary) }
                } header: { Text("Not Sent Yet") } footer: { Text("Counted on this iPhone.") }
            } else if model.error == nil { ProgressView("Loading spending") }
            if let error = model.error { Section { Text(error); Button("Try Again") { model.refresh() } } }
        } }.recapGroupedList()
        .navigationTitle("Details").navigationBarTitleDisplayMode(.inline)
        .task { if refreshOnAppear { model.refresh() } }
    }
}

/// A row that opens something, with its value and a chevron, inside a Button or a link.
struct SpendLinkRow: View {
    let title: String
    let value: String
    private var chevron: some View {
        Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary).accessibilityHidden(true)
    }
    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack {
                Text(title).fixedSize()
                Spacer()
                if !value.isEmpty { Text(value).foregroundStyle(.secondary).fixedSize() }
                chevron
            }
            // Largest type: the value goes under its title, no word broken.
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                    if !value.isEmpty { Text(value).foregroundStyle(.secondary) }
                }
                Spacer()
                chevron
            }
        }.contentShape(Rectangle()).accessibilityElement(children: .combine)
    }
}

struct UpdatesWaitingView: View {
    @ObservedObject var model: SpendingModel
    var refreshOnAppear = true
    var body: some View {
        Form { RecapRows {
            if model.held.isEmpty { Label("Nothing waiting.", systemImage: "checkmark.circle") }
            else {
                Section {
                    ForEach(model.held) { item in
                        ViewThatFits(in: .horizontal) {
                            HStack { SpendRowTitle(title: item.title, subtitle: SpendUI.day(item.day)); Spacer(); release(item) }
                            VStack(alignment: .leading, spacing: 10) { SpendRowTitle(title: item.title, subtitle: SpendUI.day(item.day)); release(item) }
                        }
                    }
                } header: {
                    Text(model.holdStatus?.noEstimate == true ? "These wait until running work has a price." : "Over your \(SpendUI.limit(model.threshold.microUSD)) limit, these wait until \(model.resetDate).")
                        .textCase(nil)
                }
                if model.held.count > 1 { Section { Button("Update All \(model.held.count)") { model.release() }.disabled(model.busy) } }
            }
            if let error = model.error { Text(error) }
        } }.recapGroupedList().navigationTitle("Updates Waiting").navigationBarTitleDisplayMode(.inline).onAppear { if refreshOnAppear { model.refresh() } }
    }
    private func release(_ item: SpendHolds.Held) -> some View {
        Button("Update Now") { model.release(item.id) }.buttonStyle(.bordered).tint(.primary)
            .accessibilityLabel("Update the recap for \(item.title) now").disabled(model.busy)
    }
}

/// The limit sheet (unchanged but for SO-F's No Limit, its first choice and the new default).
struct MonthlyLimitSheet: View {
    static let amounts: [Int64] = [25, 50, 100, 200]
    let current: Int64
    let spent: Int64
    let save: (Int64) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selected: Int64
    @State private var other: Bool
    @State private var amount: String
    @FocusState private var amountFocused: Bool
    init(current: Int64, spent: Int64, save: @escaping (Int64) -> Void) {
        self.current = current; self.spent = spent; self.save = save
        _selected = State(initialValue: current)
        let preset = current == SpendThreshold.noLimit || (Self.amounts.contains(current / 1_000_000) && current % 1_000_000 == 0)
        _other = State(initialValue: !preset)
        _amount = State(initialValue: current == SpendThreshold.noLimit ? "" : NSDecimalNumber(decimal: Decimal(current) / 1_000_000).stringValue)
    }
    var value: Int64? { other ? SpendUI.amount(amount) : selected }
    private func choice(_ title: String, value: Int64, note: String? = nil) -> some View {
        Button { selected = value; other = false } label: {
            HStack { Text(title); Spacer(); if let note { Text(note).font(.footnote).foregroundStyle(.secondary) }; if !other && selected == value { Image(systemName: "checkmark") } }
        }.foregroundStyle(.primary).accessibilityAddTraits(!other && selected == value ? .isSelected : [])
    }
    var body: some View {
        NavigationStack {
            Form { RecapRows {
                Section {
                    choice("No Limit", value: SpendThreshold.noLimit, note: "Default")
                    ForEach(Self.amounts, id: \.self) { dollars in choice("$\(dollars)", value: dollars * 1_000_000) }
                    Button { other = true; amountFocused = true } label: { HStack { Text("Other Amount"); Spacer(); if other { Image(systemName: "checkmark") } } }.foregroundStyle(.primary)
                    if other { TextField("Other amount", text: $amount).keyboardType(.decimalPad).focused($amountFocused).accessibilityLabel("Other amount in dollars") }
                } header: { Text("Over a limit, updates wait until next month.").textCase(nil) } footer: { Text("Spent this month: \(SpendOverview.dollars(spent))") }
                if value == nil { Text("Enter more than $0.") }
                else if let value, value != SpendThreshold.noLimit, value < spent { Text("Below what you’ve spent. Updates would wait now.").foregroundStyle(.orange) }
            } }.scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .toolbar {
                // Save and Cancel sit in the bar, as on other sheets.
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark", role: .cancel) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", systemImage: "checkmark", role: .confirm) { if let value { save(value); dismiss() } }.disabled(value == nil || value == current)
                }
                ToolbarItemGroup(placement: .keyboard) { Spacer(); Button("Done", systemImage: "keyboard.chevron.compact.down") { amountFocused = false } }
            }
            .navigationTitle("Monthly Limit").navigationBarTitleDisplayMode(.inline)
        }.presentationDetents([.height(580), .large]).presentationDragIndicator(.visible)
    }
}

struct WarningAmountSheet: View {
    @ObservedObject var balance: OpenRouterBalance
    @Environment(\.dismiss) private var dismiss
    @State private var amount = ""
    var body: some View {
        NavigationStack {
            Form { RecapRows {
                TextField("Amount in dollars", text: $amount).keyboardType(.decimalPad).accessibilityLabel("Amount in dollars")
            } }.recapGroupedList().scrollDismissesKeyboard(.interactively)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark", role: .cancel) { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save", systemImage: "checkmark", role: .confirm) { if let value = SpendUI.amount(amount) { Task { await balance.setWarning(value); dismiss() } } }
                            .disabled(SpendUI.amount(amount) == nil)
                    }
                    ToolbarItemGroup(placement: .keyboard) { Spacer(); Button("Done", systemImage: "keyboard.chevron.compact.down") { ProviderSettingsView.hideKeyboard() } }
                }
                .navigationTitle("Warn Me Below").navigationBarTitleDisplayMode(.inline)
        }.onAppear { amount = NSDecimalNumber(decimal: Decimal(balance.warningMicroUSD) / 1_000_000).stringValue }
            .presentationDetents([.medium]).presentationDragIndicator(.visible)
    }
}

struct SpendRowTitle: View {
    let title: String
    let subtitle: String
    var body: some View { VStack(alignment: .leading, spacing: 4) { Text(title); if !subtitle.isEmpty { Text(subtitle).font(.footnote).foregroundStyle(.secondary) } }.fixedSize(horizontal: false, vertical: true) }
}
struct SpendButtonStyle: ButtonStyle {
    var secondary = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.body.weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 14)
            .foregroundStyle(secondary ? Color(uiColor: .label) : Color(uiColor: .recapBackground))
            .background(secondary ? Color(uiColor: .tertiarySystemFill) : Color(uiColor: .label), in: RoundedRectangle(cornerRadius: 18))
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}
enum SpendUI {
    static func limit(_ value: Int64) -> String {
        if value == SpendThreshold.noLimit { return "No Limit" }
        return value % 1_000_000 == 0 ? "$\(value / 1_000_000)" : SpendOverview.dollars(value)
    }
    /// The Settings row's subtitle: the limit, over it, or nothing with No Limit.
    static func limitLine(_ overview: SpendOverview) -> String {
        if overview.thresholdMicroUSD == SpendThreshold.noLimit { return "" }
        return overview.over ? "Over your \(limit(overview.thresholdMicroUSD)) limit" : "\(limit(overview.thresholdMicroUSD)) limit"
    }
    /// "About $X" for the unreported requests the estimate covers, naming how many when it isn't all of them.
    static func unreported(_ month: MonthSpend) -> String {
        guard month.unreportedMicroUSD >= 5_000 else { return "" }
        let about = "About \(SpendOverview.dollars(month.unreportedMicroUSD))"
        return month.unreportedEstimated >= month.unknownCost ? about : "\(about) for \(month.unreportedEstimated) of them"
    }
    static func amount(_ text: String) -> Int64? {
        guard text.range(of: #"^[0-9]+([.,][0-9]{0,6})?$"#, options: .regularExpression) != nil,
              let value = Decimal(string: text.replacingOccurrences(of: ",", with: ".")), value > 0 else { return nil }
        return ProviderCostParser.roundedMicroUSD(value * 1_000_000).flatMap { $0 > 0 ? $0 : nil }
    }
    static func day(_ day: String) -> String {
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.dateFormat = "yyyy-MM-dd"
        guard let date = formatter.date(from: day) else { return day }
        return date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
    }
}

/// Diagnostics › Refresh Causes: summary updates the loop guard stopped.
struct RefreshCausesScreen: View {
    @State private var causes: [RefreshInputs.Cause]
    private let load: Bool
    init(causes: [RefreshInputs.Cause] = [], load: Bool = true) { _causes = State(initialValue: causes); self.load = load }
    var body: some View {
        List { RecapRows {
            if causes.isEmpty {
                ContentUnavailableView("No Refresh Causes", systemImage: "checkmark.circle")
            } else {
                Section {
                    ForEach(causes) { cause in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(cause.title).font(.headline)
                            Text(cause.reason).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        } }.recapGroupedList().navigationTitle("Refresh Causes").navigationBarTitleDisplayMode(.inline)
        .task {
            guard load else { return }
            causes = (try? RecapStorage.shared.get().database.queue.read { try RefreshInputs.causes($0) }) ?? []
        }
    }
}
