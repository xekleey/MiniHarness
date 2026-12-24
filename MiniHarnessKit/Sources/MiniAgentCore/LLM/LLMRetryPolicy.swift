import Foundation

/// Exponential backoff with symmetric jitter retry policy strictly for `TransientInfraError`.
public struct LLMRetryPolicy: Sendable, Codable, Equatable, Hashable {
    /// Total attempts including the initial try (`maxAttempts == 1` disables retries).
    public let maxAttempts: Int
    public let baseDelayMilliseconds: Int64
    public let maxDelayMilliseconds: Int64
    /// Jitter ratio in `[0.0, 0.5]`; e.g., `0.25` varies delay by ±25%.
    public let jitterFraction: Double
    /// Maximum visible text+reasoning characters already streamed before a mid-stream disconnect
    /// stops auto-retrying from zero and instead preserves partial output for user Continue/Retry.
    public let maxMidStreamRetryCharacters: Int

    public init(
        maxAttempts: Int = 4,
        baseDelayMilliseconds: Int64 = 500,
        maxDelayMilliseconds: Int64 = 16_000,
        jitterFraction: Double = 0.25,
        maxMidStreamRetryCharacters: Int = 256
    ) {
        self.maxAttempts = max(1, maxAttempts)
        self.baseDelayMilliseconds = max(0, baseDelayMilliseconds)
        self.maxDelayMilliseconds = max(self.baseDelayMilliseconds, maxDelayMilliseconds)
        self.jitterFraction = min(max(0.0, jitterFraction), 0.5)
        self.maxMidStreamRetryCharacters = max(0, maxMidStreamRetryCharacters)
    }

    public static let standard = LLMRetryPolicy()
    public static let disabled = LLMRetryPolicy(
        maxAttempts: 1,
        baseDelayMilliseconds: 0,
        maxDelayMilliseconds: 0,
        jitterFraction: 0,
        maxMidStreamRetryCharacters: 0
    )

    /// Computes retry delay for a failed 1-based `attempt` (e.g., `attempt == 1` is the delay before retry #1).
    /// `randomUnit` must be in `[0.0, 1.0]`, injectable for deterministic testing.
    public func computeDelay(
        forFailedAttempt attempt: Int,
        suggestedDelay: Duration? = nil,
        randomUnit: Double = Double.random(in: 0.0...1.0)
    ) -> Duration {
        let clampedUnit = min(max(0.0, randomUnit), 1.0)

        if let suggestedDelay {
            let suggestedMs = Self.durationToMilliseconds(suggestedDelay)
            let boundedMs = min(max(0.0, suggestedMs), Double(max(maxDelayMilliseconds, 60_000)))
            // Add tiny positive jitter (0..10%) to avoid synchronized thundering-herd retries.
            let jittered = boundedMs * (1.0 + clampedUnit * min(jitterFraction, 0.1))
            return .milliseconds(Int64(jittered.rounded()))
        }

        let exponent = max(0, min(attempt - 1, 20))
        let exponentialMs = Double(baseDelayMilliseconds) * pow(2.0, Double(exponent))
        let cappedMs = min(exponentialMs, Double(maxDelayMilliseconds))
        let multiplier = (1.0 - jitterFraction) + (2.0 * jitterFraction * clampedUnit)
        let finalMs = max(0.0, cappedMs * multiplier)
        return .milliseconds(Int64(finalMs.rounded()))
    }

    private static func durationToMilliseconds(_ duration: Duration) -> Double {
        let components = duration.components
        let secondsMs = Double(components.seconds) * 1_000.0
        let attoMs = Double(components.attoseconds) / 1_000_000_000_000_000.0
        return secondsMs + attoMs
    }
}

/// Retries an `LLMProvider.stream(_:)` call strictly on `TransientInfraError` using `LLMRetryPolicy`.
///
/// Guarantees:
/// - Never retries `FatalTurnError`, `ModelRecoverableError`, or `CancellationError`.
/// - Emits `.streamReset(attempt:reason:)` before re-streaming if the failed attempt already
///   emitted any events, preventing partial-chunk corruption or duplicated assistant text.
public struct LLMRetryingProvider: LLMProvider, Sendable {
    public typealias SleepFunction = @Sendable (Duration) async throws -> Void
    public typealias RandomUnitFunction = @Sendable () -> Double

    public let wrapped: any LLMProvider
    public let policy: LLMRetryPolicy
    private let sleepFn: SleepFunction
    private let randomUnitFn: RandomUnitFunction

    public var providerID: String { wrapped.providerID }
    public var defaultModelID: String { wrapped.defaultModelID }
    public var contextWindowTokens: Int { wrapped.contextWindowTokens }
    public var capabilities: LLMProviderCapabilities { wrapped.capabilities }

    public init(
        wrapping provider: any LLMProvider,
        policy: LLMRetryPolicy = .standard,
        sleep: @escaping SleepFunction = { duration in
            if duration > .zero {
                try await Task.sleep(for: duration)
            }
        },
        randomUnit: @escaping RandomUnitFunction = { Double.random(in: 0.0...1.0) }
    ) {
        self.wrapped = provider
        self.policy = policy
        self.sleepFn = sleep
        self.randomUnitFn = randomUnit
    }

    public func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMStreamEvent, Error> {
        let wrapped = self.wrapped
        let policy = self.policy
        let sleepFn = self.sleepFn
        let randomUnitFn = self.randomUnitFn

        return AsyncThrowingStream { continuation in
            let worker = Task {
                var attempt = 1
                while true {
                    if Task.isCancelled {
                        continuation.finish(throwing: CancellationError())
                        return
                    }

                    var emittedAnyEventInAttempt = false
                    var streamValidator = LLMStreamAccumulator()
                    var pendingRetryDelay: Duration? = nil
                    do {
                        for try await event in wrapped.stream(request) {
                            if Task.isCancelled {
                                continuation.finish(throwing: CancellationError())
                                return
                            }
                            emittedAnyEventInAttempt = true
                            streamValidator.apply(event)
                            continuation.yield(event)
                        }
                        if Task.isCancelled {
                            continuation.finish(throwing: CancellationError())
                            return
                        }
                        // Verify terminal completeness inside the retry boundary so streams that close
                        // without a finish reason or with truncated tool-call metadata retry cleanly.
                        _ = try streamValidator.finalize(modelID: request.modelID)
                        continuation.finish()
                        return
                    } catch is CancellationError {
                        continuation.finish(throwing: CancellationError())
                        return
                    } catch let transient as TransientInfraError {
                        if Task.isCancelled {
                            continuation.finish(throwing: CancellationError())
                            return
                        }
                        // If substantial visible text/reasoning has already been streamed to the user,
                        // do NOT wipe the screen and double-bill from zero — preserve partial output cleanly.
                        if streamValidator.visibleOutputCharacterCount >= policy.maxMidStreamRetryCharacters,
                           streamValidator.visibleOutputCharacterCount > 0 {
                            let interrupted = TransientInfraError(
                                category: .streamInterrupted,
                                code: transient.code,
                                message: transient.message,
                                httpStatusCode: transient.httpStatusCode,
                                suggestedDelay: transient.suggestedDelay
                            )
                            continuation.finish(throwing: interrupted)
                            return
                        }
                        guard attempt < policy.maxAttempts else {
                            continuation.finish(throwing: transient)
                            return
                        }
                        let delay = policy.computeDelay(
                            forFailedAttempt: attempt,
                            suggestedDelay: transient.suggestedDelay,
                            randomUnit: randomUnitFn()
                        )
                        attempt += 1
                        if emittedAnyEventInAttempt {
                            continuation.yield(
                                .streamReset(
                                    attempt: attempt,
                                    reason: "\(transient.code): \(transient.message)"
                                )
                            )
                        }
                        let delayMs = Int64(
                            (Double(delay.components.seconds) * 1_000.0
                                + Double(delay.components.attoseconds) / 1_000_000_000_000_000.0).rounded()
                        )
                        continuation.yield(
                            .retrying(
                                RetryStatus(
                                    attempt: attempt,
                                    maxAttempts: policy.maxAttempts,
                                    delayMilliseconds: max(0, delayMs),
                                    category: transient.category,
                                    reason: transient.message
                                )
                            )
                        )
                        pendingRetryDelay = delay
                    } catch {
                        // FatalTurnError, ModelRecoverableError, or any non-transient failure must NOT be retried.
                        continuation.finish(throwing: error)
                        return
                    }

                    if let delay = pendingRetryDelay {
                        do {
                            try await sleepFn(delay)
                        } catch {
                            continuation.finish(throwing: error)
                            return
                        }
                    }
                }
            }

            continuation.onTermination = { _ in
                worker.cancel()
            }
        }
    }
}
