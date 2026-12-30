import Foundation

/// Template icons use a symbol on a colour, or a picture made with Image Playground, like a routine's. They are kept
/// in account settings by template uid so the template rows and the mirror stay unchanged. A template with no custom
/// icon shows its default.
enum TemplateLooks {
    static let key = "templateLooks"

    static func all(_ settings: AccountSettings) -> [String: IconLook] {
        guard let data = settings.data(forKey: key), let looks = try? JSONDecoder().decode([String: IconLook].self, from: data) else { return [:] }
        return looks
    }
    /// nil removes the template's icon (it shows its default again).
    static func set(_ look: IconLook?, for uid: String, in settings: AccountSettings) {
        var looks = all(settings)
        looks[uid] = look.map { var stored = $0; stored.name = ""; return stored }
        if let data = try? JSONEncoder().encode(looks) { settings.set(data, forKey: key) }
    }
    static func defaultLook(_ template: RecapTemplate) -> IconLook {
        switch template.role {
        case .conversation: return IconLook(symbol: "text.bubble.fill", color: RoutineColor.blue.rawValue)
        case .day: return IconLook(symbol: "moon.stars.fill", color: RoutineColor.indigo.rawValue)
        case nil:
            // Stable across launches (unlike `hashValue`), so a template keeps its colour.
            let colors = RoutineColor.allCases
            let seed = template.uid.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF }
            return IconLook(symbol: "doc.text.fill", color: colors[seed % colors.count].rawValue)
        }
    }
    static func look(_ template: RecapTemplate, in looks: [String: IconLook]) -> IconLook {
        var look = looks[template.uid] ?? defaultLook(template)
        look.name = template.name
        return look
    }
}
