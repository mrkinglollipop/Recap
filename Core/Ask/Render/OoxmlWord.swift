import Foundation

enum OoxmlWord {
    static func render(title: String, spec: DocumentSpec, labels: [String: String], version: Int) throws -> Data {
        var paragraphs = paragraph(title, style: "Title")
        var runIDs: [Int] = [], currentNumber: Int?
        for block in spec.blocks {
            if block.style == .numbered {
                if currentNumber == nil { currentNumber = runIDs.count + 2; runIDs.append(currentNumber!) }
            } else { currentNumber = nil }
            let style: String
            switch block.style {
            case .heading1: style = "Heading1"
            case .heading2: style = "Heading2"
            case .table: style = "Normal" // F7 will lay out table cells.
            case .paragraph: style = "Normal"
            case .quote: style = "Quote"
            case .bullet, .numbered: style = "ListParagraph"
            }
            paragraphs += paragraph((block.style == .table ? block.table.map { $0.joined(separator: "\t") }.joined(separator: "\n") : block.text) + DocumentSources.refsSuffix(block, labels: labels), style: style,
                                    numID: block.style == .bullet ? 1 : currentNumber)
        }
        let cited = MadeRefOrder.sorted(Set(spec.sources).union(spec.blocks.flatMap(\.sources)).filter { labels[$0] != nil })
        if !cited.isEmpty {
            paragraphs += paragraph("Sources", style: "Heading2")
            for ref in cited { paragraphs += paragraph("\(ref) · \(labels[ref] ?? "")", style: "Normal", muted: true) }
        }
        let document = "<w:document xmlns:w=\"\(OoxmlNames.word)\"><w:body>" + paragraphs +
            "<w:sectPr><w:pgSz w:w=\"12240\" w:h=\"15840\"/><w:pgMar w:top=\"1080\" w:right=\"1080\" w:bottom=\"1080\" w:left=\"1080\" w:header=\"0\" w:footer=\"0\" w:gutter=\"0\"/></w:sectPr></w:body></w:document>"
        return try OoxmlPackage.zip([
            OoxmlXML.part("[Content_Types].xml", OoxmlXML.contentTypes([
                ("word/document.xml", "application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"),
                ("word/styles.xml", "application/vnd.openxmlformats-officedocument.wordprocessingml.styles+xml"),
                ("word/numbering.xml", "application/vnd.openxmlformats-officedocument.wordprocessingml.numbering+xml"),
                ("docProps/core.xml", OoxmlXML.coreContentType)])),
            OoxmlXML.part("_rels/.rels", OoxmlXML.relationships([
                ("rId1", OoxmlNames.officeDocument, "word/document.xml"), ("rId2", OoxmlNames.coreProperties, "docProps/core.xml")])),
            OoxmlXML.part("word/document.xml", document),
            OoxmlXML.part("word/_rels/document.xml.rels", OoxmlXML.relationships([
                ("rId1", OoxmlNames.styles, "styles.xml"), ("rId2", OoxmlNames.numbering, "numbering.xml")])),
            OoxmlXML.part("word/styles.xml", styles),
            OoxmlXML.part("word/numbering.xml", numbering(runIDs)),
            OoxmlXML.part("docProps/core.xml", OoxmlXML.coreProperties(title: title))])
    }

    private static func paragraph(_ text: String, style: String, numID: Int? = nil, muted: Bool = false) -> String {
        var properties = "<w:pStyle w:val=\"\(style)\"/>"
        if let numID { properties += "<w:numPr><w:ilvl w:val=\"0\"/><w:numId w:val=\"\(numID)\"/></w:numPr>" }
        let runProperties = muted ? "<w:rPr><w:color w:val=\"4D4D4D\"/></w:rPr>" : ""
        let content = text.isEmpty ? "" : "<w:r>" + runProperties + runText(text) + "</w:r>"
        return "<w:p><w:pPr>\(properties)</w:pPr>\(content)</w:p>"
    }

    private static func runText(_ text: String) -> String {
        var out = "", buffer = ""
        func flush() {
            if !buffer.isEmpty { out += "<w:t xml:space=\"preserve\">\(OoxmlXML.escape(buffer))</w:t>"; buffer = "" }
        }
        for scalar in OoxmlXML.lineFeeds(text).unicodeScalars {
            if scalar == "\n" { flush(); out += "<w:br/>" }
            else if scalar == "\t" { flush(); out += "<w:tab/>" }
            else { buffer.unicodeScalars.append(scalar) }
        }
        flush()
        return out
    }

    private static func numbering(_ runIDs: [Int]) -> String {
        func abstract(_ id: Int, format: String, text: String) -> String {
            let identity = String(format: "%08X", id)
            let nsid = id == 0 ? "" : "<w:nsid w:val=\"\(identity)\"/>"
            let template = id == 0 ? "" : "<w:tmpl w:val=\"\(identity)\"/>"
            return "<w:abstractNum w:abstractNumId=\"\(id)\">\(nsid)<w:multiLevelType w:val=\"singleLevel\"/>\(template)<w:lvl w:ilvl=\"0\"><w:start w:val=\"1\"/><w:numFmt w:val=\"\(format)\"/><w:lvlText w:val=\"\(text)\"/><w:lvlJc w:val=\"left\"/><w:pPr><w:ind w:left=\"480\" w:hanging=\"240\"/></w:pPr><w:rPr><w:rFonts w:ascii=\"Calibri\" w:hAnsi=\"Calibri\"/></w:rPr></w:lvl></w:abstractNum>"
        }
        var xml = "<w:numbering xmlns:w=\"\(OoxmlNames.word)\">" + abstract(0, format: "bullet", text: "•")
        for id in runIDs { xml += abstract(id - 1, format: "decimal", text: "%1.") }
        xml += "<w:num w:numId=\"1\"><w:abstractNumId w:val=\"0\"/></w:num>"
        for id in runIDs { xml += "<w:num w:numId=\"\(id)\"><w:abstractNumId w:val=\"\(id - 1)\"/></w:num>" }
        return xml + "</w:numbering>"
    }

    private static var styles: String {
        func style(_ id: String, _ name: String, p: String = "", r: String = "") -> String {
            "<w:style w:type=\"paragraph\" w:styleId=\"\(id)\"\(id == "Normal" ? " w:default=\"1\"" : "")><w:name w:val=\"\(name)\"/>" +
            (id == "Normal" ? "" : "<w:basedOn w:val=\"Normal\"/>") + "<w:next w:val=\"Normal\"/><w:qFormat/>" +
            (p.isEmpty ? "" : "<w:pPr>\(p)</w:pPr>") + (r.isEmpty ? "" : "<w:rPr>\(r)</w:rPr>") + "</w:style>"
        }
        func size(_ n: Int) -> String { "<w:b/><w:sz w:val=\"\(n)\"/><w:szCs w:val=\"\(n)\"/>" }
        return "<w:styles xmlns:w=\"\(OoxmlNames.word)\"><w:docDefaults><w:rPrDefault><w:rPr><w:rFonts w:ascii=\"Calibri\" w:hAnsi=\"Calibri\"/><w:sz w:val=\"22\"/><w:szCs w:val=\"22\"/></w:rPr></w:rPrDefault><w:pPrDefault><w:pPr><w:spacing w:after=\"160\"/></w:pPr></w:pPrDefault></w:docDefaults>" +
            style("Normal", "Normal") + style("Title", "Title", r: size(48)) +
            style("Heading1", "heading 1", p: "<w:keepNext/><w:outlineLvl w:val=\"0\"/>", r: size(40)) +
            style("Heading2", "heading 2", p: "<w:keepNext/><w:outlineLvl w:val=\"1\"/>", r: size(32)) +
            style("Quote", "Quote", p: "<w:ind w:left=\"560\"/>", r: "<w:i/>") +
            style("ListParagraph", "List Paragraph") + "</w:styles>"
    }
}
