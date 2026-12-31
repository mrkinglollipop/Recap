import Foundation
import Security

/// Dictation services turn a short spoken question into text. Each is an American company; audio goes only to the
/// service the owner picks in AI › Dictation.
enum DictationService: String, CaseIterable, Identifiable {
    case xai, openrouter, openai, groq
    var id: String { rawValue }
    var title: String {
        switch self {
        case .xai: return "xAI (Grok)"
        case .openrouter: return "OpenRouter"
        case .openai: return "OpenAI"
        case .groq: return "Groq"
        }
    }
    /// The model names offered for this service. The first is the default.
    var models: [(id: String, title: String)] {
        switch self {
        case .xai: return [("grok-voice-transcribe-2.0", "Grok Voice Transcribe 2.0")]
        case .openrouter: return [("x-ai/grok-stt-2.0", "Grok STT 2.0")]
        case .openai: return [("gpt-4o-transcribe", "GPT-4o Transcribe"), ("gpt-4o-mini-transcribe", "GPT-4o Mini Transcribe"), ("whisper-1", "Whisper")]
        case .groq: return [("whisper-large-v3-turbo", "Whisper Large v3 Turbo"), ("whisper-large-v3", "Whisper Large v3")]
        }
    }
    var defaultModel: String { models[0].id }
    /// The saved key it reuses (xAI, OpenRouter and OpenAI already have one); Groq keeps its own.
    var processingProvider: ProcessingProvider? {
        switch self {
        case .xai: return .xai
        case .openrouter: return .openrouter
        case .openai: return .openai
        case .groq: return nil
        }
    }
    var endpoint: URL {
        switch self {
        case .xai: return URL(string: "https://api.x.ai/v1/stt")!
        case .openrouter: return URL(string: "https://openrouter.ai/api/v1/audio/transcriptions")!
        case .openai: return URL(string: "https://api.openai.com/v1/audio/transcriptions")!
        case .groq: return URL(string: "https://api.groq.com/openai/v1/audio/transcriptions")!
        }
    }
}

enum DictationError: Error, LocalizedError, Equatable {
    case onDeviceOnly, hostedChoiceRequired, noKey(String), microphoneDenied, nothingHeard, failed(String)
    var errorDescription: String? {
        switch self {
        case .onDeviceOnly: return "Turn off On-device only to dictate."
        case .hostedChoiceRequired: return "Choose a dictation service in Settings › AI › Dictation while Recap Cloud is active."
        case .noKey(let service): return "Add a \(service) key in Settings › AI › Dictation."
        case .microphoneDenied: return "Allow the microphone in Settings to dictate."
        case .nothingHeard: return "Didn’t hear anything."
        case .failed(let message): return message
        }
    }
}

/// Groq has no entry in `ProcessingProvider`, so its one key lives in its own Keychain item.
struct DictationKeyStore {
    static let service = "recap.dictation-key"
    let items: any ArchiveSecItemAccess
    init(items: any ArchiveSecItemAccess = SystemArchiveSecItems()) { self.items = items }
    private var base: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: Self.service,
         kSecAttrAccount as String: "groq", kSecAttrSynchronizable as String: false]
    }
    func read() -> String? {
        var query = base
        query[kSecReturnData as String] = true; query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard items.copyMatching(query, result: &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
    func save(_ key: String) throws {
        let key = try ProviderKeyValidation.normalized(key)
        let attributes: [String: Any] = [kSecValueData as String: Data(key.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        var status = items.update(base, attributes: attributes)
        if status == errSecItemNotFound { status = items.add(base.merging(attributes) { _, new in new }) }
        guard status == errSecSuccess else { throw KeyStoreError.status(status) }
    }
    func delete() {
        _ = items.delete(base)
    }
}

/// The owner's choice, saved with the account's settings.
struct DictationChoice {
    let defaults: AccountSettings
    /// A service the person actually picked in AI › Dictation. The historic xAI fallback is not a choice.
    var explicitService: DictationService? {
        defaults.string(forKey: "dictation.service").flatMap(DictationService.init(rawValue:))
    }
    var service: DictationService {
        get { explicitService ?? .xai }
        nonmutating set { defaults.set(newValue.rawValue, forKey: "dictation.service") }
    }
    func model(for service: DictationService) -> String {
        let saved = defaults.string(forKey: "dictation.model.\(service.rawValue)")
        return service.models.contains { $0.id == saved } ? saved! : service.defaultModel
    }
    @discardableResult func setModel(_ id: String, for service: DictationService) -> Bool {
        defaults.set(id, forKey: "dictation.model.\(service.rawValue)")
    }
    func key(for service: DictationService, keys: any ProviderKeyStoring,
             groqKeys: DictationKeyStore = DictationKeyStore()) -> String? {
        if let provider = service.processingProvider {
            // Account vendors keep each key under its account; read the one in use, as recaps do.
            let saved: String?
            if provider.hasAccounts {
                let account = ClaudeAccounts(defaults: defaults, keys: keys, vendor: provider).active
                saved = (try? keys.readAccountKey(account: account, vendor: provider)) ?? nil
            } else {
                saved = (try? keys.read(for: provider)) ?? nil
            }
            guard let saved, !saved.isEmpty else { return nil }
            return saved
        }
        return groqKeys.read()
    }

    /// Resolves the service, model and personal key to send with right now. While an active Recap Cloud
    /// membership is configured, dictation is not relayed through it: the person must have explicitly
    /// picked a provider here and still hold their own key for it.
    func plan(keys: any ProviderKeyStoring, groqKeys: DictationKeyStore = DictationKeyStore(),
              hostedRestriction: Bool) throws -> DictationPlan {
        let service: DictationService
        if hostedRestriction {
            guard let saved = explicitService else { throw DictationError.hostedChoiceRequired }
            service = saved
        } else {
            service = self.service
        }
        guard let key = key(for: service, keys: keys, groqKeys: groqKeys) else {
            throw DictationError.noKey(service.title)
        }
        return DictationPlan(service: service, model: model(for: service), key: key)
    }
}

/// The personal service, model and key for one dictation send.
struct DictationPlan: Equatable {
    let service: DictationService
    let model: String
    let key: String
}

/// Reads whether this configured build has an active Recap Cloud membership. Hosted processing does not
/// include live dictation, so an active membership makes Ask dictation require a separate explicit choice.
struct HostedCloudDictationPolicy {
    let configuration: HostedCloudConfiguration?
    let membership: HostedCloudMembershipStore

    init(configuration: HostedCloudConfiguration? = HostedCloudConfiguration(),
         membership: HostedCloudMembershipStore = HostedCloudMembershipStore()) {
        self.configuration = configuration
        self.membership = membership
    }

    var restrictsDictation: Bool {
        guard let configuration else { return false }
        do {
            guard let membership = try membership.read() else { return false }
            return membership.active && membership.origin == configuration.origin
        } catch {
            // A locked Keychain does not prove the membership ended; keep the restriction in a hosted build.
            return true
        }
    }
}

/// One short recording in, text out.
struct CloudDictationClient {
    var session: URLSession = ProviderHTTPSession.make()

    /// The multipart body. xAI wants `file` last; the OpenAI-shaped services take the same fields.
    static func request(service: DictationService, model: String, key: String, audio: Data, boundary: String = UUID().uuidString) -> URLRequest {
        var request = URLRequest(url: service.endpoint, timeoutInterval: 60)
        request.httpMethod = "POST"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        if service == .openrouter {
            // OpenRouter takes the audio as base64 inside JSON, not a form upload.
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: ["model": model, "input_audio": ["data": audio.base64EncodedString(), "format": "m4a"]])
            return request
        }
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        field("model", model)
        if service == .xai { field("language", "en"); field("format", "true") } else { field("response_format", "json") }
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"dictation.m4a\"\r\nContent-Type: audio/mp4\r\n\r\n".utf8))
        body.append(audio)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        request.httpBody = body
        return request
    }
    static func text(in data: Data) -> String? {
        (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["text"] as? String
    }
    func transcribe(_ samples: [Float], service: DictationService, model: String, key: String) async throws -> String {
        let audio = try OpenRouterTranscriber.m4a(samples)
        let request = Self.request(service: service, model: model, key: key, audio: audio)
        let (data, response): (Data, URLResponse)
        do { (data, response) = try await session.data(for: request) }
        catch let error as URLError where error.code == .cancelled { throw CancellationError() }
        catch { throw DictationError.failed("Couldn’t reach \(service.title).") }
        guard let http = response as? HTTPURLResponse else { throw DictationError.failed("Couldn’t reach \(service.title).") }
        guard http.statusCode == 200 else {
            switch http.statusCode {
            case 401, 403: throw DictationError.failed("\(service.title) rejected the key.")
            case 402: throw DictationError.failed("\(service.title) is out of credit.")
            case 429: throw DictationError.failed("\(service.title) is busy. Try again.")
            default: throw DictationError.failed("\(service.title) couldn’t transcribe (HTTP \(http.statusCode)).")
            }
        }
        guard let text = Self.text(in: data)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { throw DictationError.nothingHeard }
        return text
    }
}
