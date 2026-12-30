import Foundation

enum OoxmlXML {
    static let declaration = "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>"

    /// XML 1.0 forbidden scalars are dropped, not replaced. Character references preserve legal whitespace
    /// even in attributes, where a reader otherwise normalises it.
    static func escape(_ text: String) -> String {
        var out = ""
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 9: out += "&#x9;"
            case 10: out += "&#xA;"
            case 13: out += "&#xD;"
            case 0...31, 0xFFFE, 0xFFFF: continue
            case 38: out += "&amp;"
            case 60: out += "&lt;"
            case 62: out += "&gt;"
            case 34: out += "&quot;"
            case 39: out += "&apos;"
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    static func lineFeeds(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }

    static func part(_ name: String, _ xml: String) -> (name: String, data: Data) {
        (name, Data((declaration + xml).utf8))
    }

    static func contentTypes(_ overrides: [(String, String)]) -> String {
        "<Types xmlns=\"\(OoxmlNames.contentTypes)\"><Default Extension=\"rels\" ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/><Default Extension=\"xml\" ContentType=\"application/xml\"/>" + overrides.map {
            "<Override PartName=\"/\($0.0)\" ContentType=\"\($0.1)\"/>"
        }.joined() + "</Types>"
    }

    static func relationships(_ entries: [(String, String, String)]) -> String {
        "<Relationships xmlns=\"\(OoxmlNames.relationships)\">" + entries.map {
            "<Relationship Id=\"\($0.0)\" Type=\"\($0.1)\" Target=\"\($0.2)\"/>"
        }.joined() + "</Relationships>"
    }

    static let coreContentType = "application/vnd.openxmlformats-package.core-properties+xml"
    static func coreProperties(title: String) -> String {
        "<cp:coreProperties xmlns:cp=\"\(OoxmlNames.core)\" xmlns:dc=\"\(OoxmlNames.dc)\" xmlns:dcterms=\"\(OoxmlNames.dcterms)\" xmlns:dcmitype=\"\(OoxmlNames.dcmitype)\" xmlns:xsi=\"\(OoxmlNames.xsi)\"><dc:title>\(escape(title))</dc:title><dc:creator>Recap</dc:creator></cp:coreProperties>"
    }
}
