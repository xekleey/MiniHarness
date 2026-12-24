import Foundation
import MiniRuntimeSPI
import NIOCore
import NIOSSH
import NIOTransportServices
import os

// MARK: - Active Tunnel Registry (Ensures stopForwarding / stopAll closes all bridged child tunnels)

private final class ActiveTunnelRegistry: Sendable {
    private let channels = OSAllocatedUnfairLock<[ObjectIdentifier: any Channel]>(initialState: [:])

    func register(_ channel: any Channel) {
        let key = ObjectIdentifier(channel)
        channels.withLock { $0[key] = channel }
        channel.closeFuture.whenComplete { [weak self] _ in
            self?.channels.withLock { _ = $0.removeValue(forKey: key) }
        }
    }

    func closeAll() {
        let snapshot = channels.withLock { map -> [any Channel] in
            let values = Array(map.values)
            map.removeAll()
            return values
        }
        for ch in snapshot {
            ch.close(promise: nil)
        }
    }
}

// MARK: - Bidirectional Local Loopback <-> SSH direct-tcpip Bridge Handlers (with Backpressure)

private final class LocalToSSHBridgeHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private let sshChannel: any Channel

    init(sshChannel: any Channel) {
        self.sshChannel = sshChannel
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let buf = unwrapInboundIn(data)
        let payload = SSHChannelData(type: .channel, data: .byteBuffer(buf))
        if !sshChannel.isWritable {
            _ = context.channel.setOption(ChannelOptions.autoRead, value: false)
        }
        let localChannel = context.channel
        sshChannel.writeAndFlush(payload).whenComplete { _ in
            if self.sshChannel.isWritable && localChannel.isActive {
                _ = localChannel.setOption(ChannelOptions.autoRead, value: true)
            }
        }
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        if context.channel.isWritable {
            _ = sshChannel.setOption(ChannelOptions.autoRead, value: true)
        }
        context.fireChannelWritabilityChanged()
    }

    func channelInactive(context: ChannelHandlerContext) {
        sshChannel.close(promise: nil)
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        sshChannel.close(promise: nil)
        context.close(promise: nil)
    }
}

private final class SSHToLocalBridgeHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = SSHChannelData

    private let localChannel: any Channel

    init(localChannel: any Channel) {
        self.localChannel = localChannel
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let sshData = unwrapInboundIn(data)
        guard sshData.type == .channel, case .byteBuffer(let buf) = sshData.data else { return }
        if !localChannel.isWritable {
            _ = context.channel.setOption(ChannelOptions.autoRead, value: false)
        }
        let sshChannel = context.channel
        localChannel.writeAndFlush(buf).whenComplete { _ in
            if self.localChannel.isWritable && sshChannel.isActive {
                _ = sshChannel.setOption(ChannelOptions.autoRead, value: true)
            }
        }
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        if context.channel.isWritable {
            _ = localChannel.setOption(ChannelOptions.autoRead, value: true)
        }
        context.fireChannelWritabilityChanged()
    }

    func channelInactive(context: ChannelHandlerContext) {
        localChannel.close(promise: nil)
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        localChannel.close(promise: nil)
        context.close(promise: nil)
    }
}

private final class AcceptedLocalForwardHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private static let maxPendingBytes = 4 * 1024 * 1024

    private let guestPort: UInt16
    private let connectionManager: SSHConnectionManager
    private let tunnelRegistry: ActiveTunnelRegistry
    private var pendingBuffers: [ByteBuffer] = []
    private var pendingBytes = 0
    private var bridged = false
    private var closedBeforeBridge = false

    init(
        guestPort: UInt16,
        connectionManager: SSHConnectionManager,
        tunnelRegistry: ActiveTunnelRegistry
    ) {
        self.guestPort = guestPort
        self.connectionManager = connectionManager
        self.tunnelRegistry = tunnelRegistry
    }

    func channelActive(context: ChannelHandlerContext) {
        let localChannel = context.channel
        tunnelRegistry.register(localChannel)

        guard let originator = localChannel.remoteAddress ?? (try? SocketAddress(ipAddress: "127.0.0.1", port: 0)) else {
            localChannel.close(promise: nil)
            return
        }
        let targetPort = Int(guestPort)
        let manager = connectionManager
        let registry = tunnelRegistry

        Task {
            do {
                // Use "localhost" so remote sshd resolves both IPv4 (127.0.0.1) and IPv6 (::1) dev servers.
                let sshChannel = try await manager.openDirectTCPIPChannel(
                    targetHost: "localhost",
                    targetPort: targetPort,
                    originatorAddress: originator
                ) { child in
                    child.pipeline.addHandler(SSHToLocalBridgeHandler(localChannel: localChannel))
                }
                registry.register(sshChannel)

                try await localChannel.eventLoop.submit {
                    guard !self.closedBeforeBridge, localChannel.isActive else {
                        sshChannel.close(promise: nil)
                        return
                    }
                    self.bridged = true
                    let queued = self.pendingBuffers
                    self.pendingBuffers.removeAll()
                    self.pendingBytes = 0
                    try localChannel.pipeline.syncOperations.addHandler(LocalToSSHBridgeHandler(sshChannel: sshChannel))
                    for buf in queued {
                        sshChannel.writeAndFlush(SSHChannelData(type: .channel, data: .byteBuffer(buf)), promise: nil)
                    }
                    _ = localChannel.setOption(ChannelOptions.autoRead, value: true)
                }.get()
            } catch {
                localChannel.close(promise: nil)
            }
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        if bridged {
            context.fireChannelRead(data)
            return
        }
        let buf = unwrapInboundIn(data)
        pendingBytes += buf.readableBytes
        if pendingBytes > Self.maxPendingBytes {
            pendingBuffers.removeAll()
            pendingBytes = 0
            context.close(promise: nil)
            return
        }
        pendingBuffers.append(buf)
        if pendingBytes > Self.maxPendingBytes / 2 {
            _ = context.channel.setOption(ChannelOptions.autoRead, value: false)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        closedBeforeBridge = true
        pendingBuffers.removeAll()
        pendingBytes = 0
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        closedBeforeBridge = true
        pendingBuffers.removeAll()
        pendingBytes = 0
        context.close(promise: nil)
    }
}

// MARK: - SSHPortForwarder

/// Manages local loopback (`127.0.0.1:0`) listeners forwarding traffic over SSH `direct-tcpip` channels.
actor SSHPortForwarder {
    private struct ActiveForward {
        let handle: PortForwardHandle
        let listenerChannel: any Channel
        let tunnelRegistry: ActiveTunnelRegistry
    }

    private let connectionManager: SSHConnectionManager
    private var activeForwards: [UUID: ActiveForward] = [:]
    private var inFlightByGuestPort: [UInt16: Task<PortForwardHandle, Error>] = [:]

    init(connectionManager: SSHConnectionManager) {
        self.connectionManager = connectionManager
    }

    func listActiveForwards() -> [PortForwardHandle] {
        activeForwards.values.map(\.handle).sorted { $0.guestPort < $1.guestPort }
    }

    func forwardPort(guestPort: UInt16) async throws -> PortForwardHandle {
        if let existing = activeForwards.values.first(where: { $0.handle.guestPort == guestPort }),
           existing.listenerChannel.isActive {
            return existing.handle
        }
        if let inFlight = inFlightByGuestPort[guestPort] {
            return try await inFlight.value
        }

        let task = Task<PortForwardHandle, Error> { [weak self] in
            guard let self else {
                throw RuntimeError.connectionLost(reason: "SSHPortForwarder deallocated.")
            }
            return try await self.performForwardPort(guestPort: guestPort)
        }
        inFlightByGuestPort[guestPort] = task
        defer { inFlightByGuestPort.removeValue(forKey: guestPort) }
        return try await task.value
    }

    private func performForwardPort(guestPort: UInt16) async throws -> PortForwardHandle {
        _ = try await connectionManager.ensureConnected()

        let manager = self.connectionManager
        let registry = ActiveTunnelRegistry()
        let listener = try await NIOTSListenerBootstrap(group: SSHConnectionManager.eventLoopGroup)
            .childChannelInitializer { child in
                child.pipeline.addHandler(
                    AcceptedLocalForwardHandler(
                        guestPort: guestPort,
                        connectionManager: manager,
                        tunnelRegistry: registry
                    )
                )
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()

        guard let boundPort = listener.localAddress?.port, boundPort > 0 else {
            try? await listener.close().get()
            registry.closeAll()
            throw RuntimeError.ioFailure(
                operation: "forwardPort",
                path: nil,
                reason: "Failed to allocate local loopback port for guest port \(guestPort)."
            )
        }

        let handle = PortForwardHandle(guestPort: guestPort, localPort: UInt16(boundPort))
        activeForwards[handle.id] = ActiveForward(
            handle: handle,
            listenerChannel: listener,
            tunnelRegistry: registry
        )
        return handle
    }

    func stopForwarding(_ handle: PortForwardHandle) async {
        guard let removed = activeForwards.removeValue(forKey: handle.id) else { return }
        try? await removed.listenerChannel.close().get()
        removed.tunnelRegistry.closeAll()
    }

    func stopAll() async {
        for (_, task) in inFlightByGuestPort {
            task.cancel()
        }
        inFlightByGuestPort.removeAll()

        let all = Array(activeForwards.values)
        activeForwards.removeAll()
        for item in all {
            try? await item.listenerChannel.close().get()
            item.tunnelRegistry.closeAll()
        }
    }
}
