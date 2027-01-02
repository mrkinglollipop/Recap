import Foundation

/// First recap: wording for who wrote a recap and why its queued model could not write it.
/// Nothing here picks another model: no automatic hand-off.
enum RecapWriter {
    /// The quiet line at the end of a recap: "Written by Claude Haiku 5.5", "Written by Recap Cloud" or
    /// "Written on this iPhone". nil for a writer the app no longer names (an older provider's run, a journal replay).
    static func writtenBy(origin: String, model: String, hosted: Bool = false) -> String? {
        if origin == "device" { return "Written on this iPhone" }
        if hosted, origin == "cloud" { return "Written by Recap Cloud" }
        guard origin == "cloud", AIModels.vendor(of: model) != nil else { return nil }
        return "Written by " + AIModels.fullTitle(model: model)
    }

    /// The one line under a placeholder title when the newest request for the first recap failed for
    /// good: "Claude Haiku 5.5 couldn’t write this recap after 5 tries: the reply was cut off."
    static func failure(model: String, attempts: Int, error: String?) -> String {
        if code(error) == "hosted_too_large" {
            return "Recap Cloud couldn’t write this recap: the conversation is too long to send."
        }
        if OwnModelSelection.isModelID(model) {
            return "This model can’t write this recap."
        }
        let name = AIModels.vendor(of: model) == nil ? "The recap model" : AIModels.fullTitle(model: model)
        let tries = attempts > 1 ? " after \(attempts) tries" : ""
        return name + " couldn’t write this recap" + tries + (reason(error).map { ": " + $0 } ?? "") + "."
    }

    /// The stored failure code alone, without its marks ("incomplete;routing=1" -> "incomplete").
    static func code(_ error: String?) -> String {
        (error ?? "").split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
    }

    /// B2: what happens next to a first recap that failed for good, shown in a few words under the failure line
    /// so the page does not look like it is still loading. Server purchase fences keep their own wand flow and
    /// say nothing here. `laterRetryLeft` is whether `LaterRecapRetry` can bring this one back, and `swept` is
    /// whether the redo sweep looks at this conversation at all (no run, or a device run).
    static func nextStep(_ error: String?, laterRetryLeft: Bool, swept: Bool = true) -> String? {
        let failure = code(error)
        if ServerFirstRecapHandoff.Failure(rawValue: failure) != nil { return nil }
        if swept, LocalExtractorRunner.revivableCodes.contains(failure) { return "Recap will try again by itself." }
        if swept, LaterRecapRetry.codes.contains(failure), laterRetryLeft { return "Recap will try again by itself in a few hours, or tap the wand to try now." }
        switch failure {
        case "hosted_too_large": return nil
        case "credits": return "Add credit to that account, or tap the wand to pick another model."
        case "authentication": return "Check the key in Settings, or tap the wand to pick another model."
        case "input_too_large": return "Tap the wand to pick a model that takes longer conversations."
        default: return "Tap the wand to try again."
        }
    }

    static func ownModelStep(_ error: String?) -> String {
        switch code(error) {
        case OwnModelRecapRetry.context:
            "Your transcript is saved. Raise the model’s context window to at least 16K in Ollama or LM Studio, or choose a larger model."
        case OwnModelRecapRetry.connection:
            "Your transcript is saved. Check the connection in AI Settings and try again."
        case OwnModelRecapRetry.settings:
            "Your transcript is saved. Check that the model is available, or choose another one."
        case OwnModelRecapRetry.thinking:
            "Your transcript is saved. This model spent its reply on thinking and wrote no answer. Choose a non-thinking model or turn off thinking in your model server."
        case "incomplete":
            "Your transcript is saved. The answer was cut short. Try another model."
        default:
            "Your transcript is saved. The model returned a reply Recap couldn’t use. Try another model."
        }
    }

    static let ambiguousRetryNotice = "The first request may already have been charged. Retrying will send a new request that may cost more."

    /// A short reason for a failure code stored in `job.error` ("<code>;routing=<n>;malformed=<n>").
    static func reason(_ error: String?) -> String? {
        let failure = code(error)
        switch failure {
        case ServerFirstRecapHandoff.Failure.unconfirmed.rawValue: return "the first request may already have been charged"
        case ServerFirstRecapHandoff.Failure.writerUnconfirmed.rawValue: return "the server writer changed and the first request may already have been charged"
        case ServerFirstRecapHandoff.Failure.writerChanged.rawValue: return "the server writer changed before this request was sent"
        case ServerFirstRecapHandoff.Failure.expired.rawValue: return "the server didn’t send this request within three days"
        case ServerFirstRecapHandoff.Failure.notText.rawValue: return "the server writes recaps from text only and writing on this iPhone is off"
        case "incomplete": return "the reply was cut off"
        case "malformed": return "its reply couldn’t be read"
        case "input_too_large": return "the conversation is too long for it"
        case "hosted_too_large": return "the conversation is too long to send"
        case "credits": return "the account is out of credit"
        case "authentication": return "the key wasn’t accepted"
        case "model_unavailable", "routing_unavailable": return "the model isn’t available"
        default: return failure.hasPrefix("rejected") ? "the request was refused" : nil
        }
    }
}
