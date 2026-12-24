import Darwin
import Foundation
import MiniAgentCore
import os

// MARK: - Breadcrumb Types

enum BreadcrumbCategory: String, Sendable, Codable, Equatable, Hashable, CaseIterable {
    case lifecycle
    case runtime
    case memory
    case network
    case tool
    case orchestrator
    case hang
    case kernelFatal = "kernel_fatal"
    case diagnostics
}

enum BreadcrumbSeverity: String, Sendable, Codable, Equatable, Hashable, Comparable {
    case debug
    case info
    case warning
    case error
    case fatal

    private var rank: Int {
        switch self {
        case .debug: return 0
        case .info: return 1
        case .warning: return 2
        case .error: return 3
        case .fatal: return 4
        }
    }

    static func < (lhs: BreadcrumbSeverity, rhs: BreadcrumbSeverity) -> Bool {
        lhs.rank < rhs.rank
    }
}

struct BreadcrumbEntry: Sendable, Codable, Equatable, Identifiable {
    let sequence: UInt64
    let timestamp: Date
    let category: BreadcrumbCategory
    let severity: BreadcrumbSeverity
    let message: String
    let metadata: [String: String]

    var id: UInt64 { sequence }
}

// MARK: - Async-Signal-Safe POSIX Fatal Signal Journal

/// Installs optional POSIX fatal signal handlers that write an async-signal-safe crash marker
/// and native backtrace frames directly to a pre-opened file descriptor before chaining to the
/// previous signal disposition (`SA_RESETHAND` -> default crash reporter / MetricKit).
///
/// Safety invariants:
/// - Inside `handleFatalSignal`, ONLY POSIX async-signal-safe functions are called (`write`,
///   `backtrace`, `backtrace_symbols_fd`, `raise`). Zero heap allocations, zero Swift locks,
///   zero Objective-C messaging.
enum FatalSignalRecorder {
    private static let lock = OSAllocatedUnfairLock(initialState: State())

    private struct State {
        var installedSignals: [Int32: sigaction] = [:]
        var journalFD: Int32 = -1
    }

    /// Written strictly before `sigaction` installation and cleared strictly after restoration.
    private nonisolated(unsafe) static var activeSignalFD: Int32 = -1

    /// Default fatal POSIX signals (deliberately excludes `SIGTRAP` so LLDB breakpoints stay intact).
    /// Under `HAS_TAILSCALE`, also excludes `SIGSEGV` and `SIGBUS` so Go's `SA_SIGINFO` fault-to-panic
    /// handler remains intact without false fatal crash records.
    #if HAS_TAILSCALE
    static let defaultSignals: [Int32] = [SIGABRT, SIGILL, SIGFPE]
    #else
    static let defaultSignals: [Int32] = [SIGABRT, SIGBUS, SIGSEGV, SIGILL, SIGFPE]
    #endif

    static func attachJournalFileDescriptor(_ fd: Int32) {
        lock.withLock { state in
            state.journalFD = fd
            activeSignalFD = fd
        }
    }

    static func detachJournalFileDescriptor(_ fd: Int32) {
        lock.withLock { state in
            if state.journalFD == fd {
                state.journalFD = -1
                activeSignalFD = -1
            }
        }
    }

    static func install(signals: [Int32] = defaultSignals) {
        lock.withLock { state in
            for sig in signals where state.installedSignals[sig] == nil {
                var newAction = sigaction()
                newAction.__sigaction_u.__sa_handler = fatalSignalHandler
                sigemptyset(&newAction.sa_mask)
                // SA_ONSTACK is mandatory for Go c-archive coexistence; SA_RESETHAND resets to SIG_DFL
                // upon entry so `raise(sig)` triggers the OS crash reporter cleanly without re-entering.
                newAction.sa_flags = SA_RESETHAND | SA_NODEFER | SA_ONSTACK

                var oldAction = sigaction()
                if sigaction(sig, &newAction, &oldAction) == 0 {
                    state.installedSignals[sig] = oldAction
                }
            }
        }
    }

    static func uninstall() {
        lock.withLock { state in
            for (sig, var previous) in state.installedSignals {
                _ = sigaction(sig, &previous, nil)
            }
            state.installedSignals.removeAll()
        }
    }

    static var isInstalled: Bool {
        lock.withLock { !$0.installedSignals.isEmpty }
    }

    /// Pure stack-allocated 32-frame pointer buffer (zero heap allocations inside POSIX signal handler).
    private struct StackFrameBuffer32 {
        var f0: UnsafeMutableRawPointer? = nil; var f1: UnsafeMutableRawPointer? = nil
        var f2: UnsafeMutableRawPointer? = nil; var f3: UnsafeMutableRawPointer? = nil
        var f4: UnsafeMutableRawPointer? = nil; var f5: UnsafeMutableRawPointer? = nil
        var f6: UnsafeMutableRawPointer? = nil; var f7: UnsafeMutableRawPointer? = nil
        var f8: UnsafeMutableRawPointer? = nil; var f9: UnsafeMutableRawPointer? = nil
        var f10: UnsafeMutableRawPointer? = nil; var f11: UnsafeMutableRawPointer? = nil
        var f12: UnsafeMutableRawPointer? = nil; var f13: UnsafeMutableRawPointer? = nil
        var f14: UnsafeMutableRawPointer? = nil; var f15: UnsafeMutableRawPointer? = nil
        var f16: UnsafeMutableRawPointer? = nil; var f17: UnsafeMutableRawPointer? = nil
        var f18: UnsafeMutableRawPointer? = nil; var f19: UnsafeMutableRawPointer? = nil
        var f20: UnsafeMutableRawPointer? = nil; var f21: UnsafeMutableRawPointer? = nil
        var f22: UnsafeMutableRawPointer? = nil; var f23: UnsafeMutableRawPointer? = nil
        var f24: UnsafeMutableRawPointer? = nil; var f25: UnsafeMutableRawPointer? = nil
        var f26: UnsafeMutableRawPointer? = nil; var f27: UnsafeMutableRawPointer? = nil
        var f28: UnsafeMutableRawPointer? = nil; var f29: UnsafeMutableRawPointer? = nil
        var f30: UnsafeMutableRawPointer? = nil; var f31: UnsafeMutableRawPointer? = nil
    }

    private static let fatalSignalHandler: @convention(c) (Int32) -> Void = { signum in
        let fd = activeSignalFD
        if fd >= 0 {
            var header: (
                UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8
            ) = (
                0x7B, 0x22, 0x66, 0x61, 0x74, 0x61, 0x6C, 0x5F, // {"fatal_
                0x73, 0x69, 0x67, 0x6E, 0x61, 0x6C, 0x22, 0x3A, // signal":
                0x20, 0x20, 0x20, 0x7D, 0x0A, 0x00, 0x00, 0x00  //    }\n
            )
            let clamped = max(0, min(999, Int(signum)))
            header.16 = UInt8(0x30 + (clamped / 100) % 10)
            header.17 = UInt8(0x30 + (clamped / 10) % 10)
            header.18 = UInt8(0x30 + clamped % 10)

            withUnsafeBytes(of: &header) { raw in
                if let base = raw.baseAddress {
                    _ = Darwin.write(fd, base, 21)
                }
            }

            var stackFrames = StackFrameBuffer32()
            withUnsafeMutablePointer(to: &stackFrames) { structPtr in
                structPtr.withMemoryRebound(to: UnsafeMutableRawPointer?.self, capacity: 32) { framePtr in
                    let count = backtrace(framePtr, 32)
                    if count > 0 {
                        backtrace_symbols_fd(framePtr, count, fd)
                    }
                }
            }
        }
        // Re-raise with restored SIG_DFL so the OS crash reporter captures the real crash report.
        raise(signum)
    }
}

// MARK: - CrashBreadcrumbs Ring Buffer & Persistent Journal

/// Fixed-size, lock-protected, `Redactor`-scrubbed diagnostic ring buffer with optional
/// crash-persistent JSONL journaling and kernel `die()` fatal capture.
final class CrashBreadcrumbs: Sendable {
    static let defaultCapacity = 256
    static let defaultMaxMessageLength = 512
    static let defaultMaxMetadataEntries = 12
    static let defaultMaxMetadataValueLength = 256
    static let maxJournalFileBytes: UInt64 = 256 * 1024

    private struct RingState: Sendable {
        var ring: [BreadcrumbEntry?]
        var headIndex: Int = 0
        var count: Int = 0
        var nextSequence: UInt64 = 1
        var journalFD: Int32 = -1
        var journalBytesWritten: UInt64 = 0
        var previousTrailText: String?

        init(capacity: Int) {
            self.ring = Array(repeating: nil, count: capacity)
        }
    }

    let capacity: Int
    let maxMessageLength: Int
    let redactor: Redactor
    let journalURL: URL?
    let previousJournalURL: URL?

    private let lock: OSAllocatedUnfairLock<RingState>
    private let ioQueue = DispatchQueue(label: "dev.miniharness.diagnostics.breadcrumbs-io", qos: .utility)

    init(
        capacity: Int = CrashBreadcrumbs.defaultCapacity,
        maxMessageLength: Int = CrashBreadcrumbs.defaultMaxMessageLength,
        redactor: Redactor,
        storageDirectory: URL? = nil,
        attachToFatalSignalRecorder: Bool = false
    ) {
        let clampedCapacity = max(8, capacity)
        self.capacity = clampedCapacity
        self.maxMessageLength = max(64, maxMessageLength)
        self.redactor = redactor

        var state = RingState(capacity: clampedCapacity)

        if let storageDirectory {
            let currentURL = storageDirectory.appendingPathComponent("breadcrumbs.jsonl", isDirectory: false)
            let previousURL = storageDirectory.appendingPathComponent("breadcrumbs.previous.jsonl", isDirectory: false)
            self.journalURL = currentURL
            self.previousJournalURL = previousURL

            try? FileManager.default.createDirectory(at: storageDirectory, withIntermediateDirectories: true)

            // Preserve any prior session trail before starting the new session journal.
            if FileManager.default.fileExists(atPath: currentURL.path) {
                try? FileManager.default.removeItem(at: previousURL)
                try? FileManager.default.moveItem(at: currentURL, to: previousURL)
            }
            if let priorData = try? Data(contentsOf: previousURL), !priorData.isEmpty {
                let capped = priorData.suffix(Int(Self.maxJournalFileBytes))
                state.previousTrailText = redactor.redact(String(decoding: capped, as: UTF8.self))
            }

            let fd = open(currentURL.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o600)
            if fd >= 0 {
                state.journalFD = fd
                if attachToFatalSignalRecorder {
                    FatalSignalRecorder.attachJournalFileDescriptor(fd)
                }
            }
        } else {
            self.journalURL = nil
            self.previousJournalURL = nil
        }

        self.lock = OSAllocatedUnfairLock(initialState: state)
    }

    deinit {
        let fd = lock.withLock { state -> Int32 in
            let current = state.journalFD
            state.journalFD = -1
            return current
        }
        if fd >= 0 {
            FatalSignalRecorder.detachJournalFileDescriptor(fd)
            close(fd)
        }
    }

    /// Records a redacted breadcrumb into the fixed-size ring buffer and optional persistent journal.
    @discardableResult
    func record(
        category: BreadcrumbCategory,
        severity: BreadcrumbSeverity = .info,
        message: String,
        metadata: [String: String] = [:],
        timestamp: Date = Date()
    ) -> BreadcrumbEntry {
        let sanitizedMessage = Self.truncate(redactor.redact(message), maxLength: maxMessageLength)
        let sanitizedMetadata = sanitizeMetadata(metadata)

        let (entry, fd, shouldSyncImmediately) = lock.withLock { state -> (BreadcrumbEntry, Int32, Bool) in
            let seq = state.nextSequence
            state.nextSequence &+= 1

            let entry = BreadcrumbEntry(
                sequence: seq,
                timestamp: timestamp,
                category: category,
                severity: severity,
                message: sanitizedMessage,
                metadata: sanitizedMetadata
            )

            let writeIndex = (state.headIndex + state.count) % capacity
            if state.count == capacity {
                state.ring[state.headIndex] = entry
                state.headIndex = (state.headIndex + 1) % capacity
            } else {
                state.ring[writeIndex] = entry
                state.count += 1
            }

            return (entry, state.journalFD, severity == .fatal)
        }

        if fd >= 0 {
            let lineData = Self.encodeJSONLine(entry)
            if shouldSyncImmediately {
                writeJournalData(lineData, syncToDisk: true)
            } else {
                ioQueue.async { [weak self] in
                    self?.writeJournalData(lineData, syncToDisk: false)
                }
            }
        }

        return entry
    }

    /// Synchronous, fsync-backed recorder intended for `ish_bridge_set_die_callback` fatal errors.
    @discardableResult
    func recordKernelFatal(_ rawMessage: String) -> BreadcrumbEntry {
        record(
            category: .kernelFatal,
            severity: .fatal,
            message: rawMessage,
            metadata: ["source": "ish_kernel_die"]
        )
    }

    /// Returns breadcrumbs ordered chronologically from oldest to newest.
    func snapshot(limit: Int? = nil) -> [BreadcrumbEntry] {
        lock.withLock { state in
            guard state.count > 0 else { return [] }
            let requested = limit.map { max(0, min($0, state.count)) } ?? state.count
            guard requested > 0 else { return [] }

            let skip = state.count - requested
            var result: [BreadcrumbEntry] = []
            result.reserveCapacity(requested)
            for offset in skip..<state.count {
                let idx = (state.headIndex + offset) % capacity
                if let entry = state.ring[idx] {
                    result.append(entry)
                }
            }
            return result
        }
    }

    var count: Int {
        lock.withLock { $0.count }
    }

    /// Returns the redacted breadcrumb trail captured during the previous app run (if any).
    func previousSessionTrail() -> String? {
        lock.withLock { $0.previousTrailText }
    }

    /// Waits for queued asynchronous journal writes to finish flushing to the OS file descriptor.
    func flushJournal() {
        ioQueue.sync {}
    }

    func clear() {
        lock.withLock { state in
            state.ring = Array(repeating: nil, count: capacity)
            state.headIndex = 0
            state.count = 0
        }
    }

    // MARK: - Helpers

    private func sanitizeMetadata(_ raw: [String: String]) -> [String: String] {
        guard !raw.isEmpty else { return [:] }
        var out: [String: String] = [:]
        out.reserveCapacity(min(raw.count, Self.defaultMaxMetadataEntries))
        for key in raw.keys.sorted().prefix(Self.defaultMaxMetadataEntries) {
            let safeKey = Self.truncate(redactor.redact(key), maxLength: 64)
            let safeVal = Self.truncate(redactor.redact(raw[key] ?? ""), maxLength: Self.defaultMaxMetadataValueLength)
            out[safeKey] = safeVal
        }
        return out
    }

    private func writeJournalData(_ data: Data, syncToDisk: Bool) {
        guard !data.isEmpty else { return }
        lock.withLock { state in
            let fd = state.journalFD
            guard fd >= 0 else { return }

            // Rotate/truncate cleanly if the active journal grows past maxJournalFileBytes.
            if state.journalBytesWritten + UInt64(data.count) > Self.maxJournalFileBytes {
                _ = ftruncate(fd, 0)
                _ = lseek(fd, 0, SEEK_SET)
                state.journalBytesWritten = 0
            }

            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var offset = 0
                while offset < raw.count {
                    let written = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                    if written > 0 {
                        offset += written
                    } else if written < 0 && errno == EINTR {
                        continue
                    } else {
                        break
                    }
                }
                state.journalBytesWritten += UInt64(offset)
            }

            if syncToDisk {
                _ = fsync(fd)
            }
        }
    }

    private static func truncate(_ text: String, maxLength: Int) -> String {
        guard text.count > maxLength else { return text }
        let prefixCount = max(0, maxLength - 3)
        return String(text.prefix(prefixCount)) + "..."
    }

    private static func encodeJSONLine(_ entry: BreadcrumbEntry) -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        var data = (try? encoder.encode(entry)) ?? Data()
        data.append(0x0A)
        return data
    }
}
