import Foundation

/// Invitation links use the app's existing URL scheme, for example
/// `<bundle-id>://cloud/invite?code=<invitation code>`. The code only fills in the review screen;
/// joining still takes the person's own taps.
enum HostedInvitationLink {
    static func link(for code: String, scheme: String = RecapIdentity.urlScheme) -> URL? {
        guard let valid = HostedCloudConfiguration.invitationCode(code) else { return nil }
        var parts = URLComponents()
        parts.scheme = scheme
        parts.host = "cloud"
        parts.path = "/invite"
        parts.queryItems = [URLQueryItem(name: "code", value: valid)]
        return parts.url
    }

    static func code(from url: URL) -> String? {
        guard url.scheme == RecapIdentity.urlScheme,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.host == "cloud", parts.path == "/invite" else { return nil }
        let items = (parts.queryItems ?? []).filter { $0.name == "code" }
        guard items.count == 1, let value = items.first?.value else { return nil }
        return HostedCloudConfiguration.invitationCode(value)
    }

    /// Returns true when the URL is an invitation link, so other link handlers leave it alone.
    /// Without hosted configuration (feature off) there is nothing to open and nothing changes.
    @MainActor @discardableResult
    static func open(_ url: URL, cloud: HostedCloudModel?) -> Bool {
        guard let code = code(from: url) else { return false }
        cloud?.receiveInvitation(code: code)
        return true
    }
}
