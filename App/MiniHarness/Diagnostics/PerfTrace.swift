import Foundation
import os

// MARK: - Performance Telemetry Types

enum PerfCategory: String, Sendable, Codable, Equatable, Hashable, CaseIterable {
    case runtimeBoot = "runtime_boot"
    case commandExec = "command_exec"
    case llmStep = "llm_step"
    case contextAssembly = "context_assembly"
    case compaction = "compaction"
    case memoryReclaim = "memory_reclaim"
    case dnsSync = "dns_sync"
    case backgroundSuspend = "background_suspend"
    case hangDetection = "hang_detection"
    case debugRPC = "debug_rpc"
}

enum PerfSpanOutcome: String, Sendable, Codable, Equatable, Hashable {
    case ok
    case error
    case cancelled
}

struct PerfSpanRecord: Sendable, Codable, Equatable, Identifiable {
    let id: UUID
    let category: PerfCategory
    let name: String
    let startedAt: Date
    let durationMs: Double
    let outcome: PerfSpanOutcome
}

struct PerfCategorySummary: Sendable, Codable, Equatable {
    let category: PerfCategory
    let count: Int
    let failureCount: Int
    let lastDurationMs: Double
    let maxDurationMs: Double
    let averageDurationMs: Double
}

struct PerfTraceSnapshot: Sendable, Codable, Equatable {
    let summaries: [PerfCategorySummary]
    let recentSpans: [PerfSpanRecord]
}

struct PerfSpanToken: Sendable {
    let id: UUID
    let category: PerfCategory
    let name: String
    let startedAt: Date
    fileprivate let startInstant: ContinuousClock.Instant
    fileprivate let signpostState: OSSignpostIntervalState
}

// MARK: - PerfTrace

/// Lightweight `OSSignposter`-backed performance tracer with bounded in-memory rolling stats.
final class PerfTrace: Sendable {
    static let defaultMaxRecentSpans = 128

    private struct Aggregate: Sendable {
        var count: Int = 0
        var failureCount: Int = 0
        var totalDurationMs: Double = 0
        var lastDurationMs: Double = 0
        var maxDurationMs: Double = 0
    }

    private struct State: Sendable {
        var aggregates: [PerfCategory: Aggregate] = [:]
        var recentSpans: [PerfSpanRecord] = []
    }

    private let maxRecentSpans: Int
    private let signposter: OSSignposter
    private let lock: OSAllocatedUnfairLock<State>

    init(
        subsystem: String = "dev.miniharness.app",
        category: String = "PerfTrace",
        maxRecentSpans: Int = PerfTrace.defaultMaxRecentSpans
    ) {
        self.maxRecentSpans = max(16, maxRecentSpans)
        self.signposter = OSSignposter(subsystem: subsystem, category: category)
        self.lock = OSAllocatedUnfairLock(initialState: State())
    }

    func beginSpan(category: PerfCategory, name: String) -> PerfSpanToken {
        let signpostID = signposter.makeSignpostID()
        let interval = signposter.beginInterval("MiniHarnessSpan", id: signpostID, "\(category.rawValue):\(name)")
        return PerfSpanToken(
            id: UUID(),
            category: category,
            name: name,
            startedAt: Date(),
            startInstant: ContinuousClock.now,
            signpostState: interval
        )
    }

    @discardableResult
    func endSpan(_ token: PerfSpanToken, outcome: PerfSpanOutcome = .ok) -> PerfSpanRecord {
        let elapsed = token.startInstant.duration(to: ContinuousClock.now)
        let durationMs = Double(elapsed.components.seconds) * 1_000.0
            + Double(elapsed.components.attoseconds) / 1e15
        signposter.endInterval("MiniHarnessSpan", token.signpostState, "\(outcome.rawValue)")

        let record = PerfSpanRecord(
            id: token.id,
            category: token.category,
            name: token.name,
            startedAt: token.startedAt,
            durationMs: max(0, durationMs),
            outcome: outcome
        )

        lock.withLock { state in
            var agg = state.aggregates[token.category] ?? Aggregate()
            agg.count += 1
            if outcome == .error {
                agg.failureCount += 1
            }
            agg.totalDurationMs += record.durationMs
            agg.lastDurationMs = record.durationMs
            agg.maxDurationMs = max(agg.maxDurationMs, record.durationMs)
            state.aggregates[token.category] = agg

            state.recentSpans.append(record)
            if state.recentSpans.count > maxRecentSpans {
                state.recentSpans.removeFirst(state.recentSpans.count - maxRecentSpans)
            }
        }

        return record
    }

    func measure<T: Sendable>(
        category: PerfCategory,
        name: String,
        operation: () async throws -> T
    ) async rethrows -> T {
        let token = beginSpan(category: category, name: name)
        do {
            let value = try await operation()
            endSpan(token, outcome: .ok)
            return value
        } catch is CancellationError {
            endSpan(token, outcome: .cancelled)
            throw CancellationError()
        } catch {
            endSpan(token, outcome: .error)
            throw error
        }
    }

    func snapshot(recentLimit: Int? = nil) -> PerfTraceSnapshot {
        lock.withLock { state in
            let summaries = state.aggregates.keys
                .sorted { $0.rawValue < $1.rawValue }
                .compactMap { category -> PerfCategorySummary? in
                    guard let agg = state.aggregates[category], agg.count > 0 else { return nil }
                    return PerfCategorySummary(
                        category: category,
                        count: agg.count,
                        failureCount: agg.failureCount,
                        lastDurationMs: agg.lastDurationMs,
                        maxDurationMs: agg.maxDurationMs,
                        averageDurationMs: agg.totalDurationMs / Double(agg.count)
                    )
                }

            let spans: [PerfSpanRecord]
            if let recentLimit {
                spans = Array(state.recentSpans.suffix(max(0, recentLimit)))
            } else {
                spans = state.recentSpans
            }

            return PerfTraceSnapshot(summaries: summaries, recentSpans: spans)
        }
    }
}
