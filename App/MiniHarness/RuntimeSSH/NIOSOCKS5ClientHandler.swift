import Darwin
import Foundation
import MiniRuntimeSPI
import NIOCore

/// Lightweight SwiftNIO RFC 1928 + RFC 1929 SOCKS5 client handshake handler.
///
/// Prepended ahead of `NIOSSHHandler` when dialing an SSH host through `TailscaleService`'s
/// loopback SOCKS5 server. Buffers downstream SSH writes until the SOCKS5 `CONNECT` succeeds,
/// then removes itself from the pipeline for zero steady-state overhead.
final class NIOSOCKS5ClientHandler: ChannelDuplexHandler, RemovableChannelHandler {
    typealias InboundIn = ByteBuffer
    typealias InboundOut = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private enum State {
        case idle
        case awaitingMethodSelection
        case awaitingAuthResponse
        case awaitingConnectReply
        case established
        case failed
    }

    private let targetHost: String
    private let targetPort: UInt16
    private let username: String
    private let password: String

    private var state: State = .idle
    private var readBuffer: ByteBuffer?
    private var bufferedWrites: [(data: NIOAny, promise: EventLoopPromise<Void>?)] = []
    private var pendingFlush = false
    private var handshakePromise: EventLoopPromise<Void>?

    init(
        targetHost: String,
        targetPort: UInt16,
        username: String,
        password: String,
        handshakePromise: EventLoopPromise<Void>? = nil
    ) {
        self.targetHost = targetHost
        self.targetPort = targetPort
        self.username = username
        self.password = password
        self.handshakePromise = handshakePromise
    }

    func channelActive(context: ChannelHandlerContext) {
        guard state == .idle else {
            context.fireChannelActive()
            return
        }
        state = .awaitingMethodSelection

        // RFC 1928 greeting: VER=5, NMETHODS=1, METHOD=0x02 (Username/Password)
        var buf = context.channel.allocator.buffer(capacity: 3)
        buf.writeBytes([0x05, 0x01, 0x02])
        context.writeAndFlush(wrapOutboundOut(buf), promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        if state != .established && state != .failed {
            failHandshake(
                context: context,
                error: RuntimeError.connectionLost(reason: "Tailscale SOCKS5 tunnel closed during handshake.")
            )
        }
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        if state != .established && state != .failed {
            failHandshake(context: context, error: error)
            return
        }
        context.fireErrorCaught(error)
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        switch state {
        case .established:
            context.write(data, promise: promise)
        case .failed:
            promise?.fail(RuntimeError.connectionLost(reason: "Tailscale SOCKS5 handshake failed."))
        default:
            bufferedWrites.append((data, promise))
        }
    }

    func flush(context: ChannelHandlerContext) {
        if state == .established {
            context.flush()
        } else if state != .failed {
            pendingFlush = true
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var incoming = unwrapInboundIn(data)
        if state == .established {
            context.fireChannelRead(wrapInboundOut(incoming))
            return
        }
        if state == .failed {
            return
        }

        if readBuffer == nil {
            readBuffer = incoming
        } else {
            readBuffer?.writeBuffer(&incoming)
        }

        processBuffer(context: context)
    }

    private func processBuffer(context: ChannelHandlerContext) {
        guard var buffer = readBuffer else { return }

        while state != .established && state != .failed {
            switch state {
            case .awaitingMethodSelection:
                guard buffer.readableBytes >= 2 else {
                    readBuffer = buffer
                    return
                }
                guard let ver = buffer.readInteger(as: UInt8.self),
                      let method = buffer.readInteger(as: UInt8.self) else {
                    readBuffer = buffer
                    return
                }
                guard ver == 0x05, method == 0x02 else {
                    failHandshake(
                        context: context,
                        error: RuntimeError.bootFailed(reason: "Tailscale SOCKS5 proxy rejected authentication method.")
                    )
                    return
                }
                guard sendAuthRequest(context: context) else { return }
                state = .awaitingAuthResponse

            case .awaitingAuthResponse:
                guard buffer.readableBytes >= 2 else {
                    readBuffer = buffer
                    return
                }
                guard let ver = buffer.readInteger(as: UInt8.self),
                      let status = buffer.readInteger(as: UInt8.self) else {
                    readBuffer = buffer
                    return
                }
                guard ver == 0x01, status == 0x00 else {
                    failHandshake(
                        context: context,
                        error: RuntimeError.authenticationFailed(reason: "Tailscale loopback SOCKS5 credentials rejected.")
                    )
                    return
                }
                guard sendConnectRequest(context: context) else { return }
                state = .awaitingConnectReply

            case .awaitingConnectReply:
                guard buffer.readableBytes >= 4 else {
                    readBuffer = buffer
                    return
                }
                let startIdx = buffer.readerIndex
                guard let ver = buffer.getInteger(at: startIdx, as: UInt8.self),
                      let rep = buffer.getInteger(at: startIdx + 1, as: UInt8.self),
                      let atyp = buffer.getInteger(at: startIdx + 3, as: UInt8.self) else {
                    readBuffer = buffer
                    return
                }

                let addrLen: Int
                switch atyp {
                case 0x01:
                    addrLen = 4
                case 0x04:
                    addrLen = 16
                case 0x03:
                    guard buffer.readableBytes >= 5,
                          let domainLen = buffer.getInteger(at: startIdx + 4, as: UInt8.self) else {
                        readBuffer = buffer
                        return
                    }
                    addrLen = 1 + Int(domainLen)
                default:
                    failHandshake(
                        context: context,
                        error: RuntimeError.bootFailed(reason: "Tailscale SOCKS5 returned unsupported address type \(atyp).")
                    )
                    return
                }

                let totalReplyLen = 4 + addrLen + 2
                guard buffer.readableBytes >= totalReplyLen else {
                    readBuffer = buffer
                    return
                }
                buffer.moveReaderIndex(forwardBy: totalReplyLen)

                guard ver == 0x05 else {
                    failHandshake(
                        context: context,
                        error: RuntimeError.bootFailed(reason: "Invalid SOCKS5 reply version \(ver).")
                    )
                    return
                }
                guard rep == 0x00 else {
                    failHandshake(
                        context: context,
                        error: RuntimeError.bootFailed(reason: Self.describeReplyError(rep, host: targetHost, port: targetPort))
                    )
                    return
                }

                state = .established
                let remaining = buffer.readableBytes > 0 ? buffer : nil
                readBuffer = nil

                handshakePromise?.succeed(())
                handshakePromise = nil

                // Notify downstream handlers (NIOSSHHandler) that the tunneled TCP stream is active,
                // flush buffered SSH bytes, deliver any trailing SSH banner bytes, and remove self.
                context.fireChannelActive()

                let pending = bufferedWrites
                bufferedWrites.removeAll()
                let shouldFlush = pendingFlush
                pendingFlush = false
                for item in pending {
                    context.write(item.data, promise: item.promise)
                }
                if shouldFlush || !pending.isEmpty {
                    context.flush()
                }
                if let remaining {
                    context.fireChannelRead(wrapInboundOut(remaining))
                }
                context.pipeline.syncOperations.removeHandler(self, promise: nil)
                return

            case .idle, .established, .failed:
                return
            }
        }

        readBuffer = buffer.readableBytes > 0 ? buffer : nil
    }

    private func sendAuthRequest(context: ChannelHandlerContext) -> Bool {
        let userBytes = Array(username.utf8)
        let passBytes = Array(password.utf8)
        guard userBytes.count <= 255, passBytes.count <= 255 else {
            failHandshake(
                context: context,
                error: RuntimeError.bootFailed(reason: "SOCKS5 credentials exceed RFC 1929 maximum length.")
            )
            return false
        }
        var buf = context.channel.allocator.buffer(capacity: 3 + userBytes.count + passBytes.count)
        buf.writeInteger(UInt8(0x01))
        buf.writeInteger(UInt8(userBytes.count))
        buf.writeBytes(userBytes)
        buf.writeInteger(UInt8(passBytes.count))
        buf.writeBytes(passBytes)
        context.writeAndFlush(wrapOutboundOut(buf), promise: nil)
        return true
    }

    private func sendConnectRequest(context: ChannelHandlerContext) -> Bool {
        let cleanHost = targetHost
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))

        var buf = context.channel.allocator.buffer(capacity: 16 + cleanHost.utf8.count)
        buf.writeBytes([0x05, 0x01, 0x00]) // VER=5, CMD=CONNECT, RSV=0

        var ipv4 = in_addr()
        var ipv6 = in6_addr()
        if cleanHost.withCString({ inet_pton(AF_INET, $0, &ipv4) }) == 1 {
            buf.writeInteger(UInt8(0x01))
            withUnsafeBytes(of: ipv4) { buf.writeBytes($0) }
        } else if cleanHost.withCString({ inet_pton(AF_INET6, $0, &ipv6) }) == 1 {
            buf.writeInteger(UInt8(0x04))
            withUnsafeBytes(of: ipv6) { buf.writeBytes($0) }
        } else {
            let domainBytes = Array(cleanHost.utf8)
            guard !domainBytes.isEmpty, domainBytes.count <= 255 else {
                failHandshake(
                    context: context,
                    error: RuntimeError.bootFailed(reason: "Invalid SSH target host '\(targetHost)' for SOCKS5.")
                )
                return false
            }
            buf.writeInteger(UInt8(0x03))
            buf.writeInteger(UInt8(domainBytes.count))
            buf.writeBytes(domainBytes)
        }

        buf.writeInteger(targetPort, endianness: .big)
        context.writeAndFlush(wrapOutboundOut(buf), promise: nil)
        return true
    }

    private func failHandshake(context: ChannelHandlerContext, error: any Error) {
        state = .failed
        readBuffer = nil
        let pending = bufferedWrites
        bufferedWrites.removeAll()
        for item in pending {
            item.promise?.fail(error)
        }
        handshakePromise?.fail(error)
        handshakePromise = nil
        context.fireErrorCaught(error)
        context.close(promise: nil)
    }

    private static func describeReplyError(_ rep: UInt8, host: String, port: UInt16) -> String {
        switch rep {
        case 0x02: return "Tailscale SOCKS5 connection not allowed by ruleset for \(host):\(port)."
        case 0x03: return "Tailnet network unreachable for \(host):\(port)."
        case 0x04: return "Tailnet host '\(host)' is unreachable or offline."
        case 0x05: return "Connection refused by \(host):\(port) over Tailscale."
        case 0x06: return "Tailscale connection timed out for \(host):\(port)."
        default:   return "Tailscale SOCKS5 proxy failed (code \(rep)) connecting to \(host):\(port)."
        }
    }
}
