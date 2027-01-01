import SwiftUI

/// TPL2: one `TemplateResultService` per database, so a sheet closed while Claude writes and
/// opened again joins the running call instead of buying a second one.
@MainActor enum TemplateResultServices {
    private static var services: [ObjectIdentifier: TemplateResultService] = [:]
    static func register(_ service: TemplateResultService, for database: RecapDatabase) {
        services[ObjectIdentifier(database)] = service
    }
    static func service(for database: RecapDatabase) -> TemplateResultService? {
        if let service = services[ObjectIdentifier(database)] { return service }
        guard let defaults = try? AccountSettings(database: database) else { return nil }
        let personal = CloudTopicSummaryClient(defaults: defaults)
        let service = TemplateResultService(database: database, defaults: defaults,
                                            client: HostedSummaryRouter.wrap(personal, database: database, defaults: defaults))
        services[ObjectIdentifier(database)] = service
        return service
    }
    static func modelTitle(_ database: RecapDatabase?) -> String {
        let defaults = database.flatMap { try? AccountSettings(database: $0) } ?? .standard
        return ClaudeAPI.title(model: ConversationBuilder.JobSettings.current(defaults: defaults).model)
    }
}

@MainActor final class TemplateResultModel: ObservableObject, Identifiable {
    enum Phase: Equatable {
        case loading
        case writing(estimateMicroUSD: Int64?)
        case result(TemplateResultRecord, templateEdited: Bool)
        case failed(TemplateResultService.Failure)
    }
    @Published private(set) var phase: Phase
    let template: RecapTemplate
    let modelTitle: String
    private let service: TemplateResultService?
    private let conversationID: Int64
    private var estimate: Int64?

    init(service: TemplateResultService?, conversationID: Int64, template: RecapTemplate, modelTitle: String, phase: Phase = .loading) {
        self.service = service; self.conversationID = conversationID; self.template = template
        self.modelTitle = modelTitle; self.phase = phase
    }

    /// Opening: the saved result for free, or one call when the input has none.
    func start() async {
        guard phase == .loading else { return }
        guard let service else { phase = .failed(.provider("Couldn’t open templates. Try again.")); return }
        do {
            switch try await service.open(conversationID: conversationID, template: template) {
            case .saved(let record, let edited): phase = .result(record, templateEdited: edited)
            case .needsWriting(_, let estimate): self.estimate = estimate; await write(force: false)
            }
        } catch { phase = .failed(.from(error)) }
    }
    /// Try Again buys only if the input changed; Update and Regenerate always write a new one.
    func write(force: Bool) async {
        guard let service else { return }
        phase = .writing(estimateMicroUSD: estimate)
        do { phase = .result(try await service.generate(conversationID: conversationID, template: template, force: force), templateEdited: false) }
        catch { phase = .failed(.from(error)) }
    }
}

/// The sheet in the TPL2 mock: Writing, Result and Error, titled with the template's name.
struct TemplateResultSheet: View {
    @ObservedObject var model: TemplateResultModel
    let subtitle: String
    /// The conversation's start, for time chips; nil hides them (text imports have no clock).
    let start: Int64?
    let play: (TimeInterval) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var copied = false
    /// FMT1: the owner's Recap Style, for the headings.
    @AccountText(RecapWritingStyle.key) private var style = RecapWritingStyle.standard.rawValue

    var body: some View {
        NavigationStack {
            ScrollView {
                content.padding(.horizontal, RecapSpacing.large).padding(.vertical, RecapSpacing.medium)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(Color.recapBackground)
            .safeAreaInset(edge: .bottom, spacing: 0) { footer }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 0) {
                        Text(model.template.name).font(.headline).lineLimit(1)
                        Text(subtitle).font(.caption).foregroundStyle(.recapQuiet).lineLimit(1)
                    }.accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
                }
                if case .result = model.phase {
                    ToolbarItem(placement: .topBarLeading) {
                        Menu {
                            Button { Task { await model.write(force: true) } } label: { Label("Regenerate", systemImage: "arrow.clockwise") }
                            Button { copy() } label: { Label("Copy", systemImage: "doc.on.doc") }
                            ShareLink(item: shareText) { Label("Share", systemImage: "square.and.arrow.up") }
                        } label: { Label("More", systemImage: "ellipsis") }
                            .accessibilityIdentifier("template.more")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if case .writing = model.phase {
                        Button("Cancel", systemImage: "xmark", role: .close) { dismiss() }.accessibilityHint("The result is saved when it finishes")
                    } else {
                        Button("Done", systemImage: "xmark", role: .close) { dismiss() }.accessibilityIdentifier("template.done")
                    }
                }
            }
        }
        .task { await model.start() }
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .loading: ProgressView().frame(maxWidth: .infinity, minHeight: 200)
        case .writing: writing
        case .result(let record, let edited): result(record, edited: edited)
        case .failed(let failure): failed(failure)
        }
    }

    private var writing: some View {
        VStack(alignment: .leading, spacing: RecapSpacing.section) {
            if !typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(0..<2, id: \.self) { _ in
                    VStack(alignment: .leading, spacing: 10) {
                        placeholder(0.35); placeholder(0.85); placeholder(0.7)
                    }.padding(.bottom, 12)
                }
            }.accessibilityHidden(true)
            }
            VStack(spacing: RecapSpacing.small) {
                ProgressView()
                Text("Writing with \(model.modelTitle)…").font(.headline).multilineTextAlignment(.center)
                Text("Usually under 20 seconds. You can close this; the result is saved when it finishes.")
                    .font(.subheadline).foregroundStyle(.recapQuiet).multilineTextAlignment(.center)
            }.frame(maxWidth: .infinity).padding(.top, RecapSpacing.section)
                .accessibilityElement(children: .combine).accessibilityIdentifier("template.writing")
        }
    }
    private func placeholder(_ fraction: CGFloat) -> some View {
        GeometryReader { proxy in
            Capsule().fill(Color(uiColor: .tertiarySystemFill)).frame(width: proxy.size.width * fraction)
        }.frame(height: 14)
    }

    private func result(_ record: TemplateResultRecord, edited: Bool) -> some View {
        VStack(alignment: .leading, spacing: RecapSpacing.section) {
            if edited {
                let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout())
                layout {
                    Text("Template edited").font(.subheadline).foregroundStyle(.recapQuiet)
                    if !typeSize.isAccessibilitySize { Spacer() }
                    Button { Task { await model.write(force: true) } } label: {
                        Text("Update").font(.subheadline.weight(.semibold)).frame(minHeight: 44).contentShape(Rectangle())
                    }.accessibilityIdentifier("template.update")
                }.padding(.horizontal, RecapSpacing.medium)
                    .background(Color(uiColor: .recapSecondaryBackground), in: .rect(cornerRadius: RecapStyle.cornerRadius))
            }
            if !record.body.intro.isEmpty {
                Text(record.body.intro).font(.body).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(record.body.sections, id: \.heading) { section in
                VStack(alignment: .leading, spacing: RecapSpacing.small) {
                    RecapArticleHeading(section.heading, style: RecapWritingStyle(stored: style))
                    ForEach(Array(section.points.enumerated()), id: \.offset) { _, point in pointRow(point) }
                }
            }
            ForEach(Array(record.body.visuals.enumerated()), id: \.offset) { _, visual in
                TemplateResultVisualView(visual: visual)
            }
            Text("AI may misstate. Check the transcript.").font(.footnote).foregroundStyle(.recapQuiet)
        }.accessibilityIdentifier("template.result")
    }
    @ViewBuilder private func pointRow(_ point: TemplateResultBody.Point) -> some View {
        let attributed = (try? AttributedString(markdown: point.text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(point.text)
        let offset = start.flatMap { start in point.at.map { TimeInterval(max(0, $0 - start)) / 1000 } }
        // FMT1: a list entry at full width, the moment as a small time mark after it (as on the recap).
        let text = HStack(alignment: .firstTextBaseline, spacing: RecapSpacing.small) {
            Text("•").foregroundStyle(.recapQuiet).accessibilityHidden(true)
            Text(attributed + RecapProseText.citeMark(offset.map { recapClock($0) }, style: RecapWritingStyle(stored: style))).font(.body).fixedSize(horizontal: false, vertical: true)
        }.frame(maxWidth: .infinity, alignment: .leading)
        if let offset {
            Button { dismiss(); play(offset) } label: {
                text.padding(.vertical, 2).contentShape(Rectangle())
            }.buttonStyle(.plain)
                .accessibilityLabel(point.text)
                .accessibilityHint("Plays this moment at \(recapClock(offset))")
        } else { text }
    }

    private func failed(_ failure: TemplateResultService.Failure) -> some View {
        VStack(spacing: RecapSpacing.medium) {
            Image(systemName: "exclamationmark.triangle.fill").font(.largeTitle).foregroundStyle(.red).accessibilityHidden(true)
            Text("Couldn’t write this recap").font(.headline).multilineTextAlignment(.center)
            Text(failure.errorDescription ?? "Try again.").font(.subheadline).foregroundStyle(.recapQuiet)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("template.error")
            if failure.canRetry {
                Button { Task { await model.write(force: false) } } label: {
                    Text("Try Again").font(.headline).padding(.horizontal, RecapSpacing.medium).frame(minHeight: 44)
                }.buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
                    .accessibilityIdentifier("template.retry")
            }
        }.frame(maxWidth: .infinity).padding(.top, 80)
    }

    @ViewBuilder private var footer: some View {
        let parts: (leading: String, trailing: String?) = {
            switch model.phase {
            case .writing(let estimate):
                return (estimate.map { "About " + SpendOverview.dollars($0) } ?? model.modelTitle, "Counts toward your allowance")
            case .result(let record, _):
                let cost = record.costMicroUSD.map { " · " + SpendOverview.dollars($0) } ?? ""
                let saved = Date(timeIntervalSince1970: Double(record.createdAt) / 1000).formatted(date: .omitted, time: .shortened)
                return (ClaudeAPI.title(model: record.model) + cost + " · Saved " + saved, nil)
            case .failed: return (model.modelTitle, "AI › Model to change")
            case .loading: return (model.modelTitle, nil)
            }
        }()
        VStack(spacing: 0) {
            let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(spacing: RecapSpacing.medium))
            layout {
                Text(parts.leading).fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("template.footer")
                if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
                if let trailing = parts.trailing { Text(trailing).fixedSize(horizontal: false, vertical: true) }
                if case .result = model.phase {
                    HStack(spacing: RecapSpacing.medium) {
                        Button(copied ? "Copied" : "Copy") { copy() }.frame(minHeight: 44).accessibilityIdentifier("template.copy")
                        ShareLink(item: shareText) { Text("Share") }.frame(minHeight: 44).accessibilityIdentifier("template.share")
                    }
                }
            }.font(.footnote).foregroundStyle(.recapQuiet)
                .frame(maxWidth: .infinity, alignment: .leading)
                // The footer stays a footer at AX5: the result above keeps the full type size.
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                .padding(.horizontal, RecapSpacing.large).padding(.vertical, RecapSpacing.small)
        }
    }

    private var shareText: String {
        guard case .result(let record, _) = model.phase else { return "" }
        return record.body.markdown(title: model.template.name + (subtitle.isEmpty ? "" : " · " + subtitle), start: start)
    }
    private func copy() {
        UIPasteboard.general.string = shareText
        copied = true
    }
}

/// Template results use the same Ask specs and renderers; a renderer failure keeps useful prose.
private struct TemplateResultVisualView: View {
    let visual: TemplateResultBody.Visual
    @State private var diagram: UIImage?
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: RecapSpacing.small) {
            Text(visual.title).font(.headline).accessibilityAddTraits(.isHeader)
            switch visual.kind {
            case .chart:
                if let spec = try? MadeSpec.decode(kind: .chart, spec: visual.spec, specVersion: 1), case .chart(let chart) = spec {
                    ScrollView(.horizontal) { MadeChartView(title: visual.title, spec: chart) }
                } else { fallback }
            case .diagram:
                if let diagram { DiagramZoom(image: diagram).frame(minHeight: 260).accessibilityLabel(visual.title) }
                else if failed { fallback }
                else { ProgressView("Drawing Diagram").frame(maxWidth: .infinity, minHeight: 180) }
            case .table:
                if let table = TemplateResults.table(visual.spec) {
                    ScrollView(.horizontal) {
                        let rows = [table.columns] + table.rows
                        let numericColumns = table.columns.indices.map { column in
                            table.rows.allSatisfy { Self.isNumeric($0[column]) }
                        }
                        Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                            ForEach(rows.indices, id: \.self) { row in
                                GridRow {
                                    ForEach(rows[row].indices, id: \.self) { column in
                                        Text(rows[row][column]).fontWeight(row == 0 ? .semibold : .regular)
                                            .frame(minWidth: column == 0 ? 150 : 100, maxWidth: .infinity,
                                                   alignment: numericColumns[column] ? .trailing : .leading).padding(12)
                                    }
                                }.background(row == 0 ? Color(uiColor: .tertiarySystemFill) : .clear)
                                    .accessibilityElement(children: .combine)
                                if row + 1 < rows.count { Divider().gridCellColumns(rows[row].count) }
                            }
                        }.background(Color(uiColor: .recapSecondaryBackground)).clipShape(RoundedRectangle(cornerRadius: 12))
                            .overlay(RoundedRectangle(cornerRadius: 12).stroke(.quaternary))
                    }.accessibilityIdentifier("template.visual.table")
                } else { fallback }
            case .text: fallback
            }
        }
        .task(id: visual.spec) {
            guard visual.kind == .diagram else { return }
            do {
                let data = try await MermaidRenderer().render(visual.spec, format: .png, dark: false)
                diagram = UIImage(data: data); failed = diagram == nil
            } catch is CancellationError {} catch { failed = true }
        }
    }
    private var fallback: some View {
        Text(visual.fallback).font(.body).fixedSize(horizontal: false, vertical: true)
    }

    private static func isNumeric(_ value: String) -> Bool {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let numberOrAmount = #"^(?:[\p{Sc}]\s*)?[+-]?(?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d+)?(?:\s*(?:%|[A-Z]{3}))?$"#
        let clockTime = #"^\d{1,2}:\d{2}(?::\d{2})?(?:\s*[AaPp][Mm])?$"#
        let duration = #"^[+-]?(?:\d+(?:\.\d+)?)\s*(?:ms|s|sec(?:ond)?s?|min(?:ute)?s?|h|hr|hours?)$"#
        return value.range(of: numberOrAmount, options: .regularExpression) != nil
            || value.range(of: clockTime, options: .regularExpression) != nil
            || value.range(of: duration, options: [.regularExpression, .caseInsensitive]) != nil
    }
}
