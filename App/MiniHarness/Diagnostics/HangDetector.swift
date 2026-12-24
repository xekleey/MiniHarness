import Darwin
import Dispatch
import Foundation
import MiniRuntimeSPI
import os

// MARK: - Hang Types

struct HangEvent: Sendable, Codable, Equatable, Identifiable {
    let id: UUID
    let detectedAt: Date
    let resolvedAt: Date?
    let durationSeconds: Double
    let isOngoing: Bool
    let sampledFrames: [String]
}

struct HangDetectorSnapshot: Sendable, Codable, Equatable {
    let isRunning: Bool
    let isMonitoringPaused: Bool
    let thresholdSeconds: Double
    let totalHangCount: Int
    let activeHang: HangEvent?
    let recentHangs: [HangEvent]
}

// MARK: - Safe Mach Main-Thread Sampler

/// Samples instruction/link-register addresses of the main thread via Mach `thread_get_state`.
///
/// Deadlock-prevention invariant:
/// While the target thread is suspended (`thread_suspend`), ONLY the stack-local `thread_get_state`
/// syscall executes — zero heap allocations, zero Swift locks, zero `dladdr` calls. The target
/// thread is unconditionally resumed (`thread_resume`) before any symbolication or string formatting.
enum MainThreadMachSampler {
    static func captureCurrentThreadPort() -> mach_port_t {
        mach_thread_self()
    }

    static func sampleFrames(targetThread: mach_port_t) -> [String] {
        guard targetThread != mach_port_t(MACH_PORT_NULL), targetThread != mach_thread_self() else {
            return []
        }

        var addresses: [UInt64] = []
        addresses.reserveCapacity(2)

        #if arch(arm64)
        var threadState = arm_thread_state64_t()
        var stateCount = mach_msg_type_number_t(
            MemoryLayout<arm_thread_state64_t>.size / MemoryLayout<UInt32>.size
        )
        let suspendResult = thread_suspend(targetThread)
        guard suspendResult == KERN_SUCCESS else {
            return ["<thread_suspend failed: \(suspendResult)>"]
        }
        let getStateResult = withUnsafeMutablePointer(to: &threadState) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(stateCount)) { intPtr in
                thread_get_state(targetThread, ARM_THREAD_STATE64, intPtr, &stateCount)
            }
        }
        _ = thread_resume(targetThread)

        guard getStateResult == KERN_SUCCESS else {
            return ["<thread_get_state failed: \(getStateResult)>"]
        }
        let pc = UInt64(threadState.__pc)
        let lr = UInt64(threadState.__lr)
        if pc != 0 { addresses.append(pc) }
        if lr != 0 && lr != pc { addresses.append(lr) }

        #elseif arch(x86_64)
        var threadState = x86_thread_state64_t()
        var stateCount = mach_msg_type_number_t(
            MemoryLayout<x86_thread_state64_t>.size / MemoryLayout<UInt32>.size
        )
        let suspendResult = thread_suspend(targetThread)
        guard suspendResult == KERN_SUCCESS else {
            return ["<thread_suspend failed: \(suspendResult)>"]
        }
        let getStateResult = withUnsafeMutablePointer(to: &threadState) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(stateCount)) { intPtr in
                thread_get_state(targetThread, x86_THREAD_STATE64, intPtr, &stateCount)
            }
        }
        _ = thread_resume(targetThread)

        guard getStateResult == KERN_SUCCESS else {
            return ["<thread_get_state failed: \(getStateResult)>"]
        }
        let rip = threadState.__rip
        if rip != 0 { addresses.append(rip) }
        #endif

        // Symbolicate strictly AFTER `thread_resume`.
        return addresses.enumerated().map { index, addr in
            formatAddress(addr, frameIndex: index)
        }
    }

    private static func formatAddress(_ address: UInt64, frameIndex: Int) -> String {
        var info = Dl_info()
        let pointer = UnsafeRawPointer(bitPattern: UInt(address))
        if let pointer, dladdr(pointer, &info) != 0 {
            let imageName: String
            if let fname = info.dli_fname {
                imageName = URL(fileURLWithPath: String(cString: fname)).lastPathComponent
            } else {
                imageName = "<unknown-image>"
            }
            let symbolName: String
            if let sname = info.dli_sname {
                symbolName = String(cString: sname)
            } else {
                symbolName = "<unnamed>"
            }
            let offset: UInt64
            if let saddr = info.dli_saddr {
                let symAddr = UInt64(UInt(bitPattern: saddr))
                offset = address >= symAddr ? (address - symAddr) : 0
            } else {
                offset = 0
            }
            return String(format: "#%d 0x%016llx %@`%@ + %llu", frameIndex, address, imageName, symbolName, offset)
        }
        return String(format: "#%d 0x%016llx <unsymbolicated>", frameIndex, address)
    }
}

// MARK: - HangDetector

/// Dedicated watchdog-thread main-RunLoop hang detector.
///
/// Runs on a dedicated `Thread` (independent of both the main RunLoop and Swift Concurrency's
/// cooperative thread pool) so hangs are detected even under severe executor saturation.
final class HangDetector: Sendable {
    typealias MainThreadProbe = @Sendable (@escaping @Sendable () -> Void) -> Void
    typealias StackSampler = @Sendable () -> [String]

    static let defaultThresholdSeconds: TimeInterval = 2.0
    static let defaultPollIntervalSeconds: TimeInterval = 0.25
    static let defaultMaxHistoryCount = 32

    private struct WatchdogState: Sendable {
        var isRunning: Bool = false
        var shouldStop: Bool = false
        var generation: UInt64 = 0
        var isMonitoringPaused: Bool = false
        var mainThreadPort: mach_port_t = mach_port_t(MACH_PORT_NULL)
        var totalHangCount: Int = 0
        var activeHang: HangEvent?
        var recentHangs: [HangEvent] = []
    }

    let thresholdSeconds: TimeInterval
    let pollIntervalSeconds: TimeInterval
    let maxHistoryCount: Int

    private let breadcrumbs: CrashBreadcrumbs?
    private let perfTrace: PerfTrace?
    private let probe: MainThreadProbe
    private let customSampler: StackSampler?
    private let lock: OSAllocatedUnfairLock<WatchdogState>
    private let broadcaster: StateBroadcaster<HangDetectorSnapshot>
    private let wakeSemaphore = DispatchSemaphore(value: 0)

    init(
        thresholdSeconds: TimeInterval = HangDetector.defaultThresholdSeconds,
        pollIntervalSeconds: TimeInterval = HangDetector.defaultPollIntervalSeconds,
        maxHistoryCount: Int = HangDetector.defaultMaxHistoryCount,
        breadcrumbs: CrashBreadcrumbs? = nil,
        perfTrace: PerfTrace? = nil,
        probe: MainThreadProbe? = nil,
        stackSampler: StackSampler? = nil
    ) {
        let safeThreshold = max(0.02, thresholdSeconds)
        let safePoll = max(0.01, min(pollIntervalSeconds, safeThreshold / 2.0))
        self.thresholdSeconds = safeThreshold
        self.pollIntervalSeconds = safePoll
        self.maxHistoryCount = max(4, maxHistoryCount)
        self.breadcrumbs = breadcrumbs
        self.perfTrace = perfTrace
        self.probe = probe ?? { ack in
            DispatchQueue.main.async {
                ack()
            }
        }
        self.customSampler = stackSampler
        self.lock = OSAllocatedUnfairLock(initialState: WatchdogState())
        self.broadcaster = StateBroadcaster(
            initialState: HangDetectorSnapshot(
                isRunning: false,
                isMonitoringPaused: false,
                thresholdSeconds: safeThreshold,
                totalHangCount: 0,
                activeHang: nil,
                recentHangs: []
            )
        )
    }

    deinit {
        stop()
    }

    var currentSnapshot: HangDetectorSnapshot {
        broadcaster.currentState
    }

    func subscribe() -> AsyncStream<HangDetectorSnapshot> {
        broadcaster.subscribe()
    }

    /// Starts the dedicated watchdog thread. Idempotent if already running.
    func start() {
        let launchGeneration: UInt64? = lock.withLock { state in
            guard !state.isRunning else { return nil }
            state.isRunning = true
            state.shouldStop = false
            state.generation &+= 1
            return state.generation
        }
        guard let generation = launchGeneration else { return }

        if customSampler == nil {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let port = MainThreadMachSampler.captureCurrentThreadPort()
                let kept = self.lock.withLock { state -> Bool in
                    guard state.isRunning && state.generation == generation else {
                        return false
                    }
                    if state.mainThreadPort != mach_port_t(MACH_PORT_NULL) {
                        mach_port_deallocate(mach_task_self_, state.mainThreadPort)
                    }
                    state.mainThreadPort = port
                    return true
                }
                if !kept && port != mach_port_t(MACH_PORT_NULL) {
                    mach_port_deallocate(mach_task_self_, port)
                }
            }
        }

        publishSnapshot()

        let thread = Thread { [weak self] in
            self?.runWatchdogLoop(generation: generation)
        }
        thread.name = "dev.miniharness.hang-detector"
        thread.qualityOfService = .utility
        thread.start()
    }

    /// Stops the watchdog thread cleanly.
    func stop() {
        let wasRunning = lock.withLock { state -> Bool in
            let running = state.isRunning
            state.shouldStop = true
            state.isRunning = false
            if state.mainThreadPort != mach_port_t(MACH_PORT_NULL) {
                mach_port_deallocate(mach_task_self_, state.mainThreadPort)
                state.mainThreadPort = mach_port_t(MACH_PORT_NULL)
            }
            return running
        }
        if wasRunning {
            wakeSemaphore.signal()
            publishSnapshot()
        }
    }

    /// Pauses or resumes hang detection (e.g. when the app transitions to/from background).
    func setMonitoringPaused(_ paused: Bool) {
        lock.withLock { state in
            state.isMonitoringPaused = paused
            if paused {
                state.activeHang = nil
            }
        }
        wakeSemaphore.signal()
        publishSnapshot()
    }

    // MARK: - Watchdog Thread Loop

    private func runWatchdogLoop(generation: UInt64) {
        while true {
            let (shouldExit, isPaused) = lock.withLock {
                ($0.shouldStop || $0.generation != generation, $0.isMonitoringPaused)
            }
            if shouldExit { break }

            if isPaused {
                _ = wakeSemaphore.wait(timeout: .now() + pollIntervalSeconds)
                continue
            }

            let ackSemaphore = DispatchSemaphore(value: 0)
            let pingSentAt = ContinuousClock.now
            let pingWallTime = Date()
            probe {
                ackSemaphore.signal()
            }

            // Wait for acknowledgement in short slices so stop()/pause() remain responsive.
            var activeHangID: UUID?
            var activePerfToken: PerfSpanToken?
            var sampledFrames: [String] = []
            var acknowledged = false

            while !acknowledged {
                let (stopNow, pausedNow) = lock.withLock {
                    ($0.shouldStop || $0.generation != generation, $0.isMonitoringPaused)
                }
                if stopNow || pausedNow {
                    if let token = activePerfToken {
                        perfTrace?.endSpan(token, outcome: .cancelled)
                    }
                    break
                }

                let waitResult = ackSemaphore.wait(timeout: .now() + pollIntervalSeconds)
                if waitResult == .success {
                    acknowledged = true
                    break
                }

                let elapsed = pingSentAt.duration(to: ContinuousClock.now)
                let elapsedSeconds = Self.durationToSeconds(elapsed)

                if elapsedSeconds >= thresholdSeconds {
                    if activeHangID == nil {
                        let hangID = UUID()
                        activeHangID = hangID
                        activePerfToken = perfTrace?.beginSpan(category: .hangDetection, name: "main_thread_hang")
                        sampledFrames = captureFrames()

                        let ongoing = HangEvent(
                            id: hangID,
                            detectedAt: pingWallTime,
                            resolvedAt: nil,
                            durationSeconds: elapsedSeconds,
                            isOngoing: true,
                            sampledFrames: sampledFrames
                        )
                        lock.withLock { state in
                            state.totalHangCount += 1
                            state.activeHang = ongoing
                        }
                        publishSnapshot()

                        breadcrumbs?.record(
                            category: .hang,
                            severity: .warning,
                            message: String(format: "Main thread hang detected (>= %.2fs)", elapsedSeconds),
                            metadata: [
                                "hang_id": hangID.uuidString,
                                "top_frame": sampledFrames.first ?? "<unavailable>",
                            ]
                        )
                    } else if let hangID = activeHangID {
                        let updated = HangEvent(
                            id: hangID,
                            detectedAt: pingWallTime,
                            resolvedAt: nil,
                            durationSeconds: elapsedSeconds,
                            isOngoing: true,
                            sampledFrames: sampledFrames
                        )
                        lock.withLock { state in
                            state.activeHang = updated
                        }
                        publishSnapshot()
                    }
                }
            }

            if acknowledged, let hangID = activeHangID {
                let totalDuration = Self.durationToSeconds(pingSentAt.duration(to: ContinuousClock.now))
                if let token = activePerfToken {
                    perfTrace?.endSpan(token, outcome: .ok)
                }

                let resolved = HangEvent(
                    id: hangID,
                    detectedAt: pingWallTime,
                    resolvedAt: Date(),
                    durationSeconds: totalDuration,
                    isOngoing: false,
                    sampledFrames: sampledFrames
                )

                lock.withLock { state in
                    state.activeHang = nil
                    state.recentHangs.append(resolved)
                    if state.recentHangs.count > maxHistoryCount {
                        state.recentHangs.removeFirst(state.recentHangs.count - maxHistoryCount)
                    }
                }
                publishSnapshot()

                breadcrumbs?.record(
                    category: .hang,
                    severity: .info,
                    message: String(format: "Main thread hang resolved after %.2fs", totalDuration),
                    metadata: ["hang_id": hangID.uuidString]
                )
            }

            // Cadence pause before next probe.
            let stopAfter = lock.withLock { $0.shouldStop || $0.generation != generation }
            if stopAfter { break }
            _ = wakeSemaphore.wait(timeout: .now() + pollIntervalSeconds)
        }
    }

    private func captureFrames() -> [String] {
        if let customSampler {
            return customSampler()
        }
        // Retain a send right under `lock` so concurrent `stop()` cannot deallocate the port mid-sample.
        let retainedPort: mach_port_t = lock.withLock { state in
            let port = state.mainThreadPort
            guard port != mach_port_t(MACH_PORT_NULL) else { return mach_port_t(MACH_PORT_NULL) }
            guard mach_port_mod_refs(mach_task_self_, port, MACH_PORT_RIGHT_SEND, 1) == KERN_SUCCESS else {
                return mach_port_t(MACH_PORT_NULL)
            }
            return port
        }
        guard retainedPort != mach_port_t(MACH_PORT_NULL) else { return [] }
        defer { mach_port_deallocate(mach_task_self_, retainedPort) }
        return MainThreadMachSampler.sampleFrames(targetThread: retainedPort)
    }

    private func publishSnapshot() {
        let snapshot = lock.withLock { state in
            HangDetectorSnapshot(
                isRunning: state.isRunning,
                isMonitoringPaused: state.isMonitoringPaused,
                thresholdSeconds: thresholdSeconds,
                totalHangCount: state.totalHangCount,
                activeHang: state.activeHang,
                recentHangs: state.recentHangs
            )
        }
        broadcaster.send(snapshot)
    }

    private static func durationToSeconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }
}
