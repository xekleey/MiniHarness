import Foundation
import MiniRuntimeSPI

/// Single parsed Server-Sent Events (SSE) frame per WHATWG EventSource specification.
public struct SSEEvent: Sendable, Equatable, Hashable {
    public let event: String?
    public let data: String
    public let id: String?
    public let retryMilliseconds: Int?

    public init(
        event: String? = nil,
        data: String,
        id: String? = nil,
        retryMilliseconds: Int? = nil
    ) {
        self.event = event
        self.data = data
        self.id = id
        self.retryMilliseconds = retryMilliseconds
    }
}

public enum SSEParserError: Error, Sendable, Equatable, LocalizedError {
    case eventPayloadExceededLimit(bytes: Int, limit: Int)
    case lineExceededLimit(bytes: Int, limit: Int)

    public var errorDescription: String? {
        switch self {
        case .eventPayloadExceededLimit(let bytes, let limit):
            return "SSE event payload size (\(bytes) bytes) exceeded configured limit (\(limit) bytes)."
        case .lineExceededLimit(let bytes, let limit):
            return "SSE line length (\(bytes) bytes) exceeded configured limit (\(limit) bytes)."
        }
    }
}

/// Incremental, chunk-boundary-safe WHATWG SSE parser.
///
/// Guarantees:
/// - Safely handles multi-byte UTF-8 sequences split across arbitrary TCP/HTTP chunks via `IncrementalUTF8Decoder`.
/// - Supports `\r\n`, `\n`, and bare `\r` line endings, including `\r` / `\n` split across adjacent chunks.
/// - Strips leading UTF-8 BOM (`\u{FEFF}`) on stream start.
/// - Enforces bounded line and event payload limits to prevent unbounded memory growth.
public struct SSEParser: Sendable {
    public static let defaultMaxLineBytes = 2 * 1024 * 1024      // 2 MB
    public static let defaultMaxEventBytes = 8 * 1024 * 1024     // 8 MB

    public let maxLineBytes: Int
    public let maxEventBytes: Int

    private var utf8Decoder = IncrementalUTF8Decoder()
    private var hasSeenFirstScalar = false
    private var pendingCarriageReturn = false
    private var currentLine = ""
    private var currentLineBytes = 0

    private var eventType: String?
    private var dataLines: [String] = []
    private var currentEventBytes = 0
    private var lastEventID: String?
    private var retryMilliseconds: Int?

    public init(
        maxLineBytes: Int = SSEParser.defaultMaxLineBytes,
        maxEventBytes: Int = SSEParser.defaultMaxEventBytes
    ) {
        self.maxLineBytes = max(1_024, maxLineBytes)
        self.maxEventBytes = max(4_096, maxEventBytes)
    }

    /// Feeds an arbitrary chunk of raw wire bytes and returns all complete SSE frames parsed so far.
    public mutating func feed(_ chunk: Data) throws -> [SSEEvent] {
        guard !chunk.isEmpty else { return [] }
        let decoded = utf8Decoder.decode(chunk)
        return try processText(decoded)
    }

    /// Flushes any trailing UTF-8 bytes and unterminated final line/frame when EOF is reached.
    public mutating func finish() throws -> [SSEEvent] {
        var events: [SSEEvent] = []
        let remaining = utf8Decoder.finish()
        if !remaining.isEmpty {
            events.append(contentsOf: try processText(remaining))
        }
        if !currentLine.isEmpty {
            try processLine(currentLine, emittingInto: &events)
            currentLine.removeAll(keepingCapacity: false)
            currentLineBytes = 0
        }
        if let trailing = flushPendingEvent() {
            events.append(trailing)
        }
        pendingCarriageReturn = false
        return events
    }

    // MARK: - Internal Line & Frame State Machine

    private mutating func processText(_ text: String) throws -> [SSEEvent] {
        var events: [SSEEvent] = []
        var iterator = text.unicodeScalars.makeIterator()

        while let scalar = iterator.next() {
            if !hasSeenFirstScalar {
                hasSeenFirstScalar = true
                if scalar == "\u{FEFF}" {
                    continue
                }
            }

            if pendingCarriageReturn {
                pendingCarriageReturn = false
                if scalar == "\n" {
                    // Second half of CRLF split across chunks; already dispatched line on CR.
                    continue
                }
            }

            if scalar == "\r" {
                try processLine(currentLine, emittingInto: &events)
                currentLine.removeAll(keepingCapacity: true)
                currentLineBytes = 0
                pendingCarriageReturn = true
                continue
            }

            if scalar == "\n" {
                try processLine(currentLine, emittingInto: &events)
                currentLine.removeAll(keepingCapacity: true)
                currentLineBytes = 0
                continue
            }

            let scalarBytes = scalar.utf8.count
            currentLineBytes += scalarBytes
            if currentLineBytes > maxLineBytes {
                throw SSEParserError.lineExceededLimit(bytes: currentLineBytes, limit: maxLineBytes)
            }
            currentLine.unicodeScalars.append(scalar)
        }

        return events
    }

    private mutating func processLine(_ line: String, emittingInto events: inout [SSEEvent]) throws {
        // Blank line dispatches accumulated event.
        if line.isEmpty {
            if let event = flushPendingEvent() {
                events.append(event)
            }
            return
        }

        // Lines beginning with ':' are SSE comments / keep-alives.
        if line.first == ":" {
            return
        }

        let field: String
        let value: String
        if let colonIndex = line.firstIndex(of: ":") {
            field = String(line[..<colonIndex])
            var valueStart = line.index(after: colonIndex)
            if valueStart < line.endIndex && line[valueStart] == " " {
                valueStart = line.index(after: valueStart)
            }
            value = String(line[valueStart...])
        } else {
            field = line
            value = ""
        }

        switch field {
        case "event":
            eventType = value

        case "data":
            let additionalBytes = value.utf8.count + (dataLines.isEmpty ? 0 : 1)
            currentEventBytes += additionalBytes
            if currentEventBytes > maxEventBytes {
                throw SSEParserError.eventPayloadExceededLimit(bytes: currentEventBytes, limit: maxEventBytes)
            }
            dataLines.append(value)

        case "id":
            if !value.contains("\u{0}") {
                lastEventID = value
            }

        case "retry":
            if !value.isEmpty, value.allSatisfy(\.isASCII), let ms = Int(value), ms >= 0 {
                retryMilliseconds = ms
            }

        default:
            // Unknown fields are ignored per WHATWG EventSource spec.
            break
        }
    }

    private mutating func flushPendingEvent() -> SSEEvent? {
        defer {
            eventType = nil
            dataLines.removeAll(keepingCapacity: true)
            currentEventBytes = 0
        }
        guard !dataLines.isEmpty else {
            return nil
        }
        return SSEEvent(
            event: eventType,
            data: dataLines.joined(separator: "\n"),
            id: lastEventID,
            retryMilliseconds: retryMilliseconds
        )
    }
}
