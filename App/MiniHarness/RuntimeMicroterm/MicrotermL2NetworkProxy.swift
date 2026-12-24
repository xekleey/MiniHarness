import Darwin
import Foundation
import LibLwIPNet
import Network
import os

/// Explicit 1-byte outer envelope for the Microterm Network WebSocket (`netWS`),
/// symmetric with `MicrotermBridgeWSPrefix` on `bridgeWS`.
enum MicrotermNetWSPrefix: UInt8, Sendable, Equatable {
    /// Bidirectional QEMU-framed Ethernet payload: `[0x01][u32 be len][raw Ethernet frame]`.
    case ethernetFrame = 0x01
    /// JS -> Swift downlink flow control: `[0x02][0x00=resume | 0x01=pause]`.
    case flowControl = 0x02
}

/// Loopback WebSocket L2 Ethernet bridge backed by pure-C99 zero-patch lwIP 2.2.1 (`LibLwIPNet.xcframework`).
///
/// Security & concurrency invariants:
/// - **Zero Go runtime / Zero Cloudflare**: runs 100% locally in-process via non-blocking Darwin BSD sockets.
/// - **Strict WebSocket handshake**: validates `Origin`, exact `Sec-WebSocket-Protocol`, and `/<networkPathToken>`.
/// - **Strict 1-byte `netWS` envelope + QEMU Ethernet framing**: `[0x01][u32 be len][raw Ethernet frame]`
///   enforcing `14 <= frameLen <= 16384`, plus `[0x02][0|1]` flow control; malformed frames fail closed.
/// - **End-to-end backpressure**:
///   - Downlink: tracks in-flight `NWConnection` send bytes (`256 KiB` high / `64 KiB` low) combined with
///     WebKit `netRing` pause/resume signals (`0x02`) and drives `mt_net_set_egress_paused`.
///   - Uplink: preserves unconsumed frames on `-EAGAIN` and retries on `ioQueue` before issuing the next
///     `receiveMessage`, propagating backpressure back to `netWS` with zero silent drops.
/// - **Pre-connect egress guard**: native `ssrf_cb` delegates to `LoopbackSSRFGuard.isBlockedLocalRuntimeEgress`.
/// - **Deterministic teardown**: `stop()` cancels WebSocket/listener, calls `mt_net_destroy(handle)`
///   (which `pthread_join`s `net_thread_main`), and ONLY AFTER join completes releases the retained `ctx` pointer.
final class MicrotermL2NetworkProxy: @unchecked Sendable {
    static let minEthernetFrameBytes = 14
    static let maxEthernetFrameBytes = 16384
    static let defaultMaxConnections: UInt32 = 128
    static let downlinkHighWaterBytes = 256 * 1024
    static let downlinkLowWaterBytes = 64 * 1024

    let expectedOrigin: String
    let networkPathToken: String
    let networkSubprotocol: String
    let blockedControlPorts: Set<UInt16>
    private let tailscaleService: TailscaleService?

    private let ioQueue = DispatchQueue(label: "dev.miniharness.microterm.l2net", qos: .userInitiated)

    private struct RetainedOpaqueBox: @unchecked Sendable {
        let ptr: UnsafeMutableRawPointer
    }

    private struct State: @unchecked Sendable {
        var listener: NWListener?
        var boundPort: UInt16 = 0
        var activeConn: NWConnection?
        var rxAccumulator = Data()
        var netHandle: UInt64 = 0
        var retainedSelfBox: RetainedOpaqueBox?
        var tailscaleObserverTask: Task<Void, Never>?
        var isStopped: Bool = false
        var outboundTap: (@Sendable (Data) -> Void)?
        // Downlink backpressure state
        var inFlightSendBytes: Int = 0
        var sendPaused: Bool = false
        var peerPaused: Bool = false
        var effectivePaused: Bool = false
    }

    private let stateLock = OSAllocatedUnfairLock(initialState: State())

    init(
        expectedOrigin: String,
        networkPathToken: String,
        networkSubprotocol: String,
        blockedControlPorts: Set<UInt16> = [],
        tailscaleService: TailscaleService? = nil
    ) {
        self.expectedOrigin = expectedOrigin
        self.networkPathToken = networkPathToken
        self.networkSubprotocol = networkSubprotocol
        self.blockedControlPorts = blockedControlPorts
        self.tailscaleService = tailscaleService
    }

    deinit {
        stop()
    }

    var port: UInt16 { stateLock.withLock { $0.boundPort } }
    var networkWSURL: String { "ws://127.0.0.1:\(port)/\(networkPathToken)" }

    static var activeNativeInstances: UInt32 {
        mt_net_active_instances()
    }

    var activeNativeFlows: UInt32 {
        let h = stateLock.withLock { $0.netHandle }
        return h == 0 ? 0 : mt_net_active_flows(h)
    }

    var isEgressPaused: Bool {
        stateLock.withLock { $0.effectivePaused }
    }

    /// Starts the pure-C99 lwIP user-mode L2 netstack and loopback WebSocket endpoint.
    func start(initialDNSServers: [String]) async throws -> UInt16 {
        try startNativeStack(initialDNSServers: initialDNSServers)

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        ws.maximumMessageSize = 256 * 1024

        let origin = expectedOrigin
        let expectedPath = "/\(networkPathToken)"
        let expectedSubproto = networkSubprotocol

        ws.setClientRequestHandler(ioQueue) { subprotocols, headers in
            var originHeader: String?
            var pathHeader: String?
            for (k, v) in headers {
                let lower = k.lowercased()
                if lower == "origin" {
                    originHeader = v
                } else if lower == ":path" {
                    pathHeader = v
                }
            }
            // Note: Apple's HTTP/1.1 NWProtocolWebSocket omits `:path` from `headers`; validate it
            // whenever present, and anchor authentication on strict `Origin` + 192-bit `Sec-WebSocket-Protocol`.
            let pathOK = pathHeader.map { WebKitHTTPAssetPolicy.constantTimeEquals($0, expectedPath) } ?? true
            guard pathOK,
                  WebKitHTTPAssetPolicy.validateOrigin(originHeader, expectedOrigin: origin),
                  subprotocols.contains(where: { WebKitHTTPAssetPolicy.constantTimeEquals($0, expectedSubproto) }) else {
                return NWProtocolWebSocket.Response(status: .reject, subprotocol: nil, additionalHeaders: nil)
            }
            return NWProtocolWebSocket.Response(status: .accept, subprotocol: expectedSubproto, additionalHeaders: nil)
        }

        let params = NWParameters(tls: nil, tcp: tcp)
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)

        let listener = try NWListener(using: params)
        listener.newConnectionHandler = { [weak self] conn in
            self?.acceptConnection(conn)
        }

        do {
            let resolvedPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
                let resumed = OSAllocatedUnfairLock(initialState: false)
                listener.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        guard let p = listener.port?.rawValue, p != 0 else { return }
                        if resumed.withLock({ f in guard !f else { return false }; f = true; return true }) {
                            continuation.resume(returning: p)
                        }
                    case .failed(let err):
                        if resumed.withLock({ f in guard !f else { return false }; f = true; return true }) {
                            continuation.resume(throwing: err)
                        }
                    case .cancelled:
                        if resumed.withLock({ f in guard !f else { return false }; f = true; return true }) {
                            continuation.resume(throwing: CancellationError())
                        }
                    default:
                        break
                    }
                }
                listener.start(queue: ioQueue)
            }

            stateLock.withLock { state in
                state.listener = listener
                state.boundPort = resolvedPort
            }
            return resolvedPort
        } catch {
            stop()
            throw error
        }
    }

    /// Starts ONLY the pure-C99 lwIP stack (without WebSocket listener) for deterministic native unit tests.
    func startNativeStack(initialDNSServers: [String], maxConnections: UInt32 = MicrotermL2NetworkProxy.defaultMaxConnections) throws {
        let alreadyRunning = stateLock.withLock { $0.netHandle != 0 }
        if alreadyRunning { return }

        let retainedBox = RetainedOpaqueBox(ptr: Unmanaged.passRetained(self).toOpaque())
        let handle = Self.withCStringArray(initialDNSServers) { ptrs, count in
            mt_net_create(
                ptrs,
                count,
                maxConnections,
                microtermLwIPSSRFCallback,
                microtermLwIPEthOutCallback,
                retainedBox.ptr
            )
        }
        guard handle != 0 else {
            Unmanaged<MicrotermL2NetworkProxy>.fromOpaque(retainedBox.ptr).release()
            throw MicrotermTransportError.transportClosed("Failed to initialize pure-C99 LibLwIPNet instance.")
        }
        stateLock.withLock { state in
            state.netHandle = handle
            state.retainedSelfBox = retainedBox
            state.isStopped = false
            state.inFlightSendBytes = 0
            state.sendPaused = false
            state.peerPaused = false
            state.effectivePaused = false
        }
        startTailscaleRouterSync()
    }

    func syncTailscaleRouterConfiguration() {
        let h = stateLock.withLock { $0.netHandle }
        guard h != 0 else { return }

        guard let service = tailscaleService,
              service.configStore.currentConfiguration.routeLocalContainers,
              let endpoints = service.activeLoopbackEndpoints() else {
            _ = mt_net_set_tailscale_router(h, nil, 0, nil, nil, 0)
            return
        }

        let snapshot = service.currentSnapshot
        let hasExitNode = (snapshot.activeExitNodeID?.isEmpty == false)
        let ipv4CIDRs: [String] = hasExitNode
            ? ["0.0.0.0/0"]
            : (["100.64.0.0/10"] + snapshot.ipv4AdvertisedSubnets)

        let suffix = snapshot.magicDNSSuffix
        Self.withCStringArray(ipv4CIDRs) { cidrPtrs, cidrCount in
            if let suffix, !suffix.isEmpty {
                suffix.withCString { suffixPtr in
                    _ = mt_net_set_tailscale_router(
                        h,
                        microtermLwIPTailscaleDialCallback,
                        endpoints.dnsPort,
                        suffixPtr,
                        cidrPtrs,
                        cidrCount
                    )
                }
            } else {
                _ = mt_net_set_tailscale_router(
                    h,
                    microtermLwIPTailscaleDialCallback,
                    endpoints.dnsPort,
                    nil,
                    cidrPtrs,
                    cidrCount
                )
            }
        }
    }

    private func startTailscaleRouterSync() {
        syncTailscaleRouterConfiguration()
        guard let service = tailscaleService else { return }
        let statusStream = service.subscribeStatus()
        let configStream = service.configStore.subscribe()
        let task = Task { [weak self] in
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    for await _ in statusStream {
                        if Task.isCancelled { break }
                        self?.syncTailscaleRouterConfiguration()
                    }
                }
                group.addTask {
                    for await _ in configStream {
                        if Task.isCancelled { break }
                        self?.syncTailscaleRouterConfiguration()
                    }
                }
            }
        }
        let previous = stateLock.withLock { state -> Task<Void, Never>? in
            let old = state.tailscaleObserverTask
            state.tailscaleObserverTask = task
            return old
        }
        previous?.cancel()
    }

    func updateDNS(servers: [String]) {
        let h = stateLock.withLock { $0.netHandle }
        guard h != 0 else { return }
        _ = Self.withCStringArray(servers) { ptrs, count in
            mt_net_update_dns(h, ptrs, count)
        }
    }

    func notifyNetworkPathChanged() {
        let h = stateLock.withLock { $0.netHandle }
        guard h != 0 else { return }
        mt_net_notify_path_changed(h)
    }

    func setPeerEgressPaused(_ paused: Bool) {
        let transition: (UInt64, Bool)? = stateLock.withLock { state in
            state.peerPaused = paused
            return Self.recomputeEffectivePausedLocked(&state)
        }
        if let (h, eff) = transition, h != 0 {
            mt_net_set_egress_paused(h, eff)
        }
    }

    @discardableResult
    func injectRawEthernetFrame(_ frame: Data) -> Int32 {
        guard frame.count >= Self.minEthernetFrameBytes,
              frame.count <= Self.maxEthernetFrameBytes else {
            return -EINVAL
        }
        let h = stateLock.withLock { $0.netHandle }
        guard h != 0 else { return -ENODEV }
        return frame.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return -EINVAL }
            return mt_net_input_frame(h, ptr, frame.count)
        }
    }

    func setOutboundFrameTap(_ tap: (@Sendable (Data) -> Void)?) {
        stateLock.withLock { $0.outboundTap = tap }
    }

    func stop() {
        let (listener, conn, handle, retainedBox, tsTask) = stateLock.withLock { state -> (NWListener?, NWConnection?, UInt64, RetainedOpaqueBox?, Task<Void, Never>?) in
            state.isStopped = true
            let l = state.listener
            let c = state.activeConn
            let h = state.netHandle
            let p = state.retainedSelfBox
            let t = state.tailscaleObserverTask
            state.listener = nil
            state.activeConn = nil
            state.boundPort = 0
            state.rxAccumulator.removeAll(keepingCapacity: false)
            state.netHandle = 0
            state.retainedSelfBox = nil
            state.tailscaleObserverTask = nil
            state.outboundTap = nil
            state.inFlightSendBytes = 0
            state.sendPaused = false
            state.peerPaused = false
            state.effectivePaused = false
            return (l, c, h, p, t)
        }
        tsTask?.cancel()
        listener?.cancel()
        conn?.cancel()
        if handle != 0 {
            // Blocks until `net_thread_main` joins and all sockets/lwIP state are freed.
            mt_net_destroy(handle)
        }
        if let retainedBox {
            Unmanaged<MicrotermL2NetworkProxy>.fromOpaque(retainedBox.ptr).release()
        }
    }

    // MARK: - NetWS 1-Byte Envelope & QEMU Ethernet Framing

    static func encodeQEMUEthernetFrame(_ frame: Data) -> Data {
        var out = Data(capacity: 4 + frame.count)
        var beLen = UInt32(frame.count).bigEndian
        withUnsafeBytes(of: &beLen) { out.append(contentsOf: $0) }
        out.append(frame)
        return out
    }

    static func encodePrefixedQEMUEthernetFrame(_ frame: Data) -> Data {
        var out = Data(capacity: 5 + frame.count)
        out.append(MicrotermNetWSPrefix.ethernetFrame.rawValue)
        var beLen = UInt32(frame.count).bigEndian
        withUnsafeBytes(of: &beLen) { out.append(contentsOf: $0) }
        out.append(frame)
        return out
    }

    enum InboundEnvelope: Equatable {
        case ethernetPayload(Data)
        case flowControl(paused: Bool)
    }

    static func decodeInboundEnvelope(_ message: Data) -> InboundEnvelope? {
        guard message.count >= 2 else { return nil }
        let prefix = message[message.startIndex]
        switch prefix {
        case MicrotermNetWSPrefix.ethernetFrame.rawValue:
            return .ethernetPayload(message.subdata(in: (message.startIndex + 1)..<message.endIndex))
        case MicrotermNetWSPrefix.flowControl.rawValue:
            guard message.count == 2 else { return nil }
            let val = message[message.startIndex + 1]
            guard val == 0 || val == 1 else { return nil }
            return .flowControl(paused: val == 1)
        default:
            return nil
        }
    }

    enum DrainOutcome: Equatable {
        case drained
        case backpressure
        case invalidFraming
    }

    /// Parses one or more QEMU length-prefixed Ethernet frames from `buffer`, mutating `buffer` in place.
    /// `onFrame` returns `true` when the frame was accepted and should be consumed, or `false` to halt
    /// immediately (preserving the unconsumed frame at the front of `buffer` for uplink backpressure retry).
    static func drainQEMUEthernetFramesWithBackpressure(
        from buffer: inout Data,
        onFrame: (Data) -> Bool
    ) -> DrainOutcome {
        while buffer.count >= 4 {
            let s = buffer.startIndex
            let frameLen = Int(
                (UInt32(buffer[s]) << 24)
                | (UInt32(buffer[s + 1]) << 16)
                | (UInt32(buffer[s + 2]) << 8)
                | UInt32(buffer[s + 3])
            )
            guard frameLen >= minEthernetFrameBytes, frameLen <= maxEthernetFrameBytes else {
                return .invalidFraming
            }
            guard buffer.count >= 4 + frameLen else {
                return .drained // Wait for remaining bytes
            }
            let frame = buffer.subdata(in: (s + 4)..<(s + 4 + frameLen))
            guard onFrame(frame) else {
                return .backpressure
            }
            buffer.removeFirst(4 + frameLen)
        }
        return .drained
    }

    /// Convenience helper for synchronous parsing without backpressure.
    static func drainQEMUEthernetFrames(from buffer: inout Data, onFrame: (Data) -> Void) -> Bool {
        drainQEMUEthernetFramesWithBackpressure(from: &buffer) { frame in
            onFrame(frame)
            return true
        } == .drained
    }

    // MARK: - WebSocket Connection Management

    private func acceptConnection(_ conn: NWConnection) {
        let transition: (Bool, UInt64, Bool) = stateLock.withLock { state in
            guard !state.isStopped else {
                conn.cancel()
                return (false, 0, false)
            }
            state.activeConn?.cancel()
            state.activeConn = conn
            state.rxAccumulator.removeAll(keepingCapacity: true)
            state.inFlightSendBytes = 0
            state.sendPaused = false
            state.peerPaused = false
            if let t = Self.recomputeEffectivePausedLocked(&state) {
                return (true, t.0, t.1)
            }
            return (true, 0, false)
        }
        guard transition.0 else { return }
        if transition.1 != 0 {
            mt_net_set_egress_paused(transition.1, transition.2)
        }

        conn.start(queue: ioQueue)
        receiveLoop(on: conn)
    }

    private func receiveLoop(on conn: NWConnection) {
        conn.receiveMessage { [weak self] data, _, _, error in
            guard let self else { return }
            if error != nil {
                conn.cancel()
                return
            }
            if let data, !data.isEmpty {
                guard let envelope = Self.decodeInboundEnvelope(data) else {
                    conn.cancel()
                    return
                }
                switch envelope {
                case .flowControl(let paused):
                    self.setPeerEgressPaused(paused)
                case .ethernetPayload(let payload):
                    let appended = self.stateLock.withLock { state -> Bool in
                        guard !state.isStopped, state.activeConn === conn else { return false }
                        state.rxAccumulator.append(payload)
                        return state.rxAccumulator.count <= 512 * 1024
                    }
                    guard appended else {
                        conn.cancel()
                        return
                    }
                    self.drainPendingUplinkAndContinue(on: conn)
                    return
                }
            }
            let keepGoing = self.stateLock.withLock { !$0.isStopped && $0.activeConn === conn }
            if keepGoing {
                self.receiveLoop(on: conn)
            }
        }
    }

    private func drainPendingUplinkAndContinue(on conn: NWConnection) {
        let outcome = stateLock.withLock { state -> DrainOutcome in
            guard !state.isStopped, state.activeConn === conn else { return .invalidFraming }
            let h = state.netHandle
            return Self.drainQEMUEthernetFramesWithBackpressure(from: &state.rxAccumulator) { frame in
                guard h != 0 else { return true }
                let rc: Int32 = frame.withUnsafeBytes { raw in
                    guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return -EINVAL }
                    return mt_net_input_frame(h, ptr, frame.count)
                }
                return rc != -EAGAIN
            }
        }

        switch outcome {
        case .drained:
            let keepGoing = stateLock.withLock { !$0.isStopped && $0.activeConn === conn }
            if keepGoing {
                receiveLoop(on: conn)
            }
        case .backpressure:
            // Hold off next receiveMessage briefly so loopback TCP applies real uplink backpressure.
            ioQueue.asyncAfter(deadline: .now() + .milliseconds(2)) { [weak self] in
                self?.drainPendingUplinkAndContinue(on: conn)
            }
        case .invalidFraming:
            conn.cancel()
        }
    }

    // MARK: - C Callback Bridges & Downlink Backpressure

    private static func recomputeEffectivePausedLocked(_ state: inout State) -> (UInt64, Bool)? {
        let next = state.sendPaused || state.peerPaused
        guard next != state.effectivePaused else { return nil }
        state.effectivePaused = next
        return (state.netHandle, next)
    }

    fileprivate func handleSSRFCheck(af: Int32, ipBytes: UnsafePointer<UInt8>, port: UInt16) -> Bool {
        let len = (af == AF_INET) ? 4 : ((af == AF_INET6) ? 16 : 0)
        guard len > 0 else { return false }
        let bytes = Array(UnsafeBufferPointer(start: ipBytes, count: len))
        return !LoopbackSSRFGuard.isBlockedLocalRuntimeEgress(
            addressFamily: af,
            bytes: bytes,
            port: port,
            blockedControlPorts: blockedControlPorts
        )
    }

    fileprivate func handleTailscaleDialTCP(ipv4BigEndian: UInt32, port: UInt16) -> Int32 {
        guard let service = tailscaleService else { return -1 }
        return service.dialTCPFileDescriptor(ipv4BigEndian: ipv4BigEndian, port: port)
    }

    fileprivate func handleOutboundEthernetFrame(_ ptr: UnsafePointer<UInt8>, length: Int) {
        guard length >= Self.minEthernetFrameBytes, length <= Self.maxEthernetFrameBytes else { return }
        let frame = Data(bytes: ptr, count: length)
        let wire = Self.encodePrefixedQEMUEthernetFrame(frame)
        let wireCount = wire.count

        let (conn, tap, pauseTransition) = stateLock.withLock { state -> (NWConnection?, (@Sendable (Data) -> Void)?, (UInt64, Bool)?) in
            let tapFn = state.outboundTap
            guard let c = state.activeConn, !state.isStopped else {
                return (nil, tapFn, nil)
            }
            state.inFlightSendBytes += wireCount
            if !state.sendPaused && state.inFlightSendBytes >= Self.downlinkHighWaterBytes {
                state.sendPaused = true
            }
            let transition = Self.recomputeEffectivePausedLocked(&state)
            return (c, tapFn, transition)
        }

        tap?(frame)
        if let (h, eff) = pauseTransition, h != 0 {
            mt_net_set_egress_paused(h, eff)
        }
        guard let conn else { return }

        let connID = ObjectIdentifier(conn)
        let meta = NWProtocolWebSocket.Metadata(opcode: .binary)
        let ctx = NWConnection.ContentContext(identifier: "l2eth", metadata: [meta])
        conn.send(content: wire, contentContext: ctx, isComplete: true, completion: .contentProcessed { [weak self] _ in
            guard let self else { return }
            let resumeTransition: (UInt64, Bool)? = self.stateLock.withLock { state in
                guard let active = state.activeConn, ObjectIdentifier(active) == connID, !state.isStopped else { return nil }
                state.inFlightSendBytes = max(0, state.inFlightSendBytes - wireCount)
                if state.sendPaused && state.inFlightSendBytes <= Self.downlinkLowWaterBytes {
                    state.sendPaused = false
                }
                return Self.recomputeEffectivePausedLocked(&state)
            }
            if let (h, eff) = resumeTransition, h != 0 {
                mt_net_set_egress_paused(h, eff)
            }
        })
    }

    private static func withCStringArray<R>(
        _ strings: [String],
        _ body: (UnsafePointer<UnsafePointer<CChar>?>?, Int) -> R
    ) -> R {
        if strings.isEmpty {
            return body(nil, 0)
        }
        let duplicated = strings.map { strdup($0) }
        defer { for p in duplicated { free(p) } }
        let constPtrs: [UnsafePointer<CChar>?] = duplicated.map { $0.map { UnsafePointer($0) } }
        return constPtrs.withUnsafeBufferPointer { buf in
            body(buf.baseAddress, buf.count)
        }
    }
}

private func microtermLwIPSSRFCallback(
    _ ctx: UnsafeMutableRawPointer?,
    _ af: Int32,
    _ ipBytes: UnsafePointer<UInt8>?,
    _ port: UInt16
) -> Bool {
    guard let ctx, let ipBytes else { return false }
    let proxy = Unmanaged<MicrotermL2NetworkProxy>.fromOpaque(ctx).takeUnretainedValue()
    return proxy.handleSSRFCheck(af: af, ipBytes: ipBytes, port: port)
}

private func microtermLwIPEthOutCallback(
    _ ctx: UnsafeMutableRawPointer?,
    _ frame: UnsafePointer<UInt8>?,
    _ len: Int
) {
    guard let ctx, let frame, len > 0 else { return }
    let proxy = Unmanaged<MicrotermL2NetworkProxy>.fromOpaque(ctx).takeUnretainedValue()
    proxy.handleOutboundEthernetFrame(frame, length: len)
}

private func microtermLwIPTailscaleDialCallback(
    _ ctx: UnsafeMutableRawPointer?,
    _ ipv4BE: UInt32,
    _ port: UInt16
) -> Int32 {
    guard let ctx else { return -1 }
    let proxy = Unmanaged<MicrotermL2NetworkProxy>.fromOpaque(ctx).takeUnretainedValue()
    return proxy.handleTailscaleDialTCP(ipv4BigEndian: ipv4BE, port: port)
}
