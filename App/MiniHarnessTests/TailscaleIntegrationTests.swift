import Darwin
import Foundation
import MiniAgentCore
import MiniRuntimeSPI
import Network
import NIOCore
import NIOTransportServices
import Testing
@testable import MiniHarness

#if HAS_TAILSCALE
import LibTailscale
#endif

private final class CheckedFlagBox: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !flag else { return false }
        flag = true
        return true
    }

    var isClaimed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return flag
    }
}

private actor TailscaleTestSecretVault: SecretVault {
    private var secrets: [String: String] = [:]

    func setSecret(_ value: String, forKey key: String) async throws {
        secrets[key] = value
    }

    func secret(forKey key: String) async throws -> String? {
        secrets[key]
    }

    func deleteSecret(forKey key: String) async throws {
        secrets.removeValue(forKey: key)
    }

    func allKeys() async throws -> [String] {
        Array(secrets.keys)
    }

    func allSecretValues() async throws -> [String] {
        Array(secrets.values)
    }
}

@Suite("Tailscale Integration & Signal Coexistence")
struct TailscaleIntegrationTests {
    private func makeRunningSnapshot(
        exitNodeID: String? = nil,
        advertisedSubnets: [String] = ["10.88.0.0/16"]
    ) -> TailscaleStatusSnapshot {
        let peer = TailscalePeer(
            id: "node-mac-1",
            hostName: "mac-studio",
            dnsName: "mac-studio.tail1234.ts.net",
            tailscaleIPs: ["100.64.10.20", "fd7a:115c:a1e0::20"],
            os: "macOS",
            online: true,
            active: true,
            exitNode: exitNodeID == "node-mac-1",
            exitNodeOption: true,
            tags: [],
            primaryRoutes: advertisedSubnets,
            hasTailscaleSSH: true
        )
        return TailscaleStatusSnapshot(
            backendState: .running,
            selfID: "node-self",
            selfHostName: "miniharness-ios",
            selfDNSName: "miniharness-ios.tail1234.ts.net",
            selfIPv4: "100.64.10.1",
            selfIPv6: "fd7a:115c:a1e0::1",
            magicDNSSuffix: "tail1234.ts.net",
            browseToURL: nil,
            activeExitNodeID: exitNodeID,
            advertisedSubnets: advertisedSubnets,
            peers: [peer],
            endpoints: TailscaleLoopbackEndpoints(
                socksPort: 54321,
                dnsPort: 54322,
                proxyUsername: "mh",
                proxyPassword: "secret-password"
            ),
            lastError: nil
        )
    }

    @Test("TailscaleRouteMatcher splits Tailnet vs public vs verified peer strictly")
    func routeMatcherAndStrictPeerGuard() {
        let snap = makeRunningSnapshot()

        // Tailnet routing matches CGNAT, Tailscale ULA, MagicDNS, peer short name, and subnet routes.
        #expect(TailscaleRouteMatcher.matchesTailnetRouting(host: "100.64.10.20", snapshot: snap))
        #expect(TailscaleRouteMatcher.matchesTailnetRouting(host: "100.100.100.100", snapshot: snap))
        #expect(TailscaleRouteMatcher.matchesTailnetRouting(host: "fd7a:115c:a1e0::20", snapshot: snap))
        #expect(TailscaleRouteMatcher.matchesTailnetRouting(host: "mac-studio.tail1234.ts.net", snapshot: snap))
        #expect(TailscaleRouteMatcher.matchesTailnetRouting(host: "mac-studio", snapshot: snap))
        #expect(TailscaleRouteMatcher.matchesTailnetRouting(host: "10.88.5.42", snapshot: snap))

        // Public, loopback, metadata, and guest subnet stay direct.
        #expect(!TailscaleRouteMatcher.matchesTailnetRouting(host: "example.com", snapshot: snap))
        #expect(!TailscaleRouteMatcher.matchesTailnetRouting(host: "1.1.1.1", snapshot: snap))
        #expect(!TailscaleRouteMatcher.matchesTailnetRouting(host: "127.0.0.1", snapshot: snap))
        #expect(!TailscaleRouteMatcher.matchesTailnetRouting(host: "localhost", snapshot: snap))
        #expect(!TailscaleRouteMatcher.matchesTailnetRouting(host: "169.254.169.254", snapshot: snap))
        #expect(!TailscaleRouteMatcher.matchesTailnetRouting(host: "10.0.2.2", snapshot: snap))

        // Exit Node routes public Internet but keeps loopback and RFC 1918 LAN direct.
        let exitSnap = makeRunningSnapshot(exitNodeID: "node-mac-1", advertisedSubnets: [])
        #expect(TailscaleRouteMatcher.matchesTailnetRouting(host: "example.com", snapshot: exitSnap))
        #expect(TailscaleRouteMatcher.matchesTailnetRouting(host: "1.1.1.1", snapshot: exitSnap))
        #expect(!TailscaleRouteMatcher.matchesTailnetRouting(host: "192.168.1.5", snapshot: exitSnap))
        #expect(!TailscaleRouteMatcher.matchesTailnetRouting(host: "127.0.0.1", snapshot: exitSnap))

        // Strict SSRF peer matcher accepts ONLY authenticated peers in NetMap.
        #expect(TailscaleRouteMatcher.matchesExactTailnetPeer(host: "100.64.10.20", snapshot: snap))
        #expect(TailscaleRouteMatcher.matchesExactTailnetPeer(host: "fd7a:115c:a1e0::20", snapshot: snap))
        #expect(TailscaleRouteMatcher.matchesExactTailnetPeer(host: "mac-studio.tail1234.ts.net", snapshot: snap))
        #expect(TailscaleRouteMatcher.matchesExactTailnetPeer(host: "mac-studio", snapshot: snap))
        #expect(!TailscaleRouteMatcher.matchesExactTailnetPeer(host: "100.64.99.99", snapshot: snap))
        #expect(!TailscaleRouteMatcher.matchesExactTailnetPeer(host: "10.88.5.42", snapshot: snap))
        #expect(!TailscaleRouteMatcher.matchesExactTailnetPeer(host: "169.254.169.254", snapshot: snap))
        #expect(!TailscaleRouteMatcher.matchesExactTailnetPeer(host: "127.0.0.1", snapshot: snap))
        #expect(!TailscaleRouteMatcher.matchesExactTailnetPeer(host: "100.64.10.20", snapshot: .stopped))
    }

    @Test("PolicyEngine and WebURLValidator enforce verified Tailnet peer gate symmetrically")
    func policyAndWebValidatorTailnetGate() async throws {
        let snap = makeRunningSnapshot()
        let isPeer: @Sendable (String) -> Bool = { host in
            TailscaleRouteMatcher.matchesExactTailnetPeer(host: host, snapshot: snap)
        }

        // Verified peer IPv4 & IPv6 pass both WebURLValidator and PolicyEngine.
        let okV4 = try WebURLValidator.validate(
            rawURL: "http://100.64.10.20:11434/api/tags",
            allowLoopback: false,
            isVerifiedTailnetPeer: isPeer
        )
        #expect(okV4.host == "100.64.10.20")
        let okV6 = try WebURLValidator.validate(
            rawURL: "http://[fd7a:115c:a1e0::20]:8080/health",
            allowLoopback: false,
            isVerifiedTailnetPeer: isPeer
        )
        #expect(okV6.port == 8080)

        // Unverified CGNAT and metadata/private IPs remain hard-denied.
        #expect(throws: WebURLValidationError.self) {
            _ = try WebURLValidator.validate(
                rawURL: "http://100.64.99.99:8080/",
                allowLoopback: false,
                isVerifiedTailnetPeer: isPeer
            )
        }
        #expect(WebURLValidator.hardDenyReason(forRawURL: "http://100.64.10.20:8080/", isVerifiedTailnetPeer: isPeer) == nil)
        #expect(WebURLValidator.hardDenyReason(forRawURL: "http://100.64.99.99:8080/", isVerifiedTailnetPeer: isPeer) != nil)
        #expect(WebURLValidator.hardDenyReason(forRawURL: "http://169.254.169.254/latest/meta-data/", isVerifiedTailnetPeer: isPeer) != nil)

        let policy = PolicyEngine(isVerifiedTailnetPeer: isPeer)
        let sessionID = SessionID(UUID())
        let binding = SessionWorkspaceBinding.shared(workspaceID: "test")
        let allowDecision = await policy.evaluate(
            .toolInvocation(
                toolName: "web_fetch",
                riskLevel: .low,
                summary: "Fetch peer",
                scopeKey: "web:fetch",
                externalURL: "http://100.64.10.20:11434/api/tags"
            ),
            sessionID: sessionID,
            workspaceBinding: binding
        )
        #expect(allowDecision.isAllowed)

        let denyDecision = await policy.evaluate(
            .toolInvocation(
                toolName: "web_fetch",
                riskLevel: .low,
                summary: "Fetch unknown CGNAT",
                scopeKey: "web:fetch",
                externalURL: "http://100.64.99.99:8080/"
            ),
            sessionID: sessionID,
            workspaceBinding: binding
        )
        #expect(!denyDecision.isAllowed)
    }

    @Test("TailscaleConfigStore persists config, validates Headscale URL, and stores AuthKey in vault")
    func configStorePersistenceAndValidation() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mh-ts-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let vault = TailscaleTestSecretVault()
        let url = TailscaleConfigStore.defaultStorageURL(baseDirectory: dir)
        let store = TailscaleConfigStore(storageURL: url, secretVault: vault)

        var cfg = TailscaleConfiguration(
            isEnabled: true,
            hostname: "My Phone_01!",
            controlURL: "https://headscale.internal.example",
            routeLocalContainers: false
        )
        let saved = try await store.save(configuration: cfg, authKeyUpdate: .set("tskey-auth-secret"))
        #expect(saved.hostname == "my-phone-01")
        #expect(saved.controlURL == "https://headscale.internal.example")
        #expect(saved.hasAuthKey)
        #expect(!saved.routeLocalContainers)
        #expect(try await store.readAuthKey() == "tskey-auth-secret")

        // Reload from disk confirms JSON persistence without leaking secret to disk.
        let reloaded = TailscaleConfigStore(storageURL: url, secretVault: vault)
        #expect(reloaded.currentConfiguration == saved)
        let diskText = try String(contentsOf: url, encoding: .utf8)
        #expect(!diskText.contains("tskey-auth-secret"))

        // Invalid control URL is rejected.
        cfg.controlURL = "ftp://bad-scheme"
        await #expect(throws: TailscaleConfigurationError.self) {
            _ = try await store.save(configuration: cfg)
        }
    }

    @Test("SSHConfigModels decodes legacy JSON with transportMode=.auto and round-trips .tailscaleSSH")
    func sshConfigBackwardCompatAndTailscaleAuth() throws {
        let legacyJSON = """
        {
          "id": "11111111-1111-1111-1111-111111111111",
          "displayName": "Legacy Box",
          "hostname": "10.0.0.5",
          "port": 22,
          "username": "ubuntu",
          "authMethod": { "password": { "secretKey": "k1" } }
        }
        """
        let decoded = try JSONDecoder().decode(SSHHostProfile.self, from: Data(legacyJSON.utf8))
        #expect(decoded.transportMode == .auto)

        let tsHost = SSHHostProfile(
            displayName: "Mac Studio",
            hostname: "mac-studio.tail1234.ts.net",
            port: 22,
            username: "sker",
            authMethod: .tailscaleSSH,
            transportMode: .tailscale
        )
        let encoded = try JSONEncoder().encode(tsHost)
        let roundTripped = try JSONDecoder().decode(SSHHostProfile.self, from: encoded)
        #expect(roundTripped.authMethod == .tailscaleSSH)
        #expect(roundTripped.transportMode == .tailscale)
    }

    @Test("NIOSOCKS5ClientHandler performs RFC 1928/1929 domain handshake, buffers writes, and removes self")
    func socks5ClientHandlerHandshakeAndBuffering() async throws {
        // Real loopback mock SOCKS5 server validating exact RFC 1928/1929 bytes over NIOTSConnectionBootstrap.
        let listener = try NWListener(using: .tcp, on: .any)
        let queue = DispatchQueue(label: "dev.miniharness.test.socks5mock")
        let serverFinished = CheckedFlagBox()

        let port: UInt16 = try await withCheckedThrowingContinuation { cont in
            let resumed = CheckedFlagBox()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let p = listener.port?.rawValue, p > 0, resumed.claim() {
                        cont.resume(returning: p)
                    }
                case .failed(let err):
                    if resumed.claim() { cont.resume(throwing: err) }
                default:
                    break
                }
            }
            listener.newConnectionHandler = { conn in
                conn.start(queue: queue)
                // 1. Read greeting [0x05, 0x01, 0x02]
                conn.receive(minimumIncompleteLength: 3, maximumLength: 3) { greeting, _, _, _ in
                    guard let greeting, greeting.elementsEqual([0x05, 0x01, 0x02]) else { conn.cancel(); return }
                    conn.send(content: Data([0x05, 0x02]), completion: .contentProcessed { _ in
                        // 2. Read RFC 1929 auth [0x01, 2, "mh", 2, "pw"]
                        conn.receive(minimumIncompleteLength: 7, maximumLength: 7) { auth, _, _, _ in
                            let expectedAuth: [UInt8] = [0x01, 0x02, UInt8(ascii: "m"), UInt8(ascii: "h"), 0x02, UInt8(ascii: "p"), UInt8(ascii: "w")]
                            guard let auth, auth.elementsEqual(expectedAuth) else { conn.cancel(); return }
                            conn.send(content: Data([0x01, 0x00]), completion: .contentProcessed { _ in
                                // 3. Read CONNECT request for domain "mac-studio.tail1234.ts.net":22 (4 + 1 + 26 + 2 = 33 bytes)
                                conn.receive(minimumIncompleteLength: 33, maximumLength: 33) { req, _, _, _ in
                                    guard let req, req.count == 33,
                                          req.prefix(4).elementsEqual([0x05, 0x01, 0x00, 0x03]),
                                          req.suffix(2).elementsEqual([0x00, 0x16]) else { conn.cancel(); return }
                                    // 4. Reply success + trailing SSH banner in same segment
                                    var reply = Data([0x05, 0x00, 0x00, 0x01, 127, 0, 0, 1, 0, 0])
                                    reply.append(Data("SSH-2.0-Remote\r\n".utf8))
                                    conn.send(content: reply, completion: .contentProcessed { _ in
                                        // 5. Expect buffered client SSH banner to arrive after tunnel opens
                                        conn.receive(minimumIncompleteLength: 14, maximumLength: 64) { clientBanner, _, _, _ in
                                            if let clientBanner, String(decoding: clientBanner, as: UTF8.self) == "SSH-2.0-Test\r\n" {
                                                _ = serverFinished.claim()
                                            }
                                            conn.cancel()
                                        }
                                    })
                                }
                            })
                        }
                    })
                }
            }
            listener.start(queue: queue)
        }
        defer { listener.cancel() }

        let group = NIOTSEventLoopGroup(loopCount: 1)

        let eventLoop = group.next()
        let handshakePromise = eventLoop.makePromise(of: Void.self)
        let receivedBannerPromise = eventLoop.makePromise(of: String.self)

        final class BannerCollector: ChannelInboundHandler, @unchecked Sendable {
            typealias InboundIn = ByteBuffer
            let promise: EventLoopPromise<String>
            var completed = false
            init(promise: EventLoopPromise<String>) { self.promise = promise }
            func channelRead(context: ChannelHandlerContext, data: NIOAny) {
                var buf = unwrapInboundIn(data)
                if !completed, let str = buf.readString(length: buf.readableBytes), !str.isEmpty {
                    completed = true
                    promise.succeed(str)
                }
            }
        }

        let bootstrap = NIOTSConnectionBootstrap(group: eventLoop)
            .channelInitializer { channel in
                let socks = NIOSOCKS5ClientHandler(
                    targetHost: "mac-studio.tail1234.ts.net",
                    targetPort: 22,
                    username: "mh",
                    password: "pw",
                    handshakePromise: handshakePromise
                )
                let collector = BannerCollector(promise: receivedBannerPromise)
                return channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(socks)
                    try channel.pipeline.syncOperations.addHandler(collector)
                }
            }

        let channel = try await bootstrap.connect(host: "127.0.0.1", port: Int(port)).get()
        // Write before/during handshake to verify buffering + flush after establish
        var clientBuf = channel.allocator.buffer(capacity: 16)
        clientBuf.writeString("SSH-2.0-Test\r\n")
        try await channel.writeAndFlush(clientBuf).get()

        try await handshakePromise.futureResult.get()
        let remoteBanner = try await receivedBannerPromise.futureResult.get()
        #expect(remoteBanner == "SSH-2.0-Remote\r\n")

        // Handler removed itself from pipeline after handshake completed
        let stillPresent = try await channel.eventLoop.submit {
            (try? channel.pipeline.syncOperations.handler(type: NIOSOCKS5ClientHandler.self)) != nil
        }.get()
        #expect(!stillPresent)

        try? await channel.close().get()
        try? await group.shutdownGracefully()
        // Brief settle for mock server callback
        for _ in 0..<20 where !serverFinished.isClaimed {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(serverFinished.isClaimed)
    }

    #if HAS_TAILSCALE
    @Test("LibTailscale C-ABI lifecycle, loopback rebind, and POSIX SA_ONSTACK signal chain verification")
    func nativeLifecycleAndSignalCoexistenceChain() throws {
        // 1. Verify FatalSignalRecorder under HAS_TAILSCALE installs SA_ONSTACK and does NOT hijack SIGSEGV/SIGBUS.
        #expect(!FatalSignalRecorder.defaultSignals.contains(SIGSEGV))
        #expect(!FatalSignalRecorder.defaultSignals.contains(SIGBUS))
        FatalSignalRecorder.install()
        for sig in FatalSignalRecorder.defaultSignals {
            var cur = sigaction()
            #expect(sigaction(sig, nil, &cur) == 0)
            #expect((cur.sa_flags & SA_ONSTACK) != 0)
        }

        // 2. Verify LibTailscale create -> start -> endpoints -> status JSON -> rebind -> stop -> destroy.
        let stateDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mh-ts-native-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: stateDir) }

        let handle: UInt64 = stateDir.path.withCString { dirPtr in
            "miniharness-test".withCString { hostPtr in
                mh_ts_create(dirPtr, hostPtr, nil, nil, nil, nil)
            }
        }
        #expect(handle != 0)
        defer { mh_ts_destroy(handle) }

        func decodeCString(_ buf: [CChar]) -> String {
            String(decoding: buf.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }

        var errBuf = [CChar](repeating: 0, count: 256)
        let startRC = mh_ts_start(handle, &errBuf, errBuf.count)
        let startErrMsg = decodeCString(errBuf)
        #expect(startRC == 0, Comment(rawValue: "mh_ts_start failed: \(startErrMsg)"))

        var socksPort1: UInt16 = 0
        var dnsPort1: UInt16 = 0
        var userBuf = [CChar](repeating: 0, count: 64)
        var passBuf = [CChar](repeating: 0, count: 128)
        #expect(mh_ts_get_endpoints(handle, &socksPort1, &dnsPort1, &userBuf, userBuf.count, &passBuf, passBuf.count) == 0)
        #expect(socksPort1 > 0)
        #expect(dnsPort1 > 0)
        #expect(decodeCString(userBuf) == "mh")
        #expect(decodeCString(passBuf).count >= 16)

        let rawJSON = mh_ts_copy_status_json(handle)
        #expect(rawJSON != nil)
        if let rawJSON {
            let text = String(cString: rawJSON)
            mh_ts_free_string(rawJSON)
            #expect(text.contains("backendState"))
        }

        // Rebind rotates loopback listeners cleanly without crashing.
        #expect(mh_ts_rebind(handle) == 0)
        var socksPort2: UInt16 = 0
        var dnsPort2: UInt16 = 0
        #expect(mh_ts_get_endpoints(handle, &socksPort2, &dnsPort2, &userBuf, userBuf.count, &passBuf, passBuf.count) == 0)
        #expect(socksPort2 > 0)
        #expect(dnsPort2 > 0)

        mh_ts_stop(handle)
        #expect(mh_ts_get_endpoints(handle, &socksPort2, &dnsPort2, &userBuf, userBuf.count, &passBuf, passBuf.count) == -1)
    }
    #endif
}
