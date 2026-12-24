import Foundation

/// Streaming UTF-8 decoder that buffers incomplete multi-byte sequences across arbitrary chunk boundaries
/// (including single-byte chunks) and follows WHATWG Encoding Standard maximal-subpart error recovery.
public struct IncrementalUTF8Decoder: Sendable {
    private var codePoint: UInt32 = 0
    private var bytesSeen: UInt8 = 0
    private var bytesNeeded: UInt8 = 0
    private var lowerBoundary: UInt8 = 0x80
    private var upperBoundary: UInt8 = 0xBF

    public init() {}

    /// True if trailing bytes of an incomplete multi-byte UTF-8 sequence are currently buffered.
    public var hasPendingBytes: Bool {
        bytesNeeded > 0
    }

    /// Decodes the next chunk of raw UTF-8 bytes and returns all complete Unicode scalars decoded so far.
    public mutating func decode<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
        var scalars = String.UnicodeScalarView()
        let iterator = bytes.makeIterator()
        var pendingReprocess: UInt8?

        var iter = iterator
        while true {
            let byte: UInt8
            if let replay = pendingReprocess {
                byte = replay
                pendingReprocess = nil
            } else if let next = iter.next() {
                byte = next
            } else {
                break
            }

            if bytesNeeded == 0 {
                switch byte {
                case 0x00...0x7F:
                    scalars.append(Unicode.Scalar(byte))
                case 0xC2...0xDF:
                    bytesNeeded = 1
                    codePoint = UInt32(byte & 0x1F)
                case 0xE0...0xEF:
                    if byte == 0xE0 { lowerBoundary = 0xA0 }
                    if byte == 0xED { upperBoundary = 0x9F }
                    bytesNeeded = 2
                    codePoint = UInt32(byte & 0x0F)
                case 0xF0...0xF4:
                    if byte == 0xF0 { lowerBoundary = 0x90 }
                    if byte == 0xF4 { upperBoundary = 0x8F }
                    bytesNeeded = 3
                    codePoint = UInt32(byte & 0x07)
                default:
                    scalars.append("\u{FFFD}")
                }
            } else {
                if byte < lowerBoundary || byte > upperBoundary {
                    // Reset state and reprocess current byte as a fresh lead byte.
                    codePoint = 0
                    bytesNeeded = 0
                    bytesSeen = 0
                    lowerBoundary = 0x80
                    upperBoundary = 0xBF
                    scalars.append("\u{FFFD}")
                    pendingReprocess = byte
                } else {
                    lowerBoundary = 0x80
                    upperBoundary = 0xBF
                    codePoint = (codePoint << 6) | UInt32(byte & 0x3F)
                    bytesSeen += 1
                    if bytesSeen == bytesNeeded {
                        let completed = codePoint
                        codePoint = 0
                        bytesNeeded = 0
                        bytesSeen = 0
                        if let scalar = Unicode.Scalar(completed) {
                            scalars.append(scalar)
                        } else {
                            scalars.append("\u{FFFD}")
                        }
                    }
                }
            }
        }

        return String(scalars)
    }

    public mutating func decode(_ data: Data) -> String {
        data.withUnsafeBytes { rawBuffer in
            let bytes = rawBuffer.bindMemory(to: UInt8.self)
            return decode(bytes)
        }
    }

    /// Flushes any trailing incomplete sequence as U+FFFD at EOF and resets decoder state.
    public mutating func finish() -> String {
        guard bytesNeeded > 0 else { return "" }
        codePoint = 0
        bytesSeen = 0
        bytesNeeded = 0
        lowerBoundary = 0x80
        upperBoundary = 0xBF
        return "\u{FFFD}"
    }
}
