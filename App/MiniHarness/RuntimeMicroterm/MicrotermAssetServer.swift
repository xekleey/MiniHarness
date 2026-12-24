import Foundation
import Network
import os

/// Loopback HTTP/1.1 static asset server dedicated to `RuntimeMicroterm`.
///
/// Delegates all security headers (COOP/COEP/CORP/CSP `wasm-unsafe-eval`), capability-prefix
/// verification, and Range parsing to the pure-policy `WebKitHTTPAssetPolicy`.
/// Streams file bodies in 256 KiB backpressure-paced chunks via `FileHandle` so large assets
/// (`debian-trixie.img.gz`, `bzImage.gz`) never spike Swift memory.
final class MicrotermAssetServer: @unchecked Sendable {
    struct BootstrapPayload: Codable, Sendable {
        let generation: UInt64
        let bridgeWSURL: String
        let bridgeSubprotocol: String
        let networkWSURL: String
        let networkSubprotocol: String
        let smpCores: Int
        let guestMemoryMiB: Int
        let maxMemoryPages: Int
        let dataDiskSizeBytes: Int64
        let rootfsSizeBytes: Int64
        let jitEnabled: Bool

        init(
            generation: UInt64,
            bridgeWSURL: String,
            bridgeSubprotocol: String,
            networkWSURL: String,
            networkSubprotocol: String,
            smpCores: Int,
            guestMemoryMiB: Int = MicrotermRuntimeAdapter.guestMemoryMiB,
            maxMemoryPages: Int,
            dataDiskSizeBytes: Int64,
            rootfsSizeBytes: Int64 = 0,
            jitEnabled: Bool
        ) {
            self.generation = generation
            self.bridgeWSURL = bridgeWSURL
            self.bridgeSubprotocol = bridgeSubprotocol
            self.networkWSURL = networkWSURL
            self.networkSubprotocol = networkSubprotocol
            self.smpCores = smpCores
            self.guestMemoryMiB = guestMemoryMiB
            self.maxMemoryPages = maxMemoryPages
            self.dataDiskSizeBytes = dataDiskSizeBytes
            self.rootfsSizeBytes = rootfsSizeBytes
            self.jitEnabled = jitEnabled
        }
    }

    private static let maxHeaderBytes = 16 * 1024
    private static let maxConcurrentConnections = 32
    static let streamChunkSize = 256 * 1024

    let sessionToken: String
    private let assetBundle: MicrotermAssetBundle
    private let bridgeAssets: MicrotermBridgeAssets
    private let bootstrapProvider: @Sendable () -> BootstrapPayload
    private let queue = DispatchQueue(label: "dev.miniharness.microterm.http", qos: .userInitiated)

    private var listener: NWListener?
    private var boundPort: UInt16 = 0
    private var activeConnections: [ObjectIdentifier: NWConnection] = [:]
    private var activeFileHandles: [ObjectIdentifier: FileHandle] = [:]

    init(
        sessionToken: String,
        assetBundle: MicrotermAssetBundle,
        bridgeAssets: MicrotermBridgeAssets,
        bootstrapProvider: @escaping @Sendable () -> BootstrapPayload
    ) {
        self.sessionToken = sessionToken
        self.assetBundle = assetBundle
        self.bridgeAssets = bridgeAssets
        self.bootstrapProvider = bootstrapProvider
    }

    deinit {
        stop()
    }

    var port: UInt16 {
        queue.sync { boundPort }
    }

    var originString: String {
        "http://127.0.0.1:\(port)"
    }

    var hostPageURL: URL {
        URL(string: "http://127.0.0.1:\(port)/\(sessionToken)/host.html")!
    }

    func start() async throws -> UInt16 {
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcpOptions)
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)

        let newListener = try NWListener(using: params)
        newListener.newConnectionHandler = { [weak self] conn in
            self?.acceptConnection(conn)
        }

        let resolvedPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            newListener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    guard let p = newListener.port?.rawValue, p != 0 else { return }
                    let win = resumed.withLock { flag -> Bool in
                        guard !flag else { return false }
                        flag = true
                        return true
                    }
                    if win { continuation.resume(returning: p) }
                case .failed(let err):
                    let win = resumed.withLock { flag -> Bool in
                        guard !flag else { return false }
                        flag = true
                        return true
                    }
                    if win { continuation.resume(throwing: err) }
                case .cancelled:
                    let win = resumed.withLock { flag -> Bool in
                        guard !flag else { return false }
                        flag = true
                        return true
                    }
                    if win { continuation.resume(throwing: CancellationError()) }
                default:
                    break
                }
            }
            newListener.start(queue: queue)
        }

        queue.sync {
            self.listener = newListener
            self.boundPort = resolvedPort
        }
        return resolvedPort
    }

    func stop() {
        queue.sync {
            listener?.cancel()
            listener = nil
            boundPort = 0
            for fh in activeFileHandles.values {
                try? fh.close()
            }
            activeFileHandles.removeAll()
            for conn in activeConnections.values {
                conn.cancel()
            }
            activeConnections.removeAll()
        }
    }

    private func cleanupConnection(_ conn: NWConnection, id: ObjectIdentifier) {
        if let fh = activeFileHandles.removeValue(forKey: id) {
            try? fh.close()
        }
        activeConnections.removeValue(forKey: id)
        conn.cancel()
    }

    private func acceptConnection(_ conn: NWConnection) {
        if activeConnections.count >= Self.maxConcurrentConnections {
            conn.cancel()
            return
        }
        let id = ObjectIdentifier(conn)
        activeConnections[id] = conn
        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            if case .cancelled = state {
                if let fh = self.activeFileHandles.removeValue(forKey: id) {
                    try? fh.close()
                }
                self.activeConnections.removeValue(forKey: id)
            } else if case .failed = state {
                if let fh = self.activeFileHandles.removeValue(forKey: id) {
                    try? fh.close()
                }
                self.activeConnections.removeValue(forKey: id)
            }
        }
        conn.start(queue: queue)
        receiveRequest(on: conn, accumulated: Data())
    }

    private func receiveRequest(on conn: NWConnection, accumulated: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] content, _, isComplete, error in
            guard let self else { return }
            if error != nil {
                self.cleanupConnection(conn, id: ObjectIdentifier(conn))
                return
            }
            var buffer = accumulated
            if let content { buffer.append(content) }
            if buffer.count > Self.maxHeaderBytes {
                self.sendError(status: "431 Request Header Fields Too Large", on: conn)
                return
            }
            if let range = buffer.range(of: Data("\r\n\r\n".utf8)) {
                self.handleHTTPRequest(buffer.subdata(in: 0..<range.lowerBound), on: conn)
                return
            }
            if isComplete {
                self.cleanupConnection(conn, id: ObjectIdentifier(conn))
                return
            }
            self.receiveRequest(on: conn, accumulated: buffer)
        }
    }

    private func handleHTTPRequest(_ headerData: Data, on conn: NWConnection) {
        guard let headerText = String(data: headerData, encoding: .utf8) else {
            sendError(status: "400 Bad Request", on: conn)
            return
        }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            sendError(status: "400 Bad Request", on: conn)
            return
        }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else {
            sendError(status: "400 Bad Request", on: conn)
            return
        }
        let method = String(parts[0]).uppercased()
        guard method == "GET" || method == "HEAD" else {
            sendError(status: "405 Method Not Allowed", on: conn)
            return
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }

        guard WebKitHTTPAssetPolicy.validateLoopbackHost(headers["host"], expectedPort: boundPort) else {
            sendError(status: "403 Forbidden", on: conn)
            return
        }

        guard let route = WebKitHTTPAssetPolicy.extractCapabilityRoute(
            rawTarget: String(parts[1]),
            expectedToken: sessionToken
        ) else {
            sendError(status: "403 Forbidden", on: conn)
            return
        }

        let rangeHeader = headers["range"]
        let isHead = (method == "HEAD")

        switch route {
        case "host.html":
            serveFile(bridgeAssets.hostHTMLURL, contentType: "text/html; charset=utf-8", contentEncoding: nil, rangeHeader: rangeHeader, headOnly: isHead, on: conn)
        case "host-coordinator.mjs":
            serveFile(bridgeAssets.hostCoordinatorMJSURL, contentType: "application/javascript; charset=utf-8", contentEncoding: nil, rangeHeader: rangeHeader, headOnly: isHead, on: conn)
        case "vm-worker.js":
            serveFile(bridgeAssets.vmWorkerJSURL, contentType: "application/javascript; charset=utf-8", contentEncoding: nil, rangeHeader: rangeHeader, headOnly: isHead, on: conn)
        case "cpu-worker.js":
            serveFile(bridgeAssets.cpuWorkerJSURL, contentType: "application/javascript; charset=utf-8", contentEncoding: nil, rangeHeader: rangeHeader, headOnly: isHead, on: conn)
        case MicrotermBridgeAssets.dataDiskSeedFilename:
            serveFile(bridgeAssets.dataDiskSeedURL, contentType: "application/octet-stream", contentEncoding: nil, rangeHeader: rangeHeader, headOnly: isHead, on: conn)
        case "bootstrap.json":
            let payload = bootstrapProvider()
            guard let body = try? JSONEncoder().encode(payload) else {
                sendError(status: "500 Internal Server Error", on: conn)
                return
            }
            sendPayload(status: "200 OK", contentType: "application/json; charset=utf-8", contentEncoding: nil, extraHeaders: [], body: body, headOnly: isHead, on: conn)
        case "assets/tinyarm.wasm":
            serveFile(assetBundle.wasmGzipURL, contentType: "application/wasm", contentEncoding: "gzip", rangeHeader: nil, headOnly: isHead, on: conn)
        case "assets/tinyarm-jit.js":
            serveFile(assetBundle.jitJSURL, contentType: "application/javascript; charset=utf-8", contentEncoding: nil, rangeHeader: rangeHeader, headOnly: isHead, on: conn)
        case "assets/browser_wasi_shim/index.js":
            serveFile(assetBundle.wasiShimJSURL, contentType: "application/javascript; charset=utf-8", contentEncoding: nil, rangeHeader: rangeHeader, headOnly: isHead, on: conn)
        case "assets/config":
            serveFile(assetBundle.vmConfigURL, contentType: "text/plain; charset=utf-8", contentEncoding: nil, rangeHeader: rangeHeader, headOnly: isHead, on: conn)
        case "assets/bzImage":
            serveFile(assetBundle.kernelGzipURL, contentType: "application/octet-stream", contentEncoding: "gzip", rangeHeader: nil, headOnly: isHead, on: conn)
        case "assets/rootfs.img":
            serveFile(assetBundle.rootfsGzipURL, contentType: "application/octet-stream", contentEncoding: "gzip", rangeHeader: nil, headOnly: isHead, on: conn)
        default:
            sendError(status: "404 Not Found", on: conn)
        }
    }

    private func serveFile(
        _ url: URL,
        contentType: String,
        contentEncoding: String?,
        rangeHeader: String?,
        headOnly: Bool,
        on conn: NWConnection
    ) {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let totalSize = (attrs[.size] as? NSNumber)?.int64Value,
              totalSize >= 0 else {
            sendError(status: "404 Not Found", on: conn)
            return
        }

        if let rangeHeader, contentEncoding == nil {
            guard let (start, end) = WebKitHTTPAssetPolicy.parseByteRange(rangeHeader, totalSize: totalSize) else {
                sendPayload(
                    status: "416 Range Not Satisfiable",
                    contentType: "text/plain; charset=utf-8",
                    contentEncoding: nil,
                    extraHeaders: ["Content-Range: bytes */\(totalSize)"],
                    body: Data(),
                    headOnly: headOnly,
                    on: conn
                )
                return
            }
            streamFile(
                url: url,
                status: "206 Partial Content",
                contentType: contentType,
                contentEncoding: nil,
                extraHeaders: ["Accept-Ranges: bytes", "Content-Range: bytes \(start)-\(end)/\(totalSize)"],
                offset: start,
                length: end - start + 1,
                headOnly: headOnly,
                on: conn
            )
            return
        }

        streamFile(
            url: url,
            status: "200 OK",
            contentType: contentType,
            contentEncoding: contentEncoding,
            extraHeaders: contentEncoding == nil ? ["Accept-Ranges: bytes"] : [],
            offset: 0,
            length: totalSize,
            headOnly: headOnly,
            on: conn
        )
    }

    private func streamFile(
        url: URL,
        status: String,
        contentType: String,
        contentEncoding: String?,
        extraHeaders: [String],
        offset: Int64,
        length: Int64,
        headOnly: Bool,
        on conn: NWConnection
    ) {
        let lines = WebKitHTTPAssetPolicy.responseHeaderLines(
            status: status,
            contentType: contentType,
            contentLength: Int(length),
            contentEncoding: contentEncoding,
            extraHeaders: extraHeaders
        )
        let headerData = Data(lines.joined(separator: "\r\n").utf8)
        let id = ObjectIdentifier(conn)

        if headOnly || length <= 0 {
            conn.send(content: headerData, isComplete: true, completion: .contentProcessed { [weak self, weak conn] _ in
                guard let self, let conn else { return }
                self.cleanupConnection(conn, id: id)
            })
            return
        }

        let fileHandle: FileHandle
        do {
            fileHandle = try FileHandle(forReadingFrom: url)
            if offset > 0 {
                try fileHandle.seek(toOffset: UInt64(offset))
            }
        } catch {
            sendError(status: "500 Internal Server Error", on: conn)
            return
        }

        activeFileHandles[id] = fileHandle

        conn.send(content: headerData, isComplete: false, completion: .contentProcessed { [weak self, weak conn] error in
            guard let self, let conn else {
                try? fileHandle.close()
                return
            }
            if error != nil || self.activeConnections[id] == nil {
                self.cleanupConnection(conn, id: id)
                return
            }
            self.sendNextChunk(fileHandle: fileHandle, remaining: length, id: id, on: conn)
        })
    }

    private func sendNextChunk(fileHandle: FileHandle, remaining: Int64, id: ObjectIdentifier, on conn: NWConnection) {
        guard activeConnections[id] != nil, activeFileHandles[id] === fileHandle else {
            cleanupConnection(conn, id: id)
            return
        }
        guard remaining > 0 else {
            cleanupConnection(conn, id: id)
            return
        }

        let toRead = Int(min(Int64(Self.streamChunkSize), remaining))
        let chunk: Data
        do {
            chunk = try fileHandle.read(upToCount: toRead) ?? Data()
        } catch {
            cleanupConnection(conn, id: id)
            return
        }

        if chunk.isEmpty {
            cleanupConnection(conn, id: id)
            return
        }

        let nextRemaining = remaining - Int64(chunk.count)
        let isFinal = nextRemaining <= 0
        conn.send(content: chunk, isComplete: isFinal, completion: .contentProcessed { [weak self, weak conn] error in
            guard let self, let conn else {
                try? fileHandle.close()
                return
            }
            if error != nil || isFinal || self.activeConnections[id] == nil {
                self.cleanupConnection(conn, id: id)
                return
            }
            self.sendNextChunk(fileHandle: fileHandle, remaining: nextRemaining, id: id, on: conn)
        })
    }

    private func sendError(status: String, on conn: NWConnection) {
        sendPayload(
            status: status,
            contentType: "text/plain; charset=utf-8",
            contentEncoding: nil,
            extraHeaders: [],
            body: Data(status.utf8),
            headOnly: false,
            on: conn
        )
    }

    private func sendPayload(
        status: String,
        contentType: String,
        contentEncoding: String?,
        extraHeaders: [String],
        body: Data,
        headOnly: Bool,
        on conn: NWConnection
    ) {
        let lines = WebKitHTTPAssetPolicy.responseHeaderLines(
            status: status,
            contentType: contentType,
            contentLength: body.count,
            contentEncoding: contentEncoding,
            extraHeaders: extraHeaders
        )
        var payload = Data(lines.joined(separator: "\r\n").utf8)
        if !headOnly && !body.isEmpty {
            payload.append(body)
        }
        let id = ObjectIdentifier(conn)
        conn.send(content: payload, isComplete: true, completion: .contentProcessed { [weak self, weak conn] _ in
            guard let self, let conn else { return }
            self.cleanupConnection(conn, id: id)
        })
    }
}
