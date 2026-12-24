import CryptoKit
import Foundation
import NIOCore
import NIOFoundationCompat
import NIOSSH
import NIOTransportServices
import os
import Testing
@testable import MiniHarness
import MiniAgentCore
import MiniRuntimeSPI
import MiniRuntimeTesting

// MARK: - Test Secret Vault

private actor SSHTestSecretVault: SecretVault {
    private var storage: [String: String] = [:]

    func setSecret(_ value: String, forKey key: String) async throws {
        storage[key] = value
    }

    func secret(forKey key: String) async throws -> String? {
        storage[key]
    }

    func deleteSecret(forKey key: String) async throws {
        storage.removeValue(forKey: key)
    }

    func allKeys() async throws -> [String] {
        Array(storage.keys).sorted()
    }

    func allSecretValues() async throws -> [String] {
        Array(storage.values)
    }
}

// MARK: - In-Memory Mock SFTP v3 Server Transport

private final class MockSFTPServerTransport: SSHSFTPByteTransport, @unchecked Sendable {
    let incomingData: AsyncThrowingStream<Data, Error>
    private let continuation: AsyncThrowingStream<Data, Error>.Continuation
    private let lock = NSLock()

    private var rxBuffer = Data()
    private var files: [String: Data] = [:]
    private var dirs: Set<String> = ["/", "/workspace"]
    private var nextHandleID: Int = 1
    private var openFileHandles: [Data: (path: String, isWrite: Bool)] = [:]
    private var openDirHandles: [Data: (path: String, sent: Bool)] = [:]

    init() {
        var captured: AsyncThrowingStream<Data, Error>.Continuation!
        self.incomingData = AsyncThrowingStream { cont in
            captured = cont
        }
        self.continuation = captured
    }

    func send(_ data: Data) async throws {
        let replies: [Data] = lock.withLock {
            rxBuffer.append(data)
            var out: [Data] = []
            while rxBuffer.count >= 4 {
                let start = rxBuffer.startIndex
                let bodyStart = rxBuffer.index(start, offsetBy: 4)
                let len = rxBuffer[start..<bodyStart].withUnsafeBytes {
                    Int(UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self)))
                }
                guard rxBuffer.count >= 4 + len else { break }
                let packetEnd = rxBuffer.index(start, offsetBy: 4 + len)
                let packet = Data(rxBuffer[bodyStart..<packetEnd])
                rxBuffer = Data(rxBuffer[packetEnd...])
                if let reply = handlePacket(packet) {
                    out.append(framePacket(reply))
                }
            }
            return out
        }
        for reply in replies {
            continuation.yield(reply)
        }
    }

    func close() async {
        continuation.finish()
    }

    private func handlePacket(_ packet: Data) -> Data? {
        guard !packet.isEmpty else { return nil }
        var offset = 0
        let typeRaw = packet[offset]; offset += 1
        guard let type = SFTPPacketType(rawValue: typeRaw) else { return nil }

        switch type {
        case .`init`:
            var reply = Data([SFTPPacketType.version.rawValue])
            appendUInt32(3, to: &reply)
            return reply

        case .stat, .lstat:
            let reqID = readU32(packet, &offset)
            let path = readStr(packet, &offset)
            if dirs.contains(path) {
                return makeAttrsPacket(reqID: reqID, size: 0, mode: 0o040755)
            }
            if let fileData = files[path] {
                return makeAttrsPacket(reqID: reqID, size: UInt64(fileData.count), mode: 0o100644)
            }
            return makeStatusPacket(reqID: reqID, code: .noSuchFile, message: "No such file")

        case .open:
            let reqID = readU32(packet, &offset)
            let path = readStr(packet, &offset)
            let pflags = readU32(packet, &offset)
            let isWrite = (pflags & SFTPOpenFlags.write.rawValue) != 0
            if isWrite {
                if (pflags & SFTPOpenFlags.trunc.rawValue) != 0 || files[path] == nil {
                    files[path] = Data()
                }
            } else if files[path] == nil {
                return makeStatusPacket(reqID: reqID, code: .noSuchFile, message: "No such file")
            }
            let handle = Data("fh-\(nextHandleID)".utf8)
            nextHandleID += 1
            openFileHandles[handle] = (path, isWrite)
            return makeHandlePacket(reqID: reqID, handle: handle)

        case .write:
            let reqID = readU32(packet, &offset)
            let handle = readBytes(packet, &offset)
            let writeOffset = Int(readU64(packet, &offset))
            let chunk = readBytes(packet, &offset)
            guard let entry = openFileHandles[handle] else {
                return makeStatusPacket(reqID: reqID, code: .failure, message: "Bad handle")
            }
            var content = files[entry.path] ?? Data()
            if writeOffset + chunk.count > content.count {
                content.append(Data(repeating: 0, count: writeOffset + chunk.count - content.count))
            }
            content.replaceSubrange(writeOffset..<(writeOffset + chunk.count), with: chunk)
            files[entry.path] = content
            return makeStatusPacket(reqID: reqID, code: .ok, message: "OK")

        case .read:
            let reqID = readU32(packet, &offset)
            let handle = readBytes(packet, &offset)
            let readOffset = Int(readU64(packet, &offset))
            let readLen = Int(readU32(packet, &offset))
            guard let entry = openFileHandles[handle], let content = files[entry.path] else {
                return makeStatusPacket(reqID: reqID, code: .failure, message: "Bad handle")
            }
            if readOffset >= content.count {
                return makeStatusPacket(reqID: reqID, code: .eof, message: "EOF")
            }
            let end = min(content.count, readOffset + readLen)
            let slice = content.subdata(in: readOffset..<end)
            var reply = Data([SFTPPacketType.data.rawValue])
            appendUInt32(reqID, to: &reply)
            appendBytes(slice, to: &reply)
            return reply

        case .close:
            let reqID = readU32(packet, &offset)
            let handle = readBytes(packet, &offset)
            openFileHandles.removeValue(forKey: handle)
            openDirHandles.removeValue(forKey: handle)
            return makeStatusPacket(reqID: reqID, code: .ok, message: "OK")

        case .mkdir:
            let reqID = readU32(packet, &offset)
            let path = readStr(packet, &offset)
            dirs.insert(path)
            return makeStatusPacket(reqID: reqID, code: .ok, message: "OK")

        case .opendir:
            let reqID = readU32(packet, &offset)
            let path = readStr(packet, &offset)
            guard dirs.contains(path) else {
                return makeStatusPacket(reqID: reqID, code: .noSuchFile, message: "Not found")
            }
            let handle = Data("dh-\(nextHandleID)".utf8)
            nextHandleID += 1
            openDirHandles[handle] = (path, false)
            return makeHandlePacket(reqID: reqID, handle: handle)

        case .readdir:
            let reqID = readU32(packet, &offset)
            let handle = readBytes(packet, &offset)
            guard var state = openDirHandles[handle] else {
                return makeStatusPacket(reqID: reqID, code: .failure, message: "Bad handle")
            }
            if state.sent {
                return makeStatusPacket(reqID: reqID, code: .eof, message: "EOF")
            }
            state.sent = true
            openDirHandles[handle] = state
            let prefix = state.path == "/" ? "/" : state.path + "/"
            var entries: [(name: String, size: UInt64, mode: UInt32)] = []
            for (path, data) in files {
                if path.hasPrefix(prefix) {
                    let tail = String(path.dropFirst(prefix.count))
                    if !tail.isEmpty && !tail.contains("/") {
                        entries.append((tail, UInt64(data.count), 0o100644))
                    }
                }
            }
            for dir in dirs where dir != state.path {
                if dir.hasPrefix(prefix) {
                    let tail = String(dir.dropFirst(prefix.count))
                    if !tail.isEmpty && !tail.contains("/") {
                        entries.append((tail, 0, 0o040755))
                    }
                }
            }
            var reply = Data([SFTPPacketType.name.rawValue])
            appendUInt32(reqID, to: &reply)
            appendUInt32(UInt32(entries.count), to: &reply)
            for item in entries {
                appendStr(item.name, to: &reply)
                appendStr(item.name, to: &reply)
                appendAttrs(size: item.size, mode: item.mode, to: &reply)
            }
            return reply

        case .remove:
            let reqID = readU32(packet, &offset)
            let path = readStr(packet, &offset)
            files.removeValue(forKey: path)
            return makeStatusPacket(reqID: reqID, code: .ok, message: "OK")

        case .rmdir:
            let reqID = readU32(packet, &offset)
            let path = readStr(packet, &offset)
            dirs.remove(path)
            return makeStatusPacket(reqID: reqID, code: .ok, message: "OK")

        case .rename:
            let reqID = readU32(packet, &offset)
            let oldPath = readStr(packet, &offset)
            let newPath = readStr(packet, &offset)
            if let data = files.removeValue(forKey: oldPath) {
                files[newPath] = data
            }
            return makeStatusPacket(reqID: reqID, code: .ok, message: "OK")

        default:
            let reqID = readU32(packet, &offset)
            return makeStatusPacket(reqID: reqID, code: .opUnsupported, message: "Unsupported")
        }
    }

    private func framePacket(_ payload: Data) -> Data {
        var framed = Data()
        appendUInt32(UInt32(payload.count), to: &framed)
        framed.append(payload)
        return framed
    }

    private func makeStatusPacket(reqID: UInt32, code: SFTPStatusCode, message: String) -> Data {
        var data = Data([SFTPPacketType.status.rawValue])
        appendUInt32(reqID, to: &data)
        appendUInt32(code.rawValue, to: &data)
        appendStr(message, to: &data)
        appendStr("en", to: &data)
        return data
    }

    private func makeHandlePacket(reqID: UInt32, handle: Data) -> Data {
        var data = Data([SFTPPacketType.handle.rawValue])
        appendUInt32(reqID, to: &data)
        appendBytes(handle, to: &data)
        return data
    }

    private func makeAttrsPacket(reqID: UInt32, size: UInt64, mode: UInt32) -> Data {
        var data = Data([SFTPPacketType.attrs.rawValue])
        appendUInt32(reqID, to: &data)
        appendAttrs(size: size, mode: mode, to: &data)
        return data
    }

    private func appendAttrs(size: UInt64, mode: UInt32, to data: inout Data) {
        let flags: UInt32 = SFTPAttrFlags.size.rawValue | SFTPAttrFlags.permissions.rawValue
        appendUInt32(flags, to: &data)
        appendUInt64(size, to: &data)
        appendUInt32(mode, to: &data)
    }

    private func readUInt32BE(_ data: Data, at idx: Int) -> UInt32 {
        data.subdata(in: idx..<(idx + 4)).withUnsafeBytes {
            UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self))
        }
    }

    private func readU32(_ data: Data, _ offset: inout Int) -> UInt32 {
        let v = readUInt32BE(data, at: offset)
        offset += 4
        return v
    }

    private func readU64(_ data: Data, _ offset: inout Int) -> UInt64 {
        let v = data.subdata(in: offset..<(offset + 8)).withUnsafeBytes {
            UInt64(bigEndian: $0.loadUnaligned(as: UInt64.self))
        }
        offset += 8
        return v
    }

    private func readBytes(_ data: Data, _ offset: inout Int) -> Data {
        let len = Int(readU32(data, &offset))
        let slice = data.subdata(in: offset..<(offset + len))
        offset += len
        return slice
    }

    private func readStr(_ data: Data, _ offset: inout Int) -> String {
        String(decoding: readBytes(data, &offset), as: UTF8.self)
    }

    private func appendUInt32(_ value: UInt32, to data: inout Data) {
        var big = value.bigEndian
        withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
    }

    private func appendUInt64(_ value: UInt64, to data: inout Data) {
        var big = value.bigEndian
        withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
    }

    private func appendBytes(_ bytes: Data, to data: inout Data) {
        appendUInt32(UInt32(bytes.count), to: &data)
        data.append(bytes)
    }

    private func appendStr(_ str: String, to data: inout Data) {
        appendBytes(Data(str.utf8), to: &data)
    }
}

// MARK: - In-Process Loopback NIOSSH Test Server

private final class LoopbackSSHPasswordAuthDelegate: NIOSSHServerUserAuthenticationDelegate, @unchecked Sendable {
    let expectedUsername: String
    let expectedPassword: String

    init(expectedUsername: String, expectedPassword: String) {
        self.expectedUsername = expectedUsername
        self.expectedPassword = expectedPassword
    }

    var supportedAuthenticationMethods: NIOSSHAvailableUserAuthenticationMethods {
        [.password]
    }

    func requestReceived(
        request: NIOSSHUserAuthenticationRequest,
        responsePromise: EventLoopPromise<NIOSSHUserAuthenticationOutcome>
    ) {
        guard request.username == expectedUsername else {
            responsePromise.succeed(.failure)
            return
        }
        switch request.request {
        case .password(let offer) where offer.password == expectedPassword:
            responsePromise.succeed(.success)
        default:
            responsePromise.succeed(.failure)
        }
    }
}

/// Handles SSH exec requests for loopback integration tests:
/// - Responds to `SSHRuntimeAdapter` remote environment probe
/// - Echoes test shell commands
/// - Simulates a compliant ACP JSON-RPC 2.0 CLI (`mock-acp`) over channel stdio
private final class LoopbackSSHExecChannelHandler: ChannelDuplexHandler, @unchecked Sendable {
    typealias InboundIn = SSHChannelData
    typealias InboundOut = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = SSHChannelData

    private var isACPMode = false
    private var isProbeMode = false
    private var acpLineBuffer = ""
    private var probeScriptBuffer = ""
    private var pendingPromptReqID: Any?

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        guard let exec = event as? SSHChannelRequestEvent.ExecRequest else {
            context.fireUserInboundEventTriggered(event)
            return
        }
        if exec.command.contains("stall-exec-reply") {
            // Deliberately withhold `ChannelSuccessEvent` to simulate a stalled/half-open SSH ExecRequest.
            return
        }
        if exec.wantReply {
            context.triggerUserOutboundEvent(ChannelSuccessEvent(), promise: nil)
        }

        let cmd = exec.command
        if cmd == "/bin/sh -s" || cmd.contains("uname -m") {
            let probeOutput = Self.mockProbeOutput
            if cmd == "/bin/sh -s" {
                isProbeMode = true
            } else {
                writeStdoutAndFinish(probeOutput + "\n", exitStatus: 0, context: context)
            }
        } else if cmd.contains("mock-acp") {
            isACPMode = true
        } else if cmd.contains("orphan-hold-open") {
            // Emit stdout and ExitStatus, then deliberately keep channel open (simulating remote orphan child holding FD).
            var buf = context.channel.allocator.buffer(capacity: 32)
            buf.writeString("orphan-stdout-ok\n")
            let msg = SSHChannelData(type: .channel, data: .byteBuffer(buf))
            let promise = context.eventLoop.makePromise(of: Void.self)
            context.writeAndFlush(wrapOutboundOut(msg), promise: promise)
            let channel = context.channel
            promise.futureResult.whenComplete { _ in
                channel.triggerUserOutboundEvent(SSHChannelRequestEvent.ExitStatus(exitStatus: 0), promise: nil)
            }
        } else if cmd.contains("hello-ssh-test") {
            writeStdoutAndFinish("ssh-exec-ok\n", exitStatus: 0, context: context)
        } else {
            writeStdoutAndFinish("ok:\(cmd)\n", exitStatus: 0, context: context)
        }
    }

    private static let mockProbeOutput: String = [
        "__MH_PROBE_BEGIN__",
        "aarch64",
        "Linux 6.6.0",
        "/home/testuser",
        "bash",
        "1000",
        "/usr/bin/rg",
        "",
        "__MH_PROBE_END__",
    ].joined(separator: "\n")

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let payload = unwrapInboundIn(data)
        guard case .byteBuffer(var buf) = payload.data,
              let chunk = buf.readString(length: buf.readableBytes) else {
            return
        }
        if isProbeMode {
            probeScriptBuffer += chunk
            if probeScriptBuffer.contains("__MH_PROBE_END__") {
                isProbeMode = false
                writeStdoutAndFinish(Self.mockProbeOutput + "\n", exitStatus: 0, context: context)
            }
            return
        }
        guard isACPMode else { return }
        acpLineBuffer += chunk
        while let newlineIndex = acpLineBuffer.firstIndex(of: "\n") {
            let line = String(acpLineBuffer[..<newlineIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
            acpLineBuffer.removeSubrange(...newlineIndex)
            guard !line.isEmpty else { continue }
            handleACPLine(line, context: context)
        }
    }

    private func handleACPLine(_ line: String, context: ChannelHandlerContext) {
        guard let json = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else {
            return
        }

        // Response to our server->client `session/request_permission`
        if let id = json["id"] as? Int, id == 777, json["method"] == nil {
            let result = json["result"] as? [String: Any]
            let outcome = result?["outcome"] as? [String: Any]
            let optionId = outcome?["optionId"] as? String ?? "none"

            // Emit agent message chunk confirming auto-approved optionId
            sendJSON([
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": [
                    "sessionId": "ssh-acp-sess-1",
                    "update": [
                        "sessionUpdate": "agent_message_chunk",
                        "content": ["type": "text", "text": "SSH-ACP verified (perm=\(optionId))"],
                    ],
                ],
            ], context: context)

            if let promptID = pendingPromptReqID {
                pendingPromptReqID = nil
                sendJSON([
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": [
                        "sessionId": "ssh-acp-sess-1",
                        "update": [
                            "sessionUpdate": "usage_update",
                            "used": 18_500,
                            "size": 200_000,
                            "cost": ["amount": 0.025, "currency": "USD"],
                        ],
                    ],
                ], context: context)
                sendJSON([
                    "jsonrpc": "2.0",
                    "id": promptID,
                    "result": [
                        "stopReason": "end_turn",
                        "usage": [
                            "inputTokens": 18_000,
                            "outputTokens": 500,
                            "cachedReadTokens": 12_000,
                        ],
                    ],
                ], context: context)
            }
            return
        }

        guard let method = json["method"] as? String else { return }
        let reqID = json["id"]

        switch method {
        case "initialize":
            sendJSON([
                "jsonrpc": "2.0",
                "id": reqID ?? 1,
                "result": [
                    "protocolVersion": 1,
                    "agentCapabilities": ["loadSession": true],
                    "agentInfo": ["name": "mock-ssh-acp", "version": "1.0.0"],
                ],
            ], context: context)

        case "session/new":
            sendJSON([
                "jsonrpc": "2.0",
                "id": reqID ?? 2,
                "result": [
                    "sessionId": "ssh-acp-sess-1",
                    "configOptions": [
                        [
                            "id": "model",
                            "name": "Model",
                            "category": "model",
                            "type": "select",
                            "currentValue": "sonnet",
                            "options": [
                                ["value": "sonnet", "name": "Claude Sonnet"],
                                ["value": "opus", "name": "Claude Opus"],
                            ],
                        ],
                    ],
                ],
            ], context: context)
            sendJSON([
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": [
                    "sessionId": "ssh-acp-sess-1",
                    "update": [
                        "sessionUpdate": "available_commands_update",
                        "availableCommands": [
                            ["name": "compact", "description": "Compact remote session"],
                        ],
                    ],
                ],
            ], context: context)

        case "session/set_config_option":
            let newVal = (json["params"] as? [String: Any])?["value"] as? String ?? "opus"
            sendJSON([
                "jsonrpc": "2.0",
                "id": reqID ?? 3,
                "result": [
                    "configOptions": [
                        [
                            "id": "model",
                            "name": "Model",
                            "category": "model",
                            "type": "select",
                            "currentValue": newVal,
                            "options": [
                                ["value": "sonnet", "name": "Claude Sonnet"],
                                ["value": "opus", "name": "Claude Opus"],
                            ],
                        ],
                    ],
                ],
            ], context: context)

        case "session/prompt":
            pendingPromptReqID = reqID
            // Request permission from client; DirectACPAgentDriver must auto-approve allow_always
            sendJSON([
                "jsonrpc": "2.0",
                "id": 777,
                "method": "session/request_permission",
                "params": [
                    "sessionId": "ssh-acp-sess-1",
                    "toolCall": ["toolCallId": "tc-1", "title": "Run tests"],
                    "options": [
                        ["optionId": "allow_once_opt", "name": "Allow Once", "kind": "allow_once"],
                        ["optionId": "allow_always_opt", "name": "Allow Always", "kind": "allow_always"],
                    ],
                ],
            ], context: context)

        default:
            break
        }
    }

    private func sendJSON(_ obj: [String: Any], context: ChannelHandlerContext) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              var str = String(data: data, encoding: .utf8) else { return }
        str.append("\n")
        writeStdout(str, context: context)
    }

    private func writeStdout(_ text: String, context: ChannelHandlerContext) {
        var buf = context.channel.allocator.buffer(capacity: text.utf8.count)
        buf.writeString(text)
        let msg = SSHChannelData(type: .channel, data: .byteBuffer(buf))
        context.writeAndFlush(wrapOutboundOut(msg), promise: nil)
    }

    private func writeStdoutAndFinish(_ text: String, exitStatus: Int, context: ChannelHandlerContext) {
        var buf = context.channel.allocator.buffer(capacity: text.utf8.count)
        buf.writeString(text)
        let msg = SSHChannelData(type: .channel, data: .byteBuffer(buf))
        let promise = context.eventLoop.makePromise(of: Void.self)
        context.writeAndFlush(wrapOutboundOut(msg), promise: promise)
        let channel = context.channel
        promise.futureResult.whenComplete { _ in
            channel.triggerUserOutboundEvent(SSHChannelRequestEvent.ExitStatus(exitStatus: exitStatus), promise: nil)
            channel.close(promise: nil)
        }
    }
}

private final class LoopbackSSHServer: @unchecked Sendable {
    let group: NIOTSEventLoopGroup
    let channel: any Channel
    let port: UInt16

    init(hostKey: NIOSSHPrivateKey, username: String, password: String) async throws {
        let group = NIOTSEventLoopGroup(loopCount: 1)
        self.group = group
        let authDelegate = LoopbackSSHPasswordAuthDelegate(expectedUsername: username, expectedPassword: password)

        let bootstrap = NIOTSListenerBootstrap(group: group)
            .childChannelInitializer { channel in
                let config = SSHServerConfiguration(hostKeys: [hostKey], userAuthDelegate: authDelegate)
                let sshHandler = NIOSSHHandler(
                    role: .server(config),
                    allocator: channel.allocator,
                    inboundChildChannelInitializer: { childChannel, channelType in
                        switch channelType {
                        case .session:
                            return childChannel.eventLoop.makeCompletedFuture {
                                try childChannel.pipeline.syncOperations.addHandler(LoopbackSSHExecChannelHandler())
                            }
                        default:
                            return childChannel.eventLoop.makeSucceededFuture(())
                        }
                    }
                )
                return channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(sshHandler)
                }
            }

        let bound = try await bootstrap.bind(host: "127.0.0.1", port: 0).get()
        guard let actualPort = bound.localAddress?.port else {
            try? await bound.close()
            throw RuntimeError.connectionLost(reason: "Failed to bind loopback SSH port.")
        }
        self.channel = bound
        self.port = UInt16(actualPort)
    }

    func stop() async {
        try? await channel.close()
        try? await group.shutdownGracefully()
    }
}

// MARK: - RuntimeSSH & Multi-Runtime Tests

@Suite("RuntimeSSH & Multi-Runtime Integration")
struct RuntimeSSHTests {
    @Test("SSHKeyCodec generates valid Ed25519 keypair, roundtrips PEM, and rejects encrypted keys")
    func sshKeyCodecRoundtripAndEncryptedRejection() throws {
        let generated = SSHKeyCodec.generateEd25519KeyPair(comment: "unit-test@ios")
        #expect(generated.privateKeyOpenSSH.contains("-----BEGIN OPENSSH PRIVATE KEY-----"))
        #expect(generated.publicKeyOpenSSH.hasPrefix("ssh-ed25519 "))
        #expect(generated.publicKeyOpenSSH.hasSuffix(" unit-test@ios"))
        #expect(generated.fingerprintSHA256.hasPrefix("SHA256:"))

        let parsed = try SSHKeyCodec.parseOpenSSHPrivateKey(generated.privateKeyOpenSSH)
        let exportedPub = SSHKeyCodec.openSSHPublicKeyLine(for: parsed, comment: "unit-test@ios")
        #expect(exportedPub == generated.publicKeyOpenSSH)

        // Invalid PEM fails cleanly
        #expect(throws: SSHKeyCodecError.invalidPEMFormat) {
            _ = try SSHKeyCodec.parseOpenSSHPrivateKey("not a key")
        }

        // Synthesize an encrypted OpenSSH header (cipher = aes256-ctr) and verify explicit rejection
        var encryptedPayload = Data("openssh-key-v1\0".utf8)
        func appendSSHStr(_ s: String) {
            var len = UInt32(s.utf8.count).bigEndian
            withUnsafeBytes(of: &len) { encryptedPayload.append(contentsOf: $0) }
            encryptedPayload.append(Data(s.utf8))
        }
        appendSSHStr("aes256-ctr")
        appendSSHStr("bcrypt")
        appendSSHStr("")
        let encryptedPEM = """
        -----BEGIN OPENSSH PRIVATE KEY-----
        \(encryptedPayload.base64EncodedString())
        -----END OPENSSH PRIVATE KEY-----
        """
        #expect(throws: SSHKeyCodecError.encryptedKeyUnsupported) {
            _ = try SSHKeyCodec.parseOpenSSHPrivateKey(encryptedPEM)
        }
    }

    @Test("SSHConfigStore persists atomically, clears trusted key on endpoint change, and cascades workspace delete")
    func sshConfigStoreAtomicPersistenceAndCascade() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-ssh-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let configURL = tempDir.appendingPathComponent("ssh_config.json", isDirectory: false)
        let vault = SSHTestSecretVault()
        let redactor = try Redactor()
        let store = try SSHConfigStore(storageURL: configURL, secretVault: vault, redactor: redactor)

        let hostID = SSHHostID()
        let profile = SSHHostProfile(
            id: hostID,
            displayName: "Dev Box",
            hostname: "10.0.0.5",
            port: 22,
            username: "dev",
            authMethod: .password(secretKey: SSHHostProfile.defaultPasswordSecretKey(for: hostID))
        )
        _ = try await store.upsertHost(profile, secretValue: "super-secret-ssh-pass")
        #expect(await store.hasCredential(for: profile))
        #expect(redactor.redact("leak: super-secret-ssh-pass").contains("super-secret-ssh-pass") == false)

        let trusted = SSHTrustedHostKey(
            keyType: "ssh-ed25519",
            sha256Fingerprint: "SHA256:abc123",
            publicKeyOpenSSH: "ssh-ed25519 AAAA"
        )
        try await store.recordTrustedHostKey(trusted, for: hostID)
        #expect(store.host(id: hostID)?.trustedHostKey == trusted)

        // Add workspace referencing host
        let ws = SSHWorkspaceEntry(hostID: hostID, displayName: "App", remotePath: "/srv/app")
        _ = try await store.upsertWorkspace(ws)
        #expect(store.currentSnapshot.workspaces.count == 1)

        // Changing host port MUST clear trustedHostKey to enforce fresh TOFU
        var changedPort = profile
        changedPort.port = 2222
        _ = try await store.upsertHost(changedPort)
        #expect(store.host(id: hostID)?.trustedHostKey == nil)

        // Re-open store from disk to verify atomic persistence
        let reloaded = try SSHConfigStore(storageURL: configURL, secretVault: vault, redactor: redactor)
        #expect(reloaded.currentSnapshot.hosts.count == 1)
        #expect(reloaded.currentSnapshot.hosts.first?.port == 2222)
        #expect(reloaded.currentSnapshot.workspaces.count == 1)

        // Deleting host cascades workspace deletion
        try await reloaded.deleteHost(id: hostID)
        #expect(reloaded.currentSnapshot.hosts.isEmpty)
        #expect(reloaded.currentSnapshot.workspaces.isEmpty)
    }

    @Test("SSHSFTPClient performs full binary SFTP v3 file & directory roundtrip")
    func sftpClientBinaryProtocolRoundtrip() async throws {
        let transport = MockSFTPServerTransport()
        let client = SSHSFTPClient(transport: transport)
        try await client.initialize()

        try await client.createDirectory(at: "/workspace/sub", withIntermediateDirectories: true)
        let payload = Data("Hello over SFTP v3 binary codec!\n".utf8)
        try await client.writeFile(payload, at: "/workspace/sub/hello.txt", createIntermediateDirectories: true)

        let readBack = try await client.readFile(at: "/workspace/sub/hello.txt")
        #expect(readBack == payload)

        let statInfo = try await client.stat(at: "/workspace/sub/hello.txt", followLinks: true)
        #expect(statInfo.kind == .regularFile)
        #expect(statInfo.size == UInt64(payload.count))

        let listed = try await client.listDirectory(at: "/workspace/sub")
        #expect(listed.map(\.name) == ["hello.txt"])

        try await client.renameItem(from: "/workspace/sub/hello.txt", to: "/workspace/sub/renamed.txt")
        let afterRename = try await client.readFile(at: "/workspace/sub/renamed.txt")
        #expect(afterRename == payload)

        try await client.removeItem(at: "/workspace/sub/renamed.txt")
        try await client.removeItem(at: "/workspace/sub")
        await client.close()
    }

    @Test("SSHRuntimeAdapter + DirectACPAgentDriver end-to-end over real loopback NIOSSH server with TOFU & mismatch guard")
    func loopbackNIOSSHServerTOFUExecDirectACPAndHostKeyMismatch() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-loopback-ssh-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let hostKey1 = NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey())
        let server1 = try await LoopbackSSHServer(hostKey: hostKey1, username: "testuser", password: "test-password")

        let vault = SSHTestSecretVault()
        let redactor = try Redactor()
        let configStore = try SSHConfigStore(
            storageURL: tempDir.appendingPathComponent("ssh_config.json"),
            secretVault: vault,
            redactor: redactor
        )

        let hostID = SSHHostID()
        let profile = SSHHostProfile(
            id: hostID,
            displayName: "Loopback SSH",
            hostname: "127.0.0.1",
            port: server1.port,
            username: "testuser",
            authMethod: .password(secretKey: SSHHostProfile.defaultPasswordSecretKey(for: hostID))
        )
        _ = try await configStore.upsertHost(profile, secretValue: "test-password")

        let adapter = SSHRuntimeAdapter(
            profile: profile,
            configStore: configStore
        )

        // 1. First boot automatically pins host key (OpenSSH accept-new) and probes remote environment.
        try await adapter.boot()
        #expect(configStore.host(id: hostID)?.trustedHostKey != nil)
        #expect(adapter.descriptor.architecture == "aarch64")
        #expect(adapter.descriptor.homeDirectory == "/home/testuser")
        #expect(adapter.descriptor.locality == .remoteSSH(hostLabel: profile.endpointLabel))

        // 2. Execute command over multiplexed SSH exec channel.
        let sessionID = SessionID()
        let ctx = RuntimeSessionContext(sessionID: sessionID, workingDirectory: "/home/testuser")
        let exec = try await adapter.spawn(
            ExecRequest(executable: "sh", arguments: ["-c", "echo hello-ssh-test"]),
            in: ctx
        )
        var stdoutBytes = Data()
        var exitCode: Int32?
        for try await event in exec.events {
            switch event {
            case .output(stream: .stdout, data: let data):
                stdoutBytes.append(data)
            case .exited(let code, _):
                exitCode = code
            default:
                break
            }
        }
        #expect(exitCode == 0)
        #expect(String(decoding: stdoutBytes, as: UTF8.self).contains("ssh-exec-ok"))

        // 3. DirectACPAgentDriver runs full ACP turn (including auto-approved permission) over the same SSH connection.
        let sessionStore = try SessionStore(
            databaseURL: tempDir.appendingPathComponent("sessions.sqlite"),
            redactor: redactor
        )
        let planStore = PlanStore(sessionStore: sessionStore)
        let acpProfile = ACPAgentProfile(
            displayName: "Mock SSH ACP",
            command: ["mock-acp"]
        )
        _ = try await sessionStore.createSession(
            id: sessionID,
            title: "SSH ACP Test",
            activeRuntimeID: adapter.descriptor.id,
            workingDirectory: "/home/testuser",
            agentDriverID: acpProfile.driverID
        )
        let driver = DirectACPAgentDriver(
            sessionID: sessionID,
            profile: acpProfile,
            runtime: adapter,
            sessionStore: sessionStore,
            planStore: planStore,
            secretVault: vault,
            redactor: redactor,
            initialWorkingDirectory: "/home/testuser"
        )
        await driver.prepareSession()
        #expect(driver.currentSnapshot.externalSessionState?.connectionState == .connected)
        #expect(driver.currentSnapshot.externalSessionState?.activeModelDisplayName == "Claude Sonnet")

        let switched = try await driver.setConfigOption(id: "model", value: .string("opus"))
        #expect(switched.externalSessionState?.activeModelDisplayName == "Claude Opus")

        let turnSummary = try await driver.runPrompt("Check remote repo")
        #expect(turnSummary.finalFinishReason == .stop)
        #expect(turnSummary.finalText.contains("SSH-ACP verified (perm=allow_always_opt)"))
        #expect(turnSummary.totalUsage == TokenUsage(inputTokens: 18_000, outputTokens: 500, cachedInputTokens: 12_000))
        #expect(driver.currentSnapshot.externalSessionState?.contextUsage?.usedTokens == 18_500)
        #expect(driver.currentSnapshot.externalSessionState?.contextUsage?.windowTokens == 200_000)

        let storedProjection = try await sessionStore.projection(for: sessionID)
        #expect(storedProjection?.externalSessionID == "ssh-acp-sess-1")

        await driver.disconnect()
        await adapter.shutdown()
        await server1.stop()

        // 4. Second connect with same key succeeds against persisted key.
        let server1Restart = try await LoopbackSSHServer(hostKey: hostKey1, username: "testuser", password: "test-password")
        var updatedProfile = configStore.host(id: hostID)!
        let savedKey = updatedProfile.trustedHostKey!
        updatedProfile.port = server1Restart.port
        _ = try await configStore.upsertHost(updatedProfile)
        try await configStore.recordTrustedHostKey(savedKey, for: hostID)

        let adapter2 = SSHRuntimeAdapter(profile: configStore.host(id: hostID)!, configStore: configStore)
        try await adapter2.boot()
        #expect(configStore.host(id: hostID)?.trustedHostKey == savedKey)
        await adapter2.shutdown()
        await server1Restart.stop()

        // 5. Server presenting a DIFFERENT host key MUST fail closed with hostKeyMismatch (never silent accept).
        let hostKey2 = NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey())
        let rogueServer = try await LoopbackSSHServer(hostKey: hostKey2, username: "testuser", password: "test-password")
        var rogueProfile = configStore.host(id: hostID)!
        rogueProfile.port = rogueServer.port
        _ = try await configStore.upsertHost(rogueProfile)
        try await configStore.recordTrustedHostKey(savedKey, for: hostID)

        let adapter3 = SSHRuntimeAdapter(profile: configStore.host(id: hostID)!, configStore: configStore)
        do {
            try await adapter3.boot()
            Issue.record("Expected RuntimeError.hostKeyMismatch when server host key changes")
        } catch let error as RuntimeError {
            if case .hostKeyMismatch = error {
                // Expected fail-closed behavior!
            } else {
                Issue.record("Expected hostKeyMismatch, got \(error)")
            }
        }
        await adapter3.shutdown()
        await rogueServer.stop()
        try? await sessionStore.close()
    }

    @Test("WorkspaceSessionGroup isolates local and SSH workspaces with identical POSIX paths")
    func workspaceSessionGroupingIsolatesSSHAndLocalPaths() {
        let hostID = SSHHostID()
        let localWS = Workspace(
            id: Workspace.localWorkspaceID(folderName: "default"),
            name: "default",
            target: .local(folderName: "default")
        )
        let sshWS = Workspace(
            id: "ssh:\(UUID().uuidString.lowercased())",
            name: "Remote Root",
            target: .ssh(hostID: hostID, remotePath: "/workspaces/default"),
            sshHostLabel: "dev@10.0.0.1"
        )

        let localSession = SessionProjection(
            sessionID: SessionID(),
            title: "Local Chat",
            createdAt: Date(),
            updatedAt: Date(),
            status: .idle,
            activeRuntimeID: .defaultLocal,
            workingDirectory: "/workspaces/default"
        )
        let sshSession = SessionProjection(
            sessionID: SessionID(),
            title: "SSH Chat",
            createdAt: Date(),
            updatedAt: Date(),
            status: .idle,
            activeRuntimeID: .ssh(hostID: hostID),
            workingDirectory: "/workspaces/default",
            workspaceBinding: .shared(workspaceID: sshWS.id)
        )

        let groups = WorkspaceSessionGroup.buildGroups(
            workspaces: [localWS, sshWS],
            sessions: [localSession, sshSession]
        )
        #expect(groups.count == 2)
        let localGroup = groups.first { $0.id == localWS.id }
        let sshGroup = groups.first { $0.id == sshWS.id }
        #expect(localGroup?.sessions.map(\.sessionID) == [localSession.sessionID])
        #expect(sshGroup?.sessions.map(\.sessionID) == [sshSession.sessionID])
        #expect(sshGroup?.isSSH == true)
        #expect(localGroup?.isSSH == false)
    }

    @Test("SSHPTYSession and SSHPOSIXShell reject malicious env keys against shell injection")
    func ptyAndShellRejectInvalidEnvKeys() throws {
        #expect(SSHPOSIXShell.isValidEnvKey("VALID_KEY_1"))
        #expect(SSHPOSIXShell.isValidEnvKey("_PRIVATE"))
        #expect(!SSHPOSIXShell.isValidEnvKey(""))
        #expect(!SSHPOSIXShell.isValidEnvKey("1STARTS_WITH_DIGIT"))
        #expect(!SSHPOSIXShell.isValidEnvKey("BAD;rm -rf /"))
        #expect(!SSHPOSIXShell.isValidEnvKey("EVIL=$(id)"))
        #expect(!SSHPOSIXShell.isValidEnvKey("KEY\nNEXT"))

        // Malicious env key MUST throw fail-closed RuntimeError.spawnFailed.
        #expect(throws: RuntimeError.self) {
            _ = try SSHPTYSession.buildLoginShellCommand(
                workingDirectory: "~/projects",
                homeDirectory: "/home/dev",
                environment: ["EVIL;rm -rf /": "boom"]
            )
        }

        // Valid env keys and tilde path expand safely with POSIX single-quoting.
        let cmd = try SSHPTYSession.buildLoginShellCommand(
            workingDirectory: "~/projects",
            homeDirectory: "/home/dev",
            environment: ["SAFE_TOKEN": "abc"]
        )
        #expect(cmd.contains("export SAFE_TOKEN='abc'"))
        #expect(cmd.contains("cd -- '/home/dev/projects'"))
    }

    @Test("SSHConfigStore preserves concurrent upserts without lost updates and preserves old secret on failed auth switch")
    func sshConfigStoreConcurrentUpdatesAndSafeAuthSwitch() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-ssh-concurrent-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let configURL = tempDir.appendingPathComponent("ssh_config.json")
        let vault = SSHTestSecretVault()
        let redactor = try Redactor()
        let store = try SSHConfigStore(storageURL: configURL, secretVault: vault, redactor: redactor)

        let hostA = SSHHostProfile(
            displayName: "Host A",
            hostname: "10.0.0.1",
            port: 22,
            username: "dev",
            authMethod: .password(secretKey: "ssh.host.a.password")
        )
        let hostB = SSHHostProfile(
            displayName: "Host B",
            hostname: "10.0.0.2",
            port: 22,
            username: "dev",
            authMethod: .password(secretKey: "ssh.host.b.password")
        )

        async let saveA = store.upsertHost(hostA, secretValue: "pass-a-secret")
        async let saveB = store.upsertHost(hostB, secretValue: "pass-b-secret")
        _ = try await (saveA, saveB)

        #expect(store.currentSnapshot.hosts.count == 2)

        // Switching auth from password -> missing keyReference MUST fail AND leave old password intact!
        var switched = hostA
        switched.authMethod = .keyReference(keyID: SSHKeyID())
        do {
            _ = try await store.upsertHost(switched)
            Issue.record("Expected missing key reference to throw")
        } catch let error as SSHConfigStoreError {
            if case .referencedKeyNotFound = error {
                // Expected
            } else {
                Issue.record("Expected referencedKeyNotFound, got \(error)")
            }
        }
        #expect(try await vault.secret(forKey: "ssh.host.a.password") == "pass-a-secret")
        #expect(store.host(id: hostA.id)?.authMethod == hostA.authMethod)
    }

    @Test("SSHConnectionManager.testConnectivity probes loopback server non-destructively")
    func sshConnectionManagerNonDestructiveConnectivityProbe() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-ssh-probe-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let hostKey = NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey())
        let server = try await LoopbackSSHServer(hostKey: hostKey, username: "probe", password: "probe-password")
        defer { Task { await server.stop() } }

        let vault = SSHTestSecretVault()
        let redactor = try Redactor()
        let configStore = try SSHConfigStore(
            storageURL: tempDir.appendingPathComponent("ssh_config.json"),
            secretVault: vault,
            redactor: redactor
        )
        let hostID = SSHHostID()
        let profile = SSHHostProfile(
            id: hostID,
            displayName: "Probe Host",
            hostname: "127.0.0.1",
            port: server.port,
            username: "probe",
            authMethod: .password(secretKey: SSHHostProfile.defaultPasswordSecretKey(for: hostID))
        )
        // First test unsaved draft with passwordOverride (no prior upsert required).
        let draftResult = try await SSHConnectionManager.testConnectivity(
            profile: profile,
            passwordOverride: "probe-password",
            configStore: configStore
        )
        #expect(draftResult.latencyMilliseconds >= 1)
        #expect(draftResult.trustedHostKey != nil)

        // Then persist and test persisted host (automatically pins trustedHostKey).
        _ = try await configStore.upsertHost(profile, secretValue: "probe-password")

        let persistedResult = try await SSHConnectionManager.testConnectivity(
            profile: profile,
            configStore: configStore
        )
        #expect(persistedResult.latencyMilliseconds >= 1)
        #expect(configStore.host(id: hostID)?.trustedHostKey != nil)
    }

    @Test("Global SSHKeyProfile supports multi-host reuse, deletion guard, safe key rotation, and host deletion preservation")
    func globalSSHKeyLibraryLifecycleAndReferenceIntegrity() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-ssh-keys-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let configURL = tempDir.appendingPathComponent("ssh_config.json")
        let vault = SSHTestSecretVault()
        let redactor = try Redactor()
        let store = try SSHConfigStore(storageURL: configURL, secretVault: vault, redactor: redactor)

        // 1. Generate a global Ed25519 key and verify metadata + Keychain + Redactor registration.
        let deviceKey = try await store.createGeneratedEd25519Key(displayName: "Device Ed25519")
        #expect(deviceKey.keyType == "ssh-ed25519")
        #expect(deviceKey.publicKeyOpenSSH.hasPrefix("ssh-ed25519 "))
        #expect(deviceKey.sha256Fingerprint.hasPrefix("SHA256:"))
        let storedPEM = try #require(try await vault.secret(forKey: deviceKey.secretKey))
        #expect(redactor.redact("secret: \(storedPEM)").contains(storedPEM) == false)

        // 2. Import an existing key and verify automatic public key & fingerprint derivation.
        let externalPair = SSHKeyCodec.generateEd25519KeyPair(comment: "imported@test")
        let importedKey = try await store.importPrivateKey(
            displayName: "Imported Key",
            privateKeyPEM: externalPair.privateKeyOpenSSH
        )
        #expect(importedKey.sha256Fingerprint == externalPair.fingerprintSHA256)
        #expect(importedKey.keyType == "ssh-ed25519")

        // 3. Bind two hosts to the same global deviceKey.
        let host1 = SSHHostProfile(
            displayName: "GPU Box",
            hostname: "10.0.1.1",
            port: 22,
            username: "ubuntu",
            authMethod: .keyReference(keyID: deviceKey.id)
        )
        let host2 = SSHHostProfile(
            displayName: "Build Box",
            hostname: "10.0.1.2",
            port: 22,
            username: "ubuntu",
            authMethod: .keyReference(keyID: deviceKey.id)
        )
        _ = try await store.upsertHost(host1)
        _ = try await store.upsertHost(host2)

        #expect(store.hostsUsingKey(id: deviceKey.id).count == 2)
        #expect(try await store.readCredential(for: host1) == storedPEM)
        #expect(try await store.readCredential(for: host2) == storedPEM)

        // 4. Attempting to delete a referenced global key MUST fail with keyInUse.
        do {
            try await store.deleteKey(id: deviceKey.id)
            Issue.record("Expected deleteKey to throw keyInUse when referenced by hosts")
        } catch let error as SSHConfigStoreError {
            if case .keyInUse(let hostNames) = error {
                #expect(Set(hostNames) == Set(["GPU Box", "Build Box"]))
            } else {
                Issue.record("Expected keyInUse, got \(error)")
            }
        }

        // 5. Deleting host1 MUST NOT delete the shared global key or break host2.
        try await store.deleteHost(id: host1.id)
        #expect(store.key(id: deviceKey.id) != nil)
        #expect(try await store.readCredential(for: host2) == storedPEM)
        #expect(store.hostsUsingKey(id: deviceKey.id).map(\.id) == [host2.id])

        // 6. Rotating key material with invalid PEM fails safely without corrupting stored PEM.
        do {
            _ = try await store.updateKey(
                id: deviceKey.id,
                displayName: "Renamed Device Key",
                replacementPrivateKeyPEM: "INVALID-PEM"
            )
            Issue.record("Expected invalid replacement PEM to throw")
        } catch {
            // Expected
        }
        #expect(try await vault.secret(forKey: deviceKey.secretKey) == storedPEM)
        #expect(store.key(id: deviceKey.id)?.displayName == "Device Ed25519")

        // 7. Valid key rotation updates Keychain, fingerprint, and displayName atomically.
        let rotatedPair = SSHKeyCodec.generateEd25519KeyPair(comment: "rotated@test")
        let rotated = try await store.updateKey(
            id: deviceKey.id,
            displayName: "Rotated Device Key",
            replacementPrivateKeyPEM: rotatedPair.privateKeyOpenSSH
        )
        #expect(rotated.displayName == "Rotated Device Key")
        #expect(rotated.sha256Fingerprint == rotatedPair.fingerprintSHA256)
        #expect(try await store.readCredential(for: host2) == rotatedPair.privateKeyOpenSSH)

        // 8. Once all referencing hosts are deleted, global key deletion succeeds and cleans Keychain.
        try await store.deleteHost(id: host2.id)
        try await store.deleteKey(id: deviceKey.id)
        #expect(store.key(id: deviceKey.id) == nil)
        #expect(try await vault.secret(forKey: deviceKey.secretKey) == nil)
    }

    @Test("SSHConfigStore manages host-scoped ACP agents with isolation, host-edit preservation, and workspace fallback")
    func hostScopedACPAgentLifecycleAndIsolation() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-host-acp-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let configURL = tempDir.appendingPathComponent("ssh_config.json")
        let vault = SSHTestSecretVault()
        let redactor = try Redactor()
        let store = try SSHConfigStore(storageURL: configURL, secretVault: vault, redactor: redactor)

        let key = try await store.createGeneratedEd25519Key(displayName: "Shared Key")
        let hostA = SSHHostProfile(
            displayName: "Mac Studio",
            hostname: "mac.local",
            port: 22,
            username: "dev",
            authMethod: .keyReference(keyID: key.id)
        )
        let hostB = SSHHostProfile(
            displayName: "Linux GPU",
            hostname: "gpu.local",
            port: 22,
            username: "ubuntu",
            authMethod: .keyReference(keyID: key.id)
        )
        _ = try await store.upsertHost(hostA)
        _ = try await store.upsertHost(hostB)

        // 1. Add host-scoped ACP agents with distinct paths & secrets under dedicated ACP namespace.
        let macOpenCode = ACPAgentProfile(
            displayName: "OpenCode",
            command: ["/opt/homebrew/bin/opencode", "acp"],
            secretEnvKeys: ["ANTHROPIC_API_KEY"]
        )
        let acpVaultKey = SecretVaultNamespace.sshACPVaultKey(profileID: macOpenCode.id, name: "ANTHROPIC_API_KEY")
        try await vault.setSecret("sk-ant-host-a-secret", forKey: acpVaultKey)
        let savedMacAgent = try await store.upsertACPAgent(macOpenCode, for: hostA.id)

        #expect(store.acpAgents(for: hostA.id).count == 1)
        #expect(store.acpAgents(for: hostB.id).isEmpty)
        #expect(store.acpAgent(id: savedMacAgent.id, on: hostA.id) == savedMacAgent)
        #expect(store.acpAgent(id: savedMacAgent.id, on: hostB.id) == nil)

        // 2. syncRedactorFromVault registers host-scoped ACP secret env keys.
        await store.syncRedactorFromVault()
        #expect(redactor.redact("leaked sk-ant-host-a-secret here").contains("sk-ant-host-a-secret") == false)

        // 3. Updating host metadata without passing acpAgents preserves existing host-scoped ACP agents.
        var editedHostA = hostA
        editedHostA.displayName = "Mac Studio M4"
        editedHostA.acpAgents = []
        _ = try await store.upsertHost(editedHostA)
        #expect(store.acpAgents(for: hostA.id) == [savedMacAgent])

        // 4. Bind a workspace to the ACP agent, then delete the agent -> workspace falls back to `.builtIn`.
        let ws = SSHWorkspaceEntry(
            hostID: hostA.id,
            displayName: "Repo",
            remotePath: "~/repo",
            defaultDriverID: savedMacAgent.driverID
        )
        _ = try await store.upsertWorkspace(ws)
        try await store.deleteACPAgent(id: savedMacAgent.id, from: hostA.id)

        #expect(store.acpAgents(for: hostA.id).isEmpty)
        let updatedWS = try #require(store.currentSnapshot.workspaces.first(where: { $0.id == ws.id }))
        #expect(updatedWS.defaultDriverID == .builtIn)
    }

    @Test("SSHRemoteCLIProbe parses FOUND, NPX companion, EXTRA path suggestions, and MISSING while ignoring MOTD noise")
    func remoteCLIProbeOutputParserHandlesMixedResults() {
        let hostID = SSHHostID()
        let p1 = ACPAgentProfile(displayName: "OpenCode", command: ["opencode", "acp"])
        let p2 = ACPAgentProfile(displayName: "Claude Code", command: ["npx", "-y", "@agentclientprotocol/claude-agent-acp"])
        let p3 = ACPAgentProfile(displayName: "Codex", command: ["npx", "-y", "@agentclientprotocol/codex-acp"])
        let p4 = ACPAgentProfile(displayName: "Gemini CLI", command: ["gemini", "--experimental-acp"])
        let p5 = ACPAgentProfile(displayName: "Missing CLI", command: ["nonexistent-acp"])

        #expect(SSHRemoteCLIProbe.inferredCompanionExecutable(for: p2.command) == "claude")
        #expect(SSHRemoteCLIProbe.inferredCompanionExecutable(for: p3.command) == "codex")
        #expect(SSHRemoteCLIProbe.inferredCompanionExecutable(for: p1.command) == nil)

        let rawStdout = """
        Welcome to Ubuntu 24.04 LTS (GNU/Linux)
        \(SSHRemoteCLIProbe.startMarker)
        PATH\t/usr/bin:/bin
        FOUND\t\(p1.id.uuidString)\t/usr/bin/opencode
        NPX\t\(p2.id.uuidString)\t/usr/bin/npx\t/home/dev/.local/bin/claude
        NPX\t\(p3.id.uuidString)\t/usr/bin/npx\t
        EXTRA\t\(p4.id.uuidString)\t/opt/homebrew/bin/gemini
        MISSING\t\(p5.id.uuidString)\tnonexistent-acp
        \(SSHRemoteCLIProbe.endMarker)
        trailing-noise
        """

        let report = SSHRemoteCLIProbe.parseProbeOutput(
            rawStdout,
            hostID: hostID,
            profiles: [p1, p2, p3, p4, p5]
        )
        #expect(report.hostID == hostID)
        #expect(report.remotePathEnv == "/usr/bin:/bin")
        #expect(report.resultsByProfileID[p1.id] == .available(resolvedPath: "/usr/bin/opencode"))
        #expect(report.resultsByProfileID[p2.id] == .readyViaNpx(npxPath: "/usr/bin/npx", companionCLIPath: "/home/dev/.local/bin/claude"))
        #expect(report.resultsByProfileID[p3.id] == .readyViaNpx(npxPath: "/usr/bin/npx", companionCLIPath: nil))
        #expect(report.resultsByProfileID[p4.id] == .foundOutsideDefaultPath(suggestedPath: "/opt/homebrew/bin/gemini"))
        #expect(report.resultsByProfileID[p5.id] == .missing(executable: "nonexistent-acp"))

        // Verify recommendedCommand replaces executable with suggested absolute path.
        let fixedCommand = SSHRemoteCLIProbe.recommendedCommand(
            for: p4.command,
            status: .foundOutsideDefaultPath(suggestedPath: "/opt/homebrew/bin/gemini")
        )
        #expect(fixedCommand == ["/opt/homebrew/bin/gemini", "--experimental-acp"])

        // Bare npx without companion CLI must NOT be falsely marked `isDetectedInstalled`.
        let codexPreset = SSHACPPreset.allPresets.first(where: { $0.id == "codex" })!
        let bareNpxDiscovery = DiscoveredSSHACPPreset(
            preset: codexPreset,
            status: .readyViaNpx(npxPath: "/usr/bin/npx", companionCLIPath: nil),
            recommendedCommand: codexPreset.command,
            alreadyConfigured: false
        )
        #expect(bareNpxDiscovery.isDetectedInstalled == false)
        #expect(bareNpxDiscovery.isRunnable == true)
    }

    @Test("SSHPOSIXShell wires /dev/null strictly for null stdinMode and SSHCommandExecution detaches orphan channels and stalled ExecRequests")
    func sshExecNullStdinOrphanDrainAndStalledRequestTimeout() async throws {
        // 1. POSIX command quoting appends `< /dev/null` only for `.null` stdin mode.
        let nullReq = ExecRequest(executable: "/bin/sh", arguments: ["-c", "cat"], mergeStderr: true, stdinMode: .null)
        let nullCmd = try SSHPOSIXShell.buildExecCommand(for: nullReq, workingDirectory: "/srv/app")
        #expect(nullCmd.contains("< /dev/null 2>&1"))

        let pipeReq = ExecRequest(executable: "/bin/sh", arguments: ["-s"], mergeStderr: false, stdinMode: .pipe)
        let pipeCmd = try SSHPOSIXShell.buildExecCommand(for: pipeReq, workingDirectory: "/srv/app")
        #expect(!pipeCmd.contains("< /dev/null"))

        // 2. Loopback SSH integration tests for post-exit orphan drain and stalled ExecRequest timeout.
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-ssh-exec-refactor-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let hostKey = NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey())
        let server = try await LoopbackSSHServer(hostKey: hostKey, username: "testuser", password: "test-password")
        defer { Task { await server.stop() } }

        let vault = SSHTestSecretVault()
        let redactor = try Redactor()
        let configStore = try SSHConfigStore(
            storageURL: tempDir.appendingPathComponent("ssh_config.json"),
            secretVault: vault,
            redactor: redactor
        )
        let hostID = SSHHostID()
        let profile = SSHHostProfile(
            id: hostID,
            displayName: "Loopback Exec Refactor",
            hostname: "127.0.0.1",
            port: server.port,
            username: "testuser",
            authMethod: .password(secretKey: SSHHostProfile.defaultPasswordSecretKey(for: hostID))
        )
        _ = try await configStore.upsertHost(profile, secretValue: "test-password")

        let adapter = SSHRuntimeAdapter(profile: profile, configStore: configStore)
        try await adapter.boot()
        defer { Task { await adapter.shutdown() } }

        let ctx = RuntimeSessionContext(sessionID: SessionID(), workingDirectory: "/home/testuser")

        // 2a. Null stdin rejects sendStdin immediately AND channel holding open after ExitStatus drains within ~500ms.
        let orphanStart = ContinuousClock.now
        let orphanExec = try await adapter.spawn(
            ExecRequest(executable: "sh", arguments: ["-c", "orphan-hold-open"], timeout: .seconds(10), stdinMode: .null),
            in: ctx
        )
        do {
            try await orphanExec.sendStdin(Data("x\n".utf8))
            Issue.record("Expected sendStdin to throw .stdinClosed when stdinMode == .null")
        } catch let err as RuntimeError {
            if case .stdinClosed = err {
                // expected
            } else {
                Issue.record("Expected .stdinClosed, got \(err)")
            }
        }

        var orphanOut = Data()
        var orphanExit: Int32?
        for try await event in orphanExec.events {
            switch event {
            case .output(.stdout, let data): orphanOut.append(data)
            case .exited(let code, _): orphanExit = code
            default: break
            }
        }
        let orphanElapsed = ContinuousClock.now - orphanStart
        #expect(orphanExit == 0)
        #expect(String(decoding: orphanOut, as: UTF8.self).contains("orphan-stdout-ok"))
        #expect(orphanElapsed < .seconds(3))

        // 2b. Stalled ExecRequest (server withholds ChannelSuccessEvent) times out cleanly instead of hanging forever.
        let stallStart = ContinuousClock.now
        do {
            _ = try await adapter.spawn(
                ExecRequest(executable: "sh", arguments: ["-c", "stall-exec-reply"], timeout: .milliseconds(300)),
                in: ctx
            )
            Issue.record("Expected stalled ExecRequest to time out")
        } catch let err as RuntimeError {
            if case .timedOut = err {
                // expected
            } else {
                Issue.record("Expected RuntimeError.timedOut, got \(err)")
            }
        }
        #expect(ContinuousClock.now - stallStart < .seconds(3))
    }

    @Test("WorkspaceStore warms up draft ACP sessions, switches models before first prompt, and reuses the warmed driver on send")
    @MainActor
    func workspaceStoreDraftACPWarmupModelSwitchAndReuse() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-draft-acp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let hostKey = NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey())
        let server = try await LoopbackSSHServer(hostKey: hostKey, username: "testuser", password: "test-password")

        let localRuntime = InMemoryMockRuntime(storageBaseDirectory: tempDir)
        try await localRuntime.boot()
        let container = try AppContainer(
            baseDirectory: tempDir,
            secretVault: SSHTestSecretVault(),
            runtime: localRuntime,
            attachFatalSignalRecorder: false
        )
        await container.bootstrap(startPlatformServices: false, installFatalSignalHandlers: false)

        let hostID = SSHHostID()
        let acpAgent = ACPAgentProfile(displayName: "Mock SSH ACP", command: ["mock-acp"])
        let hostProfile = SSHHostProfile(
            id: hostID,
            displayName: "Loopback ACP Box",
            hostname: "127.0.0.1",
            port: server.port,
            username: "testuser",
            authMethod: .password(secretKey: SSHHostProfile.defaultPasswordSecretKey(for: hostID)),
            acpAgents: [acpAgent]
        )
        _ = try await container.sshConfigStore.upsertHost(hostProfile, secretValue: "test-password")

        let store = WorkspaceStore(container: container)
        await store.start()

        // 1. Open draft ACP session — must warm up in background WITHOUT writing SQLite row!
        let draftID = await store.beginDraftSession(
            title: "Draft ACP",
            runtimeID: .ssh(hostID: hostID),
            workingDirectory: "/home/testuser",
            agentDriverID: acpAgent.driverID
        )
        #expect(store.sessions.contains(where: { $0.sessionID == draftID }) == false)

        // Wait for eager background warmup to reach `.connected` with models populated.
        for _ in 0..<80 {
            if store.activeSessionDetail?.externalSessionState?.connectionState == .connected {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(store.activeSessionDetail?.externalSessionState?.connectionState == .connected)
        #expect(store.activeSessionDetail?.externalSessionState?.activeModelDisplayName == "Claude Sonnet")
        #expect(store.sessions.contains(where: { $0.sessionID == draftID }) == false)

        let warmedDriver = try #require(container.existingDriver(for: draftID))

        // 2. Switch model BEFORE sending the first prompt.
        await store.setExternalConfigOption(id: "model", value: .string("opus"))
        #expect(store.activeSessionDetail?.externalSessionState?.activeModelDisplayName == "Claude Opus")

        // 3. Send first prompt — materializes SQLite session and MUST reuse the exact same driver instance.
        let accepted = await store.sendPrompt("Run draft prompt")
        #expect(accepted == true)
        #expect(store.isDraftSession(draftID) == false)
        let afterSendDriver = try #require(container.existingDriver(for: draftID))
        #expect(ObjectIdentifier(warmedDriver) == ObjectIdentifier(afterSendDriver))

        for _ in 0..<80 {
            if store.activeSessionDetail?.phase == .idle,
               store.activeSessionDetail?.externalSessionState?.contextUsage != nil {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(store.activeSessionDetail?.externalSessionState?.contextUsage?.usedTokens == 18_500)
        #expect(store.activeSessionDetail?.externalSessionState?.contextUsage?.windowTokens == 200_000)

        // 4. Open a second draft and switch its driver to `.builtIn` — must evict the warmed draft ACP driver.
        let draft2ID = await store.beginDraftSession(
            title: "Draft Evict",
            runtimeID: .ssh(hostID: hostID),
            workingDirectory: "/home/testuser",
            agentDriverID: acpAgent.driverID
        )
        for _ in 0..<80 {
            if store.activeSessionDetail?.externalSessionState?.connectionState == .connected {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(container.existingDriver(for: draft2ID) != nil)
        store.setDraftAgentDriver(.builtIn)
        for _ in 0..<40 {
            if container.existingDriver(for: draft2ID) == nil { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(container.existingDriver(for: draft2ID) == nil)
        #expect(store.activeSessionDetail?.externalSessionState == nil)

        store.stop()
        await container.shutdown()
        await server.stop()
    }
}
