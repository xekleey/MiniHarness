import AuthenticationServices
import Foundation
import MiniAgentCore
import UIKit

/// Production iOS `ASWebAuthenticationSession` bridge implementing `MCPOAuthInteractiveAuthorizer`.
/// Keeps `AuthenticationServices` and `UIKit` strictly isolated in the App shell while `MiniAgentCore` remains pure Swift.
final class MCPOAuthSessionAuthorizer: NSObject, MCPOAuthInteractiveAuthorizer, @unchecked Sendable {
    @MainActor private var activeSession: ASWebAuthenticationSession?
    @MainActor private var activeAnchorProvider: ActiveWindowPresentationContextProvider?

    func authorize(authorizationURL: URL, callbackScheme: String) async throws -> URL {
        try await presentAuthenticationSession(
            authorizationURL: authorizationURL,
            callbackScheme: callbackScheme
        )
    }

    @MainActor
    private func presentAuthenticationSession(
        authorizationURL: URL,
        callbackScheme: String
    ) async throws -> URL {
        guard let anchor = ActiveWindowPresentationContextProvider.resolveCurrentAnchor() else {
            throw MCPError.oauthError(
                code: "no_presentation_window",
                message: "No active window scene is available to present OAuth authentication."
            )
        }

        return try await withCheckedThrowingContinuation { continuation in
            let anchorProvider = ActiveWindowPresentationContextProvider(fallbackAnchor: anchor)
            let session = ASWebAuthenticationSession(
                url: authorizationURL,
                callbackURLScheme: callbackScheme
            ) { [weak self] callbackURL, error in
                Task { @MainActor in
                    self?.activeSession = nil
                    self?.activeAnchorProvider = nil
                }

                if let authError = error as? ASWebAuthenticationSessionError,
                   authError.code == .canceledLogin {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if let error {
                    continuation.resume(
                        throwing: MCPError.oauthError(
                            code: "web_auth_failed",
                            message: error.localizedDescription
                        )
                    )
                    return
                }
                guard let callbackURL else {
                    continuation.resume(
                        throwing: MCPError.oauthError(
                            code: "missing_callback_url",
                            message: "OAuth authentication completed without returning a callback URL."
                        )
                    )
                    return
                }
                continuation.resume(returning: callbackURL)
            }

            session.presentationContextProvider = anchorProvider
            session.prefersEphemeralWebBrowserSession = false
            self.activeAnchorProvider = anchorProvider
            self.activeSession = session

            if !session.start() {
                self.activeSession = nil
                self.activeAnchorProvider = nil
                continuation.resume(
                    throwing: MCPError.oauthError(
                        code: "web_auth_start_failed",
                        message: "Unable to present ASWebAuthenticationSession."
                    )
                )
            }
        }
    }
}

@MainActor
private final class ActiveWindowPresentationContextProvider: NSObject, ASWebAuthenticationPresentationContextProviding {
    private let fallbackAnchor: ASPresentationAnchor

    init(fallbackAnchor: ASPresentationAnchor) {
        self.fallbackAnchor = fallbackAnchor
        super.init()
    }

    static func resolveCurrentAnchor() -> ASPresentationAnchor? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let orderedScenes = scenes.sorted { lhs, rhs in
            (lhs.activationState == .foregroundActive ? 0 : 1) < (rhs.activationState == .foregroundActive ? 0 : 1)
        }
        if let keyWindow = orderedScenes.flatMap(\.windows).first(where: \.isKeyWindow) {
            return keyWindow
        }
        if let firstWindow = orderedScenes.flatMap(\.windows).first {
            return firstWindow
        }
        if let activeScene = orderedScenes.first {
            return ASPresentationAnchor(windowScene: activeScene)
        }
        return nil
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        Self.resolveCurrentAnchor() ?? fallbackAnchor
    }
}
