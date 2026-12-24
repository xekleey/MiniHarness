import Foundation
import Network
import Security
import os

/// Mounted preview handle returned by `LocalWebPreviewServer`.
struct MountedWebPreview: Equatable, Sendable {
    let token: String
    let entryURL: URL
    let originURL: URL
}

enum LocalWebPreviewServerError: Error, LocalizedError, Sendable {
    case failedToStart(String)
    case invalidRelativePath(String)

    var errorDescription: String? {
        switch self {
        case .failedToStart(let reason):
            return String(localized: "Failed to start local preview server: \(reason)")
        case .invalidRelativePath(let path):
            return String(localized: "Preview file is outside its permitted root directory: \(path)")
        }
    }
}

/// Lightweight loopback-only (`127.0.0.1:0`) static HTTP server backing all local `.html/.htm/.svg`
/// and inline HTML/SVG previews inside `WKWebView`.
///
/// Serving local previews over `http://127.0.0.1:<port>/s/<token>/...` eliminates `file://` CORS
/// failures (ES modules, `fetch`, Canvas), fixes `about:blank` `localStorage` errors, guarantees
/// reliable `reload()` / process-crash recovery, and allows `WebNavigationPolicy` to forbid `file://`.
final class LocalWebPreviewServer: @unchecked Sendable {
    static let shared = LocalWebPreviewServer()

    private enum MountKind: Sendable {
        case directory(canonicalRoot: String)
        case svgFile(canonicalFile: String, canonicalRoot: String)
        case inlineDocument(entryData: Data, canonicalWorkspaceRoot: String?)
    }

    private struct State {
        var listener: NWListener?
        var port: UInt16?
        var mounts: [String: MountKind] = [:]
    }

    private static let maxHeaderBytes = 64 * 1024
    private static let inlineEntryFilename = "__inline__.html"

    private let listenerQueue = DispatchQueue(label: "dev.miniharness.webpreview.listener", qos: .userInitiated)
    private let ioQueue = DispatchQueue(label: "dev.miniharness.webpreview.io", qos: .userInitiated, attributes: .concurrent)
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let startCoordinator = StartCoordinator()

    init() {}

    deinit {
        stop()
    }

    // MARK: - Public Mount API

    func mountLocalFile(
        fileURL: URL,
        rootDirectory: URL
    ) async throws -> MountedWebPreview {
        let port = try await ensureStarted()

        let canonicalRoot = Self.canonicalPath(rootDirectory)
        let canonicalFile = Self.canonicalPath(fileURL)
        let rootPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"

        guard canonicalFile.hasPrefix(rootPrefix) else {
            throw LocalWebPreviewServerError.invalidRelativePath(fileURL.path)
        }

        let relativePath = String(canonicalFile.dropFirst(rootPrefix.count))
        let token = Self.generateToken()
        let isSVG = fileURL.pathExtension.lowercased() == "svg"

        if isSVG {
            state.withLock {
                $0.mounts[token] = .svgFile(canonicalFile: canonicalFile, canonicalRoot: canonicalRoot)
            }
            let originURL = URL(string: "http://127.0.0.1:\(port)/s/\(token)/")!
            let entryURL = originURL.appendingPathComponent(Self.inlineEntryFilename)
            return MountedWebPreview(token: token, entryURL: entryURL, originURL: originURL)
        }

        state.withLock { $0.mounts[token] = .directory(canonicalRoot: canonicalRoot) }

        let encodedRelative = relativePath
            .split(separator: "/")
            .map { component in
                String(component).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String(component)
            }
            .joined(separator: "/")

        let originURL = URL(string: "http://127.0.0.1:\(port)/s/\(token)/")!
        guard let entryURL = URL(string: "http://127.0.0.1:\(port)/s/\(token)/\(encodedRelative)") else {
            state.withLock { _ = $0.mounts.removeValue(forKey: token) }
            throw LocalWebPreviewServerError.invalidRelativePath(relativePath)
        }

        return MountedWebPreview(token: token, entryURL: entryURL, originURL: originURL)
    }

    func mountInlineDocument(
        source: String,
        kind: LocalWebPreviewTarget.InlineKind,
        workspaceRoot: URL?
    ) async throws -> MountedWebPreview {
        let port = try await ensureStarted()
        let normalized = WebDocumentNormalizer.normalize(source: source, kind: kind)
        let data = Data(normalized.utf8)
        let canonicalWorkspace = workspaceRoot.map { Self.canonicalPath($0) }

        let token = Self.generateToken()
        state.withLock {
            $0.mounts[token] = .inlineDocument(
                entryData: data,
                canonicalWorkspaceRoot: canonicalWorkspace
            )
        }

        let originURL = URL(string: "http://127.0.0.1:\(port)/s/\(token)/")!
        let entryURL = originURL.appendingPathComponent(Self.inlineEntryFilename)
        return MountedWebPreview(token: token, entryURL: entryURL, originURL: originURL)
    }

    func unmount(token: String) {
        state.withLock {
            _ = $0.mounts.removeValue(forKey: token)
        }
    }

    func stop() {
        let listener: NWListener? = state.withLock { s in
            let current = s.listener
            s.listener = nil
            s.port = nil
            s.mounts.removeAll()
            return current
        }
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
    }

    // MARK: - Listener Lifecycle

    private actor StartCoordinator {
        private var inFlightTask: Task<UInt16, Error>?

        func run(_ work: @escaping @Sendable () async throws -> UInt16) async throws -> UInt16 {
            if let existing = inFlightTask {
                return try await existing.value
            }
            let task = Task { try await work() }
            inFlightTask = task
            defer { inFlightTask = nil }
            return try await task.value
        }
    }

    private func ensureStarted() async throws -> UInt16 {
        if let port = state.withLock({ $0.port }) {
            return port
        }
        return try await startCoordinator.run { [self] in
            if let port = self.state.withLock({ $0.port }) {
                return port
            }
            return try await self.startListener()
        }
    }

    private func startListener() async throws -> UInt16 {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)

        let listener: NWListener
        do {
            listener = try NWListener(using: params)
        } catch {
            throw LocalWebPreviewServerError.failedToStart(error.localizedDescription)
        }

        listener.newConnectionHandler = { [weak self] connection in
            self?.handleConnection(connection)
        }

        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            listener.stateUpdateHandler = { [weak self] newState in
                switch newState {
                case .ready:
                    guard let boundPort = listener.port?.rawValue else {
                        let shouldResume = resumed.withLock { flag -> Bool in
                            guard !flag else { return false }
                            flag = true
                            return true
                        }
                        if shouldResume {
                            listener.cancel()
                            continuation.resume(throwing: LocalWebPreviewServerError.failedToStart("No bound port reported."))
                        }
                        return
                    }
                    self?.state.withLock {
                        $0.listener = listener
                        $0.port = boundPort
                    }
                    let shouldResume = resumed.withLock { flag -> Bool in
                        guard !flag else { return false }
                        flag = true
                        return true
                    }
                    if shouldResume {
                        continuation.resume(returning: boundPort)
                    }

                case .failed(let error):
                    self?.state.withLock {
                        if $0.listener === listener {
                            $0.listener = nil
                            $0.port = nil
                        }
                    }
                    let shouldResume = resumed.withLock { flag -> Bool in
                        guard !flag else { return false }
                        flag = true
                        return true
                    }
                    if shouldResume {
                        listener.cancel()
                        continuation.resume(throwing: LocalWebPreviewServerError.failedToStart(error.localizedDescription))
                    }

                case .cancelled:
                    self?.state.withLock {
                        if $0.listener === listener {
                            $0.listener = nil
                            $0.port = nil
                        }
                    }
                    let shouldResume = resumed.withLock { flag -> Bool in
                        guard !flag else { return false }
                        flag = true
                        return true
                    }
                    if shouldResume {
                        continuation.resume(throwing: LocalWebPreviewServerError.failedToStart("Listener cancelled before ready."))
                    }

                default:
                    break
                }
            }
            listener.start(queue: listenerQueue)
        }

        return port
    }

    // MARK: - HTTP Connection Handling

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: ioQueue)
        receiveRequestHeaders(on: connection, buffer: Data())
    }

    private func receiveRequestHeaders(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] chunk, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            if error != nil {
                connection.cancel()
                return
            }

            var accumulated = buffer
            if let chunk, !chunk.isEmpty {
                accumulated.append(chunk)
            }

            if accumulated.count > Self.maxHeaderBytes {
                self.sendResponse(status: 431, reason: "Request Header Fields Too Large", contentType: "text/plain; charset=utf-8", body: Data("Header too large".utf8), headOnly: false, on: connection)
                return
            }

            let delimiter = Data([0x0D, 0x0A, 0x0D, 0x0A])
            if let headerEnd = accumulated.range(of: delimiter) {
                let headerData = accumulated.subdata(in: 0..<headerEnd.lowerBound)
                self.processHTTPRequest(headerData: headerData, on: connection)
                return
            }

            if isComplete {
                connection.cancel()
                return
            }

            self.receiveRequestHeaders(on: connection, buffer: accumulated)
        }
    }

    private func processHTTPRequest(headerData: Data, on connection: NWConnection) {
        guard let headerString = String(data: headerData, encoding: .utf8),
              let firstLine = headerString.split(separator: "\r\n", maxSplits: 1, omittingEmptySubsequences: false).first else {
            sendResponse(status: 400, reason: "Bad Request", contentType: "text/plain; charset=utf-8", body: Data("Bad Request".utf8), headOnly: false, on: connection)
            return
        }

        let parts = firstLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else {
            sendResponse(status: 400, reason: "Bad Request", contentType: "text/plain; charset=utf-8", body: Data("Malformed request line".utf8), headOnly: false, on: connection)
            return
        }

        let method = String(parts[0]).uppercased()
        guard method == "GET" || method == "HEAD" else {
            sendResponse(status: 405, reason: "Method Not Allowed", contentType: "text/plain; charset=utf-8", body: Data("Method Not Allowed".utf8), headOnly: false, on: connection)
            return
        }
        let headOnly = (method == "HEAD")

        let rawTarget = String(parts[1])
        let pathOnly = rawTarget
            .split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first
            .flatMap { $0.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first }
            .map(String.init) ?? rawTarget

        guard pathOnly.hasPrefix("/s/") else {
            sendResponse(status: 404, reason: "Not Found", contentType: "text/plain; charset=utf-8", body: Data("Not Found".utf8), headOnly: headOnly, on: connection)
            return
        }

        let afterPrefix = String(pathOnly.dropFirst(3))
        let splitParts = afterPrefix.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard let tokenSub = splitParts.first, !tokenSub.isEmpty else {
            sendResponse(status: 404, reason: "Not Found", contentType: "text/plain; charset=utf-8", body: Data("Not Found".utf8), headOnly: headOnly, on: connection)
            return
        }
        let token = String(tokenSub)
        let rawRelative = splitParts.count > 1 ? String(splitParts[1]) : ""

        guard let mount = state.withLock({ $0.mounts[token] }) else {
            sendResponse(status: 404, reason: "Not Found", contentType: "text/plain; charset=utf-8", body: Data("Preview session expired".utf8), headOnly: headOnly, on: connection)
            return
        }

        switch mount {
        case .inlineDocument(let entryData, let canonicalWorkspaceRoot):
            if rawRelative.isEmpty || rawRelative == Self.inlineEntryFilename {
                sendResponse(
                    status: 200,
                    reason: "OK",
                    contentType: "text/html; charset=utf-8",
                    body: entryData,
                    headOnly: headOnly,
                    on: connection
                )
                return
            }
            guard let workspaceRoot = canonicalWorkspaceRoot else {
                sendResponse(status: 404, reason: "Not Found", contentType: "text/plain; charset=utf-8", body: Data("Not Found".utf8), headOnly: headOnly, on: connection)
                return
            }
            serveStaticFile(rawRelative: rawRelative, canonicalRoot: workspaceRoot, headOnly: headOnly, on: connection)

        case .svgFile(let canonicalFile, let canonicalRoot):
            if rawRelative.isEmpty || rawRelative == Self.inlineEntryFilename {
                guard let rawSVG = try? String(contentsOfFile: canonicalFile, encoding: .utf8) else {
                    sendResponse(status: 404, reason: "Not Found", contentType: "text/plain; charset=utf-8", body: Data("Not Found".utf8), headOnly: headOnly, on: connection)
                    return
                }
                let wrapped = WebDocumentNormalizer.wrapSVG(rawSVG)
                sendResponse(
                    status: 200,
                    reason: "OK",
                    contentType: "text/html; charset=utf-8",
                    body: Data(wrapped.utf8),
                    headOnly: headOnly,
                    on: connection
                )
                return
            }
            serveStaticFile(rawRelative: rawRelative, canonicalRoot: canonicalRoot, headOnly: headOnly, on: connection)

        case .directory(let canonicalRoot):
            serveStaticFile(rawRelative: rawRelative, canonicalRoot: canonicalRoot, headOnly: headOnly, on: connection)
        }
    }

    private func serveStaticFile(
        rawRelative: String,
        canonicalRoot: String,
        headOnly: Bool,
        on connection: NWConnection
    ) {
        let rawSegments = rawRelative.split(separator: "/", omittingEmptySubsequences: true)
        var decodedSegments: [String] = []
        decodedSegments.reserveCapacity(rawSegments.count)

        for seg in rawSegments {
            guard let decoded = String(seg).removingPercentEncoding,
                  !decoded.contains("\0"),
                  !decoded.contains("/") else {
                sendResponse(status: 400, reason: "Bad Request", contentType: "text/plain; charset=utf-8", body: Data("Invalid path encoding".utf8), headOnly: headOnly, on: connection)
                return
            }
            if decoded == ".." {
                sendResponse(status: 403, reason: "Forbidden", contentType: "text/plain; charset=utf-8", body: Data("Forbidden".utf8), headOnly: headOnly, on: connection)
                return
            }
            if decoded == "." || decoded.isEmpty {
                continue
            }
            decodedSegments.append(decoded)
        }

        var targetURL = URL(fileURLWithPath: canonicalRoot, isDirectory: true)
        for seg in decodedSegments {
            targetURL.appendPathComponent(seg, isDirectory: false)
        }

        let fm = FileManager.default
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: targetURL.path, isDirectory: &isDir), isDir.boolValue {
            targetURL.appendPathComponent("index.html", isDirectory: false)
        }

        guard fm.fileExists(atPath: targetURL.path, isDirectory: &isDir), !isDir.boolValue else {
            sendResponse(status: 404, reason: "Not Found", contentType: "text/plain; charset=utf-8", body: Data("Not Found".utf8), headOnly: headOnly, on: connection)
            return
        }

        let resolvedTarget = targetURL.resolvingSymlinksInPath().standardizedFileURL.path
        let rootPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"
        guard resolvedTarget == canonicalRoot || resolvedTarget.hasPrefix(rootPrefix) else {
            sendResponse(status: 403, reason: "Forbidden", contentType: "text/plain; charset=utf-8", body: Data("Forbidden".utf8), headOnly: headOnly, on: connection)
            return
        }

        do {
            let fileData = try Data(contentsOf: URL(fileURLWithPath: resolvedTarget), options: [.mappedIfSafe])
            let mime = Self.mimeType(forPathExtension: targetURL.pathExtension)
            sendResponse(
                status: 200,
                reason: "OK",
                contentType: mime,
                body: fileData,
                headOnly: headOnly,
                on: connection
            )
        } catch {
            sendResponse(status: 500, reason: "Internal Server Error", contentType: "text/plain; charset=utf-8", body: Data("Unable to read file".utf8), headOnly: headOnly, on: connection)
        }
    }

    private func sendResponse(
        status: Int,
        reason: String,
        contentType: String,
        body: Data,
        headOnly: Bool,
        on connection: NWConnection
    ) {
        let header = """
        HTTP/1.1 \(status) \(reason)\r
        Content-Type: \(contentType)\r
        Content-Length: \(body.count)\r
        Cache-Control: no-store\r
        X-Content-Type-Options: nosniff\r
        Connection: close\r
        \r

        """
        var responseData = Data(header.utf8)
        if !headOnly && !body.isEmpty {
            responseData.append(body)
        }
        connection.send(content: responseData, isComplete: true, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    // MARK: - Helpers

    private static func canonicalPath(_ url: URL) -> String {
        var current = url.standardizedFileURL
        var trailing: [String] = []
        let fm = FileManager.default
        while !fm.fileExists(atPath: current.path) {
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            trailing.append(current.lastPathComponent)
            current = parent
        }
        var resolved = current.resolvingSymlinksInPath().standardizedFileURL
        for component in trailing.reversed() {
            resolved.appendPathComponent(component)
        }
        return resolved.standardizedFileURL.path
    }

    private static func generateToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func mimeType(forPathExtension rawExt: String) -> String {
        switch rawExt.lowercased() {
        case "html", "htm", "xhtml": return "text/html; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "js", "mjs", "cjs": return "application/javascript; charset=utf-8"
        case "json", "map": return "application/json; charset=utf-8"
        case "svg": return "image/svg+xml"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "ico": return "image/x-icon"
        case "avif": return "image/avif"
        case "woff": return "font/woff"
        case "woff2": return "font/woff2"
        case "ttf": return "font/ttf"
        case "otf": return "font/otf"
        case "wasm": return "application/wasm"
        case "xml": return "application/xml; charset=utf-8"
        case "txt", "md", "csv": return "text/plain; charset=utf-8"
        case "pdf": return "application/pdf"
        case "mp3": return "audio/mpeg"
        case "wav": return "audio/wav"
        case "ogg": return "audio/ogg"
        case "mp4", "m4v": return "video/mp4"
        case "webm": return "video/webm"
        default: return "application/octet-stream"
        }
    }
}
