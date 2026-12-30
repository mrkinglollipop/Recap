import Foundation

/// Turns a round's web citations into one short "Sources" list: each page once, by its title and
/// site, skipping pages already listed in an earlier round or already linked in the answer text.
struct AskWebSources {
    private var seen = Set<String>()

    mutating func block(for annotations: [ProviderToolRound.Annotation], answer: String) -> String {
        var lines: [String] = []
        for annotation in annotations {
            guard let url = URL(string: annotation.url), let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme) else { continue }
            let key = Self.key(url)
            guard !key.isEmpty, seen.insert(key).inserted, !answer.contains("](\(annotation.url))") else { continue }
            let site = Self.site(url)
            var title = annotation.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if title.isEmpty || title == annotation.url { title = site }
            if title.count > 90 { title = String(title.prefix(89)).trimmingCharacters(in: .whitespaces) + "…" }
            let escaped = title.replacingOccurrences(of: "[", with: "\\[").replacingOccurrences(of: "]", with: "\\]")
            let destination = annotation.url.replacingOccurrences(of: " ", with: "%20")
                .replacingOccurrences(of: "(", with: "%28").replacingOccurrences(of: ")", with: "%29")
            lines.append(title == site ? "- [\(escaped)](\(destination))" : "- [\(escaped)](\(destination)) · \(site)")
        }
        return lines.isEmpty ? "" : "**Sources**\n" + lines.joined(separator: "\n")
    }

    /// The same page cited twice (fragment, trailing slash, www., letter case of the host) counts once.
    static func key(_ url: URL) -> String {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false), let host = parts.host?.lowercased() else { return "" }
        parts.fragment = nil; parts.scheme = nil
        parts.host = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        if parts.path.hasSuffix("/") { parts.path.removeLast() }
        return parts.string ?? ""
    }

    static func site(_ url: URL) -> String {
        let host = url.host?.lowercased() ?? url.absoluteString
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }
}
