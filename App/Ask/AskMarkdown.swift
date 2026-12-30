import SwiftUI
import Markdown

/// Swift Markdown parses the complete GFM document; this view only presents its AST natively.
struct AskMarkdown: View {
    let text: String
    var body: some View { blocks(Array(Markdown.Document(parsing: text).children)) }
    private func inline(_ node: any Markup) -> SwiftUI.Text {
        node.children.reduce(SwiftUI.Text("")) { result, child in
            if let link = child as? Markdown.Link, let destination = link.destination, destination.hasPrefix("recap-source://") {
                let label = link.plainText
                var attributed = AttributedString(" " + label)
                attributed.link = URL(string: destination)
                return SwiftUI.Text("\(result)\(SwiftUI.Text(Image(systemName: "waveform")).foregroundStyle(Color.accentColor))\(SwiftUI.Text(attributed).font(.footnote))")
            }
            if child is Strong { return SwiftUI.Text("\(result)\(inline(child).bold())") }
            if child is Emphasis { return SwiftUI.Text("\(result)\(inline(child).italic())") }
            if child is Strikethrough { return SwiftUI.Text("\(result)\(inline(child).strikethrough())") }
            let source = child.detachedFromParent.format()
            let attributed = (try? AttributedString(markdown: source, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(source)
            return SwiftUI.Text("\(result)\(SwiftUI.Text(attributed))")
        }
    }
    private func blocks(_ nodes: [any Markup]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(nodes.indices, id: \.self) { index in block(nodes[index]) }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    private func block(_ node: any Markup) -> AnyView {
        if let heading = node as? Heading {
            return AnyView(inline(heading).font(heading.level == 1 ? .title2.bold() : .title3.bold()).accessibilityAddTraits(.isHeader))
        }
        if let paragraph = node as? Paragraph { return AnyView(inline(paragraph).font(.body).lineSpacing(5).textSelection(.enabled)) }
        if let code = node as? CodeBlock {
            return AnyView(ScrollView(.horizontal) { SwiftUI.Text(code.code).font(.system(.callout, design: .monospaced)).textSelection(.enabled).padding(12) }.background(.quaternary, in: RoundedRectangle(cornerRadius: 12)))
        }
        if node is OrderedList || node is UnorderedList {
            let children = Array(node.children), ordered = node as? OrderedList
            return AnyView(VStack(alignment: .leading, spacing: 8) {
                ForEach(children.indices, id: \.self) { i in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        SwiftUI.Text(ordered == nil ? "•" : "\(Int(ordered!.startIndex) + i).").monospacedDigit().frame(minWidth: 20, alignment: .trailing).foregroundStyle(.recapQuiet)
                        blocks(Array(children[i].children))
                    }
                }
            })
        }
        if node is BlockQuote {
            return AnyView(HStack(alignment: .top, spacing: 12) {
                RoundedRectangle(cornerRadius: 2).fill(.secondary.opacity(0.45)).frame(width: 3)
                blocks(Array(node.children)).foregroundStyle(.recapQuiet)
            }.fixedSize(horizontal: false, vertical: true))
        }
        if let table = node as? Markdown.Table {
            let rows = [Array(table.head.cells)] + Array(table.body.rows).map { Array($0.cells) }
            return AnyView(ScrollView(.horizontal) {
                Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                    ForEach(rows.indices, id: \.self) { r in
                        GridRow {
                            ForEach(rows[r].indices, id: \.self) { c in
                                inline(rows[r][c]).fontWeight(r == 0 ? .semibold : .regular).monospacedDigit()
                                    .frame(minWidth: c == 0 ? 150 : 100, maxWidth: .infinity, alignment: c == 0 ? .leading : .trailing)
                                    .padding(12)
                            }
                        }.background(r == 0 ? Color(uiColor: .tertiarySystemFill) : .clear).accessibilityElement(children: .combine)
                        if r + 1 < rows.count { Divider().gridCellColumns(rows[r].count) }
                    }
                }.background(Color(uiColor: .recapSecondaryBackground)).clipShape(RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(.quaternary))
            }.accessibilityIdentifier("ask.answer.table"))
        }
        if node is ThematicBreak { return AnyView(Divider()) }
        return AnyView(blocks(Array(node.children)))
    }
}
