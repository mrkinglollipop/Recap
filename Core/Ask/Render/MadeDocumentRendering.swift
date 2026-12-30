import Foundation

protocol MadeDocumentRendering {
    func render(title: String, spec: DocumentSpec, labels: [String: String], version: Int) throws -> Data
}

struct PlatformDocumentRenderer: MadeDocumentRendering {
    func render(title: String, spec: DocumentSpec, labels: [String: String], version: Int) throws -> Data {
        #if os(iOS)
        return try DocumentPDF.render(title: title, spec: spec, labels: labels, version: version)
        #else
        throw MadeFileError.couldNotMake
        #endif
    }
}

enum DocumentSources {
    static func refsSuffix(_ block: DocumentSpec.Block, labels: [String: String]) -> String {
        let missing = MadeRefOrder.sorted(Set(block.sources)).filter { labels[$0] != nil && !block.text.contains("[\($0)]") }
        return missing.isEmpty ? "" : " " + missing.map { "[\($0)]" }.joined()
    }
}
