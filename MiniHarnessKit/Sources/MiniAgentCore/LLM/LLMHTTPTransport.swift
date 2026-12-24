import Foundation
import os

/// Streaming HTTP response abstraction decoupling LLM protocol clients from `URLSession` internals.
public struct LLMHTTPStreamResponse: Sendable {
    public let statusCode: Int
    public let headers: [String: String]
    public let bodyChunks: AsyncThrowingStream<Data, Error>

    public init(
        statusCode: Int,
        headers: [String: String],
        bodyChunks: AsyncThrowingStream<Data, Error>
    ) {
        self.statusCode = statusCode
        self.headers = headers
        self.bodyChunks = bodyChunks
    }

    /// Case-insensitive HTTP header lookup.
    public func headerValue(for name: String) -> String? {
        let lower = name.lowercased()
        for (key, value) in headers where key.lowercased() == lower {
            return value
        }
        return nil
    }

    /// Parses RFC 9110 `Retry-After` header (integer/fractional delta seconds or HTTP-date).
    public func retryAfterDuration(now: Date = Date()) -> Duration? {
        guard let raw = headerValue(for: "retry-after")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        let maxRetryAfterSeconds = 86_400.0
        if let seconds = Double(raw), seconds.isFinite, seconds >= 0 {
            let clamped = min(seconds, maxRetryAfterSeconds)
            return .milliseconds(Int64((clamped * 1_000.0).rounded()))
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        if let targetDate = formatter.date(from: raw) {
            let delta = min(max(0.0, targetDate.timeIntervalSince(now)), maxRetryAfterSeconds)
            return .milliseconds(Int64((delta * 1_000.0).rounded()))
        }
        return nil
    }

    /// Collects up to `maxBytes` of the response body (used for HTTP error diagnostics).
    public func collectBodyText(maxBytes: Int = 16_384) async -> String {
        var collected = Data()
        do {
            for try await chunk in bodyChunks {
                let remaining = maxBytes - collected.count
                guard remaining > 0 else { break }
                if chunk.count <= remaining {
                    collected.append(chunk)
                } else {
                    collected.append(chunk.prefix(remaining))
                    break
                }
            }
        } catch {
            // Best-effort diagnostic body collection on already-failed HTTP status.
        }
        return String(decoding: collected, as: UTF8.self)
    }
}

public protocol LLMHTTPTransport: Sendable {
    func stream(for request: URLRequest) async throws -> LLMHTTPStreamResponse
}

// MARK: - Production URLSession Streaming Transport

/// Production streaming HTTP transport backed by `URLSessionDataDelegate`.
///
/// Delivers native OS `Data` chunks directly without per-byte async overhead,
/// maps transient transport failures cleanly to `TransientInfraError`, and
/// immediately cancels the underlying `URLSessionDataTask` on task or stream cancellation.
public final class URLSessionHTTPTransport: LLMHTTPTransport, @unchecked Sendable {
    private let configuration: URLSessionConfiguration

    public init(configuration: URLSessionConfiguration = .ephemeral) {
        let copy = (configuration.copy() as? URLSessionConfiguration) ?? .ephemeral
        copy.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        copy.urlCache = nil
        self.configuration = copy
    }

    public func stream(for request: URLRequest) async throws -> LLMHTTPStreamResponse {
        try Task.checkCancellation()

        let delegate = StreamingTaskDelegate()
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        let dataTask = session.dataTask(with: request)

        return try await withTaskCancellationHandler {
            try await delegate.start(task: dataTask, session: session)
        } onCancel: {
            delegate.cancel()
        }
    }
}

private final class StreamingTaskDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private struct State {
        var task: URLSessionDataTask?
        var session: URLSession?
        var headerContinuation: CheckedContinuation<LLMHTTPStreamResponse, Error>?
        var bodyContinuation: AsyncThrowingStream<Data, Error>.Continuation?
        var didResumeHeader: Bool = false
        var didFinishBody: Bool = false
        var isCancelled: Bool = false
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    func start(
        task: URLSessionDataTask,
        session: URLSession
    ) async throws -> LLMHTTPStreamResponse {
        try await withCheckedThrowingContinuation { continuation in
            let shouldCancelImmediately: Bool = lock.withLock { state in
                state.task = task
                state.session = session
                if state.isCancelled {
                    state.didResumeHeader = true
                    return true
                }
                state.headerContinuation = continuation
                return false
            }

            if shouldCancelImmediately {
                task.cancel()
                session.invalidateAndCancel()
                continuation.resume(throwing: CancellationError())
                return
            }

            task.resume()
        }
    }

    func cancel() {
        let actions: (
            task: URLSessionDataTask?,
            session: URLSession?,
            header: CheckedContinuation<LLMHTTPStreamResponse, Error>?,
            body: AsyncThrowingStream<Data, Error>.Continuation?
        ) = lock.withLock { state in
            state.isCancelled = true
            let header = state.didResumeHeader ? nil : state.headerContinuation
            state.headerContinuation = nil
            state.didResumeHeader = true

            let body = state.didFinishBody ? nil : state.bodyContinuation
            state.bodyContinuation = nil
            state.didFinishBody = true

            return (state.task, state.session, header, body)
        }

        actions.task?.cancel()
        actions.session?.invalidateAndCancel()
        actions.header?.resume(throwing: CancellationError())
        actions.body?.finish(throwing: CancellationError())
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let httpResponse = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            failAll(
                with: FatalTurnError(
                    category: .protocolMismatch,
                    code: "invalid_http_response",
                    message: "LLM transport received a non-HTTP response."
                )
            )
            return
        }

        var normalizedHeaders: [String: String] = [:]
        for (rawKey, rawValue) in httpResponse.allHeaderFields {
            let key = String(describing: rawKey)
            let value = String(describing: rawValue)
            normalizedHeaders[key] = value
        }

        let bodyStream = AsyncThrowingStream<Data, Error> { continuation in
            let alreadyCancelled = lock.withLock { state -> Bool in
                if state.isCancelled || state.didFinishBody {
                    return true
                }
                state.bodyContinuation = continuation
                return false
            }
            if alreadyCancelled {
                continuation.finish(throwing: CancellationError())
                return
            }
            continuation.onTermination = { [weak self] termination in
                if case .cancelled = termination {
                    self?.cancel()
                }
            }
        }

        let streamResponse = LLMHTTPStreamResponse(
            statusCode: httpResponse.statusCode,
            headers: normalizedHeaders,
            bodyChunks: bodyStream
        )

        let headerCont: CheckedContinuation<LLMHTTPStreamResponse, Error>? = lock.withLock { state in
            guard !state.didResumeHeader else { return nil }
            state.didResumeHeader = true
            let cont = state.headerContinuation
            state.headerContinuation = nil
            return cont
        }

        if let headerCont {
            completionHandler(.allow)
            headerCont.resume(returning: streamResponse)
        } else {
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !data.isEmpty else { return }
        let bodyCont: AsyncThrowingStream<Data, Error>.Continuation? = lock.withLock { state in
            state.didFinishBody ? nil : state.bodyContinuation
        }
        bodyCont?.yield(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if let error {
            let mapped = LLMErrorClassifier.classifyTransportError(error)
            failAll(with: mapped)
            return
        }

        let actions: (
            session: URLSession?,
            header: CheckedContinuation<LLMHTTPStreamResponse, Error>?,
            body: AsyncThrowingStream<Data, Error>.Continuation?
        ) = lock.withLock { state in
            let header = state.didResumeHeader ? nil : state.headerContinuation
            state.headerContinuation = nil
            state.didResumeHeader = true

            let body = state.didFinishBody ? nil : state.bodyContinuation
            state.bodyContinuation = nil
            state.didFinishBody = true

            return (state.session, header, body)
        }

        actions.header?.resume(
            throwing: TransientInfraError(
                category: .connectionLost,
                code: "empty_http_response",
                message: "HTTP connection closed before receiving response headers."
            )
        )
        actions.body?.finish()
        actions.session?.finishTasksAndInvalidate()
    }

    private func failAll(with error: Error) {
        let actions: (
            session: URLSession?,
            header: CheckedContinuation<LLMHTTPStreamResponse, Error>?,
            body: AsyncThrowingStream<Data, Error>.Continuation?
        ) = lock.withLock { state in
            let header = state.didResumeHeader ? nil : state.headerContinuation
            state.headerContinuation = nil
            state.didResumeHeader = true

            let body = state.didFinishBody ? nil : state.bodyContinuation
            state.bodyContinuation = nil
            state.didFinishBody = true

            return (state.session, header, body)
        }

        actions.header?.resume(throwing: error)
        actions.body?.finish(throwing: error)
        actions.session?.invalidateAndCancel()
    }
}
