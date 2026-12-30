import Foundation

/// A build must opt in to both the endpoint and the approved disclosure. In particular, a development
/// endpoint by itself cannot accidentally enable enrollment in an otherwise ordinary build.
struct HostedCloudConfiguration {
    let origin: URL
    let processingDisclosure: String

    init?(info: [String: Any] = Bundle.main.infoDictionary ?? [:]) {
        guard info["RecapSignInWithApple"] as? Bool == true,
              let address = info["RecapHostedURL"] as? String, !address.isEmpty,
              let host = RecapServerChoice.normalized(address), let origin = URL(string: "https://" + host),
              let disclosure = (info["RecapHostedProcessingDisclosure"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !disclosure.isEmpty else { return nil }
        self.origin = origin
        self.processingDisclosure = disclosure
    }

    /// Validate locally without altering the code's case or treating it as an endpoint.
    static func invitationCode(_ typed: String) -> String? {
        let code = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...128).contains(code.utf8.count),
              code.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
        return code
    }
}

enum HostedCloudEligibility {
    /// A chosen but not yet signed-in server and a profile waiting for restore are both bindings.
    static func mayJoin(server: RecapServerChoice.State, hasSession: Bool, hasProfile: Bool) -> Bool {
        server == .build && !hasSession && !hasProfile
    }
}
