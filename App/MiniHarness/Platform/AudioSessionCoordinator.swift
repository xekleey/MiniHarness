import AVFoundation
import Foundation
import os

struct AudioSessionProfile: Sendable, Equatable {
    let category: AVAudioSession.Category
    let mode: AVAudioSession.Mode
    let options: AVAudioSession.CategoryOptions

    static let replyTTS = AudioSessionProfile(
        category: .playback,
        mode: .spokenAudio,
        options: [.duckOthers]
    )
}

enum AudioSessionSystemEvent: Sendable, Equatable {
    case interruptionBegan
    case interruptionEnded(shouldResume: Bool)
    case routeOldDeviceUnavailable
}

protocol AudioSessionBackend: Sendable {
    func configure(profile: AudioSessionProfile) throws
    func setActive(_ active: Bool, notifyOthersOnDeactivation: Bool) throws
}

final class SystemAudioSessionBackend: AudioSessionBackend {
    func configure(profile: AudioSessionProfile) throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(profile.category, mode: profile.mode, options: profile.options)
    }

    func setActive(_ active: Bool, notifyOthersOnDeactivation: Bool) throws {
        let session = AVAudioSession.sharedInstance()
        if active {
            try session.setActive(true)
        } else if notifyOthersOnDeactivation {
            try session.setActive(false, options: .notifyOthersOnDeactivation)
        } else {
            try session.setActive(false)
        }
    }
}

/// The single owner of `AVAudioSession` category, activation, and system audio interruption /
/// route-change arbitration for spoken reply narration (`BackgroundAudioSpeechService`).
final class AudioSessionCoordinator: @unchecked Sendable {
    enum Intent: Int, CaseIterable, Hashable, Comparable, Sendable {
        case replyTTS = 1

        static func < (lhs: Intent, rhs: Intent) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    private struct State {
        var activeIntents: Set<Intent> = []
        var appliedProfile: AudioSessionProfile?
        var isSessionActive: Bool = false
        var eventContinuations: [UUID: AsyncStream<AudioSessionSystemEvent>.Continuation] = [:]
    }

    private struct NotificationTokenBox: @unchecked Sendable {
        let token: NSObjectProtocol
    }

    private let backend: any AudioSessionBackend
    private let breadcrumbs: CrashBreadcrumbs?
    private let stateLock = OSAllocatedUnfairLock(initialState: State())
    private let observerLock = OSAllocatedUnfairLock<[NotificationTokenBox]>(initialState: [])
    private let serialQueue = DispatchQueue(
        label: "dev.miniharness.audio-session-coordinator",
        qos: .userInitiated
    )

    init(
        backend: any AudioSessionBackend = SystemAudioSessionBackend(),
        breadcrumbs: CrashBreadcrumbs? = nil,
        installSystemObservers: Bool? = nil
    ) {
        self.backend = backend
        self.breadcrumbs = breadcrumbs
        let shouldInstall = installSystemObservers ?? (backend is SystemAudioSessionBackend)
        if shouldInstall {
            self.installObservers()
        }
    }

    deinit {
        let tokens = observerLock.withLock { list -> [NotificationTokenBox] in
            let copy = list
            list.removeAll()
            return copy
        }
        for box in tokens {
            NotificationCenter.default.removeObserver(box.token)
        }
        let continuations = stateLock.withLock { state -> [AsyncStream<AudioSessionSystemEvent>.Continuation] in
            let copy = Array(state.eventContinuations.values)
            state.eventContinuations.removeAll()
            return copy
        }
        for cont in continuations {
            cont.finish()
        }
    }

    var activeIntents: Set<Intent> {
        stateLock.withLock { $0.activeIntents }
    }

    var highestIntent: Intent? {
        stateLock.withLock { $0.activeIntents.max() }
    }

    var isSessionActive: Bool {
        stateLock.withLock { $0.isSessionActive }
    }

    /// Subscribes to arbitrated system audio interruption and route-change events.
    func subscribeSystemEvents() -> AsyncStream<AudioSessionSystemEvent> {
        let id = UUID()
        return AsyncStream { continuation in
            stateLock.withLock { state in
                state.eventContinuations[id] = continuation
            }
            continuation.onTermination = { [weak self] _ in
                self?.stateLock.withLock { state in
                    _ = state.eventContinuations.removeValue(forKey: id)
                }
            }
        }
    }

    /// Declares that `intent` requires the audio session and awaits serial application.
    @discardableResult
    func begin(_ intent: Intent) async -> Bool {
        let targetProfile = stateLock.withLock { state -> AudioSessionProfile? in
            state.activeIntents.insert(intent)
            return Self.resolveProfile(activeIntents: state.activeIntents)
        }
        return await applyOnSerialQueue(targetProfile: targetProfile, reason: "begin(\(intent))")
    }

    /// Releases `intent` and deactivates the session with `.notifyOthersOnDeactivation` when idle.
    @discardableResult
    func end(_ intent: Intent) async -> Bool {
        let nextProfile = stateLock.withLock { state -> AudioSessionProfile? in
            state.activeIntents.remove(intent)
            return Self.resolveProfile(activeIntents: state.activeIntents)
        }
        return await applyOnSerialQueue(targetProfile: nextProfile, reason: "end(\(intent))")
    }

    /// Re-applies the active profile (e.g. after audio interruption ended or route change).
    @discardableResult
    func reactivateCurrentProfile(reason: String = "reactivate") async -> Bool {
        let targetProfile = stateLock.withLock { state -> AudioSessionProfile? in
            Self.resolveProfile(activeIntents: state.activeIntents)
        }
        return await applyOnSerialQueue(
            targetProfile: targetProfile,
            forceReapply: true,
            reason: reason
        )
    }

    /// Processes a system interruption deterministically (exposed internally for unit tests).
    func handleSystemInterruption(
        type: AVAudioSession.InterruptionType?,
        options: AVAudioSession.InterruptionOptions
    ) async {
        guard let type else { return }
        switch type {
        case .began:
            stateLock.withLock { state in
                state.isSessionActive = false
            }
            breadcrumbs?.record(
                category: .lifecycle,
                severity: .info,
                message: "AVAudioSession interruption began"
            )
            emitSystemEvent(.interruptionBegan)

        case .ended:
            let shouldResume = options.contains(.shouldResume)
            breadcrumbs?.record(
                category: .lifecycle,
                severity: .info,
                message: "AVAudioSession interruption ended (shouldResume=\(shouldResume))"
            )
            let hasActive = stateLock.withLock { !$0.activeIntents.isEmpty }
            if hasActive && shouldResume {
                _ = await reactivateCurrentProfile(reason: "interruption_ended")
            }
            emitSystemEvent(.interruptionEnded(shouldResume: shouldResume))

        @unknown default:
            break
        }
    }

    /// Processes an audio route change deterministically (exposed internally for unit tests).
    func handleSystemRouteChange(reason: AVAudioSession.RouteChangeReason?) async {
        guard reason == .oldDeviceUnavailable else { return }
        breadcrumbs?.record(
            category: .lifecycle,
            severity: .info,
            message: "AVAudioSession route oldDeviceUnavailable"
        )
        emitSystemEvent(.routeOldDeviceUnavailable)
    }

    static func resolveProfile(activeIntents: Set<Intent>) -> AudioSessionProfile? {
        activeIntents.contains(.replyTTS) ? .replyTTS : nil
    }

    private func installObservers() {
        let interruptionObs = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: nil
        ) { [weak self] note in
            let rawType = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let rawOptions = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            guard let self, let rawType else { return }
            let type = AVAudioSession.InterruptionType(rawValue: rawType)
            let options = AVAudioSession.InterruptionOptions(rawValue: rawOptions)
            Task {
                await self.handleSystemInterruption(type: type, options: options)
            }
        }
        let routeObs = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] note in
            let rawReason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            guard let self, let rawReason else { return }
            let reason = AVAudioSession.RouteChangeReason(rawValue: rawReason)
            Task {
                await self.handleSystemRouteChange(reason: reason)
            }
        }
        let interruptionBox = NotificationTokenBox(token: interruptionObs)
        let routeBox = NotificationTokenBox(token: routeObs)
        observerLock.withLock { list in
            list = [interruptionBox, routeBox]
        }
    }

    private func emitSystemEvent(_ event: AudioSessionSystemEvent) {
        let continuations = stateLock.withLock { Array($0.eventContinuations.values) }
        for cont in continuations {
            cont.yield(event)
        }
    }

    private func applyOnSerialQueue(
        targetProfile: AudioSessionProfile?,
        forceReapply: Bool = false,
        reason: String
    ) async -> Bool {
        await withCheckedContinuation { continuation in
            serialQueue.async { [backend, stateLock, breadcrumbs] in
                let result: Bool
                if let profile = targetProfile {
                    let alreadyApplied = stateLock.withLock { state in
                        !forceReapply && state.isSessionActive && state.appliedProfile == profile
                    }
                    if alreadyApplied {
                        result = true
                    } else {
                        do {
                            try backend.configure(profile: profile)
                            try backend.setActive(true, notifyOthersOnDeactivation: false)
                            stateLock.withLock { state in
                                state.appliedProfile = profile
                                state.isSessionActive = true
                            }
                            result = true
                        } catch {
                            stateLock.withLock { state in
                                state.isSessionActive = false
                            }
                            breadcrumbs?.record(
                                category: .lifecycle,
                                severity: .warning,
                                message: "AudioSession activate failed (\(reason)): \(error.localizedDescription)"
                            )
                            result = false
                        }
                    }
                } else {
                    let wasActive = stateLock.withLock { $0.isSessionActive }
                    if !wasActive && !forceReapply {
                        result = true
                    } else {
                        do {
                            try backend.setActive(false, notifyOthersOnDeactivation: true)
                            stateLock.withLock { state in
                                state.appliedProfile = nil
                                state.isSessionActive = false
                            }
                            result = true
                        } catch {
                            // Clear local flag even if another app already took ownership.
                            stateLock.withLock { state in
                                state.appliedProfile = nil
                                state.isSessionActive = false
                            }
                            breadcrumbs?.record(
                                category: .lifecycle,
                                severity: .info,
                                message: "AudioSession deactivate note (\(reason)): \(error.localizedDescription)"
                            )
                            result = false
                        }
                    }
                }
                continuation.resume(returning: result)
            }
        }
    }
}
