import CryptoKit
import Foundation
import MiniRuntimeSPI

// MARK: - Interactive Browser Authorization SPI (Implemented by App via ASWebAuthenticationSession)

/// Platform-agnostic authorization presenter SPI keeping `MiniAgentCore` 100% free of `AuthenticationServices`.
public protocol MCPOAuthInteractiveAuthorizer: Sendable {
    func authorize(authorizationURL: URL, callbackScheme: String) async throws -> URL
}

// MARK: - Token & Metadata Models

public struct MCPOAuthTokenSet: Sendable, Codable, Equatable, Hashable {
    public let accessToken: String
    public let tokenType: String
    public let refreshToken: String?
    public let expiresAt: Date?
    public let scope: String?

    public init(
        accessToken: String,
        tokenType: String = "Bearer",
        refreshToken: String? = nil,
        expiresAt: Date? = nil,
        scope: String? = nil
    ) {
        self.accessToken = accessToken
        self.tokenType = tokenType
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
        self.scope = scope
    }

    public func isExpired(now: Date = Date(), skewSeconds: TimeInterval = 60) -> Bool {
        guard let expiresAt else { return false }
        return now.addingTimeInterval(skewSeconds) >= expiresAt
    }
}

public struct MCPOAuthDiscoveredMetadata: Sendable, Equatable {
    public let resourceURL: URL
    public let authorizationServerURL: URL
    public let authorizationEndpoint: URL
    public let tokenEndpoint: URL
    public let registrationEndpoint: URL?
    public let scopesSupported: [String]
}

public struct MCPOAuthDynamicClientRegistration: Sendable, Equatable {
    public let clientID: String
    public let clientSecret: String?
}

public struct MCPOAuthAuthorizationOutcome: Sendable, Equatable {
    public let tokenSet: MCPOAuthTokenSet
    public let dynamicClient: MCPOAuthDynamicClientRegistration?

    public init(tokenSet: MCPOAuthTokenSet, dynamicClient: MCPOAuthDynamicClientRegistration? = nil) {
        self.tokenSet = tokenSet
        self.dynamicClient = dynamicClient
    }
}

// MARK: - MCPOAuth2Engine (RFC 9728 + RFC 8414 + RFC 7591 + RFC 8707 + OAuth 2.1 PKCE S256)

/// Pure-Swift OAuth 2.1 + PKCE (`S256`) engine compliant with the MCP Authorization Specification.
///
/// Guarantees:
/// - Single-flight token refresh per server (concurrent 401/expiry callers share one refresh request).
/// - Strict PKCE `S256` + `state` CSRF verification + RFC 8707 `resource` indicator.
/// - Zero plaintext token storage: all access/refresh tokens and client secrets live strictly in `SecretVault`
///   and are immediately registered with `Redactor`.
public actor MCPOAuth2Engine {
    public typealias ClientRegistrationPersistHandler = @Sendable (MCPServerID, MCPOAuthDynamicClientRegistration) async -> Void

    private let httpTransport: any LLMHTTPTransport
    private let secretVault: any SecretVault
    private let redactor: Redactor
    private let interactiveAuthorizer: (any MCPOAuthInteractiveAuthorizer)?
    private let onPersistDynamicClient: ClientRegistrationPersistHandler?
    private let now: @Sendable () -> Date

    private var inFlightRefreshes: [MCPServerID: Task<MCPOAuthTokenSet, Error>] = [:]
    private var cachedMetadata: [MCPServerID: MCPOAuthDiscoveredMetadata] = [:]

    public init(
        httpTransport: any LLMHTTPTransport = URLSessionHTTPTransport(),
        secretVault: any SecretVault,
        redactor: Redactor,
        interactiveAuthorizer: (any MCPOAuthInteractiveAuthorizer)? = nil,
        onPersistDynamicClient: ClientRegistrationPersistHandler? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.httpTransport = httpTransport
        self.secretVault = secretVault
        self.redactor = redactor
        self.interactiveAuthorizer = interactiveAuthorizer
        self.onPersistDynamicClient = onPersistDynamicClient
        self.now = now
    }

    // MARK: - Keychain Keys

    public static func tokenSecretKey(for serverID: MCPServerID) -> String {
        "mcp.oauth.token.\(serverID.uuidString)"
    }

    public static func dynamicClientSecretKey(for serverID: MCPServerID) -> String {
        "mcp.oauth.client_secret.\(serverID.uuidString)"
    }

    // MARK: - Token Access & Single-Flight Refresh

    public func storedTokenSet(for serverID: MCPServerID) async throws -> MCPOAuthTokenSet? {
        guard let raw = try await secretVault.secret(forKey: Self.tokenSecretKey(for: serverID)),
              let data = raw.data(using: .utf8) else {
            return nil
        }
        let decoded = try JSONDecoder().decode(MCPOAuthTokenSet.self, from: data)
        registerSecretsInRedactor(decoded)
        return decoded
    }

    public func hasStoredToken(for serverID: MCPServerID) async -> Bool {
        (try? await storedTokenSet(for: serverID)) != nil
    }

    public func clearCredentials(for serverID: MCPServerID) async {
        cachedMetadata.removeValue(forKey: serverID)
        inFlightRefreshes[serverID]?.cancel()
        inFlightRefreshes.removeValue(forKey: serverID)
        try? await secretVault.deleteSecret(forKey: Self.tokenSecretKey(for: serverID))
        try? await secretVault.deleteSecret(forKey: Self.dynamicClientSecretKey(for: serverID))
    }

    /// Returns a valid non-expired access token if available (refreshing single-flight if expired),
    /// or throws `MCPError.authRequired` when interactive user sign-in is required.
    public func validAccessToken(
        for serverID: MCPServerID,
        serverURL: URL,
        oauthConfig: MCPOAuthConfiguration,
        forceRefresh: Bool = false,
        wwwAuthenticateHeader: String? = nil
    ) async throws -> String {
        let challenge = wwwAuthenticateHeader.flatMap(Self.parseWWWAuthenticate)

        if !forceRefresh, let existing = try await storedTokenSet(for: serverID), !existing.isExpired(now: now()) {
            return existing.accessToken
        }

        if let existing = try await storedTokenSet(for: serverID),
           let refreshToken = existing.refreshToken,
           !refreshToken.isEmpty {
            let refreshed = try await refreshAccessTokenSingleFlight(
                serverID: serverID,
                serverURL: serverURL,
                oauthConfig: oauthConfig,
                refreshToken: refreshToken,
                resourceMetadataURL: challenge?.resourceMetadataURL
            )
            return refreshed.accessToken
        }

        throw MCPError.authRequired(
            reason: "Sign in with OAuth 2.1 to connect to \(serverURL.host ?? serverURL.absoluteString).",
            resourceMetadataURL: challenge?.resourceMetadataURL,
            scopeHint: challenge?.scope
        )
    }

    // MARK: - Interactive OAuth 2.1 + PKCE Authorization Code Flow

    @discardableResult
    public func authenticateInteractive(
        serverID: MCPServerID,
        serverURL: URL,
        oauthConfig: MCPOAuthConfiguration,
        resourceMetadataURL: URL? = nil,
        scopeHint: String? = nil
    ) async throws -> MCPOAuthAuthorizationOutcome {
        guard let authorizer = interactiveAuthorizer else {
            throw MCPError.oauthError(
                code: "no_interactive_authorizer",
                message: "Interactive OAuth sign-in is unavailable in this environment."
            )
        }

        let metadata = try await discoverMetadata(
            serverID: serverID,
            serverURL: serverURL,
            oauthConfig: oauthConfig,
            resourceMetadataURL: resourceMetadataURL
        )

        var effectiveClientID = oauthConfig.clientID
        var effectiveClientSecret: String?
        var registeredDynamicClient: MCPOAuthDynamicClientRegistration?
        if let secretKey = oauthConfig.clientSecretKey {
            effectiveClientSecret = try await secretVault.secret(forKey: secretKey)
        }

        if effectiveClientID == nil {
            guard let regEndpoint = metadata.registrationEndpoint else {
                throw MCPError.oauthError(
                    code: "client_id_required",
                    message: "Authorization server does not support RFC 7591 dynamic client registration. Provide a Client ID in server settings."
                )
            }
            let registered = try await performDynamicClientRegistration(
                registrationEndpoint: regEndpoint,
                redirectURI: oauthConfig.redirectURI
            )
            registeredDynamicClient = registered
            effectiveClientID = registered.clientID
            effectiveClientSecret = registered.clientSecret
            if let secret = registered.clientSecret, !secret.isEmpty {
                try await secretVault.setSecret(secret, forKey: Self.dynamicClientSecretKey(for: serverID))
                redactor.registerSecret(secret)
            }
            await onPersistDynamicClient?(serverID, registered)
        }

        guard let clientID = effectiveClientID, !clientID.isEmpty else {
            throw MCPError.oauthError(code: "missing_client_id", message: "OAuth Client ID could not be resolved.")
        }

        let verifier = Self.generateCodeVerifier()
        let challenge = Self.makeCodeChallengeS256(verifier: verifier)
        let state = Self.generateRandomURLSafeToken(byteCount: 24)

        let effectiveScopes: [String]
        if !oauthConfig.scopes.isEmpty {
            effectiveScopes = oauthConfig.scopes
        } else if let hint = scopeHint, !hint.isEmpty {
            effectiveScopes = hint.split(separator: " ").map(String.init)
        } else {
            effectiveScopes = metadata.scopesSupported
        }

        let authURL = try Self.buildAuthorizationURL(
            authorizationEndpoint: metadata.authorizationEndpoint,
            clientID: clientID,
            redirectURI: oauthConfig.redirectURI,
            codeChallenge: challenge,
            state: state,
            scopes: effectiveScopes,
            resource: metadata.resourceURL
        )

        let callbackURL = try await authorizer.authorize(
            authorizationURL: authURL,
            callbackScheme: oauthConfig.callbackScheme
        )

        let (code, returnedState) = try Self.parseAuthorizationCallback(callbackURL)
        guard returnedState == state else {
            throw MCPError.oauthError(
                code: "state_mismatch",
                message: "OAuth callback state did not match request state (possible CSRF)."
            )
        }

        let tokenSet = try await exchangeAuthorizationCode(
            tokenEndpoint: metadata.tokenEndpoint,
            code: code,
            codeVerifier: verifier,
            redirectURI: oauthConfig.redirectURI,
            clientID: clientID,
            clientSecret: effectiveClientSecret,
            resource: metadata.resourceURL
        )

        try await persistTokenSet(tokenSet, for: serverID)
        return MCPOAuthAuthorizationOutcome(tokenSet: tokenSet, dynamicClient: registeredDynamicClient)
    }

    // MARK: - RFC 9728 & RFC 8414 Metadata Discovery

    public func discoverMetadata(
        serverID: MCPServerID,
        serverURL: URL,
        oauthConfig: MCPOAuthConfiguration,
        resourceMetadataURL: URL? = nil
    ) async throws -> MCPOAuthDiscoveredMetadata {
        let canonicalResource = Self.canonicalResourceURL(from: serverURL)

        // If user explicitly configured both authorization and token endpoints, honor them directly.
        if let explicitAuth = oauthConfig.authorizationEndpoint,
           let explicitToken = oauthConfig.tokenEndpoint {
            let explicit = MCPOAuthDiscoveredMetadata(
                resourceURL: canonicalResource,
                authorizationServerURL: explicitAuth,
                authorizationEndpoint: explicitAuth,
                tokenEndpoint: explicitToken,
                registrationEndpoint: nil,
                scopesSupported: oauthConfig.scopes
            )
            cachedMetadata[serverID] = explicit
            return explicit
        }

        if let cached = cachedMetadata[serverID], resourceMetadataURL == nil {
            return cached
        }

        // 1. RFC 9728 Protected Resource Metadata discovery.
        let prmCandidates = Self.protectedResourceMetadataCandidates(
            serverURL: serverURL,
            explicitMetadataURL: resourceMetadataURL
        )
        var discoveredAuthServerURL: URL?
        var discoveredResourceURL: URL = canonicalResource
        var prmScopes: [String] = []

        for candidate in prmCandidates {
            if let prm = try? await fetchJSONObject(from: candidate) {
                if let resourceStr = prm["resource"] as? String, let parsed = URL(string: resourceStr) {
                    discoveredResourceURL = parsed
                }
                if let servers = prm["authorization_servers"] as? [String],
                   let first = servers.first,
                   let authURL = URL(string: first) {
                    discoveredAuthServerURL = authURL
                }
                if let scopes = prm["scopes_supported"] as? [String] {
                    prmScopes = scopes
                }
                break
            }
        }

        let authServerBase = discoveredAuthServerURL ?? Self.originURL(from: serverURL)

        // 2. RFC 8414 Authorization Server Metadata (with OIDC discovery fallback per spec).
        let asmCandidates = Self.authorizationServerMetadataCandidates(for: authServerBase)
        var asmJSON: [String: Any]?
        for candidate in asmCandidates {
            if let fetched = try? await fetchJSONObject(from: candidate) {
                asmJSON = fetched
                break
            }
        }

        guard let asm = asmJSON,
              let authEndpointRaw = asm["authorization_endpoint"] as? String,
              let authEndpoint = URL(string: authEndpointRaw),
              let tokenEndpointRaw = asm["token_endpoint"] as? String,
              let tokenEndpoint = URL(string: tokenEndpointRaw) else {
            throw MCPError.oauthError(
                code: "discovery_failed",
                message: "Unable to discover OAuth 2.1 authorization/token endpoints for \(authServerBase.absoluteString)."
            )
        }

        let registrationEndpoint = (asm["registration_endpoint"] as? String).flatMap(URL.init(string:))
        let asmScopes = (asm["scopes_supported"] as? [String]) ?? []

        let resolved = MCPOAuthDiscoveredMetadata(
            resourceURL: discoveredResourceURL,
            authorizationServerURL: authServerBase,
            authorizationEndpoint: authEndpoint,
            tokenEndpoint: tokenEndpoint,
            registrationEndpoint: registrationEndpoint,
            scopesSupported: prmScopes.isEmpty ? asmScopes : prmScopes
        )
        cachedMetadata[serverID] = resolved
        return resolved
    }

    // MARK: - Single-Flight Refresh Implementation

    private func refreshAccessTokenSingleFlight(
        serverID: MCPServerID,
        serverURL: URL,
        oauthConfig: MCPOAuthConfiguration,
        refreshToken: String,
        resourceMetadataURL: URL?
    ) async throws -> MCPOAuthTokenSet {
        if let existingTask = inFlightRefreshes[serverID] {
            return try await existingTask.value
        }

        let task = Task<MCPOAuthTokenSet, Error> {
            let metadata = try await self.discoverMetadata(
                serverID: serverID,
                serverURL: serverURL,
                oauthConfig: oauthConfig,
                resourceMetadataURL: resourceMetadataURL
            )

            var clientSecret: String?
            if let key = oauthConfig.clientSecretKey {
                clientSecret = try await self.secretVault.secret(forKey: key)
            } else {
                clientSecret = try await self.secretVault.secret(forKey: Self.dynamicClientSecretKey(for: serverID))
            }

            var params: [(String, String)] = [
                ("grant_type", "refresh_token"),
                ("refresh_token", refreshToken),
                ("resource", metadata.resourceURL.absoluteString),
            ]
            if let clientID = oauthConfig.clientID, !clientID.isEmpty {
                params.append(("client_id", clientID))
            }
            if let clientSecret, !clientSecret.isEmpty {
                params.append(("client_secret", clientSecret))
            }

            do {
                let refreshed = try await self.postTokenRequest(
                    tokenEndpoint: metadata.tokenEndpoint,
                    formParameters: params,
                    fallbackRefreshToken: refreshToken
                )
                try await self.persistTokenSet(refreshed, for: serverID)
                return refreshed
            } catch let error as MCPError {
                if case .oauthError(let code, let message) = error,
                   code == "invalid_grant" || code == "invalid_token" || code == "unauthorized_client" {
                    try? await self.secretVault.deleteSecret(forKey: Self.tokenSecretKey(for: serverID))
                    throw MCPError.authRequired(
                        reason: "OAuth session expired (\(message)). Please sign in again.",
                        resourceMetadataURL: resourceMetadataURL
                    )
                }
                throw error
            }
        }

        inFlightRefreshes[serverID] = task
        defer { inFlightRefreshes.removeValue(forKey: serverID) }
        return try await task.value
    }

    // MARK: - RFC 7591 Dynamic Client Registration & Token Exchange

    private func performDynamicClientRegistration(
        registrationEndpoint: URL,
        redirectURI: String
    ) async throws -> MCPOAuthDynamicClientRegistration {
        var req = URLRequest(url: registrationEndpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = 20
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        let payload: [String: Any] = [
            "client_name": "MiniHarness",
            "redirect_uris": [redirectURI],
            "grant_types": ["authorization_code", "refresh_token"],
            "response_types": ["code"],
            "token_endpoint_auth_method": "none",
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])

        let response = try await httpTransport.stream(for: req)
        let bodyText = await response.collectBodyText(maxBytes: 65_536)
        guard (200...299).contains(response.statusCode) else {
            throw MCPError.oauthError(
                code: "registration_failed",
                message: "Dynamic client registration failed (HTTP \(response.statusCode)): \(bodyText.prefix(240))"
            )
        }
        guard let data = bodyText.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let clientID = json["client_id"] as? String,
              !clientID.isEmpty else {
            throw MCPError.oauthError(
                code: "invalid_registration_response",
                message: "Dynamic client registration response did not include client_id."
            )
        }
        let clientSecret = (json["client_secret"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return MCPOAuthDynamicClientRegistration(clientID: clientID, clientSecret: clientSecret)
    }

    private func exchangeAuthorizationCode(
        tokenEndpoint: URL,
        code: String,
        codeVerifier: String,
        redirectURI: String,
        clientID: String,
        clientSecret: String?,
        resource: URL
    ) async throws -> MCPOAuthTokenSet {
        var params: [(String, String)] = [
            ("grant_type", "authorization_code"),
            ("code", code),
            ("code_verifier", codeVerifier),
            ("redirect_uri", redirectURI),
            ("client_id", clientID),
            ("resource", resource.absoluteString),
        ]
        if let clientSecret, !clientSecret.isEmpty {
            params.append(("client_secret", clientSecret))
        }
        return try await postTokenRequest(
            tokenEndpoint: tokenEndpoint,
            formParameters: params,
            fallbackRefreshToken: nil
        )
    }

    private func postTokenRequest(
        tokenEndpoint: URL,
        formParameters: [(String, String)],
        fallbackRefreshToken: String?
    ) async throws -> MCPOAuthTokenSet {
        var req = URLRequest(url: tokenEndpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = 20
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.httpBody = Data(Self.encodeFormURLEncoded(formParameters).utf8)

        let response = try await httpTransport.stream(for: req)
        let bodyText = await response.collectBodyText(maxBytes: 65_536)
        let json = bodyText.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }

        guard (200...299).contains(response.statusCode) else {
            let errCode = (json?["error"] as? String) ?? "http_\(response.statusCode)"
            let errDesc = (json?["error_description"] as? String) ?? String(bodyText.prefix(240))
            throw MCPError.oauthError(code: errCode, message: errDesc)
        }

        guard let json, let accessToken = json["access_token"] as? String, !accessToken.isEmpty else {
            throw MCPError.oauthError(
                code: "invalid_token_response",
                message: "OAuth token endpoint response did not include access_token."
            )
        }

        let tokenType = (json["token_type"] as? String) ?? "Bearer"
        let refreshToken = (json["refresh_token"] as? String) ?? fallbackRefreshToken
        let scope = json["scope"] as? String
        let expiresAt: Date?
        if let expiresIn = json["expires_in"] as? Double, expiresIn > 0 {
            expiresAt = now().addingTimeInterval(expiresIn)
        } else if let expiresIn = json["expires_in"] as? Int, expiresIn > 0 {
            expiresAt = now().addingTimeInterval(TimeInterval(expiresIn))
        } else {
            expiresAt = nil
        }

        return MCPOAuthTokenSet(
            accessToken: accessToken,
            tokenType: tokenType,
            refreshToken: refreshToken,
            expiresAt: expiresAt,
            scope: scope
        )
    }

    private func fetchJSONObject(from url: URL) async throws -> [String: Any] {
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 15
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let response = try await httpTransport.stream(for: req)
        let body = await response.collectBodyText(maxBytes: 131_072)
        guard (200...299).contains(response.statusCode),
              let data = body.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MCPError.oauthError(code: "metadata_http_\(response.statusCode)", message: "Metadata fetch failed at \(url.absoluteString).")
        }
        return obj
    }

    private func persistTokenSet(_ tokenSet: MCPOAuthTokenSet, for serverID: MCPServerID) async throws {
        let data = try JSONEncoder().encode(tokenSet)
        guard let encoded = String(data: data, encoding: .utf8) else {
            throw MCPError.oauthError(code: "token_encode_failed", message: "Failed to encode OAuth token set.")
        }
        try await secretVault.setSecret(encoded, forKey: Self.tokenSecretKey(for: serverID))
        registerSecretsInRedactor(tokenSet)
    }

    private func registerSecretsInRedactor(_ tokenSet: MCPOAuthTokenSet) {
        redactor.registerSecret(tokenSet.accessToken)
        if let refresh = tokenSet.refreshToken {
            redactor.registerSecret(refresh)
        }
    }

    // MARK: - Pure Cryptographic & URL Helpers (Testable)

    public static func generateCodeVerifier() -> String {
        generateRandomURLSafeToken(byteCount: 32)
    }

    public static func makeCodeChallengeS256(verifier: String) -> String {
        let digest = SHA256.hash(data: Data(verifier.utf8))
        return base64URLEncode(Data(digest))
    }

    public static func generateRandomURLSafeToken(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: max(16, byteCount))
        for i in bytes.indices {
            bytes[i] = UInt8.random(in: 0...255)
        }
        return base64URLEncode(Data(bytes))
    }

    public static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func buildAuthorizationURL(
        authorizationEndpoint: URL,
        clientID: String,
        redirectURI: String,
        codeChallenge: String,
        state: String,
        scopes: [String],
        resource: URL
    ) throws -> URL {
        guard var components = URLComponents(url: authorizationEndpoint, resolvingAgainstBaseURL: false) else {
            throw MCPError.oauthError(code: "invalid_auth_url", message: "Invalid authorization endpoint URL.")
        }
        var items = components.queryItems ?? []
        items.append(contentsOf: [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "code_challenge", value: codeChallenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "resource", value: resource.absoluteString),
        ])
        if !scopes.isEmpty {
            items.append(URLQueryItem(name: "scope", value: scopes.joined(separator: " ")))
        }
        components.queryItems = items
        guard let url = components.url else {
            throw MCPError.oauthError(code: "invalid_auth_url", message: "Unable to construct OAuth authorization URL.")
        }
        return url
    }

    public static func parseAuthorizationCallback(_ callbackURL: URL) throws -> (code: String, state: String) {
        guard let components = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false) else {
            throw MCPError.oauthError(code: "invalid_callback", message: "Malformed OAuth callback URL.")
        }
        let items = components.queryItems ?? []
        func value(_ name: String) -> String? {
            items.first(where: { $0.name == name })?.value
        }
        if let err = value("error"), !err.isEmpty {
            let desc = value("error_description") ?? err
            throw MCPError.oauthError(code: err, message: desc)
        }
        guard let code = value("code"), !code.isEmpty,
              let state = value("state"), !state.isEmpty else {
            throw MCPError.oauthError(
                code: "missing_callback_parameters",
                message: "OAuth callback URL is missing required 'code' or 'state' parameter."
            )
        }
        return (code, state)
    }

    public struct WWWAuthenticateChallenge: Sendable, Equatable {
        public let resourceMetadataURL: URL?
        public let scope: String?
    }

    public static func parseWWWAuthenticate(_ header: String) -> WWWAuthenticateChallenge? {
        let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().contains("bearer") else { return nil }

        func extractParam(_ key: String) -> String? {
            let pattern = #"(?i)\b"# + key + #"=(?:"([^"]*)"|([^\s,]+))"#
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)) else {
                return nil
            }
            for idx in 1...2 {
                if let range = Range(match.range(at: idx), in: trimmed) {
                    return String(trimmed[range])
                }
            }
            return nil
        }

        let metadataURL = extractParam("resource_metadata").flatMap(URL.init(string:))
        let scope = extractParam("scope")
        return WWWAuthenticateChallenge(resourceMetadataURL: metadataURL, scope: scope)
    }

    public static func canonicalResourceURL(from serverURL: URL) -> URL {
        guard var components = URLComponents(url: serverURL, resolvingAgainstBaseURL: false) else {
            return serverURL
        }
        components.fragment = nil
        components.query = nil
        return components.url ?? serverURL
    }

    public static func originURL(from url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url
        }
        components.path = ""
        components.query = nil
        components.fragment = nil
        return components.url ?? url
    }

    public static func protectedResourceMetadataCandidates(
        serverURL: URL,
        explicitMetadataURL: URL?
    ) -> [URL] {
        var candidates: [URL] = []
        if let explicitMetadataURL {
            candidates.append(explicitMetadataURL)
        }
        let origin = originURL(from: serverURL)
        let path = serverURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if !path.isEmpty, let pathScoped = URL(string: "\(origin.absoluteString)/.well-known/oauth-protected-resource/\(path)") {
            candidates.append(pathScoped)
        }
        if let root = URL(string: "\(origin.absoluteString)/.well-known/oauth-protected-resource") {
            candidates.append(root)
        }
        return candidates
    }

    public static func authorizationServerMetadataCandidates(for authServerURL: URL) -> [URL] {
        var candidates: [URL] = []
        let origin = originURL(from: authServerURL)
        let path = authServerURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if !path.isEmpty {
            if let u = URL(string: "\(origin.absoluteString)/.well-known/oauth-authorization-server/\(path)") {
                candidates.append(u)
            }
            if let u = URL(string: "\(origin.absoluteString)/.well-known/openid-configuration/\(path)") {
                candidates.append(u)
            }
            if let u = URL(string: "\(origin.absoluteString)/\(path)/.well-known/openid-configuration") {
                candidates.append(u)
            }
        }
        if let u = URL(string: "\(origin.absoluteString)/.well-known/oauth-authorization-server") {
            candidates.append(u)
        }
        if let u = URL(string: "\(origin.absoluteString)/.well-known/openid-configuration") {
            candidates.append(u)
        }
        return candidates
    }

    private static func encodeFormURLEncoded(_ pairs: [(String, String)]) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return pairs.map { key, value in
            let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(k)=\(v)"
        }.joined(separator: "&")
    }
}
