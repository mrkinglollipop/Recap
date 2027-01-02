import Darwin
import Foundation

/// Fixed messages: the address, credentials and the server's response never appear in errors.
enum OwnModelError: Error, Equatable, LocalizedError {
    case invalidAddress, publicHTTP, unreachable, localNetworkDenied, authentication, wrongServer, noModels
    case unavailable, contextLimit, invalidReply, doesNotUseTools, secureConnection, settingsUnavailable, outputLimit, thinkingOnly, textOnly, askAttachments, selectionChanged, privacyChanged

    var errorDescription: String? {
        switch self {
        case .invalidAddress: "Enter your computer’s address, including the port if it needs one."
        case .publicHTTP: "Use HTTPS for this address. HTTP is only allowed on a local or private network."
        case .unreachable: "Can’t reach your computer. Check that it’s awake and the model server is running."
        case .localNetworkDenied: "Turn on Local Network for Recap in iPhone Settings, then try again."
        case .authentication: "That key didn’t work. Check the key from your computer and try again."
        case .wrongServer: "This address doesn’t serve an OpenAI-compatible model list."
        case .noModels: "Your computer answered. Load a model on it, then check again."
        case .unavailable: "Your computer couldn’t use the selected model. Check that it’s available and try again."
        case .contextLimit: "This model can’t fit all the text. Raise its context window to at least 16K in Ollama or LM Studio, or choose a larger model."
        case .textOnly: "This model only receives text. Remove images and other non-text files, then try again."
        case .askAttachments: "Ask with your own model searches recordings in Recap. Remove the attachments, or import them into Recap first."
        case .outputLimit: "This model stopped before its answer was complete."
        case .thinkingOnly: "This model spent its reply on thinking and wrote no answer. Choose a non-thinking model or turn off thinking in your model server."
        case .invalidReply: "This model didn’t return a usable answer. Choose another model or try again."
        case .doesNotUseTools: "This model doesn’t support the tools Ask needs. Choose another model."
        case .privacyChanged: "Privacy settings changed before Ask could finish. Your question is saved; try again."
        case .selectionChanged: "Your model settings changed or aren’t available. Check AI settings and try again."
        case .settingsUnavailable: "Couldn’t save your model settings. Try again."
        case .secureConnection: "Recap couldn’t make a secure connection. Check the address and your computer’s certificate."
        }
    }
}

/// Normalizes user input before any request can be constructed. HTTP host allowlists here and in
/// Info.plist must agree. HTTPS uses ordinary system trust, including for Tailscale names.
struct OwnModelEndpoint: Equatable, Sendable {
    enum Resource: String {
        case models
        case chat = "chat/completions"
    }

    let base: URL
    let isLocalName: Bool
    let isPrivate: Bool

    init(_ address: String) throws {
        let text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= 2048,
              text.unicodeScalars.allSatisfy({ !CharacterSet.whitespacesAndNewlines.contains($0)
                  && !CharacterSet.controlCharacters.contains($0) }),
              !text.contains("\\") else { throw OwnModelError.invalidAddress }

        let explicitScheme = text.contains("://")
        guard var parts = URLComponents(string: explicitScheme ? text : "https://" + text),
              let parsedHost = parts.host, !parsedHost.isEmpty,
              let authority = (explicitScheme ? text.components(separatedBy: "://").dropFirst().first : text)?
                  .split(separator: "/", maxSplits: 1).first,
              !authority.contains("%"), !authority.hasSuffix(":"),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.port.map({ (1...65535).contains($0) }) ?? true else { throw OwnModelError.invalidAddress }

        let host = parsedHost.lowercased()
        let unbracketed = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        let ip = Self.literalIsPrivate(unbracketed)
        let dotless = !host.contains(".") && Self.isDNSLabel(host) && !Self.isAmbiguousNumeric(host)
        let local = host.hasSuffix(".local") || (dotless && ip == nil)
        // URL parsers can interpret abbreviated, hexadecimal and octal IPv4 spellings differently.
        // Accept only canonical IPv4/IPv6 literals or conventional DNS names.
        guard ip != nil || (host.split(separator: ".", omittingEmptySubsequences: false)
            .allSatisfy { Self.isDNSLabel(String($0)) } && !Self.isAmbiguousNumeric(host)),
              !host.hasSuffix(".") else { throw OwnModelError.invalidAddress }

        let scheme = explicitScheme ? parts.scheme?.lowercased() : ((ip == true || local) ? "http" : "https")
        guard scheme == "http" || scheme == "https" else { throw OwnModelError.invalidAddress }
        guard scheme != "http" || ip == true || local else { throw OwnModelError.publicHTTP }

        let segments = parts.percentEncodedPath.split(separator: "/")
        guard segments.allSatisfy({ part in
            part != "." && part != ".." && part.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95, 126].contains($0)
            }
        }) else { throw OwnModelError.invalidAddress }
        let path = segments.map(String.init) + (segments.last == "v1" ? [] : ["v1"])
        parts.scheme = scheme
        parts.percentEncodedPath = "/" + path.joined(separator: "/")
        guard let url = parts.url else { throw OwnModelError.invalidAddress }
        base = url
        isLocalName = local
        isPrivate = ip == true || local
    }

    func url(for resource: Resource) -> URL {
        base.appending(path: resource.rawValue)
    }

    /// nil is a name, false is a well-formed literal that must use HTTPS.
    static func literalIsPrivate(_ host: String) -> Bool? {
        var v4 = in_addr()
        if inet_pton(AF_INET, host, &v4) == 1 {
            let ip = UInt32(bigEndian: v4.s_addr)
            return ip >> 24 == 10 || ip >> 24 == 127 || ip >> 22 == 0x191
                || ip >> 20 == 0xAC1 || ip >> 16 == 0xC0A8 || ip >> 16 == 0xA9FE
        }
        var v6 = in6_addr()
        guard inet_pton(AF_INET6, host, &v6) == 1 else { return nil }
        return withUnsafeBytes(of: &v6) { bytes in
            bytes[0] & 0xFE == 0xFC || (bytes.prefix(15).allSatisfy { $0 == 0 } && bytes[15] == 1)
        }
    }

    private static func isAmbiguousNumeric(_ host: String) -> Bool {
        host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            !label.isEmpty && (label.utf8.allSatisfy { (48...57).contains($0) } || label.hasPrefix("0x"))
        }
    }

    private static func isDNSLabel(_ label: String) -> Bool {
        (1...63).contains(label.utf8.count) && !label.hasPrefix("-") && !label.hasSuffix("-")
            && label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
    }
}