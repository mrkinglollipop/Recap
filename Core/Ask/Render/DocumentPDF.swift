import UIKit

/// A document spec to PDF (flow 4): US Letter, fixed margins, laid out with TextKit across as many text
/// containers as it takes and drawn into `UIGraphicsPDFRenderer`, one page after another. The title comes
/// first, then the blocks, then a "Sources" heading and one line per cited source in numeric `aN` order.
/// Colours are fixed (black on white), never dynamic, so the file looks the same in any appearance.
enum DocumentPDF {
    static let pageSize = CGSize(width: 612, height: 792)
    static let margin: CGFloat = 54

    static func render(title: String, spec: DocumentSpec, labels: [String: String], version: Int) throws -> Data {
        let text = attributedText(title: title, spec: spec, labels: labels)
        let storage = NSTextStorage(attributedString: text)
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let contentSize = CGSize(width: pageSize.width - 2 * margin, height: pageSize.height - 2 * margin)
        var containers: [NSTextContainer] = []
        while true {
            let container = NSTextContainer(size: contentSize)
            container.lineFragmentPadding = 0
            layout.addTextContainer(container)
            containers.append(container)
            let range = layout.glyphRange(for: container)
            if NSMaxRange(range) >= layout.numberOfGlyphs { break }
            // A container that took nothing would repeat forever.
            if range.length == 0 { throw MadeFileError.couldNotMake }
        }
        let format = UIGraphicsPDFRendererFormat()
        format.documentInfo = [kCGPDFContextTitle as String: title, kCGPDFContextCreator as String: "Recap"]
        let renderer = UIGraphicsPDFRenderer(bounds: CGRect(origin: .zero, size: pageSize), format: format)
        let origin = CGPoint(x: margin, y: margin)
        return renderer.pdfData { context in
            for container in containers {
                context.beginPage()
                let range = layout.glyphRange(for: container)
                layout.drawBackground(forGlyphRange: range, at: origin)
                layout.drawGlyphs(forGlyphRange: range, at: origin)
            }
        }
    }

    // MARK: - Text

    private static let ink = UIColor.black, quiet = UIColor(white: 0.30, alpha: 1)

    private static func paragraph(before: CGFloat = 0, after: CGFloat, head: CGFloat = 0, first: CGFloat = 0) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.paragraphSpacingBefore = before
        style.paragraphSpacing = after
        style.headIndent = head
        style.firstLineHeadIndent = first
        style.lineBreakMode = .byWordWrapping
        return style
    }

    private static func italic(_ size: CGFloat) -> UIFont {
        let base = UIFont.systemFont(ofSize: size)
        return base.fontDescriptor.withSymbolicTraits(.traitItalic).map { UIFont(descriptor: $0, size: size) } ?? UIFont.italicSystemFont(ofSize: size)
    }

    static func attributedText(title: String, spec: DocumentSpec, labels: [String: String]) -> NSAttributedString {
        let out = NSMutableAttributedString()
        func add(_ string: String, font: UIFont, color: UIColor = ink, style: NSParagraphStyle) {
            out.append(NSAttributedString(string: string + "\n", attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style]))
        }
        // A list marker, then the text hanging at `indent`. The gap after the marker is kerning, not a tab:
        // PDFKit drops doubled letters from the text that follows a tab, which would break copy and search.
        func addListItem(marker: String, indent: CGFloat, _ string: String) {
            let font = UIFont.systemFont(ofSize: 11)
            let style = paragraph(after: 4, head: indent)
            let width = (marker as NSString).size(withAttributes: [.font: font]).width
            let head = String(marker.dropLast()), tail = String(marker.suffix(1))
            let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: ink, .paragraphStyle: style]
            out.append(NSAttributedString(string: head, attributes: attributes))
            out.append(NSAttributedString(string: tail, attributes: attributes.merging([.kern: max(4, indent - width)]) { $1 }))
            out.append(NSAttributedString(string: string + "\n", attributes: attributes))
        }
        add(title, font: .boldSystemFont(ofSize: 24), style: paragraph(after: 14))
        var number = 0
        for block in spec.blocks {
            let body = block.text + refsSuffix(block, labels: labels)
            if block.style == .numbered { number += 1 } else { number = 0 }
            switch block.style {
            case .table:
                let columns = block.table.map(\.count).max() ?? 1
                let tableStyle = NSMutableParagraphStyle()
                let width = (pageSize.width - 2 * margin) / CGFloat(max(1, columns))
                tableStyle.tabStops = (1..<max(1, columns)).map { NSTextTab(textAlignment: .left, location: CGFloat($0) * width) }
                tableStyle.defaultTabInterval = width; tableStyle.paragraphSpacing = 6
                for (index, cells) in block.table.enumerated() {
                    add(cells.joined(separator: "\t"), font: index == 0 ? .boldSystemFont(ofSize: 10) : .systemFont(ofSize: 10), style: tableStyle)
                }
            case .heading1: add(body, font: .boldSystemFont(ofSize: 20), style: paragraph(before: 10, after: 6))
            case .heading2: add(body, font: .boldSystemFont(ofSize: 16), style: paragraph(before: 8, after: 5))
            case .paragraph: add(body, font: .systemFont(ofSize: 11), style: paragraph(after: 8))
            case .bullet: addListItem(marker: "•", indent: 20, body)
            case .numbered: addListItem(marker: "\(number).", indent: 24, body)
            case .quote: add(body, font: italic(11), color: quiet, style: paragraph(after: 8, head: 28, first: 28))
            }
        }
        let cited = MadeRefOrder.sorted(Set(spec.sources).union(spec.blocks.flatMap(\.sources)).filter { labels[$0] != nil })
        if !cited.isEmpty {
            add("Sources", font: .boldSystemFont(ofSize: 16), style: paragraph(before: 14, after: 6))
            for ref in cited { add("\(ref) · \(labels[ref] ?? "")", font: .systemFont(ofSize: 9.5), color: quiet, style: paragraph(after: 3)) }
        }
        return out
    }

    /// Decision 7: a block that cites sources ends with its refs, `[a1][a3]`. A ref the block's text already
    /// shows as `[aN]` is not repeated, and a ref with no `made_item_source` row is left out.
    static func refsSuffix(_ block: DocumentSpec.Block, labels: [String: String]) -> String {
        DocumentSources.refsSuffix(block, labels: labels)
    }
}
