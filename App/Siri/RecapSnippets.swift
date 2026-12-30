import AppIntents
import SwiftUI

struct DayRecapSnippet: View {
    let answer: SiriDayRecap
    @ScaledMetric(relativeTo: .callout) private var textLeading = 3.0
    var body: some View {
        Button(intent: OpenDayIntent(target: DayEntity(id: answer.day, line: answer.header, paragraph: answer.page.paragraph ?? ""))) {
            VStack(alignment: .leading, spacing: 0) {
                Text(answer.header).font(.subheadline).monospacedDigit().foregroundStyle(.recapQuiet).padding(.vertical, 1)
                if let paragraph = answer.page.paragraph {
                    Text(paragraph).font(.callout).foregroundStyle(Color.primary.opacity(0.8))
                        .lineSpacing(textLeading).padding(.vertical, textLeading / 2).padding(.top, 6)
                    ForEach(Array(answer.page.sections.filter { !$0.lines.isEmpty }.prefix(2).enumerated()), id: \.offset) { _, section in
                        Divider().padding(.vertical, 12)
                        Text(section.title).font(.footnote.weight(.semibold)).tracking(0.52).textCase(.uppercase)
                            .foregroundStyle(.recapQuiet).accessibilityAddTraits(.isHeader).padding(.vertical, 1)
                        Text(section.lines[0].text).font(.callout).lineSpacing(textLeading)
                            .padding(.vertical, textLeading / 2).padding(.top, 2)
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 18).padding(.top, 16).padding(.bottom, 18)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22))
                .contentShape(RoundedRectangle(cornerRadius: 22))
        }.buttonStyle(.plain).foregroundStyle(.primary)
    }
}

struct PromisedSnippet: View {
    let answer: SiriPromised
    @ScaledMetric(relativeTo: .callout) private var textLeading = 3.0
    var body: some View {
        // A background intent supplies the whole-card tap without nesting interactive controls.
        ZStack {
            cardTap
            VStack(alignment: .leading, spacing: 0) {
                Text(answer.title).font(.title3.bold()).accessibilityAddTraits(.isHeader).padding(.vertical, 0.5).padding(.bottom, 6)
                    .allowsHitTesting(false)
                ForEach(answer.rows) { row in
                    Divider()
                    Button(intent: OpenFollowUpConversationIntent(followUp: row.entity)) {
                        VStack(alignment: .leading, spacing: 0) {
                            Text(row.entity.words).font(.callout).lineSpacing(textLeading).padding(.vertical, textLeading / 2)
                            Text(row.meta).font(.subheadline).foregroundStyle(.recapQuiet).padding(.vertical, 1)
                        }.fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 10).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }.padding(.horizontal, 18).padding(.top, 16).padding(.bottom, 18)
        }.foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
    }
    private var cardBackground: some View { RoundedRectangle(cornerRadius: 22).fill(Color(uiColor: .secondarySystemGroupedBackground)) }
    /// A person's list opens that person's page; a day's list only brings Recap forward.
    @ViewBuilder private var cardTap: some View {
        if let person = answer.person {
            Button(intent: OpenPersonIntent(target: person)) { cardBackground }
                .buttonStyle(.plain).accessibilityLabel("Open \(person.name)")
        } else {
            Button(intent: OpenRecapSnippetIntent()) { cardBackground }
                .buttonStyle(.plain).accessibilityLabel("Open Recap")
        }
    }
}

struct RememberedSnippet: View {
    let answer: SiriRemembered
    @ScaledMetric(relativeTo: .callout) private var textLeading = 3.0
    var body: some View {
        Button(intent: OpenDayIntent(target: DayEntity(id: answer.day, line: answer.header, paragraph: answer.paragraph))) {
            VStack(alignment: .leading, spacing: 0) {
                Text(answer.header).font(.subheadline).monospacedDigit().foregroundStyle(.recapQuiet).padding(.vertical, 1)
                Text("Things to Remember").font(.footnote.weight(.semibold)).tracking(0.52).textCase(.uppercase)
                    .foregroundStyle(.recapQuiet).accessibilityAddTraits(.isHeader).padding(.vertical, 1).padding(.top, 12)
                if answer.items.isEmpty {
                    Text(answer.emptyDialog).font(.callout).lineSpacing(textLeading).padding(.vertical, textLeading / 2).padding(.top, 2)
                }
                ForEach(Array(answer.items.enumerated()), id: \.offset) { index, item in
                    if index > 0 { Divider().padding(.vertical, 8) }
                    VStack(alignment: .leading, spacing: 0) {
                        Text(item.line.text).font(.callout).lineSpacing(textLeading).padding(.vertical, textLeading / 2).padding(.top, 2)
                        Text(item.detail).font(.footnote).foregroundStyle(.recapQuiet).monospacedDigit().padding(.vertical, 1)
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 18).padding(.top, 16).padding(.bottom, 18)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22))
                .contentShape(RoundedRectangle(cornerRadius: 22))
        }.buttonStyle(.plain).foregroundStyle(.primary)
    }
}
