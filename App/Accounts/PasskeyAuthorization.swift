import AuthenticationServices
import UIKit

@MainActor protocol PasskeyAuthorizing {
    func register(options: PasskeyRegistrationOptions, anchor: UIWindow) async throws -> PasskeyCredential
    func assert(options: PasskeyAssertionOptions, anchor: UIWindow) async throws -> PasskeyCredential
}

/// The same retained-controller lifetime as AppleAccountAuthorization. No AutoFill request or PRF extension.
@MainActor final class PasskeyAuthorization: NSObject, PasskeyAuthorizing,
    ASAuthorizationControllerDelegate, ASAuthorizationControllerPresentationContextProviding {
    /// The build's server host (RECAP_SERVER_HOST in Config/Recap.xcconfig), which is also the associated domain.
    /// Never a server chosen on the sign-in page: iOS allows passkeys only for the build's associated domain.
    nonisolated static let relyingParty = AccountConfiguration.bundledServerURL.host() ?? ""
    private var controller: ASAuthorizationController?
    private var continuation: CheckedContinuation<PasskeyCredential, Error>?
    private var window: UIWindow?

    static func registrationRequest(_ options: PasskeyRegistrationOptions) throws -> ASAuthorizationPlatformPublicKeyCredentialRegistrationRequest {
        guard options.rp.id == relyingParty, options.user.name == "Recap", options.user.displayName == "Recap" else { throw AccountError.response }
        let provider = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: relyingParty)
        let request = provider.createCredentialRegistrationRequest(challenge: try PasskeyEncoding.decode(options.challenge), name: "Recap", userID: try PasskeyEncoding.decode(options.user.id))
        request.displayName = "Recap"
        request.userVerificationPreference = .required
        request.attestationPreference = .none
        request.excludedCredentials = try (options.excludeCredentials ?? []).map {
            ASAuthorizationPlatformPublicKeyCredentialDescriptor(credentialID: try PasskeyEncoding.decode($0.id))
        }
        return request
    }
    static func assertionRequest(_ options: PasskeyAssertionOptions) throws -> ASAuthorizationPlatformPublicKeyCredentialAssertionRequest {
        guard options.rpId == relyingParty else { throw AccountError.response }
        let request = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: relyingParty)
            .createCredentialAssertionRequest(challenge: try PasskeyEncoding.decode(options.challenge))
        request.userVerificationPreference = .required
        request.allowedCredentials = try (options.allowCredentials ?? []).map {
            ASAuthorizationPlatformPublicKeyCredentialDescriptor(credentialID: try PasskeyEncoding.decode($0.id))
        }
        return request
    }
    func register(options: PasskeyRegistrationOptions, anchor: UIWindow) async throws -> PasskeyCredential {
        try await perform(Self.registrationRequest(options), anchor: anchor, immediatelyAvailable: false)
    }
    func assert(options: PasskeyAssertionOptions, anchor: UIWindow) async throws -> PasskeyCredential {
        try await perform(Self.assertionRequest(options), anchor: anchor, immediatelyAvailable: true)
    }
    private func perform(_ request: ASAuthorizationRequest, anchor: UIWindow, immediatelyAvailable: Bool) async throws -> PasskeyCredential {
        guard continuation == nil else { throw AccountError.busy }
        return try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation; window = anchor
            let controller = ASAuthorizationController(authorizationRequests: [request])
            self.controller = controller
            controller.delegate = self; controller.presentationContextProvider = self
            if immediatelyAvailable { controller.performRequests(options: .preferImmediatelyAvailableCredentials) }
            else { controller.performRequests() }
        }
    }
    func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor { window! }
    func authorizationController(controller: ASAuthorizationController, didCompleteWithAuthorization authorization: ASAuthorization) {
        let credential: PasskeyCredential
        if let registration = authorization.credential as? ASAuthorizationPlatformPublicKeyCredentialRegistration,
           let attestation = registration.rawAttestationObject {
            let id = PasskeyEncoding.encode(registration.credentialID)
            credential = PasskeyCredential(id: id, rawId: id, type: "public-key", response: .init(
                clientDataJSON: PasskeyEncoding.encode(registration.rawClientDataJSON),
                attestationObject: PasskeyEncoding.encode(attestation), transports: ["internal", "hybrid"]))
        } else if let assertion = authorization.credential as? ASAuthorizationPlatformPublicKeyCredentialAssertion {
            let id = PasskeyEncoding.encode(assertion.credentialID)
            credential = PasskeyCredential(id: id, rawId: id, type: "public-key", response: .init(
                clientDataJSON: PasskeyEncoding.encode(assertion.rawClientDataJSON),
                authenticatorData: PasskeyEncoding.encode(assertion.rawAuthenticatorData),
                signature: PasskeyEncoding.encode(assertion.signature),
                userHandle: assertion.userID.isEmpty ? nil : PasskeyEncoding.encode(assertion.userID)))
        } else { finish(.failure(AccountError.missingCredential)); return }
        finish(.success(credential))
    }
    func authorizationController(controller: ASAuthorizationController, didCompleteWithError error: Error) {
        finish(.failure((error as? ASAuthorizationError)?.code == .canceled ? AccountError.cancelled : AccountError.missingCredential))
    }
    private func finish(_ result: Result<PasskeyCredential, Error>) {
        let pending = continuation; continuation = nil; controller = nil; window = nil
        pending?.resume(with: result)
    }
}
