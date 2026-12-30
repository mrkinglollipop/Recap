import AuthenticationServices
import CryptoKit
import UIKit

@MainActor protocol AppleAccountAuthorizing {
    func authorize(nonce: String, anchor: UIWindow) async throws -> AppleAccountCredential
    func credentialState(user: String) async throws -> AppleAccountState
}

/// Retains the controller, delegate and window until Apple's answer.
@MainActor final class AppleAccountAuthorization: NSObject, AppleAccountAuthorizing,
    ASAuthorizationControllerDelegate, ASAuthorizationControllerPresentationContextProviding {
    private var controller: ASAuthorizationController?
    private var continuation: CheckedContinuation<AppleAccountCredential, Error>?
    private var window: UIWindow?
    static func request(nonce: String) -> ASAuthorizationAppleIDRequest {
        let request = ASAuthorizationAppleIDProvider().createRequest()
        request.requestedScopes = []
        request.nonce = SHA256.hash(data: Data(nonce.utf8)).map { String(format: "%02x", $0) }.joined()
        return request
    }
    func authorize(nonce: String, anchor: UIWindow) async throws -> AppleAccountCredential {
        guard continuation == nil else { throw AccountError.busy }
        return try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation; window = anchor
            let controller = ASAuthorizationController(authorizationRequests: [Self.request(nonce: nonce)])
            self.controller = controller
            controller.delegate = self; controller.presentationContextProvider = self
            controller.performRequests()
        }
    }
    func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor { window! }
    func authorizationController(controller: ASAuthorizationController, didCompleteWithAuthorization authorization: ASAuthorization) {
        guard let apple = authorization.credential as? ASAuthorizationAppleIDCredential,
              let token = apple.identityToken.flatMap({ String(data: $0, encoding: .utf8) }), !token.isEmpty,
              let code = apple.authorizationCode.flatMap({ String(data: $0, encoding: .utf8) }), !code.isEmpty else {
            finish(.failure(AccountError.missingCredential)); return
        }
        finish(.success(AppleAccountCredential(user: apple.user, identityToken: token, authorizationCode: code)))
    }
    func authorizationController(controller: ASAuthorizationController, didCompleteWithError error: Error) {
        finish(.failure((error as? ASAuthorizationError)?.code == .canceled ? AccountError.cancelled : AccountError.missingCredential))
    }
    private func finish(_ result: Result<AppleAccountCredential, Error>) {
        let pending = continuation; continuation = nil; controller = nil; window = nil
        pending?.resume(with: result)
    }
    func credentialState(user: String) async throws -> AppleAccountState {
        let state = try await ASAuthorizationAppleIDProvider().credentialState(forUserID: user)
        switch state {
        case .authorized: return .authorized
        case .revoked: return .revoked
        case .notFound: return .notFound
        case .transferred: return .transferred
        @unknown default: return .notFound
        }
    }
}
