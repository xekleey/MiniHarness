import CryptoKit
import Foundation
import MiniRuntimeSPI
import Network
import os

// MARK: - MHRC v1 Frame Codec (24-byte Header + Payload + IEEE 802.3 CRC32)

enum MicrotermMHRCChannel: UInt8, Sendable, Equatable {
    case control = 0
    case pty = 1
    case bulk = 2

    var maxPayloadBytes: Int {
        switch self {
        case .control: return 65500
        case .pty: return 4096
        case .bulk: return 16384
        }
    }
}

enum MicrotermMHRCKind: UInt8, Sendable, Equatable {
    case rpcRequest = 0x01
    case rpcResponse = 0x02
    case rpcError = 0x03
    case event = 0x04
    case procStdout = 0x10
    case procStderr = 0x11
    case procStdin = 0x12
    case ptyOutput = 0x13
    case ptyInput = 0x14
    case streamCredit = 0x15
    case hostCall = 0x20
    case hostReply = 0x21
    case hostError = 0x22
}

enum MicrotermBridgeWSPrefix: UInt8, Sendable, Equatable {
    case hvc0Control = 0x00
    case hvc1Data = 0x01
    case hostCall = 0x20
    case hostReply = 0x21
    case hostError = 0x22
}

enum MicrotermStreamCreditChannel: UInt8, Sendable {
    case stdout = 0
    case stderr = 1
    case pty = 2
}

struct MicrotermMHRCFlags: OptionSet, Sendable, Equatable {
    let rawValue: UInt8
    static let firstFrag = MicrotermMHRCFlags(rawValue: 1 << 0)
    static let lastFrag  = MicrotermMHRCFlags(rawValue: 1 << 1)
    static let noReplay  = MicrotermMHRCFlags(rawValue: 1 << 2)
    static let singleFrame: MicrotermMHRCFlags = [.firstFrag, .lastFrag]
}

enum MicrotermMHRCDecodeError: Error, Sendable, Equatable {
    case truncated
    case invalidMagic
    case unsupportedVersion(UInt8)
    case invalidChannel(UInt8)
    case invalidKind(UInt8)
    case controlFragmentationForbidden
    case payloadTooLarge(actual: Int, limit: Int)
    case trailingBytes(extra: Int)
    case crcMismatch(expected: UInt32, actual: UInt32)
}

struct MicrotermMHRCFrame: Sendable, Equatable {
    static let magicBytes: [UInt8] = [0x4D, 0x48, 0x52, 0x43] // "MHRC"
    static let protocolVersion: UInt8 = 1
    static let headerSize = 24
    static let trailerSize = 4

    let version: UInt8
    let channel: MicrotermMHRCChannel
    let kind: MicrotermMHRCKind
    let flags: MicrotermMHRCFlags
    let generation: UInt64
    let id: UInt32
    let fragIndex: UInt16
    let payload: Data

    init(
        channel: MicrotermMHRCChannel,
        kind: MicrotermMHRCKind,
        flags: MicrotermMHRCFlags = .singleFrame,
        generation: UInt64,
        id: UInt32,
        fragIndex: UInt16 = 0,
        payload: Data = Data()
    ) {
        self.version = Self.protocolVersion
        self.channel = channel
        self.kind = kind
        self.flags = flags
        self.generation = generation
        self.id = id
        self.fragIndex = fragIndex
        self.payload = payload
    }

    func encode() throws -> Data {
        if channel == .control && (fragIndex != 0 || !flags.contains(.firstFrag) || !flags.contains(.lastFrag)) {
            throw MicrotermMHRCDecodeError.controlFragmentationForbidden
        }
        guard payload.count <= channel.maxPayloadBytes else {
            throw MicrotermMHRCDecodeError.payloadTooLarge(actual: payload.count, limit: channel.maxPayloadBytes)
        }
        var out = Data(capacity: Self.headerSize + payload.count + Self.trailerSize)
        out.append(contentsOf: Self.magicBytes)
        out.append(version)
        out.append(channel.rawValue)
        out.append(kind.rawValue)
        out.append(flags.rawValue)
        var genLE = generation.littleEndian
        withUnsafeBytes(of: &genLE) { out.append(contentsOf: $0) }
        var idLE = id.littleEndian
        withUnsafeBytes(of: &idLE) { out.append(contentsOf: $0) }
        var fragLE = fragIndex.littleEndian
        withUnsafeBytes(of: &fragLE) { out.append(contentsOf: $0) }
        var lenLE = UInt16(payload.count).littleEndian
        withUnsafeBytes(of: &lenLE) { out.append(contentsOf: $0) }
        out.append(payload)
        let crc = Self.crc32(out)
        var crcLE = crc.littleEndian
        withUnsafeBytes(of: &crcLE) { out.append(contentsOf: $0) }
        return out
    }

    static func decode(_ data: Data) throws -> MicrotermMHRCFrame {
        guard data.count >= headerSize + trailerSize else {
            throw MicrotermMHRCDecodeError.truncated
        }
        let s = data.startIndex
        guard data[s] == magicBytes[0],
              data[s + 1] == magicBytes[1],
              data[s + 2] == magicBytes[2],
              data[s + 3] == magicBytes[3] else {
            throw MicrotermMHRCDecodeError.invalidMagic
        }
        let ver = data[s + 4]
        guard ver == protocolVersion else {
            throw MicrotermMHRCDecodeError.unsupportedVersion(ver)
        }
        guard let channel = MicrotermMHRCChannel(rawValue: data[s + 5]) else {
            throw MicrotermMHRCDecodeError.invalidChannel(data[s + 5])
        }
        guard let kind = MicrotermMHRCKind(rawValue: data[s + 6]) else {
            throw MicrotermMHRCDecodeError.invalidKind(data[s + 6])
        }
        let flags = MicrotermMHRCFlags(rawValue: data[s + 7])

        let gen = readU64LE(data, offset: 8)
        let id = readU32LE(data, offset: 16)
        let fragIdx = readU16LE(data, offset: 20)
        let payloadLen = Int(readU16LE(data, offset: 22))

        guard payloadLen <= channel.maxPayloadBytes else {
            throw MicrotermMHRCDecodeError.payloadTooLarge(actual: payloadLen, limit: channel.maxPayloadBytes)
        }
        if channel == .control && (fragIdx != 0 || !flags.contains(.firstFrag) || !flags.contains(.lastFrag)) {
            throw MicrotermMHRCDecodeError.controlFragmentationForbidden
        }
        let expectedTotal = headerSize + payloadLen + trailerSize
        guard data.count >= expectedTotal else {
            throw MicrotermMHRCDecodeError.truncated
        }
        guard data.count == expectedTotal else {
            throw MicrotermMHRCDecodeError.trailingBytes(extra: data.count - expectedTotal)
        }

        let bodyEnd = s + headerSize + payloadLen
        let expectedCRC = readU32LE(data, offset: headerSize + payloadLen)
        let actualCRC = crc32(data[s..<bodyEnd])
        guard expectedCRC == actualCRC else {
            throw MicrotermMHRCDecodeError.crcMismatch(expected: expectedCRC, actual: actualCRC)
        }
        let payload = payloadLen > 0 ? data.subdata(in: (s + headerSize)..<bodyEnd) : Data()
        return MicrotermMHRCFrame(
            channel: channel,
            kind: kind,
            flags: flags,
            generation: gen,
            id: id,
            fragIndex: fragIdx,
            payload: payload
        )
    }

    static func encodeCreditPayload(channel: MicrotermStreamCreditChannel, deltaBytes: UInt32) -> Data {
        var out = Data(capacity: 5)
        out.append(channel.rawValue)
        var le = deltaBytes.littleEndian
        withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
        return out
    }

    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            let idx = Int((crc ^ UInt32(byte)) & 0xFF)
            crc = crcTable[idx] ^ (crc >> 8)
        }
        return crc ^ 0xFFFF_FFFF
    }

    private static let crcTable: [UInt32] = {
        (0..<256).map { i in
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (0xEDB8_8320 ^ (c >> 1)) : (c >> 1)
            }
            return c
        }
    }()

    private static func readU16LE(_ data: Data, offset: Int) -> UInt16 {
        let i = data.startIndex + offset
        return UInt16(data[i]) | (UInt16(data[i + 1]) << 8)
    }

    private static func readU32LE(_ data: Data, offset: Int) -> UInt32 {
        let i = data.startIndex + offset
        return UInt32(data[i])
            | (UInt32(data[i + 1]) << 8)
            | (UInt32(data[i + 2]) << 16)
            | (UInt32(data[i + 3]) << 24)
    }

    private static func readU64LE(_ data: Data, offset: Int) -> UInt64 {
        UInt64(readU32LE(data, offset: offset)) | (UInt64(readU32LE(data, offset: offset + 4)) << 32)
    }
}

// MARK: - Single Bridge WebSocket Transport (1-byte Outer Envelope: 0x00 hvc0 / 0x01 hvc1 / 0x20 hostCall)

enum MicrotermTransportError: Error, Sendable, LocalizedError {
    case notConnected
    case remoteError(code: String, message: String)
    case timedOut(method: String, duration: Duration)
    case staleGeneration(expected: UInt64, actual: UInt64)
    case protocolViolation(String)
    case transportClosed(String)

    var errorDescription: String? {
        switch self {
        case .notConnected:
            return "Microterm bridge transport is not connected."
        case let .remoteError(code, message):
            return "Microterm guest error [\(code)]: \(message)"
        case let .timedOut(method, duration):
            return "Microterm RPC '\(method)' timed out after \(duration)."
        case let .staleGeneration(expected, actual):
            return "Rejected stale Microterm generation \(actual) (active: \(expected))."
        case .protocolViolation(let detail):
            return "Microterm MHRC protocol violation: \(detail)"
        case .transportClosed(let reason):
            return "Microterm transport closed: \(reason)"
        }
    }
}

protocol MicrotermTransportDelegate: AnyObject, Sendable {
    func microtermTransportConnected(generation: UInt64)
    func microtermTransportDisconnected(generation: UInt64, reason: String)
    func microtermReceivedEvent(generation: UInt64, name: String, payload: [String: Any])
    func microtermReceivedStreamData(generation: UInt64, kind: MicrotermMHRCKind, streamID: UInt32, data: Data)
}

/// Single authenticated Bridge WebSocket transport multiplexing:
/// - `0x00` + MHRC v1 bytes: `hvc0` Control plane (RPCs, events, stream credits)
/// - `0x01` + MHRC v1 bytes: `hvc1` Data/PTY plane (stdout/stderr/stdin/PTY streams)
/// - `0x20`/`0x21`/`0x22` + u32 callID + hybrid JSON/binary: synchronous `disk.*` and `wasiFs.*` host calls
///
/// Enforces exact `Origin` + `Sec-WebSocket-Protocol` + capability path-token handshake,
/// strict per-channel streaming MHRC reassembly + CRC32 + `generation` validation,
/// and zero boot-log interleaving (all diagnostics travel over `mhDiag`).
final class MicrotermDualChannelTransport: @unchecked Sendable {
    typealias HostCallHandler = @Sendable (_ generation: UInt64, _ op: String, _ params: [String: Any], _ binary: Data) throws -> (json: [String: Any], binary: Data)

    final class PendingRPCGate: @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock<CheckedContinuation<Data, Error>?>(initialState: nil)
        private let settled = OSAllocatedUnfairLock<Bool>(initialState: false)
        private var timeoutTask: Task<Void, Never>?

        func install(_ continuation: CheckedContinuation<Data, Error>) {
            lock.withLock { $0 = continuation }
        }

        func setTimeout(_ task: Task<Void, Never>) {
            timeoutTask = task
        }

        @discardableResult
        func resolve(_ result: Result<Data, Error>) -> Bool {
            let win = settled.withLock { done -> Bool in
                guard !done else { return false }
                done = true
                return true
            }
            guard win else { return false }
            timeoutTask?.cancel()
            timeoutTask = nil
            let cont = lock.withLock { slot -> CheckedContinuation<Data, Error>? in
                let c = slot
                slot = nil
                return c
            }
            cont?.resume(with: result)
            return true
        }
    }

    let generation: UInt64
    let expectedOrigin: String
    let bridgePathToken: String
    let bridgeSubprotocol: String

    private let ioQueue = DispatchQueue(label: "dev.miniharness.microterm.transport", qos: .userInitiated)
    private let hostCallQueue = DispatchQueue(label: "dev.miniharness.microterm.hostcall", qos: .userInitiated)
    private let gate: GenerationGate
    private weak var delegate: (any MicrotermTransportDelegate)?
    private let hostCallHandler: HostCallHandler

    private struct State {
        var bridgeListener: NWListener?
        var bridgePort: UInt16 = 0
        var bridgeConn: NWConnection?
        var controlRXBuffer: Data = Data()
        var dataRXBuffer: Data = Data()
        var nextRequestID: UInt32 = 1
        var pendingRPCs: [UInt32: PendingRPCGate] = [:]
        var isStopped: Bool = false
    }

    private let stateLock = OSAllocatedUnfairLock(initialState: State())

    init(
        generation: UInt64,
        expectedOrigin: String,
        bridgePathToken: String,
        bridgeSubprotocol: String,
        delegate: any MicrotermTransportDelegate,
        hostCallHandler: @escaping HostCallHandler
    ) {
        self.generation = generation
        self.expectedOrigin = expectedOrigin
        self.bridgePathToken = bridgePathToken
        self.bridgeSubprotocol = bridgeSubprotocol
        self.gate = GenerationGate(initialGeneration: generation, accepting: true)
        self.delegate = delegate
        self.hostCallHandler = hostCallHandler
    }

    deinit {
        failAndStop(reason: "deinit")
    }

    var bridgePort: UInt16 { stateLock.withLock { $0.bridgePort } }
    var pendingRPCCount: Int { stateLock.withLock { $0.pendingRPCs.count } }
    var bridgeWSURL: String { "ws://127.0.0.1:\(bridgePort)/\(bridgePathToken)" }

    func start() async throws -> UInt16 {
        let (listener, port) = try await startWSListener()
        stateLock.withLock { state in
            state.bridgeListener = listener
            state.bridgePort = port
        }
        return port
    }

    func sendRPCRequest(
        method: String,
        params: [String: any Sendable] = [:],
        timeout: Duration = .seconds(15)
    ) async throws -> Data {
        guard gate.isValid(generation) else {
            throw MicrotermTransportError.staleGeneration(expected: gate.currentGeneration, actual: generation)
        }
        var bodyObj: [String: Any] = params
        bodyObj["method"] = method
        let payload = try JSONSerialization.data(withJSONObject: bodyObj)
        guard payload.count <= MicrotermMHRCChannel.control.maxPayloadBytes else {
            throw MicrotermMHRCDecodeError.payloadTooLarge(
                actual: payload.count,
                limit: MicrotermMHRCChannel.control.maxPayloadBytes
            )
        }

        let rpcGate = PendingRPCGate()
        let (reqID, conn): (UInt32, NWConnection) = try stateLock.withLock { state in
            guard !state.isStopped, let c = state.bridgeConn else {
                throw MicrotermTransportError.notConnected
            }
            var candidate = state.nextRequestID
            var attempts = 0
            while candidate == 0 || state.pendingRPCs[candidate] != nil {
                candidate &+= 1
                attempts += 1
                if attempts > 65536 {
                    throw MicrotermTransportError.protocolViolation("Request ID space exhausted.")
                }
            }
            state.nextRequestID = candidate &+ 1
            if state.nextRequestID == 0 { state.nextRequestID = 1 }
            state.pendingRPCs[candidate] = rpcGate
            return (candidate, c)
        }

        let frame = MicrotermMHRCFrame(
            channel: .control,
            kind: .rpcRequest,
            flags: [.firstFrag, .lastFrag, .noReplay],
            generation: generation,
            id: reqID,
            payload: payload
        )
        let wire = Self.wrapPrefixed(prefix: .hvc0Control, mhrcWire: try frame.encode())

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                rpcGate.install(continuation)
                let timer = Task { [weak self] in
                    try? await Task.sleep(for: timeout)
                    guard !Task.isCancelled else { return }
                    let removed = self?.stateLock.withLock { $0.pendingRPCs.removeValue(forKey: reqID) }
                    removed?.resolve(.failure(MicrotermTransportError.timedOut(method: method, duration: timeout)))
                }
                rpcGate.setTimeout(timer)
                self.sendBinaryWS(wire, on: conn)
            }
        } onCancel: { [weak self] in
            let removed = self?.stateLock.withLock { $0.pendingRPCs.removeValue(forKey: reqID) }
            removed?.resolve(.failure(CancellationError()))
        }
    }

    func sendDataStreamFrame(kind: MicrotermMHRCKind, channel: MicrotermMHRCChannel, streamID: UInt32, data: Data) throws {
        guard gate.isValid(generation) else {
            throw MicrotermTransportError.staleGeneration(expected: gate.currentGeneration, actual: generation)
        }
        guard let conn = stateLock.withLock({ $0.bridgeConn }) else {
            throw MicrotermTransportError.notConnected
        }
        if data.isEmpty {
            let wire = try MicrotermMHRCFrame(
                channel: channel,
                kind: kind,
                flags: .singleFrame,
                generation: generation,
                id: streamID,
                payload: Data()
            ).encode()
            sendBinaryWS(Self.wrapPrefixed(prefix: .hvc1Data, mhrcWire: wire), on: conn)
            return
        }
        let maxChunk = channel.maxPayloadBytes
        var offset = data.startIndex
        while offset < data.endIndex {
            let end = min(data.endIndex, offset + maxChunk)
            let slice = data.subdata(in: offset..<end)
            let wire = try MicrotermMHRCFrame(
                channel: channel,
                kind: kind,
                flags: .singleFrame,
                generation: generation,
                id: streamID,
                payload: slice
            ).encode()
            sendBinaryWS(Self.wrapPrefixed(prefix: .hvc1Data, mhrcWire: wire), on: conn)
            offset = end
        }
    }

    func sendStreamCredit(streamID: UInt32, channel: MicrotermStreamCreditChannel, deltaBytes: UInt32) {
        guard deltaBytes > 0, gate.isValid(generation) else { return }
        guard let conn = stateLock.withLock({ $0.bridgeConn }) else { return }
        let payload = MicrotermMHRCFrame.encodeCreditPayload(channel: channel, deltaBytes: deltaBytes)
        if let wire = try? MicrotermMHRCFrame(
            channel: .control,
            kind: .streamCredit,
            flags: .singleFrame,
            generation: generation,
            id: streamID,
            payload: payload
        ).encode() {
            sendBinaryWS(Self.wrapPrefixed(prefix: .hvc0Control, mhrcWire: wire), on: conn)
        }
    }

    func failAndStop(reason: String) {
        gate.revoke(generation)
        let (pending, listener, conn) = stateLock.withLock { state -> ([PendingRPCGate], NWListener?, NWConnection?) in
            state.isStopped = true
            let p = Array(state.pendingRPCs.values)
            state.pendingRPCs.removeAll()
            let res = (p, state.bridgeListener, state.bridgeConn)
            state.bridgeListener = nil
            state.bridgeConn = nil
            state.controlRXBuffer.removeAll(keepingCapacity: false)
            state.dataRXBuffer.removeAll(keepingCapacity: false)
            return res
        }
        let err = MicrotermTransportError.transportClosed(reason)
        for p in pending {
            p.resolve(.failure(err))
        }
        listener?.cancel()
        conn?.cancel()
    }

    static func wrapPrefixed(prefix: MicrotermBridgeWSPrefix, mhrcWire: Data) -> Data {
        var out = Data(capacity: 1 + mhrcWire.count)
        out.append(prefix.rawValue)
        out.append(mhrcWire)
        return out
    }

    // MARK: - WebSocket Listener & Handshake

    private func startWSListener() async throws -> (NWListener, UInt16) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        ws.maximumMessageSize = 4 * 1024 * 1024
        let origin = expectedOrigin
        let expectedPath = "/\(bridgePathToken)"
        let expectedSub = bridgeSubprotocol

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
                  subprotocols.contains(where: { WebKitHTTPAssetPolicy.constantTimeEquals($0, expectedSub) }) else {
                return NWProtocolWebSocket.Response(status: .reject, subprotocol: nil, additionalHeaders: nil)
            }
            return NWProtocolWebSocket.Response(status: .accept, subprotocol: expectedSub, additionalHeaders: nil)
        }

        let params = NWParameters(tls: nil, tcp: tcp)
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)

        let listener = try NWListener(using: params)
        listener.newConnectionHandler = { [weak self] conn in
            self?.acceptWSConnection(conn)
        }

        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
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
        return (listener, port)
    }

    private func acceptWSConnection(_ conn: NWConnection) {
        let accepted: Bool = stateLock.withLock { state in
            guard !state.isStopped else {
                conn.cancel()
                return false
            }
            state.bridgeConn?.cancel()
            state.bridgeConn = conn
            state.controlRXBuffer.removeAll(keepingCapacity: true)
            state.dataRXBuffer.removeAll(keepingCapacity: true)
            return true
        }
        guard accepted else { return }

        conn.stateUpdateHandler = { [weak self] st in
            guard let self else { return }
            if case .failed(let err) = st {
                self.delegate?.microtermTransportDisconnected(generation: self.generation, reason: err.localizedDescription)
            } else if case .cancelled = st {
                if self.gate.isValid(self.generation) {
                    self.delegate?.microtermTransportDisconnected(generation: self.generation, reason: "Bridge WebSocket cancelled")
                }
            }
        }
        conn.start(queue: ioQueue)
        receiveWSMessage(on: conn)
        delegate?.microtermTransportConnected(generation: generation)
    }

    private func receiveWSMessage(on conn: NWConnection) {
        conn.receiveMessage { [weak self] data, _, _, error in
            guard let self else { return }
            if let error {
                self.delegate?.microtermTransportDisconnected(generation: self.generation, reason: error.localizedDescription)
                return
            }
            if let data, !data.isEmpty {
                self.handleInboundFrame(data, on: conn)
            }
            if self.gate.isValid(self.generation) {
                self.receiveWSMessage(on: conn)
            }
        }
    }

    private func handleInboundFrame(_ data: Data, on conn: NWConnection) {
        guard gate.isValid(generation) else { return }
        guard data.count >= 2 else {
            delegate?.microtermTransportDisconnected(generation: generation, reason: "Truncated Bridge WS envelope (\(data.count) B)")
            return
        }

        let prefixByte = data[data.startIndex]
        switch prefixByte {
        case MicrotermBridgeWSPrefix.hostCall.rawValue:
            guard data.count >= 5 else {
                delegate?.microtermTransportDisconnected(generation: generation, reason: "Truncated hostCall envelope")
                return
            }
            let callID = readU32LE(data, offset: 1)
            let body = data.subdata(in: (data.startIndex + 5)..<data.endIndex)
            dispatchHostCall(callID: callID, body: body, on: conn)

        case MicrotermBridgeWSPrefix.hvc0Control.rawValue,
             MicrotermBridgeWSPrefix.hvc1Data.rawValue:
            let isControl = (prefixByte == MicrotermBridgeWSPrefix.hvc0Control.rawValue)
            let payloadSlice = data.subdata(in: (data.startIndex + 1)..<data.endIndex)
            let decodedFrames: [MicrotermMHRCFrame]
            do {
                decodedFrames = try stateLock.withLock { state -> [MicrotermMHRCFrame] in
                    if isControl {
                        return try Self.extractMHRCFrames(from: &state.controlRXBuffer, appending: payloadSlice)
                    } else {
                        return try Self.extractMHRCFrames(from: &state.dataRXBuffer, appending: payloadSlice)
                    }
                }
            } catch {
                delegate?.microtermTransportDisconnected(generation: generation, reason: "Invalid MHRC frame on hvc\(isControl ? 0 : 1): \(error)")
                return
            }

            for frame in decodedFrames {
                if frame.generation != 0 && frame.generation != generation {
                    continue
                }

                switch frame.kind {
                case .rpcResponse:
                    let pending = stateLock.withLock { $0.pendingRPCs.removeValue(forKey: frame.id) }
                    pending?.resolve(.success(frame.payload))

                case .rpcError:
                    let pending = stateLock.withLock { $0.pendingRPCs.removeValue(forKey: frame.id) }
                    let obj = (try? JSONSerialization.jsonObject(with: frame.payload) as? [String: Any]) ?? [:]
                    let code = (obj["code"] as? String) ?? "EIO"
                    let message = (obj["message"] as? String) ?? "Guest RPC error"
                    pending?.resolve(.failure(MicrotermTransportError.remoteError(code: code, message: message)))

                case .event:
                    if let obj = try? JSONSerialization.jsonObject(with: frame.payload) as? [String: Any],
                       let name = obj["event"] as? String {
                        delegate?.microtermReceivedEvent(generation: generation, name: name, payload: obj)
                    }

                case .procStdout, .procStderr, .ptyOutput:
                    delegate?.microtermReceivedStreamData(generation: generation, kind: frame.kind, streamID: frame.id, data: frame.payload)

                default:
                    break
                }
            }

        default:
            delegate?.microtermTransportDisconnected(
                generation: generation,
                reason: "Unexpected Bridge WS frame prefix 0x\(String(prefixByte, radix: 16))"
            )
        }
    }

    static func extractMHRCFrames(from buffer: inout Data, appending chunk: Data) throws -> [MicrotermMHRCFrame] {
        buffer.append(chunk)
        var frames: [MicrotermMHRCFrame] = []
        let minFrameSize = MicrotermMHRCFrame.headerSize + MicrotermMHRCFrame.trailerSize

        while buffer.count >= minFrameSize {
            let s = buffer.startIndex
            guard buffer[s] == MicrotermMHRCFrame.magicBytes[0],
                  buffer[s + 1] == MicrotermMHRCFrame.magicBytes[1],
                  buffer[s + 2] == MicrotermMHRCFrame.magicBytes[2],
                  buffer[s + 3] == MicrotermMHRCFrame.magicBytes[3] else {
                throw MicrotermMHRCDecodeError.invalidMagic
            }
            let payloadLen = Int(UInt16(buffer[s + 22]) | (UInt16(buffer[s + 23]) << 8))
            let expectedTotal = MicrotermMHRCFrame.headerSize + payloadLen + MicrotermMHRCFrame.trailerSize
            let maxFramePayload = max(MicrotermMHRCChannel.control.maxPayloadBytes, MicrotermMHRCChannel.bulk.maxPayloadBytes)
            if expectedTotal > MicrotermMHRCFrame.headerSize + maxFramePayload + MicrotermMHRCFrame.trailerSize {
                throw MicrotermMHRCDecodeError.payloadTooLarge(actual: payloadLen, limit: maxFramePayload)
            }
            guard buffer.count >= expectedTotal else {
                break
            }
            let slice = buffer.subdata(in: s..<(s + expectedTotal))
            let frame = try MicrotermMHRCFrame.decode(slice)
            frames.append(frame)
            if expectedTotal == buffer.count {
                buffer.removeAll(keepingCapacity: true)
            } else {
                buffer = Data(buffer[(s + expectedTotal)...])
            }
        }
        return frames
    }

    private func dispatchHostCall(callID: UInt32, body: Data, on conn: NWConnection) {
        let gen = generation
        let handler = hostCallHandler
        hostCallQueue.async { [weak self, weak conn] in
            guard let self, let conn, self.gate.isValid(gen) else { return }
            guard body.count >= 4 else { return }
            let jsonLen = Int(self.readU32LE(body, offset: 0))
            guard jsonLen >= 0, body.count >= 4 + jsonLen else { return }
            let jsonSlice = body.subdata(in: (body.startIndex + 4)..<(body.startIndex + 4 + jsonLen))
            let binSlice = (4 + jsonLen < body.count) ? body.subdata(in: (body.startIndex + 4 + jsonLen)..<body.endIndex) : Data()

            do {
                guard let params = try JSONSerialization.jsonObject(with: jsonSlice) as? [String: Any],
                      let op = params["op"] as? String else {
                    throw MicrotermTransportError.protocolViolation("Missing hostCall op")
                }
                let result = try handler(gen, op, params, binSlice)
                let replyJSON = try JSONSerialization.data(withJSONObject: result.json)
                let frame = self.packHostReply(prefix: .hostReply, callID: callID, json: replyJSON, binary: result.binary)
                self.sendBinaryWS(frame, on: conn)
            } catch let fsErr as MicrotermWasiFSError {
                let errJSON = (try? JSONSerialization.data(withJSONObject: [
                    "code": fsErr.code,
                    "errno": Int(fsErr.errnoCode),
                    "message": fsErr.message,
                ])) ?? Data("{}".utf8)
                let frame = self.packHostReply(prefix: .hostError, callID: callID, json: errJSON, binary: Data())
                self.sendBinaryWS(frame, on: conn)
            } catch {
                let errJSON = (try? JSONSerialization.data(withJSONObject: [
                    "code": "EIO",
                    "errno": Int(EIO),
                    "message": error.localizedDescription,
                ])) ?? Data("{}".utf8)
                let frame = self.packHostReply(prefix: .hostError, callID: callID, json: errJSON, binary: Data())
                self.sendBinaryWS(frame, on: conn)
            }
        }
    }

    private func packHostReply(prefix: MicrotermBridgeWSPrefix, callID: UInt32, json: Data, binary: Data) -> Data {
        var out = Data(capacity: 9 + json.count + binary.count)
        out.append(prefix.rawValue)
        var idLE = callID.littleEndian
        withUnsafeBytes(of: &idLE) { out.append(contentsOf: $0) }
        var jLenLE = UInt32(json.count).littleEndian
        withUnsafeBytes(of: &jLenLE) { out.append(contentsOf: $0) }
        out.append(json)
        out.append(binary)
        return out
    }

    private func sendBinaryWS(_ data: Data, on conn: NWConnection) {
        let meta = NWProtocolWebSocket.Metadata(opcode: .binary)
        let ctx = NWConnection.ContentContext(identifier: "mhrc", metadata: [meta])
        conn.send(content: data, contentContext: ctx, isComplete: true, completion: .idempotent)
    }

    private func readU32LE(_ data: Data, offset: Int) -> UInt32 {
        let i = data.startIndex + offset
        return UInt32(data[i])
            | (UInt32(data[i + 1]) << 8)
            | (UInt32(data[i + 2]) << 16)
            | (UInt32(data[i + 3]) << 24)
    }
}
