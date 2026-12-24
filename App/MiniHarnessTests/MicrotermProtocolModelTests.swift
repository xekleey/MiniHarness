import Darwin
import Foundation
import MiniRuntimeSPI
import os
import Testing
@testable import MiniHarness

@Suite("RuntimeMicroterm Protocol, Policies, WASI FS & Pure-C99 LibLwIPNet", .serialized)
struct MicrotermProtocolModelTests {
    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-\(prefix)-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - 1. MHRC v1 Codec

    @Test("MHRC v1 codec round-trips frames and rejects CRC corruption, oversized control, and control fragmentation")
    func mhrcFrameCodecSecurity() throws {
        let payload = Data("{\"method\":\"stats\"}".utf8)
        let frame = MicrotermMHRCFrame(
            channel: .control,
            kind: .rpcRequest,
            flags: [.firstFrag, .lastFrag, .noReplay],
            generation: 99,
            id: 1234,
            fragIndex: 0,
            payload: payload
        )
        let wire = try frame.encode()
        #expect(wire.count == MicrotermMHRCFrame.headerSize + payload.count + MicrotermMHRCFrame.trailerSize)

        let decoded = try MicrotermMHRCFrame.decode(wire)
        #expect(decoded == frame)

        // Corrupt CRC byte -> must fail closed
        var badCRC = wire
        badCRC[badCRC.count - 1] ^= 0xFF
        #expect(throws: MicrotermMHRCDecodeError.self) {
            _ = try MicrotermMHRCFrame.decode(badCRC)
        }

        // Trailing garbage bytes -> must fail closed
        var withTrailing = wire
        withTrailing.append(0x00)
        #expect(throws: MicrotermMHRCDecodeError.trailingBytes(extra: 1)) {
            _ = try MicrotermMHRCFrame.decode(withTrailing)
        }

        // Control frame > 65500 B -> rejected; 12 KiB control frame -> accepted
        let bigControl = MicrotermMHRCFrame(
            channel: .control,
            kind: .rpcRequest,
            generation: 1,
            id: 10,
            payload: Data(repeating: 0x42, count: 12 * 1024)
        )
        #expect(try MicrotermMHRCFrame.decode(try bigControl.encode()) == bigControl)

        let controlLimit = MicrotermMHRCChannel.control.maxPayloadBytes
        let oversized = MicrotermMHRCFrame(
            channel: .control,
            kind: .rpcRequest,
            generation: 1,
            id: 1,
            payload: Data(repeating: 0x41, count: controlLimit + 1)
        )
        #expect(throws: MicrotermMHRCDecodeError.payloadTooLarge(actual: controlLimit + 1, limit: controlLimit)) {
            _ = try oversized.encode()
        }

        // Control fragmentation forbidden
        let fragmented = MicrotermMHRCFrame(
            channel: .control,
            kind: .rpcRequest,
            flags: .firstFrag,
            generation: 1,
            id: 2,
            fragIndex: 1,
            payload: Data("hi".utf8)
        )
        #expect(throws: MicrotermMHRCDecodeError.controlFragmentationForbidden) {
            _ = try fragmented.encode()
        }

        // Bulk channel accepts up to 16 KiB
        let bulk = MicrotermMHRCFrame(
            channel: .bulk,
            kind: .procStdout,
            generation: 5,
            id: 77,
            payload: Data(repeating: 0x55, count: 16384)
        )
        let bulkWire = try bulk.encode()
        #expect(try MicrotermMHRCFrame.decode(bulkWire) == bulk)
    }

    // MARK: - 2. RuntimeWebKitPolicy Pure Primitives

    @Test("BoundedCreditLedger prevents integer overflow, clamps consumption, and preserves remainder")
    func boundedCreditLedgerMath() {
        var ledger = BoundedCreditLedger(maxBufferedBytes: 1024, refillThresholdBytes: 256)
        let ok1 = ledger.tryAcceptIncoming(600)
        #expect(ok1)
        let okOverflow = ledger.tryAcceptIncoming(Int.max)
        #expect(!okOverflow)
        let okOverCap = ledger.tryAcceptIncoming(425)
        #expect(!okOverCap)
        let okExact = ledger.tryAcceptIncoming(424)
        #expect(okExact)
        #expect(ledger.bufferedBytes == 1024)

        // Consuming below threshold returns 0
        let c1 = ledger.recordConsumed(200)
        #expect(c1 == 0)
        // Consuming above threshold emits accumulated delta
        let c2 = ledger.recordConsumed(100)
        #expect(c2 == 300)
        // Over-consumption clamps cleanly to remaining bufferedBytes
        let c3 = ledger.recordConsumed(9999)
        #expect(c3 == 724)
        #expect(ledger.bufferedBytes == 0)
        #expect(ledger.unackedBytes == 0)
    }

    @Test("GenerationGate enforces strictly monotonic activation and fail-closed revocation")
    func generationGateMonotonicity() {
        let gate = GenerationGate(initialGeneration: 2, accepting: true)
        #expect(gate.isValid(2))
        #expect(!gate.isValid(1))

        // Regression attempt to older generation is ignored
        gate.activate(1)
        #expect(gate.currentGeneration == 2)

        let next = gate.advanceAndActivate()
        #expect(next == 3)
        #expect(gate.isValid(3))
        #expect(!gate.isValid(2))

        gate.revoke(3)
        #expect(!gate.isValid(3))
    }

    @Test("LoopbackSSRFGuard blocks RFC1918, CGNAT, loopback, link-local, ULA, multicast, and v4-mapped IPv6")
    func ssrfGuardFullMatrix() {
        let blockedHosts = [
            "127.0.0.1", "127.255.255.254", "0.0.0.0", "localhost", "api.localhost",
            "10.0.0.1", "172.16.0.1", "172.31.255.254", "192.168.1.1",
            "100.64.0.1", "100.127.255.254", "169.254.169.254",
            "192.0.2.1", "198.18.0.1", "224.0.0.1", "255.255.255.255",
            "::", "::1", "fc00::1", "fd12:3456::1", "fe80::1", "ff02::1", "2001:db8::1",
            "::ffff:127.0.0.1", "::ffff:10.0.0.5", "::ffff:192.168.1.10",
            "64:ff9b::10.0.0.1",
        ]
        for host in blockedHosts {
            #expect(LoopbackSSRFGuard.isBlockedDestination(host: host, port: 443), "Expected \(host) to be blocked")
        }

        let allowedHosts = ["1.1.1.1", "8.8.8.8", "93.184.216.34", "2606:4700:4700::1111", "deb.debian.org"]
        for host in allowedHosts {
            #expect(!LoopbackSSRFGuard.isBlockedDestination(host: host, port: 443), "Expected \(host) to be allowed")
        }

        // Local runtime egress policy protects host loopback/metadata/virtual subnet while permitting VPN Fake-IP, Tailscale & LAN
        let blockedLocalV4: [[UInt8]] = [
            [127, 0, 0, 1], [0, 0, 0, 0], [10, 0, 2, 2], [10, 0, 2, 15], [169, 254, 169, 254], [224, 0, 0, 1], [255, 255, 255, 255],
        ]
        for bytes in blockedLocalV4 {
            #expect(LoopbackSSRFGuard.isBlockedLocalRuntimeEgress(addressFamily: AF_INET, bytes: bytes, port: 443))
        }
        let allowedLocalV4: [[UInt8]] = [
            [1, 1, 1, 1], [198, 18, 0, 42], [198, 19, 1, 5], [100, 64, 0, 1], [172, 19, 0, 2], [192, 168, 1, 10], [10, 0, 0, 1],
        ]
        for bytes in allowedLocalV4 {
            #expect(!LoopbackSSRFGuard.isBlockedLocalRuntimeEgress(addressFamily: AF_INET, bytes: bytes, port: 443))
        }
    }

    @Test("WebKitHTTPAssetPolicy blocks percent-encoded traversal and emits COOP/COEP/CSP headers")
    func httpAssetPolicyValidation() {
        let token = "abc123token"
        #expect(WebKitHTTPAssetPolicy.extractCapabilityRoute(rawTarget: "/\(token)/host.html", expectedToken: token) == "host.html")
        #expect(WebKitHTTPAssetPolicy.extractCapabilityRoute(rawTarget: "/\(token)/assets/tinyarm.wasm", expectedToken: token) == "assets/tinyarm.wasm")
        #expect(WebKitHTTPAssetPolicy.extractCapabilityRoute(rawTarget: "/\(token)/%2e%2e/secret", expectedToken: token) == nil)
        #expect(WebKitHTTPAssetPolicy.extractCapabilityRoute(rawTarget: "/\(token)/assets/%2e%2e/x", expectedToken: token) == nil)
        #expect(WebKitHTTPAssetPolicy.extractCapabilityRoute(rawTarget: "/wrong/host.html", expectedToken: token) == nil)

        let headers = WebKitHTTPAssetPolicy.responseHeaderLines(
            status: "200 OK",
            contentType: "text/html",
            contentLength: 10
        ).joined(separator: "\r\n")
        #expect(headers.contains("Cross-Origin-Opener-Policy: same-origin"))
        #expect(headers.contains("Cross-Origin-Embedder-Policy: require-corp"))
        #expect(headers.contains("wasm-unsafe-eval"))
    }

    // MARK: - 3. Capability-Handle WASI FS Handler

    @Test("MicrotermWasiFSHandler enforces containerRoot EROFS, cross-mount EXDEV, O_NOFOLLOW escape denial, and generation EBADF")
    func wasiFSHandlerSecurityInvariants() throws {
        let dir = try makeTempDir("mt-wasifs")
        defer { try? FileManager.default.removeItem(at: dir) }

        let wsDir = dir.appendingPathComponent("workspaces", isDirectory: true)
        let harnessDir = dir.appendingPathComponent("harness", isDirectory: true)
        let outsideFile = dir.appendingPathComponent("secret.txt", isDirectory: false)
        try FileManager.default.createDirectory(at: wsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: harnessDir, withIntermediateDirectories: true)
        try Data("host-secret".utf8).write(to: outsideFile)
        try FileManager.default.createSymbolicLink(
            at: wsDir.appendingPathComponent("escape-link"),
            withDestinationURL: outsideFile
        )

        let fs = MicrotermWasiFSHandler()
        defer { fs.closeAll() }
        try fs.registerNamedMount(name: "workspaces", hostDirectory: wsDir, readOnly: false)
        try fs.registerNamedMount(name: "harness", hostDirectory: harnessDir, readOnly: false)
        fs.activateGeneration(1)

        // 1. containerRoot exposes ONLY named mounts and rejects root mutations with EROFS
        let rootEntries = try fs.fdReaddir(generation: 1, handleID: MicrotermWasiFSHandler.containerRootHandleID)
        #expect(rootEntries.map(\.name) == ["harness", "workspaces"])

        do {
            try fs.pathCreateDirectory(generation: 1, parentHandleID: MicrotermWasiFSHandler.containerRootHandleID, relativePath: "evil")
            Issue.record("Expected EROFS at containerRoot")
        } catch let err as MicrotermWasiFSError {
            #expect(err.errnoCode == EROFS)
        }

        // 2. Write & read inside mount works cleanly
        let opened = try fs.pathOpen(
            generation: 1,
            parentHandleID: MicrotermWasiFSHandler.containerRootHandleID,
            relativePath: "workspaces/hello.txt",
            create: true,
            truncate: true,
            write: true
        )
        let written = try fs.fdPwrite(generation: 1, handleID: opened.handleID, offset: 0, data: Data("debian13".utf8))
        #expect(written == 8)
        let readBack = try fs.fdPread(generation: 1, handleID: opened.handleID, offset: 0, length: 64)
        #expect(readBack == Data("debian13".utf8))

        // 3. Cross-mount rename unconditionally fails with EXDEV
        do {
            try fs.pathRename(
                generation: 1,
                oldParentHandleID: MicrotermWasiFSHandler.containerRootHandleID,
                oldPath: "workspaces/hello.txt",
                newParentHandleID: MicrotermWasiFSHandler.containerRootHandleID,
                newPath: "harness/hello.txt"
            )
            Issue.record("Expected EXDEV on cross-mount rename")
        } catch let err as MicrotermWasiFSError {
            #expect(err.errnoCode == EXDEV)
        }

        // 4. Symlink escape outside mount root denied via O_NOFOLLOW AND even with followSymlinks=true
        for follow in [false, true] {
            do {
                _ = try fs.pathOpen(
                    generation: 1,
                    parentHandleID: MicrotermWasiFSHandler.containerRootHandleID,
                    relativePath: "workspaces/escape-link",
                    write: false,
                    followSymlinks: follow
                )
                Issue.record("Expected symlink escape denial (follow=\(follow))")
            } catch let err as MicrotermWasiFSError {
                #expect(err.errnoCode == ELOOP || err.errnoCode == EPERM)
            }
        }

        // 4b. Relative symlink escaping mount root via .. is also rejected with EPERM
        try fs.pathSymlink(
            generation: 1,
            parentHandleID: MicrotermWasiFSHandler.containerRootHandleID,
            target: "../secret.txt",
            linkPath: "workspaces/rel-escape"
        )
        #expect(try fs.pathReadlink(generation: 1, parentHandleID: MicrotermWasiFSHandler.containerRootHandleID, relativePath: "workspaces/rel-escape") == "../secret.txt")
        do {
            _ = try fs.pathOpen(
                generation: 1,
                parentHandleID: MicrotermWasiFSHandler.containerRootHandleID,
                relativePath: "workspaces/rel-escape",
                write: false,
                followSymlinks: true
            )
            Issue.record("Expected relative escape symlink denial")
        } catch let err as MicrotermWasiFSError {
            #expect(err.errnoCode == EPERM)
        }

        // 4c. In-mount relative symlink works safely when followSymlinks=true
        try fs.pathCreateDirectory(generation: 1, parentHandleID: MicrotermWasiFSHandler.containerRootHandleID, relativePath: "workspaces/sub")
        try fs.pathSymlink(
            generation: 1,
            parentHandleID: MicrotermWasiFSHandler.containerRootHandleID,
            target: "../hello.txt",
            linkPath: "workspaces/sub/link-hello"
        )
        #expect(try fs.pathReadlink(generation: 1, parentHandleID: MicrotermWasiFSHandler.containerRootHandleID, relativePath: "workspaces/sub/link-hello") == "../hello.txt")
        let followed = try fs.pathOpen(
            generation: 1,
            parentHandleID: MicrotermWasiFSHandler.containerRootHandleID,
            relativePath: "workspaces/sub/link-hello",
            write: false,
            followSymlinks: true
        )
        #expect(try fs.fdPread(generation: 1, handleID: followed.handleID, offset: 0, length: 32) == Data("debian13".utf8))
        try fs.fdClose(generation: 1, handleID: followed.handleID)

        // 4d. pathFilestatSetTimes & fdFilestatSetTimes persist real mtime
        let targetSec: UInt64 = 1_714_521_600 // 2024-05-01T00:00:00Z
        try fs.pathFilestatSetTimes(
            generation: 1,
            parentHandleID: MicrotermWasiFSHandler.containerRootHandleID,
            relativePath: "workspaces/hello.txt",
            atimNs: targetSec * 1_000_000_000,
            mtimNs: targetSec * 1_000_000_000,
            fstFlags: 0x05 // FSTFLAGS_ATIM | FSTFLAGS_MTIM
        )
        let timedStat = try fs.pathFilestatGet(
            generation: 1,
            parentHandleID: MicrotermWasiFSHandler.containerRootHandleID,
            relativePath: "workspaces/hello.txt"
        )
        #expect(timedStat.mtimNs / 1_000_000_000 == targetSec)

        // 4e. Paginated fdReaddirPage returns all entries cleanly across multiple pages
        let bigDir = wsDir.appendingPathComponent("bigdir", isDirectory: true)
        try FileManager.default.createDirectory(at: bigDir, withIntermediateDirectories: true)
        for i in 0..<600 {
            let f = bigDir.appendingPathComponent(String(format: "file-%04d.txt", i))
            try Data().write(to: f)
        }
        let bigDirHandle = try fs.pathOpen(
            generation: 1,
            parentHandleID: MicrotermWasiFSHandler.containerRootHandleID,
            relativePath: "workspaces/bigdir",
            directoryOnly: true
        )
        var collected: [String] = []
        var cursor: Int? = 0
        var pageCount = 0
        while let off = cursor {
            let page = try fs.fdReaddirPage(generation: 1, handleID: bigDirHandle.handleID, offset: off, limit: 256)
            #expect(page.totalCount == 600)
            collected.append(contentsOf: page.entries.map(\.name))
            cursor = page.nextOffset
            pageCount += 1
        }
        try fs.fdClose(generation: 1, handleID: bigDirHandle.handleID)
        #expect(pageCount == 3)
        #expect(collected.count == 600)
        #expect(collected.first == "file-0000.txt")
        #expect(collected.last == "file-0599.txt")

        // 5. Revoking generation invalidates existing handles (read & close) with EBADF
        fs.revokeGenerationAndCloseHandles(1)
        do {
            _ = try fs.fdPread(generation: 1, handleID: opened.handleID, offset: 0, length: 8)
            Issue.record("Expected EBADF after generation revocation")
        } catch let err as MicrotermWasiFSError {
            #expect(err.errnoCode == EBADF)
        }
        do {
            try fs.fdClose(generation: 1, handleID: opened.handleID)
            Issue.record("Expected EBADF on fdClose after generation revocation")
        } catch let err as MicrotermWasiFSError {
            #expect(err.errnoCode == EBADF)
        }
    }

    // MARK: - 4. Pure-C99 Zero-Patch LibLwIPNet Real Native Tests

    @Test("LibLwIPNet 20x rapid create/destroy cycle leaks zero native instances or flows")
    func lwipNetZeroLeakLifecycle() throws {
        let baseline = MicrotermL2NetworkProxy.activeNativeInstances
        for i in 0..<20 {
            let proxy = MicrotermL2NetworkProxy(
                expectedOrigin: "http://127.0.0.1:9000",
                networkPathToken: "tok-\(i)",
                networkSubprotocol: "mh-mt-net-\(i)"
            )
            try proxy.startNativeStack(initialDNSServers: ["8.8.8.8"])
            #expect(MicrotermL2NetworkProxy.activeNativeInstances == baseline + 1)
            proxy.updateDNS(servers: ["1.1.1.1", "8.8.4.4"])
            proxy.notifyNetworkPathChanged()
            #expect(proxy.activeNativeFlows == 0)
            proxy.stop()
            #expect(MicrotermL2NetworkProxy.activeNativeInstances == baseline)
        }
    }

    @Test("LibLwIPNet responds to raw L2 Ethernet DHCP DISCOVER -> OFFER and REQUEST -> ACK with 10.0.2.15")
    func lwipNetRealDHCPHandshake() async throws {
        let proxy = MicrotermL2NetworkProxy(
            expectedOrigin: "http://127.0.0.1:9001",
            networkPathToken: "dhcp-tok",
            networkSubprotocol: "mh-mt-net-dhcp"
        )
        defer { proxy.stop() }

        let capturedFrames = OSAllocatedUnfairLock<[Data]>(initialState: [])
        proxy.setOutboundFrameTap { frame in
            capturedFrames.withLock { $0.append(frame) }
        }
        try proxy.startNativeStack(initialDNSServers: ["8.8.8.8"])

        let guestMAC: [UInt8] = [0x52, 0x54, 0x00, 0x12, 0x34, 0x56]
        let xid: UInt32 = 0x1A2B_3C4D

        // 1. Send DHCP DISCOVER (msg type 1)
        let discover = Self.buildDHCPEthernetFrame(clientMAC: guestMAC, xid: xid, msgType: 1)
        #expect(proxy.injectRawEthernetFrame(discover) == 0)

        var offerFrame: Data?
        for _ in 0..<40 {
            if let found = capturedFrames.withLock({ frames in
                frames.first(where: { Self.dhcpMessageType(inEthernetFrame: $0) == 2 })
            }) {
                offerFrame = found
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        let offer = try #require(offerFrame, "Expected pure-C99 LibLwIPNet to emit DHCP OFFER")
        #expect(Self.dhcpYiaddr(inEthernetFrame: offer) == [10, 0, 2, 15])

        // 2. Send DHCP REQUEST (msg type 3)
        let request = Self.buildDHCPEthernetFrame(clientMAC: guestMAC, xid: xid, msgType: 3)
        #expect(proxy.injectRawEthernetFrame(request) == 0)

        var ackFrame: Data?
        for _ in 0..<40 {
            if let found = capturedFrames.withLock({ frames in
                frames.first(where: { Self.dhcpMessageType(inEthernetFrame: $0) == 5 })
            }) {
                ackFrame = found
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        let ack = try #require(ackFrame, "Expected pure-C99 LibLwIPNet to emit DHCP ACK")
        #expect(Self.dhcpYiaddr(inEthernetFrame: ack) == [10, 0, 2, 15])
    }

    @Test("LibLwIPNet pre-connect SYN gate emits immediate TCP RST-ACK on SSRF denial and validates netWS envelope + backpressure")
    func lwipNetSSRFAndFraming() async throws {
        let proxy = MicrotermL2NetworkProxy(
            expectedOrigin: "http://127.0.0.1:9002",
            networkPathToken: "ssrf-tok",
            networkSubprotocol: "mh-mt-net-ssrf",
            blockedControlPorts: [8080]
        )
        defer { proxy.stop() }

        let outboundFrames = OSAllocatedUnfairLock<[Data]>(initialState: [])
        proxy.setOutboundFrameTap { frame in
            outboundFrames.withLock { $0.append(frame) }
        }
        try proxy.startNativeStack(initialDNSServers: ["8.8.8.8"])

        let synLoopback = Self.buildTCPSYNEthernetFrame(
            srcIP: [10, 0, 2, 15],
            srcPort: 45000,
            dstIP: [127, 0, 0, 1],
            dstPort: 8080
        )
        let synMetadata = Self.buildTCPSYNEthernetFrame(
            srcIP: [10, 0, 2, 15],
            srcPort: 45001,
            dstIP: [169, 254, 169, 254],
            dstPort: 80
        )
        #expect(proxy.injectRawEthernetFrame(synLoopback) == 0)
        #expect(proxy.injectRawEthernetFrame(synMetadata) == 0)

        var sawLoopbackRST = false
        var sawMetadataRST = false
        for _ in 0..<40 {
            let frames = outboundFrames.withLock { $0 }
            sawLoopbackRST = frames.contains(where: {
                Self.isTCPRSTAck(inEthernetFrame: $0, expectedSrcIP: [127, 0, 0, 1], expectedSrcPort: 8080, expectedDstPort: 45000, expectedAck: 2)
            })
            sawMetadataRST = frames.contains(where: {
                Self.isTCPRSTAck(inEthernetFrame: $0, expectedSrcIP: [169, 254, 169, 254], expectedSrcPort: 80, expectedDstPort: 45001, expectedAck: 2)
            })
            if sawLoopbackRST && sawMetadataRST { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(sawLoopbackRST, "Expected immediate RFC 793 TCP RST-ACK for SSRF-blocked 127.0.0.1:8080")
        #expect(sawMetadataRST, "Expected immediate RFC 793 TCP RST-ACK for SSRF-blocked 169.254.169.254:80")
        #expect(proxy.activeNativeFlows == 0)

        // Downlink pause/resume backpressure toggle
        #expect(!proxy.isEgressPaused)
        proxy.setPeerEgressPaused(true)
        #expect(proxy.isEgressPaused)
        proxy.setPeerEgressPaused(false)
        #expect(!proxy.isEgressPaused)

        // NetWS 1-byte outer envelope validation (0x01 eth data, 0x02 flow control, fail-closed on invalid)
        let f1 = Data(repeating: 0x11, count: 60)
        let f2 = Data(repeating: 0x22, count: 64)
        let prefixed = MicrotermL2NetworkProxy.encodePrefixedQEMUEthernetFrame(f1)
        #expect(MicrotermL2NetworkProxy.decodeInboundEnvelope(prefixed) == .ethernetPayload(MicrotermL2NetworkProxy.encodeQEMUEthernetFrame(f1)))
        #expect(MicrotermL2NetworkProxy.decodeInboundEnvelope(Data([0x02, 0x01])) == .flowControl(paused: true))
        #expect(MicrotermL2NetworkProxy.decodeInboundEnvelope(Data([0x02, 0x00])) == .flowControl(paused: false))
        #expect(MicrotermL2NetworkProxy.decodeInboundEnvelope(Data([0x02, 0x02])) == nil)
        #expect(MicrotermL2NetworkProxy.decodeInboundEnvelope(Data([0xFF, 0x00])) == nil)
        #expect(MicrotermL2NetworkProxy.decodeInboundEnvelope(Data([0x01])) == nil)

        // QEMU Ethernet framing + uplink -EAGAIN backpressure preservation
        var stream = MicrotermL2NetworkProxy.encodeQEMUEthernetFrame(f1)
        stream.append(MicrotermL2NetworkProxy.encodeQEMUEthernetFrame(f2))
        var decoded: [Data] = []
        var rejectSecondOnce = true
        let firstPass = MicrotermL2NetworkProxy.drainQEMUEthernetFramesWithBackpressure(from: &stream) { frame in
            if decoded.count == 1 && rejectSecondOnce {
                rejectSecondOnce = false
                return false
            }
            decoded.append(frame)
            return true
        }
        #expect(firstPass == .backpressure)
        #expect(decoded == [f1])
        #expect(stream == MicrotermL2NetworkProxy.encodeQEMUEthernetFrame(f2))

        let retryPass = MicrotermL2NetworkProxy.drainQEMUEthernetFramesWithBackpressure(from: &stream) { frame in
            decoded.append(frame)
            return true
        }
        #expect(retryPass == .drained)
        #expect(decoded == [f1, f2])
        #expect(stream.isEmpty)

        var badShort = Data([0, 0, 0, 8]) + Data(repeating: 0, count: 8)
        #expect(MicrotermL2NetworkProxy.drainQEMUEthernetFramesWithBackpressure(from: &badShort) { _ in true } == .invalidFraming)
    }

    // MARK: - Raw Ethernet / IPv4 / UDP / TCP Packet Builders for Real L2 Testing

    private static func ipv4Checksum(_ bytes: [UInt8]) -> UInt16 {
        var sum: UInt32 = 0
        var i = 0
        while i + 1 < bytes.count {
            sum += (UInt32(bytes[i]) << 8) | UInt32(bytes[i + 1])
            i += 2
        }
        if i < bytes.count { sum += UInt32(bytes[i]) << 8 }
        while (sum >> 16) != 0 { sum = (sum & 0xFFFF) + (sum >> 16) }
        return ~UInt16(sum & 0xFFFF)
    }

    private static func buildDHCPEthernetFrame(clientMAC: [UInt8], xid: UInt32, msgType: UInt8) -> Data {
        var bootp = [UInt8](repeating: 0, count: 244)
        bootp[0] = 1 // BOOTREQUEST
        bootp[1] = 1 // Ethernet
        bootp[2] = 6 // MAC len
        bootp[4] = UInt8((xid >> 24) & 0xFF)
        bootp[5] = UInt8((xid >> 16) & 0xFF)
        bootp[6] = UInt8((xid >> 8) & 0xFF)
        bootp[7] = UInt8(xid & 0xFF)
        for i in 0..<6 { bootp[28 + i] = clientMAC[i] }
        // DHCP Magic cookie 99.130.83.99
        bootp[236] = 99; bootp[237] = 130; bootp[238] = 83; bootp[239] = 99
        // Option 53 (DHCP Message Type) + End (255)
        bootp[240] = 53; bootp[241] = 1; bootp[242] = msgType; bootp[243] = 255

        let udpLen = UInt16(8 + bootp.count)
        let udpHdr: [UInt8] = [
            0, 68, // src port 68
            0, 67, // dst port 67
            UInt8(udpLen >> 8), UInt8(udpLen & 0xFF),
            0, 0,  // UDP checksum 0 (valid in IPv4)
        ]

        let ipTotal = UInt16(20 + udpHdr.count + bootp.count)
        var ipHdr: [UInt8] = [
            0x45, 0x00, UInt8(ipTotal >> 8), UInt8(ipTotal & 0xFF),
            0x00, 0x01, 0x00, 0x00,
            64, 17, 0, 0, // TTL 64, UDP 17
            0, 0, 0, 0,
            255, 255, 255, 255,
        ]
        let csum = ipv4Checksum(ipHdr)
        ipHdr[10] = UInt8(csum >> 8)
        ipHdr[11] = UInt8(csum & 0xFF)

        let ethHdr: [UInt8] = [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF] + clientMAC + [0x08, 0x00]
        return Data(ethHdr + ipHdr + udpHdr + bootp)
    }

    private static func buildTCPSYNEthernetFrame(
        srcIP: [UInt8],
        srcPort: UInt16,
        dstIP: [UInt8],
        dstPort: UInt16
    ) -> Data {
        var tcpHdr: [UInt8] = [
            UInt8(srcPort >> 8), UInt8(srcPort & 0xFF),
            UInt8(dstPort >> 8), UInt8(dstPort & 0xFF),
            0, 0, 0, 1, // seq = 1
            0, 0, 0, 0, // ack = 0
            0x50, 0x02, // data offset 5, SYN
            0xFA, 0xF0, // window
            0, 0,       // checksum
            0, 0,       // urgent
        ]
        var pseudo: [UInt8] = srcIP + dstIP + [0, 6, 0, UInt8(tcpHdr.count)]
        pseudo.append(contentsOf: tcpHdr)
        let tsum = ipv4Checksum(pseudo)
        tcpHdr[16] = UInt8(tsum >> 8)
        tcpHdr[17] = UInt8(tsum & 0xFF)

        let ipTotal = UInt16(20 + tcpHdr.count)
        var ipHdr: [UInt8] = [
            0x45, 0x00, UInt8(ipTotal >> 8), UInt8(ipTotal & 0xFF),
            0x12, 0x34, 0x40, 0x00,
            64, 6, 0, 0,
        ] + srcIP + dstIP
        let isum = ipv4Checksum(ipHdr)
        ipHdr[10] = UInt8(isum >> 8)
        ipHdr[11] = UInt8(isum & 0xFF)

        let gwMAC: [UInt8] = [0x02, 0x4D, 0x48, 0x00, 0x00, 0x01]
        let guestMAC: [UInt8] = [0x52, 0x54, 0x00, 0x12, 0x34, 0x56]
        return Data(gwMAC + guestMAC + [0x08, 0x00] + ipHdr + tcpHdr)
    }

    private static func dhcpMessageType(inEthernetFrame frame: Data) -> UInt8? {
        guard frame.count >= 14 + 20 + 8 + 240 else { return nil }
        guard frame[12] == 0x08, frame[13] == 0x00, frame[23] == 17 else { return nil }
        let udpStart = 14 + Int((frame[14] & 0x0F) * 4)
        guard frame.count >= udpStart + 8 + 240 else { return nil }
        let bootpStart = udpStart + 8
        var opt = bootpStart + 240
        while opt + 2 < frame.count {
            let code = frame[opt]
            if code == 255 { break }
            if code == 0 { opt += 1; continue }
            let len = Int(frame[opt + 1])
            if code == 53 && len == 1 && opt + 2 < frame.count {
                return frame[opt + 2]
            }
            opt += 2 + len
        }
        return nil
    }

    private static func isTCPRSTAck(
        inEthernetFrame frame: Data,
        expectedSrcIP: [UInt8],
        expectedSrcPort: UInt16,
        expectedDstPort: UInt16,
        expectedAck: UInt32
    ) -> Bool {
        guard frame.count >= 14 + 20 + 20 else { return false }
        guard frame[12] == 0x08, frame[13] == 0x00, frame[23] == 6 else { return false }
        let ihl = Int((frame[14] & 0x0F) * 4)
        guard ihl >= 20, frame.count >= 14 + ihl + 20 else { return false }
        let srcIP = [frame[26], frame[27], frame[28], frame[29]]
        guard srcIP == expectedSrcIP else { return false }
        let tcp = 14 + ihl
        let srcPort = (UInt16(frame[tcp]) << 8) | UInt16(frame[tcp + 1])
        let dstPort = (UInt16(frame[tcp + 2]) << 8) | UInt16(frame[tcp + 3])
        let ackNum = (UInt32(frame[tcp + 8]) << 24)
            | (UInt32(frame[tcp + 9]) << 16)
            | (UInt32(frame[tcp + 10]) << 8)
            | UInt32(frame[tcp + 11])
        let flags = frame[tcp + 13]
        return srcPort == expectedSrcPort && dstPort == expectedDstPort && ackNum == expectedAck && (flags & 0x14) == 0x14
    }

    private static func dhcpYiaddr(inEthernetFrame frame: Data) -> [UInt8] {
        let udpStart = 14 + Int((frame[14] & 0x0F) * 4)
        let yiaddr = udpStart + 8 + 16
        guard frame.count >= yiaddr + 4 else { return [] }
        return [frame[yiaddr], frame[yiaddr + 1], frame[yiaddr + 2], frame[yiaddr + 3]]
    }
}
