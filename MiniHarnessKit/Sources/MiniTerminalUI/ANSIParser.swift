import Foundation
import MiniRuntimeSPI

/// Structured CSI parameter supporting both semicolon-separated parameters (`38;2;R;G;B`)
/// and ISO-8613-6 colon-separated subparameters (`38:2::R:G:B`).
public struct CSIParameter: Sendable, Equatable, Hashable {
    public let value: Int?
    public let subparameters: [Int?]

    public init(value: Int?, subparameters: [Int?] = []) {
        self.value = value
        self.subparameters = subparameters
    }

    public func valueOrDefault(_ fallback: Int) -> Int {
        value ?? fallback
    }
}

/// High-level semantic actions emitted by `ANSIParser`.
public enum ANSIAction: Sendable, Equatable {
    /// Printable Unicode scalar (UTF-8 decoded across arbitrary chunk boundaries).
    case print(Unicode.Scalar)
    /// C0 control byte (e.g. `0x07` BEL, `0x08` BS, `0x09` HT, `0x0A` LF, `0x0D` CR).
    case execute(UInt8)
    /// ESC sequence dispatch (`ESC <intermediates> <final>`).
    case escDispatch(intermediates: [UInt8], final: UInt8)
    /// CSI sequence dispatch (`ESC [ <prefix?> <params> <intermediates> <final>`).
    case csiDispatch(prefix: UInt8?, params: [CSIParameter], intermediates: [UInt8], final: UInt8)
    /// OSC sequence dispatch (`ESC ] <command?> ; <payload> (BEL | ST)`).
    case oscDispatch(command: Int?, payload: String)
}

/// Byte-level streaming VT100/VT500/xterm ANSI escape sequence state machine.
///
/// Design guarantees:
/// - Handles arbitrary 1-byte chunk splits across both multi-byte UTF-8 sequences (delegated to
///   `MiniRuntimeSPI.IncrementalUTF8Decoder`) and CSI/OSC/ESC/DCS control sequences.
/// - Strictly bounded internal buffers (parameter count, intermediate bytes, OSC string length)
///   preventing unbounded memory growth on malformed or hostile byte streams.
public struct ANSIParser: Sendable {
    private enum State: Sendable {
        case ground
        case escape
        case escapeIntermediate
        case csiEntry
        case csiParam
        case csiIntermediate
        case csiIgnore
        case oscString
        case oscEscape // saw ESC inside OSC waiting for '\' (ST)
        case dcsEntry
        case dcsParam
        case dcsIntermediate
        case dcsPassthrough
        case dcsEscape // saw ESC inside DCS waiting for '\' (ST)
        case dcsIgnore
        case sosPmApcString
        case sosPmApcEscape
    }

    private static let maxParameters = 16
    private static let maxSubparameters = 8
    private static let maxIntermediates = 4
    private static let maxParamValue = 65_535
    private static let maxOSCPayloadBytes = 4_096

    private var state: State = .ground
    private var utf8Decoder = IncrementalUTF8Decoder()

    // ESC / CSI accumulator state
    private var csiPrefix: UInt8?
    private var intermediates: [UInt8] = []
    private var params: [CSIParameter] = []
    private var currentParamValue: Int?
    private var currentSubparams: [Int?] = []
    private var inSubparameter = false
    private var hasSeenParamContent = false

    // OSC accumulator state
    private var oscBytes: [UInt8] = []
    private var oscTruncated = false

    public init() {}

    /// Resets the parser back to `.ground`, clearing any buffered partial escape or UTF-8 bytes.
    public mutating func reset() {
        state = .ground
        utf8Decoder = IncrementalUTF8Decoder()
        clearSequenceBuffers()
        oscBytes.removeAll(keepingCapacity: true)
        oscTruncated = false
    }

    /// Feeds raw bytes into the parser, invoking `emit` synchronously for each decoded `ANSIAction`.
    public mutating func feed(_ data: Data, emit: (ANSIAction) -> Void) {
        data.withUnsafeBytes { rawBuffer in
            let bytes = rawBuffer.bindMemory(to: UInt8.self)
            feed(bytes, emit: emit)
        }
    }

    /// Convenience helper returning all decoded actions for the given byte chunk.
    public mutating func parse(_ data: Data) -> [ANSIAction] {
        var actions: [ANSIAction] = []
        feed(data) { actions.append($0) }
        return actions
    }

    /// Feeds a sequence of raw bytes into the VT500 state machine.
    public mutating func feed<S: Sequence>(_ bytes: S, emit: (ANSIAction) -> Void) where S.Element == UInt8 {
        for byte in bytes {
            process(byte: byte, emit: emit)
        }
    }

    /// Flushes any trailing incomplete UTF-8 sequence at EOF.
    public mutating func finish(emit: (ANSIAction) -> Void) {
        let trailing = utf8Decoder.finish()
        for scalar in trailing.unicodeScalars {
            emit(.print(scalar))
        }
    }

    // MARK: - VT500 State Transitions

    private mutating func flushIncompleteUTF8IfNeeded(emit: (ANSIAction) -> Void) {
        guard utf8Decoder.hasPendingBytes else { return }
        let replacement = utf8Decoder.finish()
        for scalar in replacement.unicodeScalars {
            emit(.print(scalar))
        }
    }

    private mutating func clearSequenceBuffers() {
        csiPrefix = nil
        intermediates.removeAll(keepingCapacity: true)
        params.removeAll(keepingCapacity: true)
        currentParamValue = nil
        currentSubparams.removeAll(keepingCapacity: true)
        inSubparameter = false
        hasSeenParamContent = false
    }

    private mutating func process(byte: UInt8, emit: (ANSIAction) -> Void) {
        // Handle ESC-inside-string terminators before global anywhere transitions.
        if state == .oscEscape {
            if byte == 0x5C { // '\' completes ST (ESC \)
                dispatchOSC(emit: emit)
                state = .ground
                return
            }
            // Interrupted OSC followed by a new ESC sequence.
            oscBytes.removeAll(keepingCapacity: true)
            oscTruncated = false
            clearSequenceBuffers()
            state = .escape
            process(byte: byte, emit: emit)
            return
        }

        if state == .dcsEscape {
            if byte == 0x5C { // ST
                state = .ground
                return
            }
            clearSequenceBuffers()
            state = .escape
            process(byte: byte, emit: emit)
            return
        }

        if state == .sosPmApcEscape {
            if byte == 0x5C { // ST
                state = .ground
                return
            }
            clearSequenceBuffers()
            state = .escape
            process(byte: byte, emit: emit)
            return
        }

        // Global VT500 "anywhere" transitions: CAN (0x18), SUB (0x1A), ESC (0x1B).
        switch byte {
        case 0x18, 0x1A:
            flushIncompleteUTF8IfNeeded(emit: emit)
            clearSequenceBuffers()
            oscBytes.removeAll(keepingCapacity: true)
            oscTruncated = false
            state = .ground
            emit(.execute(byte))
            return
        case 0x1B:
            flushIncompleteUTF8IfNeeded(emit: emit)
            switch state {
            case .oscString:
                state = .oscEscape
                return
            case .dcsPassthrough, .dcsIgnore:
                state = .dcsEscape
                return
            case .sosPmApcString:
                state = .sosPmApcEscape
                return
            default:
                clearSequenceBuffers()
                state = .escape
                return
            }
        default:
            break
        }

        switch state {
        case .ground:
            processGround(byte: byte, emit: emit)
        case .escape:
            processEscape(byte: byte, emit: emit)
        case .escapeIntermediate:
            processEscapeIntermediate(byte: byte, emit: emit)
        case .csiEntry:
            processCSIEntry(byte: byte, emit: emit)
        case .csiParam:
            processCSIParam(byte: byte, emit: emit)
        case .csiIntermediate:
            processCSIIntermediate(byte: byte, emit: emit)
        case .csiIgnore:
            processCSIIgnore(byte: byte, emit: emit)
        case .oscString:
            processOSCString(byte: byte, emit: emit)
        case .dcsEntry:
            processDCSEntry(byte: byte)
        case .dcsParam:
            processDCSParam(byte: byte)
        case .dcsIntermediate:
            processDCSIntermediate(byte: byte)
        case .dcsPassthrough:
            // Ignore passthrough payload until ST (ESC \).
            break
        case .dcsIgnore:
            // Ignore until ST (ESC \).
            break
        case .sosPmApcString:
            // Ignore APC/PM/SOS payload until ST (ESC \).
            break
        case .oscEscape, .dcsEscape, .sosPmApcEscape:
            break
        }
    }

    private mutating func processGround(byte: UInt8, emit: (ANSIAction) -> Void) {
        if byte < 0x20 {
            flushIncompleteUTF8IfNeeded(emit: emit)
            emit(.execute(byte))
            return
        }
        if byte == 0x7F {
            // DEL is ignored in ground state.
            return
        }
        if !utf8Decoder.hasPendingBytes && byte < 0x80 {
            emit(.print(Unicode.Scalar(byte)))
            return
        }
        let decoded = utf8Decoder.decode(CollectionOfOne(byte))
        for scalar in decoded.unicodeScalars {
            emit(.print(scalar))
        }
    }

    private mutating func processEscape(byte: UInt8, emit: (ANSIAction) -> Void) {
        switch byte {
        case 0x00...0x1F:
            emit(.execute(byte))
        case 0x20...0x2F:
            if intermediates.count < Self.maxIntermediates {
                intermediates.append(byte)
            }
            state = .escapeIntermediate
        case 0x5B: // '[' -> CSI
            clearSequenceBuffers()
            state = .csiEntry
        case 0x5D: // ']' -> OSC
            oscBytes.removeAll(keepingCapacity: true)
            oscTruncated = false
            state = .oscString
        case 0x50: // 'P' -> DCS
            clearSequenceBuffers()
            state = .dcsEntry
        case 0x58, 0x5E, 0x5F: // 'X' SOS, '^' PM, '_' APC
            state = .sosPmApcString
        case 0x30...0x4F, 0x51...0x57, 0x59, 0x5A, 0x5C, 0x60...0x7E:
            emit(.escDispatch(intermediates: intermediates, final: byte))
            clearSequenceBuffers()
            state = .ground
        case 0x7F:
            break
        default:
            state = .ground
        }
    }

    private mutating func processEscapeIntermediate(byte: UInt8, emit: (ANSIAction) -> Void) {
        switch byte {
        case 0x00...0x1F:
            emit(.execute(byte))
        case 0x20...0x2F:
            if intermediates.count < Self.maxIntermediates {
                intermediates.append(byte)
            }
        case 0x30...0x7E:
            emit(.escDispatch(intermediates: intermediates, final: byte))
            clearSequenceBuffers()
            state = .ground
        case 0x7F:
            break
        default:
            clearSequenceBuffers()
            state = .ground
        }
    }

    private mutating func processCSIEntry(byte: UInt8, emit: (ANSIAction) -> Void) {
        switch byte {
        case 0x00...0x1F:
            emit(.execute(byte))
        case 0x20...0x2F:
            if intermediates.count < Self.maxIntermediates {
                intermediates.append(byte)
            }
            state = .csiIntermediate
        case 0x30...0x39: // '0'...'9'
            accumulateDigit(byte)
            state = .csiParam
        case 0x3A: // ':' subparameter separator
            beginSubparameter()
            state = .csiParam
        case 0x3B: // ';' parameter separator
            finalizeCurrentParameter()
            state = .csiParam
        case 0x3C...0x3F: // '<', '=', '>', '?' private prefix
            csiPrefix = byte
            state = .csiParam
        case 0x40...0x7E:
            dispatchCSI(final: byte, emit: emit)
            state = .ground
        case 0x7F:
            break
        default:
            state = .csiIgnore
        }
    }

    private mutating func processCSIParam(byte: UInt8, emit: (ANSIAction) -> Void) {
        switch byte {
        case 0x00...0x1F:
            emit(.execute(byte))
        case 0x20...0x2F:
            if intermediates.count < Self.maxIntermediates {
                intermediates.append(byte)
            }
            state = .csiIntermediate
        case 0x30...0x39:
            accumulateDigit(byte)
        case 0x3A: // ':'
            beginSubparameter()
        case 0x3B: // ';'
            finalizeCurrentParameter()
        case 0x3C...0x3F:
            // Private marker appearing mid-parameters is malformed per VT500.
            state = .csiIgnore
        case 0x40...0x7E:
            dispatchCSI(final: byte, emit: emit)
            state = .ground
        case 0x7F:
            break
        default:
            state = .csiIgnore
        }
    }

    private mutating func processCSIIntermediate(byte: UInt8, emit: (ANSIAction) -> Void) {
        switch byte {
        case 0x00...0x1F:
            emit(.execute(byte))
        case 0x20...0x2F:
            if intermediates.count < Self.maxIntermediates {
                intermediates.append(byte)
            }
        case 0x30...0x3F:
            state = .csiIgnore
        case 0x40...0x7E:
            dispatchCSI(final: byte, emit: emit)
            state = .ground
        case 0x7F:
            break
        default:
            state = .csiIgnore
        }
    }

    private mutating func processCSIIgnore(byte: UInt8, emit: (ANSIAction) -> Void) {
        switch byte {
        case 0x00...0x1F:
            emit(.execute(byte))
        case 0x40...0x7E:
            clearSequenceBuffers()
            state = .ground
        default:
            break
        }
    }

    private mutating func processOSCString(byte: UInt8, emit: (ANSIAction) -> Void) {
        if byte == 0x07 { // BEL terminates OSC
            dispatchOSC(emit: emit)
            state = .ground
            return
        }
        if byte < 0x20 {
            // Non-BEL C0 bytes inside OSC are ignored per VT500.
            return
        }
        if oscBytes.count < Self.maxOSCPayloadBytes {
            oscBytes.append(byte)
        } else {
            oscTruncated = true
        }
    }

    private mutating func processDCSEntry(byte: UInt8) {
        switch byte {
        case 0x20...0x2F:
            state = .dcsIntermediate
        case 0x30...0x3F:
            state = .dcsParam
        case 0x40...0x7E:
            state = .dcsPassthrough
        default:
            break
        }
    }

    private mutating func processDCSParam(byte: UInt8) {
        switch byte {
        case 0x20...0x2F:
            state = .dcsIntermediate
        case 0x30...0x3B:
            break
        case 0x3C...0x3F:
            state = .dcsIgnore
        case 0x40...0x7E:
            state = .dcsPassthrough
        default:
            break
        }
    }

    private mutating func processDCSIntermediate(byte: UInt8) {
        switch byte {
        case 0x20...0x2F:
            break
        case 0x30...0x3F:
            state = .dcsIgnore
        case 0x40...0x7E:
            state = .dcsPassthrough
        default:
            break
        }
    }

    // MARK: - Parameter Accumulation & Dispatch

    private mutating func accumulateDigit(_ byte: UInt8) {
        hasSeenParamContent = true
        let digit = Int(byte - 0x30)
        if inSubparameter {
            guard !currentSubparams.isEmpty else { return }
            let lastIdx = currentSubparams.count - 1
            let existing = currentSubparams[lastIdx] ?? 0
            currentSubparams[lastIdx] = min(Self.maxParamValue, existing * 10 + digit)
        } else {
            let existing = currentParamValue ?? 0
            currentParamValue = min(Self.maxParamValue, existing * 10 + digit)
        }
    }

    private mutating func beginSubparameter() {
        hasSeenParamContent = true
        inSubparameter = true
        if currentSubparams.count < Self.maxSubparameters {
            currentSubparams.append(nil)
        }
    }

    private mutating func finalizeCurrentParameter() {
        hasSeenParamContent = true
        if params.count < Self.maxParameters {
            params.append(CSIParameter(value: currentParamValue, subparameters: currentSubparams))
        }
        currentParamValue = nil
        currentSubparams.removeAll(keepingCapacity: true)
        inSubparameter = false
    }

    private mutating func dispatchCSI(final: UInt8, emit: (ANSIAction) -> Void) {
        if hasSeenParamContent {
            if params.count < Self.maxParameters {
                params.append(CSIParameter(value: currentParamValue, subparameters: currentSubparams))
            }
        }
        emit(.csiDispatch(
            prefix: csiPrefix,
            params: params,
            intermediates: intermediates,
            final: final
        ))
        clearSequenceBuffers()
    }

    private mutating func dispatchOSC(emit: (ANSIAction) -> Void) {
        defer {
            oscBytes.removeAll(keepingCapacity: true)
            oscTruncated = false
        }
        var decoder = IncrementalUTF8Decoder()
        var decoded = decoder.decode(oscBytes)
        decoded.append(decoder.finish())

        if let semicolonIndex = decoded.firstIndex(of: ";") {
            let cmdPart = decoded[..<semicolonIndex]
            let payloadPart = String(decoded[decoded.index(after: semicolonIndex)...])
            let cmd = Int(cmdPart)
            emit(.oscDispatch(command: cmd, payload: payloadPart))
        } else if let cmd = Int(decoded) {
            emit(.oscDispatch(command: cmd, payload: ""))
        } else if !decoded.isEmpty || oscTruncated {
            emit(.oscDispatch(command: nil, payload: decoded))
        }
    }
}
