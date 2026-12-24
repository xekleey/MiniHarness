import Foundation
import Testing
@testable import MiniTerminalUI

@Suite("ANSIParser")
struct ANSIParserTests {
    @Test("Splits multi-byte UTF-8 CJK and Emoji across 1-byte chunks identically to whole buffer")
    func byteByByteUTF8AndCSI() {
        let payload = Data("\u{1B}[38;2;255;128;64m你好世界🚀\u{1B}[0m\r\n".utf8)

        var wholeParser = ANSIParser()
        let wholeActions = wholeParser.parse(payload)

        var streamingParser = ANSIParser()
        var streamedActions: [ANSIAction] = []
        for byte in payload {
            streamingParser.feed(Data([byte])) { streamedActions.append($0) }
        }

        #expect(streamedActions == wholeActions)
        #expect(streamedActions.contains(.csiDispatch(
            prefix: nil,
            params: [
                CSIParameter(value: 38),
                CSIParameter(value: 2),
                CSIParameter(value: 255),
                CSIParameter(value: 128),
                CSIParameter(value: 64),
            ],
            intermediates: [],
            final: 0x6D
        )))
        #expect(streamedActions.contains(.print("你")))
        #expect(streamedActions.contains(.print("好")))
        #expect(streamedActions.contains(.print("🚀")))
    }

    @Test("Parses ISO-8613-6 colon subparameters and DEC private prefixes")
    func colonSubparametersAndPrivateCSI() {
        var parser = ANSIParser()
        let actions = parser.parse(Data("\u{1B}[38:2::10:20:30m\u{1B}[?1049h\u{1B}[2 q".utf8))

        #expect(actions == [
            .csiDispatch(
                prefix: nil,
                params: [CSIParameter(value: 38, subparameters: [2, nil, 10, 20, 30])],
                intermediates: [],
                final: 0x6D
            ),
            .csiDispatch(
                prefix: 0x3F,
                params: [CSIParameter(value: 1049)],
                intermediates: [],
                final: 0x68
            ),
            .csiDispatch(
                prefix: nil,
                params: [CSIParameter(value: 2)],
                intermediates: [0x20],
                final: 0x71
            ),
        ])
    }

    @Test("Parses OSC sequences terminated by BEL or ST with UTF-8 payloads and enforces payload bound")
    func oscSequencesAndBounds() {
        var parser = ANSIParser()
        let seq = Data("\u{1B}]0;终端标题 🚀\u{07}\u{1B}]8;;https://example.com\u{1B}\\".utf8)
        let actions = parser.parse(seq)

        #expect(actions == [
            .oscDispatch(command: 0, payload: "终端标题 🚀"),
            .oscDispatch(command: 8, payload: ";https://example.com"),
        ])

        // Verify oversized OSC payload is bounded cleanly without crashing or dropping subsequent text.
        let hugePayload = "\u{1B}]2;" + String(repeating: "A", count: 10_000) + "\u{07}OK"
        let hugeActions = parser.parse(Data(hugePayload.utf8))
        #expect(hugeActions.count == 3) // OSC + 'O' + 'K'
        if case .oscDispatch(let cmd, let text) = hugeActions[0] {
            #expect(cmd == 2)
            #expect(text.utf8.count <= 4_096)
        } else {
            Issue.record("Expected OSC dispatch action")
        }
        #expect(hugeActions[1] == .print("O"))
        #expect(hugeActions[2] == .print("K"))
    }

    @Test("Flushes incomplete UTF-8 with U+FFFD when interrupted by ESC or C0 control")
    func incompleteUTF8InterruptedByEscape() {
        var parser = ANSIParser()
        // First 2 bytes of 3-byte UTF-8 '中' (E4 B8 AD), immediately interrupted by ESC [ 0 m
        let raw = Data([0xE4, 0xB8, 0x1B, 0x5B, 0x30, 0x6D, 0x41])
        let actions = parser.parse(raw)

        #expect(actions == [
            .print("\u{FFFD}"),
            .csiDispatch(prefix: nil, params: [CSIParameter(value: 0)], intermediates: [], final: 0x6D),
            .print("A"),
        ])
    }

    @Test("Ignores DCS, malformed DCS (dcsIgnore), and APC strings cleanly until ST without leaking payload into ground state")
    func ignoresDCSAndAPC() {
        var parser = ANSIParser()
        // Include a malformed DCS with mid-parameter '?' (enters dcsIgnore) followed by ST (ESC \).
        let raw = Data("A\u{1B}P1$r0m\u{1B}\\B\u{1B}P1?2ignored\u{1B}\\C\u{1B}_Ga=T,f=100;AAAA\u{1B}\\D".utf8)
        let actions = parser.parse(raw)

        #expect(actions == [.print("A"), .print("B"), .print("C"), .print("D")])
    }
}
