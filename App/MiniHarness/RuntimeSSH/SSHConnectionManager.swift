import Foundation
import MiniRuntimeSPI
import Network
import NIOCore
import NIOFoundationCompat
import NIOSSH
import NIOTransportServices
import os

// MARK: - Connectivity Test Result

struct SSHConnectivityTestResult: Sendable, Equatable {
    let latencyMilliseconds: Int
    let trustedHostKey: SSHTrustedHostKey?
}

// MARK: - NIO Auth Delegates

private final class SSHHostKeyVerifierDelegate: NIOSSHClientServerAuthenticationDelegate, @unchecked Sendable {
    private let profile: SSHHostProfile
    private let configStore: SSHConfigStore
    private let onVerifiedHostKey: (@Sendable (SSHTrustedHostKey) -> Void)?

    init(
        profile: SSHHostProfile,
        configStore: SSHConfigStore,
        onVerifiedHostKey: (@Sendable (SSHTrustedHostKey) -> Void)? = nil
    ) {
        self.profile = profile
        self.configStore = configStore
        self.onVerifiedHostKey = onVerifiedHostKey
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        let openSSHString = String(openSSHPublicKey: hostKey)
        let parts = openSSHString.split(separator: " ", maxSplits: 2).map(String.init)
        guard parts.count >= 2, let blobData = Data(base64Encoded: parts[1]), !blobData.isEmpty else {
            validationCompletePromise.fail(
                RuntimeError.authenticationFailed(reason: "Server presented an invalid OpenSSH host key encoding.")
            )
            return
        }
        let keyType = parts[0]
        let fingerprint = SSHKeyCodec.sha256Fingerprint(publicKeyBlob: blobData)

        let profile = self.profile
        let store = self.configStore
        let onVerifiedHostKey = self.onVerifiedHostKey

        Task {
            let stored = await store.snapshot().host(for: profile.id)
            let sameEndpointAsStored = stored.map {
                $0.hostname.lowercased() == profile.hostname.lowercased() && $0.port == profile.port
            } ?? false
            let trustedKey = profile.trustedHostKey ?? (sameEndpointAsStored ? stored?.trustedHostKey : nil)
            let effectiveProfile = sameEndpointAsStored ? (stored ?? profile) : profile

            if let trusted = trustedKey {
                if trusted.sha256Fingerprint == fingerprint {
                    onVerifiedHostKey?(trusted)
                    validationCompletePromise.succeed(())
                } else {
                    validationCompletePromise.fail(
                        RuntimeError.hostKeyMismatch(
                            host: effectiveProfile.endpointLabel,
                            expectedFingerprint: trusted.sha256Fingerprint,
                            actualFingerprint: fingerprint
                        )
                    )
                }
                return
            }

            // OpenSSH `StrictHostKeyChecking=accept-new`: automatically pin on first connection,
            // then strictly enforce against future key changes (`hostKeyMismatch`).
            let record = SSHTrustedHostKey(
                keyType: keyType,
                sha256Fingerprint: fingerprint,
                publicKeyOpenSSH: openSSHString
            )
            do {
                if sameEndpointAsStored {
                    try await store.recordTrustedHostKey(
                        record,
                        for: effectiveProfile.id,
                        expectedHostname: profile.hostname,
                        expectedPort: profile.port
                    )
                }
                onVerifiedHostKey?(record)
                validationCompletePromise.succeed(())
            } catch {
                validationCompletePromise.fail(error)
            }
        }
    }
}

private final class SSHCredentialAuthDelegate: NIOSSHClientUserAuthenticationDelegate, @unchecked Sendable {
    private enum Credential: Sendable {
        case password(String)
        case privateKey(NIOSSHPrivateKey)
        case tailscaleSSH
    }

    private let username: String
    private let credential: Credential
    private var attempted = false

    init(username: String, password: String) {
        self.username = username
        self.credential = .password(password)
    }

    init(username: String, privateKey: NIOSSHPrivateKey) {
        self.username = username
        self.credential = .privateKey(privateKey)
    }

    init(tailscaleUsername username: String) {
        self.username = username
        self.credential = .tailscaleSSH
    }

    func nextAuthenticationType(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    ) {
        guard !attempted else {
            nextChallengePromise.fail(
                RuntimeError.authenticationFailed(reason: "Server rejected credentials for '\(username)'.")
            )
            return
        }
        attempted = true

        switch credential {
        case .password(let password):
            guard availableMethods.contains(.password) else {
                let guidance = availableMethods.contains(.publicKey)
                    ? "Server disabled password auth (e.g. macOS/PAM keyboard-interactive only). Switch this host to a global SSH Key in Settings > SSH Keys & SSH Hosts."
                    : "Server does not allow password authentication."
                nextChallengePromise.fail(RuntimeError.authenticationFailed(reason: guidance))
                return
            }
            nextChallengePromise.succeed(
                NIOSSHUserAuthenticationOffer(
                    username: username,
                    serviceName: "",
                    offer: .password(.init(password: password))
                )
            )

        case .privateKey(let privateKey):
            guard availableMethods.contains(.publicKey) else {
                nextChallengePromise.fail(
                    RuntimeError.authenticationFailed(reason: "Server does not allow publickey authentication.")
                )
                return
            }
            nextChallengePromise.succeed(
                NIOSSHUserAuthenticationOffer(
                    username: username,
                    serviceName: "",
                    offer: .privateKey(.init(privateKey: privateKey))
                )
            )

        case .tailscaleSSH:
            nextChallengePromise.succeed(
                NIOSSHUserAuthenticationOffer(
                    username: username,
                    serviceName: "",
                    offer: .none
                )
            )
        }
    }
}

// MARK: - Auth Ready, Viability & Connection Error Observer Handler

private final class SSHConnectionLifecycleHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = Any

    private var authPromise: EventLoopPromise<Void>?
    private let onDisconnect: @Sendable (String?) -> Void
    private var disconnected = false

    init(
        authPromise: EventLoopPromise<Void>,
        onDisconnect: @escaping @Sendable (String?) -> Void
    ) {
        self.authPromise = authPromise
        self.onDisconnect = onDisconnect
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if event is UserAuthSuccessEvent {
            authPromise?.succeed(())
            authPromise = nil
        } else if let viability = event as? NIOTSNetworkEvents.ViabilityUpdate, !viability.isViable {
            // Network.framework reported the underlying iOS network path is no longer viable.
            if let promise = authPromise {
                authPromise = nil
                promise.fail(RuntimeError.connectionLost(reason: "Network connection became non-viable."))
            }
            context.close(promise: nil)
            notifyDisconnect(reason: "Network connection became non-viable.")
        }
        context.fireUserInboundEventTriggered(event)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        if let promise = authPromise {
            authPromise = nil
            promise.fail(error)
        }
        context.close(promise: nil)
        notifyDisconnect(reason: error.localizedDescription)
    }

    func channelInactive(context: ChannelHandlerContext) {
        if let promise = authPromise {
            authPromise = nil
            promise.fail(RuntimeError.connectionLost(reason: "SSH connection closed during handshake."))
        }
        notifyDisconnect(reason: nil)
        context.fireChannelInactive()
    }

    private func notifyDisconnect(reason: String?) {
        guard !disconnected else { return }
        disconnected = true
        onDisconnect(reason)
    }
}

// MARK: - NIO SFTP Subsystem Channel Transport

private final class NIOSSHSFTPChannelHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = SSHChannelData

    private let continuation: AsyncThrowingStream<Data, Error>.Continuation

    init(continuation: AsyncThrowingStream<Data, Error>.Continuation) {
        self.continuation = continuation
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let sshData = unwrapInboundIn(data)
        guard sshData.type == .channel, case .byteBuffer(var buf) = sshData.data else {
            return
        }
        if let bytes = buf.readData(length: buf.readableBytes), !bytes.isEmpty {
            continuation.yield(bytes)
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        continuation.finish(throwing: error)
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        continuation.finish()
        context.fireChannelInactive()
    }
}

private final class NIOSSHSFTPByteTransport: SSHSFTPByteTransport, @unchecked Sendable {
    let incomingData: AsyncThrowingStream<Data, Error>
    private let channel: any Channel

    init(channel: any Channel, incomingData: AsyncThrowingStream<Data, Error>) {
        self.channel = channel
        self.incomingData = incomingData
    }

    func send(_ data: Data) async throws {
        var buffer = channel.allocator.buffer(capacity: data.count)
        buffer.writeBytes(data)
        let payload = SSHChannelData(type: .channel, data: .byteBuffer(buffer))
        try await channel.writeAndFlush(payload).get()
    }

    func close() async {
        try? await channel.close().get()
    }
}

// MARK: - Single-Host Multiplexed SSH Connection Manager

/// Owns a single multiplexed `NIOSSH` TCP connection (`NIOTSConnectionBootstrap`) for one `SSHHostProfile`.
/// All workspaces, agent turns, SFTP requests, PTYs, and port forwards targeting this host share one connection.
actor SSHConnectionManager {
    private static let sharedEventLoopGroup = NIOTSEventLoopGroup()
    private static let channelOpenTimeout: Duration = .seconds(15)

    nonisolated let hostID: SSHHostID
    private let configStore: SSHConfigStore
    private let tailscaleService: TailscaleService?
    private let draftProfileOverride: SSHHostProfile?
    private let passwordOverride: String?
    private let onVerifiedHostKey: (@Sendable (SSHTrustedHostKey) -> Void)?

    private var connectionGeneration: UInt64 = 0
    private var activeChannel: (any Channel)?
    private var sftpClient: SSHSFTPClient?
    private var inFlightConnect: (token: UUID, task: Task<any Channel, Error>)?
    private var inFlightSFTPConnect: (token: UUID, task: Task<SSHSFTPClient, Error>)?
    private var onDisconnectHandler: (@Sendable (String?) -> Void)?

    init(
        hostID: SSHHostID,
        configStore: SSHConfigStore,
        tailscaleService: TailscaleService? = nil,
        draftProfileOverride: SSHHostProfile? = nil,
        passwordOverride: String? = nil,
        onVerifiedHostKey: (@Sendable (SSHTrustedHostKey) -> Void)? = nil
    ) {
        self.hostID = hostID
        self.configStore = configStore
        self.tailscaleService = tailscaleService
        self.draftProfileOverride = draftProfileOverride
        self.passwordOverride = passwordOverride
        self.onVerifiedHostKey = onVerifiedHostKey
    }

    func setOnDisconnect(_ handler: (@Sendable (String?) -> Void)?) {
        self.onDisconnectHandler = handler
    }

    var isConnected: Bool {
        activeChannel?.isActive == true
    }

    func currentProfile() async throws -> SSHHostProfile {
        if let draftProfileOverride {
            return draftProfileOverride
        }
        guard let profile = await configStore.snapshot().host(for: hostID) else {
            throw RuntimeError.bootFailed(reason: "SSH host profile '\(hostID.uuidString.lowercased())' was removed.")
        }
        return profile
    }

    /// Non-destructive connectivity probe opening a short-lived independent SSH connection
    /// without disturbing active terminals, port forwards, or agent sessions on this host.
    /// Supports both persisted hosts and unsaved editor drafts (via `passwordOverride`).
    @discardableResult
    static func testConnectivity(
        profile: SSHHostProfile,
        passwordOverride: String? = nil,
        configStore: SSHConfigStore,
        tailscaleService: TailscaleService? = nil
    ) async throws -> SSHConnectivityTestResult {
        let verifiedKeyBox = OSAllocatedUnfairLock<SSHTrustedHostKey?>(initialState: nil)
        let probeManager = SSHConnectionManager(
            hostID: profile.id,
            configStore: configStore,
            tailscaleService: tailscaleService,
            draftProfileOverride: profile,
            passwordOverride: passwordOverride,
            onVerifiedHostKey: { key in
                verifiedKeyBox.withLock { $0 = key }
            }
        )
        defer {
            Task { await probeManager.disconnect() }
        }
        let clock = ContinuousClock()
        let started = clock.now
        _ = try await probeManager.ensureConnected()
        let alive = await probeManager.probeLiveness(timeout: .seconds(5))
        guard alive else {
            throw RuntimeError.connectionLost(reason: "SSH liveness probe failed.")
        }
        let elapsed = started.duration(to: clock.now)
        let ms = Int(elapsed.components.seconds * 1_000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
        let verifiedKey = verifiedKeyBox.withLock { $0 }
        return SSHConnectivityTestResult(
            latencyMilliseconds: max(1, ms),
            trustedHostKey: verifiedKey
        )
    }

    /// Single-flight connection establishment returning the authenticated multiplexed parent `Channel`.
    func ensureConnected() async throws -> any Channel {
        if let channel = activeChannel, channel.isActive {
            return channel
        }
        if let inFlight = inFlightConnect {
            return try await inFlight.task.value
        }

        let token = UUID()
        let generation = connectionGeneration &+ 1
        connectionGeneration = generation

        let task = Task<any Channel, Error> { [weak self] in
            guard let self else {
                throw RuntimeError.connectionLost(reason: "SSHConnectionManager deallocated.")
            }
            return try await self.performConnect(generation: generation)
        }
        inFlightConnect = (token, task)
        defer {
            if inFlightConnect?.token == token {
                inFlightConnect = nil
            }
        }
        return try await task.value
    }

    /// Performs an actual round-trip wire probe over the active SSH connection to detect half-open
    /// TCP sockets (e.g. after iOS background suspension, Wi-Fi/Cellular switches, or NAT expiry).
    /// Returns `false` and tears down the dead connection if the probe fails or times out.
    func probeLiveness(timeout: Duration = .seconds(5)) async -> Bool {
        guard let parent = activeChannel, parent.isActive else {
            return false
        }
        let probedGeneration = connectionGeneration

        if let sftp = sftpClient, await sftp.isOpen {
            do {
                _ = try await sftp.realpath(at: ".", timeout: timeout)
                return connectionGeneration == probedGeneration && activeChannel?.isActive == true
            } catch {
                await handleTransportInactive(
                    generation: probedGeneration,
                    reason: "SSH liveness probe failed: \(error.localizedDescription)"
                )
                return false
            }
        }

        // No active SFTP subsystem yet: verify transport round-trip by opening and immediately
        // closing a lightweight session channel within `timeout`.
        do {
            let probeChannel = try await createChildChannel(
                on: parent,
                channelType: .session,
                timeout: timeout
            ) { child in
                child.eventLoop.makeSucceededFuture(())
            }
            try? await probeChannel.close().get()
            return connectionGeneration == probedGeneration && activeChannel?.isActive == true
        } catch {
            await handleTransportInactive(
                generation: probedGeneration,
                reason: "SSH liveness probe timed out or failed: \(error.localizedDescription)"
            )
            return false
        }
    }

    func openSessionChannel(
        channelInitializer: @escaping @Sendable (any Channel) -> EventLoopFuture<Void>
    ) async throws -> any Channel {
        let parent = try await ensureConnected()
        return try await createChildChannel(
            on: parent,
            channelType: .session,
            timeout: Self.channelOpenTimeout,
            initializer: channelInitializer
        )
    }

    func openDirectTCPIPChannel(
        targetHost: String,
        targetPort: Int,
        originatorAddress: SocketAddress,
        channelInitializer: @escaping @Sendable (any Channel) -> EventLoopFuture<Void>
    ) async throws -> any Channel {
        let parent = try await ensureConnected()
        let spec = SSHChannelType.DirectTCPIP(
            targetHost: targetHost,
            targetPort: targetPort,
            originatorAddress: originatorAddress
        )
        return try await createChildChannel(
            on: parent,
            channelType: .directTCPIP(spec),
            timeout: Self.channelOpenTimeout,
            initializer: channelInitializer
        )
    }

    /// Returns the single persistent SFTP v3 client on this multiplexed connection,
    /// using single-flight deduplication and auto-healing if the remote `sftp-server` exited.
    func ensureSFTPClient() async throws -> SSHSFTPClient {
        if let existing = sftpClient, activeChannel?.isActive == true, await existing.isOpen {
            return existing
        }
        if let inFlight = inFlightSFTPConnect {
            return try await inFlight.task.value
        }

        if let stale = sftpClient {
            sftpClient = nil
            await stale.close()
        }

        let token = UUID()
        let generation = connectionGeneration
        let task = Task<SSHSFTPClient, Error> { [weak self] in
            guard let self else {
                throw RuntimeError.connectionLost(reason: "SSHConnectionManager deallocated.")
            }
            return try await self.performOpenSFTPClient(expectedGeneration: generation)
        }
        inFlightSFTPConnect = (token, task)
        defer {
            if inFlightSFTPConnect?.token == token {
                inFlightSFTPConnect = nil
            }
        }
        return try await task.value
    }

    func invalidateSFTPClient() async {
        inFlightSFTPConnect?.task.cancel()
        inFlightSFTPConnect = nil
        if let existing = sftpClient {
            sftpClient = nil
            await existing.close()
        }
    }

    func disconnect() async {
        // Bump generation immediately so any in-flight connect or old channelInactive callback
        // is ignored and can never resurrect or clobber a future connection.
        connectionGeneration &+= 1
        inFlightConnect?.task.cancel()
        inFlightConnect = nil
        inFlightSFTPConnect?.task.cancel()
        inFlightSFTPConnect = nil
        if let sftp = sftpClient {
            sftpClient = nil
            await sftp.close()
        }
        if let channel = activeChannel {
            activeChannel = nil
            try? await SSHNIOAsync.awaitFuture(channel.close(), timeout: .seconds(2))
        }
    }

    static var eventLoopGroup: NIOTSEventLoopGroup {
        sharedEventLoopGroup
    }

    // MARK: - Private Connect & SFTP Implementation

    private func performOpenSFTPClient(expectedGeneration _: UInt64) async throws -> SSHSFTPClient {
        let parent = try await ensureConnected()
        let connectGeneration = self.connectionGeneration

        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        let channel = try await createChildChannel(
            on: parent,
            channelType: .session,
            timeout: Self.channelOpenTimeout
        ) { childChannel in
            childChannel.pipeline.addHandler(NIOSSHSFTPChannelHandler(continuation: continuation))
        }

        let subsystemPromise = channel.eventLoop.makePromise(of: Void.self)
        channel.triggerUserOutboundEvent(
            SSHChannelRequestEvent.SubsystemRequest(subsystem: "sftp", wantReply: true),
            promise: subsystemPromise
        )
        do {
            try await Self.awaitFuture(subsystemPromise.futureResult, timeout: Self.channelOpenTimeout)
        } catch {
            try? await channel.close().get()
            throw RuntimeError.ioFailure(
                operation: "sftp.subsystem",
                path: nil,
                reason: "Remote SSH server failed to start 'sftp' subsystem: \(error.localizedDescription)"
            )
        }

        let transport = NIOSSHSFTPByteTransport(channel: channel, incomingData: stream)
        let client = SSHSFTPClient(
            transport: transport,
            onClosed: { [weak self] in
                Task { [weak self] in
                    await self?.clearClosedSFTPClient(generation: connectGeneration)
                }
            }
        )
        do {
            try await client.initialize(timeout: Self.channelOpenTimeout)
            guard self.connectionGeneration == connectGeneration, self.activeChannel?.isActive == true else {
                await client.close()
                throw RuntimeError.connectionLost(reason: "SSH connection changed while opening SFTP subsystem.")
            }
            self.sftpClient = client
            return client
        } catch {
            await client.close()
            throw error
        }
    }

    private func clearClosedSFTPClient(generation: UInt64) {
        guard connectionGeneration == generation else { return }
        sftpClient = nil
    }

    private func performConnect(generation: UInt64) async throws -> any Channel {
        let profile = try await currentProfile()
        guard !profile.hostname.isEmpty else {
            throw RuntimeError.bootFailed(reason: "SSH hostname must not be empty.")
        }
        guard !profile.username.isEmpty else {
            throw RuntimeError.bootFailed(reason: "SSH username must not be empty.")
        }

        let userAuthDelegate: SSHCredentialAuthDelegate
        switch profile.authMethod {
        case .password:
            let resolvedPassword: String?
            if let passwordOverride, !passwordOverride.isEmpty {
                resolvedPassword = passwordOverride
            } else {
                resolvedPassword = try await configStore.readCredential(for: profile)
            }
            guard let rawPassword = resolvedPassword, !rawPassword.isEmpty else {
                throw RuntimeError.authenticationFailed(
                    reason: "No SSH password stored in Keychain for '\(profile.displayName)'."
                )
            }
            userAuthDelegate = SSHCredentialAuthDelegate(username: profile.username, password: rawPassword)

        case .keyReference(let keyID):
            guard let keyProfile = configStore.key(id: keyID) else {
                throw RuntimeError.authenticationFailed(
                    reason: "The SSH key assigned to '\(profile.displayName)' was not found in your global SSH key library."
                )
            }
            guard let rawSecret = try await configStore.readCredential(for: profile), !rawSecret.isEmpty else {
                throw RuntimeError.authenticationFailed(
                    reason: "No private key stored in Keychain for SSH key '\(keyProfile.displayName)'."
                )
            }
            let parsed = try SSHKeyCodec.parseOpenSSHPrivateKey(rawSecret)
            let nioKey: NIOSSHPrivateKey
            switch parsed {
            case .ed25519(let k): nioKey = NIOSSHPrivateKey(ed25519Key: k)
            case .p256(let k): nioKey = NIOSSHPrivateKey(p256Key: k)
            case .p384(let k): nioKey = NIOSSHPrivateKey(p384Key: k)
            case .p521(let k): nioKey = NIOSSHPrivateKey(p521Key: k)
            }
            userAuthDelegate = SSHCredentialAuthDelegate(username: profile.username, privateKey: nioKey)

        case .tailscaleSSH:
            userAuthDelegate = SSHCredentialAuthDelegate(tailscaleUsername: profile.username)
        }

        let tailscaleProxyEndpoints: TailscaleLoopbackEndpoints?
        switch profile.transportMode {
        case .direct:
            tailscaleProxyEndpoints = nil
        case .tailscale:
            guard let ep = tailscaleService?.activeLoopbackEndpoints() else {
                throw RuntimeError.bootFailed(
                    reason: "Host '\(profile.displayName)' requires Tailscale, but Tailscale is not connected. Enable and sign in under Settings > Tailscale."
                )
            }
            tailscaleProxyEndpoints = ep
        case .auto:
            if let service = tailscaleService,
               service.shouldProxyHost(profile.hostname),
               let ep = service.activeLoopbackEndpoints() {
                tailscaleProxyEndpoints = ep
            } else {
                tailscaleProxyEndpoints = nil
            }
        }

        let serverAuthDelegate = SSHHostKeyVerifierDelegate(
            profile: profile,
            configStore: configStore,
            onVerifiedHostKey: onVerifiedHostKey
        )

        let group = Self.sharedEventLoopGroup
        let eventLoop = group.next()
        let authPromise = eventLoop.makePromise(of: Void.self)

        let disconnectCallback: @Sendable (String?) -> Void = { [weak self] reason in
            Task { [weak self] in
                await self?.handleTransportInactive(generation: generation, reason: reason)
            }
        }

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.enableKeepalive = true
        tcpOptions.keepaliveIdle = max(10, profile.keepAliveIntervalSeconds)
        tcpOptions.keepaliveInterval = 10
        tcpOptions.keepaliveCount = 3
        tcpOptions.noDelay = true

        let targetHost = profile.hostname
        let targetPort = profile.port
        let bootstrap = NIOTSConnectionBootstrap(group: eventLoop)
            .tcpOptions(tcpOptions)
            .connectTimeout(.seconds(Int64(profile.connectTimeoutSeconds)))
            .channelInitializer { channel in
                let clientConfig = SSHClientConfiguration(
                    userAuthDelegate: userAuthDelegate,
                    serverAuthDelegate: serverAuthDelegate
                )
                let sshHandler = NIOSSHHandler(
                    role: .client(clientConfig),
                    allocator: channel.allocator,
                    inboundChildChannelInitializer: nil
                )
                let lifecycleHandler = SSHConnectionLifecycleHandler(
                    authPromise: authPromise,
                    onDisconnect: disconnectCallback
                )
                return channel.eventLoop.makeCompletedFuture {
                    if let ep = tailscaleProxyEndpoints {
                        let socksHandler = NIOSOCKS5ClientHandler(
                            targetHost: targetHost,
                            targetPort: targetPort,
                            username: ep.proxyUsername,
                            password: ep.proxyPassword
                        )
                        try channel.pipeline.syncOperations.addHandler(socksHandler)
                    }
                    try channel.pipeline.syncOperations.addHandler(sshHandler)
                    try channel.pipeline.syncOperations.addHandler(lifecycleHandler)
                }
            }

        let connectTimeout = Duration.seconds(profile.connectTimeoutSeconds)
        let connectHost = tailscaleProxyEndpoints != nil ? "127.0.0.1" : profile.hostname
        let connectPort = tailscaleProxyEndpoints.map { Int($0.socksPort) } ?? Int(profile.port)
        let channel: any Channel
        do {
            let connectFuture = bootstrap.connect(host: connectHost, port: connectPort)
            channel = try await Self.awaitFuture(connectFuture, timeout: connectTimeout)
        } catch is CancellationError {
            authPromise.fail(CancellationError())
            throw CancellationError()
        } catch {
            authPromise.fail(error)
            throw RuntimeError.bootFailed(
                reason: "Unable to connect to \(profile.hostname):\(profile.port): \(error.localizedDescription)"
            )
        }

        let authTimeout = Duration.seconds(max(20, profile.connectTimeoutSeconds))
        do {
            try await Self.awaitFuture(authPromise.futureResult, timeout: authTimeout)
        } catch is CancellationError {
            try? await channel.close().get()
            throw CancellationError()
        } catch let runtimeErr as RuntimeError {
            try? await channel.close().get()
            throw runtimeErr
        } catch {
            try? await channel.close().get()
            throw RuntimeError.authenticationFailed(reason: error.localizedDescription)
        }

        // Guard against `disconnect()` or a newer connect having superseded this generation while awaiting.
        guard !Task.isCancelled, self.connectionGeneration == generation else {
            try? await channel.close().get()
            throw CancellationError()
        }

        self.activeChannel = channel
        return channel
    }

    private func handleTransportInactive(generation: UInt64, reason: String?) async {
        // Ignore stale disconnect notifications from already-replaced connections.
        guard generation == connectionGeneration else { return }
        let staleChannel = activeChannel
        activeChannel = nil
        inFlightSFTPConnect?.task.cancel()
        inFlightSFTPConnect = nil
        if let sftp = sftpClient {
            sftpClient = nil
            await sftp.close()
        }
        // Actively close the dead parent transport so all multiplexed child exec/PTY channels
        // receive `channelInactive` immediately instead of hanging until their individual timeouts.
        if let staleChannel, staleChannel.isActive {
            staleChannel.close(promise: nil)
        }
        if staleChannel != nil {
            onDisconnectHandler?(reason)
        }
    }

    private func createChildChannel(
        on parent: any Channel,
        channelType: SSHChannelType,
        timeout: Duration,
        initializer: @escaping @Sendable (any Channel) -> EventLoopFuture<Void>
    ) async throws -> any Channel {
        let future = parent.pipeline.handler(type: NIOSSHHandler.self).flatMap { sshHandler in
            let promise = parent.eventLoop.makePromise(of: Channel.self)
            sshHandler.createChannel(promise, channelType: channelType) { child, _ in
                // Enable RFC-compliant half-closure across all exec/SFTP/PTY/direct-tcpip child channels
                // so remote EOF never prematurely tears down the reverse direction.
                child.setOption(ChannelOptions.allowRemoteHalfClosure, value: true).flatMap {
                    initializer(child)
                }
            }
            return promise.futureResult
        }
        return try await SSHNIOAsync.awaitFuture(future, timeout: timeout)
    }

    private static func awaitFuture<T: Sendable>(
        _ future: EventLoopFuture<T>,
        timeout: Duration
    ) async throws -> T {
        try await SSHNIOAsync.awaitFuture(future, timeout: timeout)
    }
}

/// Shared timeout- and cancellation-aware NIO `EventLoopFuture` bridge for all SSH transports.
enum SSHNIOAsync {
    static func awaitFuture<T: Sendable>(
        _ future: EventLoopFuture<T>,
        timeout: Duration
    ) async throws -> T {
        try Task.checkCancellation()
        let gate = FutureRaceGate<T>()
        let timeoutTask = Task {
            do {
                try await Task.sleep(for: timeout)
                gate.finish(with: .failure(RuntimeError.timedOut(after: timeout)))
            } catch {}
        }
        defer { timeoutTask.cancel() }

        future.whenComplete { result in
            gate.finish(with: result)
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                gate.install(continuation)
            }
        } onCancel: {
            gate.finish(with: .failure(CancellationError()))
        }
    }
}

private final class FutureRaceGate<T: Sendable>: Sendable {
    private struct State: Sendable {
        var continuation: CheckedContinuation<T, Error>?
        var result: Result<T, Error>?
        var isResumed: Bool = false
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    func install(_ continuation: CheckedContinuation<T, Error>) {
        let immediate: Result<T, Error>? = lock.withLock { state in
            if let existing = state.result, !state.isResumed {
                state.isResumed = true
                return existing
            }
            state.continuation = continuation
            return nil
        }
        if let immediate {
            continuation.resume(with: immediate)
        }
    }

    func finish(with result: Result<T, Error>) {
        let cont: CheckedContinuation<T, Error>? = lock.withLock { state in
            guard !state.isResumed, state.result == nil else { return nil }
            if let existing = state.continuation {
                state.continuation = nil
                state.isResumed = true
                return existing
            }
            state.result = result
            return nil
        }
        cont?.resume(with: result)
    }
}
