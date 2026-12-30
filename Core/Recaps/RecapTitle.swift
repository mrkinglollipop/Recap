import Foundation

/// A model can finish successfully while returning an empty or generic title.
/// Use the recap's own content rather than persisting that placeholder as its name.
enum RecapTitle {
    static func meaningful(_ title: String?) -> String? {
        guard let title else { return nil }
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.lowercased() != "conversation" else { return nil }
        return clean
    }

    static func fromContent(_ text: String?) -> String? {
        guard let text = meaningful(text) else { return nil }
        let sentence = String(text.prefix { !".!?\n".contains($0) }).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let sentence = meaningful(sentence) else { return nil }
        return ConversationGrouping.clip(sentence, limit: 79) + (sentence.count > 79 ? "…" : "")
    }
}
