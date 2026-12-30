import Foundation
import MetricKit

/// A small, privacy-safe daily digest of MetricKit's on-device smoothness data.
/// MetricKit contains no user content; we retain only aggregate animation and hang buckets.
struct SmoothnessDay: Codable, Identifiable, Equatable {
    var id: String { day }
    let day: String
    let scrollHitchTimeRatio: Double?
    let hangHistogram: String?
}

final class SmoothnessTelemetry: NSObject, MXMetricManagerSubscriber, ObservableObject {
    static let shared = SmoothnessTelemetry()
    @Published private(set) var days: [SmoothnessDay] = []
    private let key = "diagnostics.smoothness.days"
    private let settings: AccountSettings

    init(settings: AccountSettings = .standard) {
        self.settings = settings
        super.init()
        if let data = settings.object(forKey: key) as? Data {
            days = (try? JSONDecoder().decode([SmoothnessDay].self, from: data)) ?? []
        }
    }

    func start() { MXMetricManager.shared.add(self) }
    deinit { MXMetricManager.shared.remove(self) }

    func didReceive(_ payloads: [MXMetricPayload]) {
        for payload in payloads { record(payload) }
    }

    private func record(_ payload: MXMetricPayload) {
        guard let object = try? JSONSerialization.jsonObject(with: payload.jsonRepresentation()) else { return }
        let day = ISO8601DateFormatter().string(from: payload.timeStampEnd).prefix(10)
        let ratio = Self.number(named: "scrollHitchTimeRatio", in: object)
        let hangs = Self.value(named: "hangTimeHistogram", in: object).map { String(describing: $0) }
        guard ratio != nil || hangs != nil else { return }
        let sample = SmoothnessDay(day: String(day), scrollHitchTimeRatio: ratio, hangHistogram: hangs)
        days.removeAll { $0.day == sample.day }
        days.insert(sample, at: 0)
        days = Array(days.prefix(30))
        if let data = try? JSONEncoder().encode(days) { settings.set(data, forKey: key) }
    }

    private static func value(named name: String, in value: Any) -> Any? {
        if let dictionary = value as? [String: Any] {
            if let found = dictionary[name] { return found }
            for child in dictionary.values { if let found = self.value(named: name, in: child) { return found } }
        } else if let array = value as? [Any] {
            for child in array { if let found = self.value(named: name, in: child) { return found } }
        }
        return nil
    }

    private static func number(named name: String, in value: Any) -> Double? {
        guard let value = Self.value(named: name, in: value) else { return nil }
        if let number = value as? NSNumber { return number.doubleValue }
        if let dictionary = value as? [String: Any] {
            return (dictionary["value"] as? NSNumber)?.doubleValue
        }
        return nil
    }
}
