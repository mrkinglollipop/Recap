import Foundation

struct HostedCloudUsageNotice: Equatable {
    let title: String
    let detail: String

    /// The same pause wording the Usage screen shows, for one feature without having to read the others.
    static func paused(_ feature: HostedCloudFeature, resetAt: Int64?) -> Self {
        let item = feature == .ask ? "Ask" : HostedCloudUsageWords.name(feature)
        return Self(title: "Cloud \(item) paused", detail: detail(reset: resetAt, paused: true))
    }

    static func servicePaused() -> Self {
        Self(title: "Recap Cloud paused", detail: detail(reset: nil, paused: true))
    }

    static func make(from wait: ServerProcessingEngine.HostedAudioWait) -> Self? {
        if wait.reason == "hosted-audio-too-long" {
            return Self(title: "Recording too long for Cloud transcription", detail: detail(reset: nil, paused: true))
        }
        let reason: String
        switch wait.reason {
        case "hosted-pause:quota-exceeded": reason = "Monthly transcription allowance used."
        case "hosted-pause:spending-paused": reason = "The test server’s processing budget is paused."
        case "hosted-pause:hosted-disabled": reason = "The test server has turned off transcription."
        default: return nil
        }
        let reset = wait.resetAt.map {
            let date = Date(timeIntervalSince1970: Double($0) / 1000).formatted(date: .abbreviated, time: .shortened)
            return "Resets \(date). "
        } ?? ""
        return Self(title: "Cloud transcription paused",
                    detail: reset + reason + " Recording continues. Audio stays on this iPhone.")
    }

    static func make(from usage: HostedCloudUsage) -> Self? {
        let features = HostedCloudFeature.monthly + [.summary]
        if features.contains(where: { usage.status(for: $0) == .servicePaused }) {
            return servicePaused()
        }
        for feature in features {
            if case .paused(let reset) = usage.status(for: feature) {
                return paused(feature, resetAt: reset)
            }
        }
        for feature in HostedCloudFeature.monthly where usage.status(for: feature) == .near {
            if let allowance = usage.allowance(for: feature) {
                let remaining = HostedCloudUsageWords.units(allowance.remaining, for: feature, abbreviated: false)
                let item = HostedCloudUsageWords.name(feature)
                let title = feature == .audio ? "\(remaining) of Cloud transcription left" : "\(remaining) Cloud \(item) left"
                return Self(title: title, detail: detail(reset: allowance.resetAt, paused: false))
            }
        }
        return nil
    }

    private static func detail(reset: Int64?, paused: Bool) -> String {
        let safe = paused ? "Recording continues. Audio stays on this iPhone." : "Recording continues."
        return reset.map { "Resets \(HostedCloudUsageWords.date($0)). \(safe)" } ?? safe
    }
}

enum HostedCloudUsageWords {
    static func label(_ feature: HostedCloudFeature) -> String {
        switch feature {
        case .audio: return "Transcription"
        case .recap: return "Recaps"
        case .ask: return "Ask questions"
        case .summary: return "Background summaries"
        }
    }

    static func name(_ feature: HostedCloudFeature) -> String {
        feature == .ask ? "Ask questions" : label(feature).lowercased()
    }

    static func units(_ value: Int64, for feature: HostedCloudFeature, abbreviated: Bool = true) -> String {
        guard feature == .audio else { return value.formatted() }
        guard value > 0 else { return "0 \(abbreviated ? "h" : "hours")" }
        if value < 60_000 { return abbreviated ? "<1 min" : "Less than 1 minute" }
        let totalMinutes = value / 60_000
        let hours = totalMinutes / 60, minutes = totalMinutes % 60
        if hours == 0 {
            return "\(minutes.formatted()) \(abbreviated ? "min" : minutes == 1 ? "minute" : "minutes")"
        }
        if abbreviated {
            return minutes == 0 ? "\(hours.formatted()) h" : "\(hours.formatted()) h \(minutes.formatted()) min"
        }
        let hourText = "\(hours.formatted()) \(hours == 1 ? "hour" : "hours")"
        guard minutes > 0 else { return hourText }
        return hourText + " \(minutes.formatted()) \(minutes == 1 ? "minute" : "minutes")"
    }

    static func date(_ value: Int64) -> String {
        Date(timeIntervalSince1970: Double(value) / 1000).formatted(date: .abbreviated, time: .omitted)
    }
}
