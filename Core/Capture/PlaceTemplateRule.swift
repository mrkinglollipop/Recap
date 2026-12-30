import Foundation

/// Small additions F: a place's "Recap Template" row reads and writes the same Place rule Recording Rules makes
/// (a While rule on that place with the Afterwards action Recap Template). The rule list is the one source of
/// truth: nothing is stored on the place, and editing either screen changes the other.
///
/// A rule covers a saved place when its trigger is a place whose circle contains the saved place's point.
enum PlaceTemplateRule {
    /// What the row shows.
    enum State: Equatable {
        /// No rule with a template covers the place: the conversation default.
        case noRule
        /// One rule does: its template uid ("" is the conversation default it was cleared to).
        case one(rule: UUID, template: String)
        /// A matching rule exists but cannot affect conversations until it is enabled in Recording Rules.
        case disabled(rule: UUID, template: String)
        /// More than one rule does. The row names the count and opens Recording Rules rather than guess which wins.
        case several(Int)
    }
    /// What choosing a template changes in the rule list.
    enum Change: Equatable {
        case save(RecordingRule)
        case delete(UUID)
        case nothing
    }
    /// A new rule's circle, the same radius the rule editor starts a place with.
    static let radius: Double = 200

    /// Metres between two points on the Earth's surface (haversine).
    static func distance(_ a: (latitude: Double, longitude: Double), _ b: (latitude: Double, longitude: Double)) -> Double {
        let r = 6_371_000.0, rad = Double.pi / 180
        let dLat = (b.latitude - a.latitude) * rad, dLon = (b.longitude - a.longitude) * rad
        let h = sin(dLat / 2) * sin(dLat / 2) + cos(a.latitude * rad) * cos(b.latitude * rad) * sin(dLon / 2) * sin(dLon / 2)
        return 2 * r * asin(min(1, sqrt(h)))
    }

    static func covers(_ rule: RecordingRule, latitude: Double, longitude: Double) -> Bool {
        guard let place = rule.place, !place.latitude.isNaN, !place.longitude.isNaN else { return false }
        return distance((place.latitude, place.longitude), (latitude, longitude)) <= max(place.radius, 1)
    }
    static func template(of rule: RecordingRule) -> String? {
        rule.actions.lazy.compactMap { action -> String? in
            if case .recapTemplate(let uid) = action { return uid }
            return nil
        }.first
    }
    /// The rules covering this place that carry a Recap Template action, in list order.
    static func rules(_ rules: [RecordingRule], latitude: Double, longitude: Double) -> [RecordingRule] {
        rules.filter { template(of: $0) != nil && covers($0, latitude: latitude, longitude: longitude) }
    }
    static func state(_ all: [RecordingRule], latitude: Double, longitude: Double) -> State {
        let found = rules(all, latitude: latitude, longitude: longitude)
        guard let first = found.first else { return .noRule }
        guard found.count == 1 else { return .several(found.count) }
        return first.enabled ? .one(rule: first.id, template: template(of: first) ?? "")
            : .disabled(rule: first.id, template: template(of: first) ?? "")
    }

    /// Choosing `uid` on the place's page ("" is Use Conversation Default).
    /// - One rule: its template changes; the default removes the action, and the rule too when that was all it did.
    /// - No rule: a template adds "At <place> · Recap Template"; the default changes nothing.
    /// - Several: nothing here; they are edited in Recording Rules.
    static func choose(_ uid: String, in all: [RecordingRule], name: String, latitude: Double, longitude: Double) -> Change {
        switch state(all, latitude: latitude, longitude: longitude) {
        case .several, .disabled: return .nothing
        case .noRule:
            guard !uid.isEmpty else { return .nothing }
            let place = PlaceRule(name: name, latitude: latitude, longitude: longitude, radius: radius)
            return .save(RecordingRule(trigger: .init(thing: .place(place), moment: .while), actions: [.recapTemplate(uid)]))
        case .one(let id, let current):
            guard current != uid || uid.isEmpty, var rule = all.first(where: { $0.id == id }) else { return .nothing }
            if uid.isEmpty {
                rule.actions.removeAll { action -> Bool in
                    if case .recapTemplate = action { return true }
                    return false
                }
                return rule.actions.isEmpty ? .delete(id) : .save(rule)
            }
            rule.actions = rule.actions.map { action -> RuleAction in
                if case .recapTemplate = action { return .recapTemplate(uid) }
                return action
            }
            return .save(rule)
        }
    }
}
