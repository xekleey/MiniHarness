import Foundation
import MiniRuntimeSPI

// MARK: - Backoff Persistence

/// Persistence abstraction for `OnDemandBashProvisioner` failure backoff across launches.
public protocol OnDemandBashBackoffStore: Sendable {
    func failureCount() -> Int
    func lastFailureTimestamp() -> TimeInterval?
    func recordFailure(count: Int, at timestamp: TimeInterval)
    func clearFailures()
}

/// Production `UserDefaults`-backed backoff store.
public struct UserDefaultsBashBackoffStore: OnDemandBashBackoffStore, Sendable {
    private let suiteName: String?
    private let countKey: String
    private let lastFailureKey: String

    public init(
        suiteName: String? = nil,
        countKey: String = "miniharness.bash.install.failCount",
        lastFailureKey: String = "miniharness.bash.install.lastFailAt"
    ) {
        self.suiteName = suiteName
        self.countKey = countKey
        self.lastFailureKey = lastFailureKey
    }

    private var defaults: UserDefaults {
        suiteName.flatMap { UserDefaults(suiteName: $0) } ?? .standard
    }

    public func failureCount() -> Int {
        defaults.integer(forKey: countKey)
    }

    public func lastFailureTimestamp() -> TimeInterval? {
        let value = defaults.double(forKey: lastFailureKey)
        return value > 0 ? value : nil
    }

    public func recordFailure(count: Int, at timestamp: TimeInterval) {
        let d = defaults
        d.set(count, forKey: countKey)
        d.set(timestamp, forKey: lastFailureKey)
    }

    public func clearFailures() {
        let d = defaults
        d.removeObject(forKey: countKey)
        d.removeObject(forKey: lastFailureKey)
    }
}

/// Thread-safe in-memory backoff store for unit tests.
public final class InMemoryBashBackoffStore: OnDemandBashBackoffStore, @unchecked Sendable {
    private let lock = NSLock()
    private var count: Int = 0
    private var lastTimestamp: TimeInterval?

    public init(initialCount: Int = 0, initialLastTimestamp: TimeInterval? = nil) {
        self.count = initialCount
        self.lastTimestamp = initialLastTimestamp
    }

    public func failureCount() -> Int {
        lock.withLock { count }
    }

    public func lastFailureTimestamp() -> TimeInterval? {
        lock.withLock { lastTimestamp }
    }

    public func recordFailure(count: Int, at timestamp: TimeInterval) {
        lock.withLock {
            self.count = count
            self.lastTimestamp = timestamp
        }
    }

    public func clearFailures() {
        lock.withLock {
            self.count = 0
            self.lastTimestamp = nil
        }
    }
}

// MARK: - OnDemandBashProvisioner

/// Transparently probes and installs `/bin/bash` on demand when a command targeting a
/// BusyBox `ash` runtime contains Bash-only syntax (inspired by OpenMinis `OnDemandBash`).
///
/// Safeguards:
/// - Tri-state in-process availability cache (`unknown`, `available`, `unavailable(until:)` with 10-min TTL).
/// - Self-heals via `markDisappeared()` if `/bin/bash` later exits 127 (e.g. user ran `apk del bash`).
/// - At most one failing install attempt per process launch (a successful install re-arms the guard).
/// - Persistent 3-strike / 24h failure backoff so offline or broken mirrors never stall every command.
/// - Optional fast host-side network precheck before invoking `apk add bash`.
public actor OnDemandBashProvisioner {
    public enum Availability: Sendable, Equatable {
        case unknown
        case available
        case unavailable(until: Date)
    }

    public enum Outcome: Sendable, Equatable {
        case available
        case unavailable(reason: String)
    }

    public typealias CommandRunner = @Sendable (_ command: String, _ timeout: Duration) async -> Int32
    public typealias NetworkReachabilityProbe = @Sendable () async -> Bool
    public typealias ClockProvider = @Sendable () -> Date

    private struct RuntimeProvisionState: Sendable {
        var availability: Availability = .unknown
        var attemptedInstallThisLaunch: Bool = false
    }

    private var statesByRuntime: [RuntimeID: RuntimeProvisionState] = [:]

    private let backoffStore: any OnDemandBashBackoffStore
    private let maxStrikes: Int
    private let backoffWindow: TimeInterval
    private let unavailableTTL: TimeInterval
    private let probeTimeout: Duration
    private let installTimeout: Duration
    private let networkProbe: NetworkReachabilityProbe
    private let now: ClockProvider

    public init(
        backoffStore: any OnDemandBashBackoffStore = UserDefaultsBashBackoffStore(),
        maxStrikes: Int = 3,
        backoffWindow: TimeInterval = 24 * 3600,
        unavailableTTL: TimeInterval = 10 * 60,
        probeTimeout: Duration = .seconds(15),
        installTimeout: Duration = .seconds(60),
        networkProbe: @escaping NetworkReachabilityProbe = OnDemandBashProvisioner.defaultNetworkProbe,
        now: @escaping ClockProvider = { Date() }
    ) {
        self.backoffStore = backoffStore
        self.maxStrikes = max(1, maxStrikes)
        self.backoffWindow = max(0, backoffWindow)
        self.unavailableTTL = max(1, unavailableTTL)
        self.probeTimeout = probeTimeout
        self.installTimeout = installTimeout
        self.networkProbe = networkProbe
        self.now = now
    }

    public var currentAvailability: Availability {
        statesByRuntime[.defaultLocal]?.availability ?? .unknown
    }

    public func currentAvailability(for runtimeID: RuntimeID) -> Availability {
        statesByRuntime[runtimeID]?.availability ?? .unknown
    }

    /// Ensures `/bin/bash` is installed and usable in `runtime`.
    public func ensureBash(
        using runtime: any ExecutionRuntime,
        in context: RuntimeSessionContext,
        onStatus: (@Sendable (String) async -> Void)? = nil
    ) async -> Outcome {
        let runtimeID = runtime.descriptor.id
        let isRemote = runtime.descriptor.locality.isRemote
        return await ensureBash(
            runtimeID: runtimeID,
            allowAlpineInstall: !isRemote,
            onStatus: onStatus
        ) { command, timeout in
            await Self.runShellCommand(command, timeout: timeout, using: runtime, in: context)
        }
    }

    /// Testable core entry point accepting an arbitrary command runner returning a POSIX exit code.
    public func ensureBash(
        runtimeID: RuntimeID = .defaultLocal,
        allowAlpineInstall: Bool = true,
        onStatus: (@Sendable (String) async -> Void)? = nil,
        run: CommandRunner
    ) async -> Outcome {
        guard !Task.isCancelled else {
            return .unavailable(reason: "cancelled")
        }
        let currentDate = now()
        var state = statesByRuntime[runtimeID] ?? RuntimeProvisionState()
        switch state.availability {
        case .available:
            return .available
        case .unavailable(let until):
            if currentDate < until {
                return .unavailable(reason: "bash not installed")
            }
            state.availability = .unknown
            statesByRuntime[runtimeID] = state
        case .unknown:
            break
        }

        // 1. Probe whether `/bin/bash` is already installed.
        if await run("command -v bash >/dev/null 2>&1", probeTimeout) == 0 {
            state.availability = .available
            statesByRuntime[runtimeID] = state
            return .available
        }
        guard !Task.isCancelled else {
            return .unavailable(reason: "cancelled")
        }

        // Never auto-run Alpine `apk add bash` on remote SSH hosts (nor probe Alpine CDN from iOS for them).
        guard allowAlpineInstall else {
            state.availability = .unavailable(until: now().addingTimeInterval(unavailableTTL))
            statesByRuntime[runtimeID] = state
            return .unavailable(reason: "bash not installed on remote host")
        }

        // 2. Guard against repeated failing install attempts.
        if state.attemptedInstallThisLaunch {
            state.availability = .unavailable(until: now().addingTimeInterval(unavailableTTL))
            statesByRuntime[runtimeID] = state
            return .unavailable(reason: "bash install already attempted this session")
        }
        if let reason = backoffReason(at: currentDate) {
            state.availability = .unavailable(until: now().addingTimeInterval(unavailableTTL))
            statesByRuntime[runtimeID] = state
            return .unavailable(reason: reason)
        }

        state.attemptedInstallThisLaunch = true
        statesByRuntime[runtimeID] = state

        // 3. Cheap host-side reachability check before running `apk`.
        if !(await networkProbe()) {
            guard !Task.isCancelled else {
                state.attemptedInstallThisLaunch = false
                statesByRuntime[runtimeID] = state
                return .unavailable(reason: "cancelled")
            }
            recordFailure(at: now())
            state.availability = .unavailable(until: now().addingTimeInterval(unavailableTTL))
            statesByRuntime[runtimeID] = state
            return .unavailable(reason: "network/apk mirror unreachable")
        }
        guard !Task.isCancelled else {
            state.attemptedInstallThisLaunch = false
            statesByRuntime[runtimeID] = state
            return .unavailable(reason: "cancelled")
        }

        // 4. Install bash with an independent timeout budget and verify it exists.
        await onStatus?("Installing bash for script compatibility…")
        let rc = await run("apk add --no-progress bash", installTimeout)
        guard !Task.isCancelled else {
            state.attemptedInstallThisLaunch = false
            statesByRuntime[runtimeID] = state
            return .unavailable(reason: "cancelled")
        }
        let verified = rc == 0 ? (await run("command -v bash >/dev/null 2>&1", probeTimeout) == 0) : false
        guard !Task.isCancelled else {
            state.attemptedInstallThisLaunch = false
            statesByRuntime[runtimeID] = state
            return .unavailable(reason: "cancelled")
        }
        if verified {
            backoffStore.clearFailures()
            state.availability = .available
            // Re-arm per-launch guard after a successful install so self-heal still works
            // if bash is later removed inside the same session.
            state.attemptedInstallThisLaunch = false
            statesByRuntime[runtimeID] = state
            return .available
        }

        recordFailure(at: now())
        state.availability = .unavailable(until: now().addingTimeInterval(unavailableTTL))
        statesByRuntime[runtimeID] = state
        return .unavailable(reason: "apk add bash failed (exit code \(rc))")
    }

    /// Invalidates cached `.available` state when `/bin/bash` subsequently fails with exit code 127.
    public func markDisappeared(for runtimeID: RuntimeID = .defaultLocal) {
        var state = statesByRuntime[runtimeID] ?? RuntimeProvisionState()
        state.availability = .unknown
        statesByRuntime[runtimeID] = state
    }

    /// Fully invalidates cached bash availability and per-launch install state for `runtimeID`
    /// (e.g. after resetting a local Linux rootfs/ext4 environment or switching local engines).
    public func invalidate(for runtimeID: RuntimeID) {
        statesByRuntime.removeValue(forKey: runtimeID)
        backoffStore.clearFailures()
    }

    // MARK: - Helpers

    private func backoffReason(at date: Date) -> String? {
        let count = backoffStore.failureCount()
        if count >= maxStrikes {
            return "bash install disabled after \(maxStrikes) failures (retry manually: apk add bash)"
        }
        if let last = backoffStore.lastFailureTimestamp(),
           date.timeIntervalSince1970 - last < backoffWindow {
            return "bash install backing off after a recent failure"
        }
        return nil
    }

    private func recordFailure(at date: Date) {
        let nextCount = backoffStore.failureCount() + 1
        backoffStore.recordFailure(count: nextCount, at: date.timeIntervalSince1970)
    }

    private static func runShellCommand(
        _ command: String,
        timeout: Duration,
        using runtime: any ExecutionRuntime,
        in context: RuntimeSessionContext
    ) async -> Int32 {
        let request = ExecRequest.shell(
            command,
            workingDirectory: context.workingDirectory,
            timeout: timeout,
            mergeStderr: true,
            stdinMode: .null
        )
        do {
            try Task.checkCancellation()
            let execution = try await runtime.spawn(request, in: context)
            var exitCode: Int32 = -1
            try await withTaskCancellationHandler {
                for try await event in execution.events {
                    if case .exited(let code, let signal) = event {
                        exitCode = signal != nil ? (128 + signal!) : code
                    }
                }
            } onCancel: {
                Task {
                    await execution.terminate(gracePeriod: .milliseconds(250))
                }
            }
            return exitCode
        } catch {
            return -1
        }
    }

    public static func defaultNetworkProbe() async -> Bool {
        guard let url = URL(string: "https://dl-cdn.alpinelinux.org/alpine/") else {
            return true
        }
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 5
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse {
                return (200..<500).contains(http.statusCode)
            }
            return true
        } catch {
            return false
        }
    }
}
