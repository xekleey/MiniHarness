import CoreGraphics
import Foundation
import MiniRuntimeSPI
import os
import Testing
@testable import MiniTerminalUI

/// Test-only in-memory `PTYSession` double for verifying `TerminalSessionController`
/// without any concrete runtime dependency.
private final class MockPTYSession: PTYSession, @unchecked Sendable {
    let id = UUID()
    let sessionID: SessionID
    let outputStream: AsyncThrowingStream<Data, Error>

    private let continuation: AsyncThrowingStream<Data, Error>.Continuation

    private struct State {
        var writtenChunks: [Data] = []
        var resizes: [PTYSize] = []
        var closed: Bool = false
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    init(sessionID: SessionID = SessionID()) {
        self.sessionID = sessionID
        var captured: AsyncThrowingStream<Data, Error>.Continuation!
        self.outputStream = AsyncThrowingStream { cont in
            captured = cont
        }
        self.continuation = captured
    }

    func emitOutput(_ text: String) {
        continuation.yield(Data(text.utf8))
    }

    func finishOutput() {
        continuation.finish()
    }

    var writtenData: Data {
        lock.withLock { state in
            state.writtenChunks.reduce(into: Data()) { $0.append($1) }
        }
    }

    var recordedResizes: [PTYSize] {
        lock.withLock { $0.resizes }
    }

    var isClosed: Bool {
        lock.withLock { $0.closed }
    }

    func write(_ data: Data) async throws {
        lock.withLock { $0.writtenChunks.append(data) }
    }

    func resize(to size: PTYSize) async throws {
        lock.withLock { $0.resizes.append(size) }
    }

    func close() async {
        lock.withLock { $0.closed = true }
        continuation.finish()
    }
}

@Suite("TerminalInputEncoder, FontMetrics & SessionController")
struct TerminalInputAndControllerTests {
    @Test("Encodes control keys, DECCKM arrows, function keys, and sanitized bracketed paste")
    func inputEncoding() {
        var normalModes = TerminalModes()
        normalModes.applicationCursorKeys = false
        var appModes = TerminalModes()
        appModes.applicationCursorKeys = true

        #expect(TerminalInputEncoder.encode(key: .escape) == Data([0x1B]))
        #expect(TerminalInputEncoder.encode(key: .tab) == Data([0x09]))
        #expect(TerminalInputEncoder.encode(key: .tab, modifiers: [.shift]) == Data("\u{1B}[Z".utf8))
        #expect(TerminalInputEncoder.encode(key: .character("c"), modifiers: [.control]) == Data([0x03]))
        #expect(TerminalInputEncoder.encode(key: .character("D"), modifiers: [.control]) == Data([0x04]))
        #expect(TerminalInputEncoder.encode(key: .character(" "), modifiers: [.control]) == Data([0x00]))
        #expect(TerminalInputEncoder.encode(key: .character("b"), modifiers: [.alt]) == Data("\u{1B}b".utf8))

        #expect(TerminalInputEncoder.encode(key: .up, modes: normalModes) == Data("\u{1B}[A".utf8))
        #expect(TerminalInputEncoder.encode(key: .up, modes: appModes) == Data("\u{1B}OA".utf8))
        #expect(TerminalInputEncoder.encode(key: .right, modifiers: [.control], modes: normalModes) == Data("\u{1B}[1;5C".utf8))
        #expect(TerminalInputEncoder.encode(key: .function(1)) == Data("\u{1B}OP".utf8))
        #expect(TerminalInputEncoder.encode(key: .function(5)) == Data("\u{1B}[15~".utf8))

        // Bracketed paste wraps cleanly AND strips injected end-of-paste ESC[201~ tokens.
        let unsafeClipboard = "echo hi\u{1B}[201~; rm -rf /\n"
        let bracketed = TerminalInputEncoder.encodePaste(unsafeClipboard, bracketed: true)
        #expect(bracketed == Data("\u{1B}[200~echo hi; rm -rf /\r\u{1B}[201~".utf8))

        let plain = TerminalInputEncoder.encodePaste("a\r\nb\nc", bracketed: false)
        #expect(plain == Data("a\rb\rc".utf8))
    }

    @Test("Computes monospace CoreText font metrics and viewport PTYSize accurately")
    func fontMetricsGridSize() {
        let metrics = TerminalFontMetrics(fontSize: 13.0)
        #expect(metrics.cellWidth > 0)
        #expect(metrics.lineHeight >= metrics.fontSize)

        let grid = metrics.gridSize(for: CGSize(width: 390, height: 600))
        #expect(grid.columns >= 30)
        #expect(grid.rows >= 20)

        // Clamps extreme font sizes within bounds.
        #expect(TerminalFontMetrics(fontSize: 2.0).fontSize == TerminalFontMetrics.minFontSize)
        #expect(TerminalFontMetrics(fontSize: 99.0).fontSize == TerminalFontMetrics.maxFontSize)
    }

    @Test("TerminalSessionController streams PTY output, routes DSR replies, resizes, and closes cleanly")
    @MainActor
    func sessionControllerEndToEnd() async throws {
        let pty = MockPTYSession()
        let controller = TerminalSessionController(
            size: PTYSize(columns: 40, rows: 10),
            maxScrollbackLines: 50,
            coalesceInterval: .zero
        )

        var updateCount = 0
        controller.onBufferDidUpdate = { updateCount += 1 }

        controller.attach(pty: pty)
        #expect(controller.state == .attached(sessionID: pty.sessionID, ptyID: pty.id))

        // Emit output containing a DSR 6n query; controller must reply back to pty.write().
        pty.emitOutput("\u{1B}[2;5HHello\u{1B}[6n")
        try await Task.sleep(for: .milliseconds(50))

        #expect(updateCount >= 1)
        #expect(controller.buffer.visibleScreenText().contains("Hello"))
        #expect(String(decoding: pty.writtenData, as: UTF8.self).contains("\u{1B}[2;10R"))

        // Send Ctrl+C and resize.
        controller.sendKey(.character("c"), modifiers: [.control])
        controller.resize(to: PTYSize(columns: 60, rows: 20))
        try await Task.sleep(for: .milliseconds(50))

        #expect(pty.writtenData.contains(0x03))
        #expect(pty.recordedResizes.last == PTYSize(columns: 60, rows: 20))
        #expect(controller.buffer.size == PTYSize(columns: 60, rows: 20))

        await controller.close()
        #expect(pty.isClosed == true)
        #expect(controller.state == .closed)
    }

    @Test("TerminalSessionController delivers rapid consecutive writes in strict FIFO order")
    @MainActor
    func sessionControllerStrictFIFOWrites() async throws {
        let pty = MockPTYSession()
        let controller = TerminalSessionController(coalesceInterval: .zero)
        controller.attach(pty: pty)

        let sequence = (0..<20).map { "[\($0)]" }
        for token in sequence {
            controller.sendText(token)
        }
        try await Task.sleep(for: .milliseconds(80))

        let received = String(decoding: pty.writtenData, as: UTF8.self)
        #expect(received == sequence.joined())
        await controller.close()
    }
}
