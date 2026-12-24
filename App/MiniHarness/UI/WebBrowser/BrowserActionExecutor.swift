import Foundation
import MiniAgentCore
import MiniRuntimeSPI

/// Unified application-layer executor backing `BrowserUseTool` (LLM tool calls).
///
/// Single source of truth for:
/// - In-App Browser enablement guard
/// - Deterministic URL/SSRF validation
/// - Screenshot JPEG atomic persistence into `/var/harness/attachments/<sessionID>/`
/// - Cookie env script persistence into `/var/harness/offloads/<sessionID>/` + `Redactor` registration
final class BrowserActionExecutor: WebBrowserBackend, Sendable {
    private let backend: any WebBrowserBackend
    private let settingsProvider: any WebToolsSettingsProviding
    private let storageLayout: WorkspaceStorageLayout
    private let redactor: Redactor

    init(
        backend: any WebBrowserBackend,
        settingsProvider: any WebToolsSettingsProviding,
        storageLayout: WorkspaceStorageLayout,
        redactor: Redactor
    ) {
        self.backend = backend
        self.settingsProvider = settingsProvider
        self.storageLayout = storageLayout
        self.redactor = redactor
    }

    func execute(_ request: WebBrowserRequest) async throws -> WebBrowserResponse {
        let settings = settingsProvider.currentWebToolsSettings()
        guard settings.browserUseEnabled else {
            throw ModelRecoverableError(
                code: "tool_disabled",
                message: "In-App Browser is disabled in Settings > Web & Browser Tools."
            )
        }

        if let rawURL = request.operation.targetURLForValidation,
           !rawURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            do {
                _ = try WebURLValidator.validate(rawURL: rawURL, allowLoopback: request.allowLoopback)
            } catch let validationError as WebURLValidationError {
                throw validationError.asModelRecoverableError()
            }
        }

        try Task.checkCancellation()
        let raw = try await backend.execute(request)
        try Task.checkCancellation()

        var savedArtifactPath = raw.savedArtifactPath
        if savedArtifactPath == nil, let jpegData = raw.screenshotJPEGData, !jpegData.isEmpty {
            try storageLayout.ensureSessionAuxiliaryDirectoriesExist(for: request.sessionID)
            let filename = "browser_\(Int64(Date().timeIntervalSince1970 * 1000)).jpg"
            let hostURL = storageLayout.attachmentsDirectory(for: request.sessionID)
                .appendingPathComponent(filename, isDirectory: false)
            try AtomicFileWriter.write(jpegData, to: hostURL)
            savedArtifactPath = storageLayout.attachmentGuestPath(for: request.sessionID, filename: filename)
        }

        var savedCookieEnvPath = raw.savedCookieEnvPath
        if let cookieScript = raw.cookieEnvScriptContent, !cookieScript.isEmpty {
            for secret in raw.cookieSecretValues where secret.count >= 6 {
                redactor.registerSecret(secret)
            }
            if savedCookieEnvPath == nil {
                try storageLayout.ensureSessionAuxiliaryDirectoriesExist(for: request.sessionID)
                let filename = "env_cookies_\(Int64(Date().timeIntervalSince1970 * 1000)).sh"
                let hostURL = storageLayout.offloadsDirectory(for: request.sessionID)
                    .appendingPathComponent(filename, isDirectory: false)
                try AtomicFileWriter.write(Data(cookieScript.utf8), to: hostURL)
                savedCookieEnvPath = storageLayout.offloadGuestPath(for: request.sessionID, filename: filename)
            }
        }

        return WebBrowserResponse(
            text: raw.text,
            success: raw.success,
            errorCode: raw.errorCode,
            tabID: raw.tabID,
            pageURL: raw.pageURL,
            pageTitle: raw.pageTitle,
            httpStatusCode: raw.httpStatusCode,
            navigated: raw.navigated,
            interceptedDialogs: raw.interceptedDialogs,
            savedArtifactPath: savedArtifactPath,
            savedCookieEnvPath: savedCookieEnvPath,
            screenshotJPEGData: nil,
            cookieEnvScriptContent: nil,
            cookieSecretValues: raw.cookieSecretValues,
            structuredData: raw.structuredData,
            metadata: raw.metadata
        )
    }

    func renderReadable(
        sessionID: SessionID,
        url: URL,
        allowLoopback: Bool,
        maxCharacters: Int
    ) async throws -> WebFetchResponse {
        try await backend.renderReadable(
            sessionID: sessionID,
            url: url,
            allowLoopback: allowLoopback,
            maxCharacters: maxCharacters
        )
    }
}
