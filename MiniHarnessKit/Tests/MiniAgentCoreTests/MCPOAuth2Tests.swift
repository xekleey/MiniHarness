import Foundation
import MiniAgentCore
import os
import Testing

private final class MockOAuthHTTPTransport: LLMHTTPTransport, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) async throws -> LLMHTTPStreamResponse

    private let lock: OSAllocatedUnfairLock<(count: Int, requests: [URLRequest], handler: Handler)>

    init(handler: @escaping Handler) {
        self.lock = OSAllocatedUnfairLock(initialState: (0, [], handler))
    }

    var requestCount: Int { lock.withLock { $0.count } }
    var requests: [URLRequest] { lock.withLock { $0.requests } }

    func stream(for request: URLRequest) async throws -> LLMHTTPStreamResponse {
        let handler = lock.withLock { state -> Handler in
            state.count += 1
            state.requests.append(request)
            return state.handler
        }
        return try await handler(request)
    }

    static func json(_ status: Int = 200, _ obj: [String: Any]) -> LLMHTTPStreamResponse {
        let data = (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data()
        let stream = AsyncThrowingStream<Data, Error> { cont in
            cont.yield(data)
            cont.finish()
        }
        return LLMHTTPStreamResponse(statusCode: status, headers: ["Content-Type": "application/json"], bodyChunks: stream)
    }
}

private final class MockInteractiveAuthorizer: MCPOAuthInteractiveAuthorizer, @unchecked Sendable {
    let callbackBuilder: @Sendable (URL, String) throws -> URL
    private let capturedURLs = OSAllocatedUnfairLock<[URL]>(initialState: [])

    init(callbackBuilder: @escaping @Sendable (URL, String) throws -> URL) {
        self.callbackBuilder = callbackBuilder
    }

    var lastAuthURL: URL? { capturedURLs.withLock { $0.last } }

    func authorize(authorizationURL: URL, callbackScheme: String) async throws -> URL {
        capturedURLs.withLock { $0.append(authorizationURL) }
        return try callbackBuilder(authorizationURL, callbackScheme)
    }
}

@Suite("MCP OAuth 2.1 + PKCE (RFC 9728 / 8414 / 7591 / 8707)")
struct MCPOAuth2Tests {
    @Test("PKCE S256 challenge and WWW-Authenticate header parsing conform to RFC 7636 / RFC 9728")
    func pkceAndWWWAuthenticate() {
        // RFC 7636 Appendix B test vector:
        let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
        let expectedChallenge = "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
        #expect(MCPOAuth2Engine.makeCodeChallengeS256(verifier: verifier) == expectedChallenge)

        let challenge = MCPOAuth2Engine.parseWWWAuthenticate(
            #"Bearer realm="mcp", resource_metadata="https://api.example.com/.well-known/oauth-protected-resource", scope="mcp:read mcp:write""#
        )
        #expect(challenge?.resourceMetadataURL?.absoluteString == "https://api.example.com/.well-known/oauth-protected-resource")
        #expect(challenge?.scope == "mcp:read mcp:write")
    }

    @Test("Full RFC 9728 -> RFC 8414 -> RFC 7591 DCR -> PKCE S256 interactive flow stores tokens in Keychain and Redactor")
    func fullInteractiveOAuthFlow() async throws {
        let serverID = MCPServerID()
        let serverURL = URL(string: "https://mcp.example.com/api")!
        let vault = InMemorySecretVault()
        let redactor = try Redactor()
        let persistedClientID = OSAllocatedUnfairLock<String?>(initialState: nil)

        let http = MockOAuthHTTPTransport { req in
            let url = req.url?.absoluteString ?? ""
            if url.contains("oauth-protected-resource") {
                return MockOAuthHTTPTransport.json(200, [
                    "resource": "https://mcp.example.com/api",
                    "authorization_servers": ["https://auth.example.com"],
                    "scopes_supported": ["mcp:tools"],
                ])
            }
            if url.contains("oauth-authorization-server") {
                return MockOAuthHTTPTransport.json(200, [
                    "issuer": "https://auth.example.com",
                    "authorization_endpoint": "https://auth.example.com/authorize",
                    "token_endpoint": "https://auth.example.com/token",
                    "registration_endpoint": "https://auth.example.com/register",
                ])
            }
            if url == "https://auth.example.com/register" {
                return MockOAuthHTTPTransport.json(201, [
                    "client_id": "dyn-client-42",
                ])
            }
            if url == "https://auth.example.com/token" {
                let bodyStr = String(decoding: req.httpBody ?? Data(), as: UTF8.self)
                #expect(bodyStr.contains("grant_type=authorization_code"))
                #expect(bodyStr.contains("client_id=dyn-client-42"))
                #expect(bodyStr.contains("code=auth-code-999"))
                #expect(bodyStr.contains("code_verifier="))
                #expect(bodyStr.contains("resource=https%3A%2F%2Fmcp.example.com%2Fapi"))
                return MockOAuthHTTPTransport.json(200, [
                    "access_token": "oauth-access-secret-token-12345",
                    "refresh_token": "oauth-refresh-secret-token-67890",
                    "token_type": "Bearer",
                    "expires_in": 3600,
                    "scope": "mcp:tools",
                ])
            }
            return MockOAuthHTTPTransport.json(404, ["error": "not_found"])
        }

        let authorizer = MockInteractiveAuthorizer { authURL, scheme in
            #expect(scheme == "miniharness")
            let comps = URLComponents(url: authURL, resolvingAgainstBaseURL: false)!
            let state = comps.queryItems?.first(where: { $0.name == "state" })?.value ?? ""
            let method = comps.queryItems?.first(where: { $0.name == "code_challenge_method" })?.value
            let resource = comps.queryItems?.first(where: { $0.name == "resource" })?.value
            #expect(method == "S256")
            #expect(resource == "https://mcp.example.com/api")
            return URL(string: "miniharness://oauth/mcp/callback?code=auth-code-999&state=\(state)")!
        }

        let engine = MCPOAuth2Engine(
            httpTransport: http,
            secretVault: vault,
            redactor: redactor,
            interactiveAuthorizer: authorizer,
            onPersistDynamicClient: { _, reg in
                persistedClientID.withLock { $0 = reg.clientID }
            }
        )

        let outcome = try await engine.authenticateInteractive(
            serverID: serverID,
            serverURL: serverURL,
            oauthConfig: MCPOAuthConfiguration()
        )
        #expect(outcome.tokenSet.accessToken == "oauth-access-secret-token-12345")
        #expect(outcome.tokenSet.refreshToken == "oauth-refresh-secret-token-67890")
        #expect(outcome.dynamicClient?.clientID == "dyn-client-42")
        #expect(persistedClientID.withLock { $0 } == "dyn-client-42")
        #expect(await engine.hasStoredToken(for: serverID))

        // Verify both access and refresh tokens are scrubbed by Redactor!
        #expect(redactor.redact("leaked oauth-access-secret-token-12345 and oauth-refresh-secret-token-67890") == "leaked [REDACTED] and [REDACTED]")
    }

    @Test("OAuth rejects CSRF state mismatch without calling token endpoint")
    func rejectsCSRFStateMismatch() async throws {
        let vault = InMemorySecretVault()
        let redactor = try Redactor()
        let http = MockOAuthHTTPTransport { _ in
            Issue.record("Token endpoint must NOT be called when state mismatches")
            return MockOAuthHTTPTransport.json(500, [:])
        }
        let authorizer = MockInteractiveAuthorizer { _, _ in
            URL(string: "miniharness://oauth/mcp/callback?code=evil-code&state=wrong-state")!
        }
        let engine = MCPOAuth2Engine(
            httpTransport: http,
            secretVault: vault,
            redactor: redactor,
            interactiveAuthorizer: authorizer
        )
        let config = MCPOAuthConfiguration(
            clientID: "static-id",
            authorizationEndpoint: URL(string: "https://auth.example.com/authorize")!,
            tokenEndpoint: URL(string: "https://auth.example.com/token")!
        )
        do {
            _ = try await engine.authenticateInteractive(
                serverID: MCPServerID(),
                serverURL: URL(string: "https://mcp.example.com")!,
                oauthConfig: config
            )
            Issue.record("Expected state_mismatch error")
        } catch let error as MCPError {
            if case .oauthError(let code, _) = error {
                #expect(code == "state_mismatch")
            } else {
                Issue.record("Unexpected MCPError: \(error)")
            }
        }
        #expect(http.requestCount == 0)
    }

    @Test("Single-flight refresh coalesces concurrent callers into exactly ONE refresh POST")
    func singleFlightConcurrentRefresh() async throws {
        let serverID = MCPServerID()
        let serverURL = URL(string: "https://mcp.example.com/api")!
        let vault = InMemorySecretVault()
        let redactor = try Redactor()

        // Seed an expired token set with a valid refresh_token in Keychain.
        let expired = MCPOAuthTokenSet(
            accessToken: "expired-access-token",
            refreshToken: "valid-refresh-token",
            expiresAt: Date(timeIntervalSinceNow: -300)
        )
        let encoded = String(decoding: try JSONEncoder().encode(expired), as: UTF8.self)
        try await vault.setSecret(encoded, forKey: MCPOAuth2Engine.tokenSecretKey(for: serverID))

        let tokenRefreshCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let http = MockOAuthHTTPTransport { req in
            if req.url?.absoluteString == "https://auth.example.com/token" {
                try await Task.sleep(for: .milliseconds(80))
                tokenRefreshCount.withLock { $0 += 1 }
                return MockOAuthHTTPTransport.json(200, [
                    "access_token": "fresh-access-token-abc",
                    "refresh_token": "fresh-refresh-token-xyz",
                    "expires_in": 3600,
                ])
            }
            return MockOAuthHTTPTransport.json(404, [:])
        }

        let engine = MCPOAuth2Engine(
            httpTransport: http,
            secretVault: vault,
            redactor: redactor
        )
        let config = MCPOAuthConfiguration(
            clientID: "my-client",
            authorizationEndpoint: URL(string: "https://auth.example.com/authorize")!,
            tokenEndpoint: URL(string: "https://auth.example.com/token")!
        )

        let results = try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<5 {
                group.addTask {
                    try await engine.validAccessToken(
                        for: serverID,
                        serverURL: serverURL,
                        oauthConfig: config
                    )
                }
            }
            var tokens: [String] = []
            for try await token in group {
                tokens.append(token)
            }
            return tokens
        }

        #expect(results == Array(repeating: "fresh-access-token-abc", count: 5))
        #expect(tokenRefreshCount.withLock { $0 } == 1)
    }
}
