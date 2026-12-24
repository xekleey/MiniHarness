import AVFoundation
import Foundation
import MiniRuntimeSPI
import os

struct BackgroundSpeechSettingsSnapshot: Sendable, Codable, Equatable {
    var keepScreenAwake: Bool
    var backgroundExecutionEnabled: Bool
    var autoSpeakReplies: Bool
    var announceBackgroundEvents: Bool
    var speechVoiceIdentifier: String?
    var speechRate: Float
    var privacyModeEnabled: Bool
    var taskNotificationsEnabled: Bool

    static let defaultSpeechRate: Float = AVSpeechUtteranceDefaultSpeechRate

    init(
        keepScreenAwake: Bool = true,
        backgroundExecutionEnabled: Bool = true,
        autoSpeakReplies: Bool = false,
        announceBackgroundEvents: Bool = true,
        speechVoiceIdentifier: String? = nil,
        speechRate: Float = BackgroundSpeechSettingsSnapshot.defaultSpeechRate,
        privacyModeEnabled: Bool = false,
        taskNotificationsEnabled: Bool = true
    ) {
        self.keepScreenAwake = keepScreenAwake
        self.backgroundExecutionEnabled = backgroundExecutionEnabled
        self.autoSpeakReplies = autoSpeakReplies
        self.announceBackgroundEvents = announceBackgroundEvents
        self.speechVoiceIdentifier = speechVoiceIdentifier
        self.speechRate = min(
            AVSpeechUtteranceMaximumSpeechRate,
            max(AVSpeechUtteranceMinimumSpeechRate, speechRate)
        )
        self.privacyModeEnabled = privacyModeEnabled
        self.taskNotificationsEnabled = taskNotificationsEnabled
    }
}

/// Thread-safe persistent store for foreground awake, background execution,
/// TTS narration, and task notification preferences.
final class BackgroundSpeechPreferences: @unchecked Sendable {
    private enum Keys {
        static let keepScreenAwake = "dev.miniharness.bg.keepScreenAwake"
        static let backgroundExecutionEnabled = "dev.miniharness.bg.executionEnabled"
        static let autoSpeakReplies = "dev.miniharness.bg.autoSpeakReplies"
        static let announceBackgroundEvents = "dev.miniharness.bg.announceBackgroundEvents"
        static let speechVoiceIdentifier = "dev.miniharness.bg.speechVoiceIdentifier"
        static let speechRate = "dev.miniharness.bg.speechRate"
        static let privacyModeEnabled = "dev.miniharness.bg.privacyModeEnabled"
        static let taskNotificationsEnabled = "dev.miniharness.bg.taskNotificationsEnabled"
    }

    private let defaults: UserDefaults
    private let lock = OSAllocatedUnfairLock<BackgroundSpeechSettingsSnapshot>(
        initialState: BackgroundSpeechSettingsSnapshot()
    )
    private let broadcaster: StateBroadcaster<BackgroundSpeechSettingsSnapshot>

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let initial = Self.load(from: defaults)
        self.lock.withLock { $0 = initial }
        self.broadcaster = StateBroadcaster(initialState: initial)
    }

    var current: BackgroundSpeechSettingsSnapshot {
        lock.withLock { $0 }
    }

    func subscribe() -> AsyncStream<BackgroundSpeechSettingsSnapshot> {
        broadcaster.subscribe()
    }

    @discardableResult
    func update(_ mutate: (inout BackgroundSpeechSettingsSnapshot) -> Void) -> BackgroundSpeechSettingsSnapshot {
        let updated = lock.withLockUnchecked { state -> BackgroundSpeechSettingsSnapshot in
            var copy = state
            mutate(&copy)
            copy.speechRate = min(
                AVSpeechUtteranceMaximumSpeechRate,
                max(AVSpeechUtteranceMinimumSpeechRate, copy.speechRate)
            )
            state = copy
            return copy
        }
        persist(updated)
        broadcaster.send(updated)
        return updated
    }

    private static func load(from defaults: UserDefaults) -> BackgroundSpeechSettingsSnapshot {
        func boolValue(_ key: String, default fallback: Bool) -> Bool {
            guard defaults.object(forKey: key) != nil else { return fallback }
            return defaults.bool(forKey: key)
        }
        let storedRate: Float
        if defaults.object(forKey: Keys.speechRate) != nil {
            storedRate = defaults.float(forKey: Keys.speechRate)
        } else {
            storedRate = BackgroundSpeechSettingsSnapshot.defaultSpeechRate
        }
        return BackgroundSpeechSettingsSnapshot(
            keepScreenAwake: boolValue(Keys.keepScreenAwake, default: true),
            backgroundExecutionEnabled: boolValue(Keys.backgroundExecutionEnabled, default: true),
            autoSpeakReplies: boolValue(Keys.autoSpeakReplies, default: false),
            announceBackgroundEvents: boolValue(Keys.announceBackgroundEvents, default: true),
            speechVoiceIdentifier: defaults.string(forKey: Keys.speechVoiceIdentifier),
            speechRate: storedRate,
            privacyModeEnabled: boolValue(Keys.privacyModeEnabled, default: false),
            taskNotificationsEnabled: boolValue(Keys.taskNotificationsEnabled, default: true)
        )
    }

    private func persist(_ snapshot: BackgroundSpeechSettingsSnapshot) {
        defaults.set(snapshot.keepScreenAwake, forKey: Keys.keepScreenAwake)
        defaults.set(snapshot.backgroundExecutionEnabled, forKey: Keys.backgroundExecutionEnabled)
        defaults.set(snapshot.autoSpeakReplies, forKey: Keys.autoSpeakReplies)
        defaults.set(snapshot.announceBackgroundEvents, forKey: Keys.announceBackgroundEvents)
        if let voiceID = snapshot.speechVoiceIdentifier, !voiceID.isEmpty {
            defaults.set(voiceID, forKey: Keys.speechVoiceIdentifier)
        } else {
            defaults.removeObject(forKey: Keys.speechVoiceIdentifier)
        }
        defaults.set(snapshot.speechRate, forKey: Keys.speechRate)
        defaults.set(snapshot.privacyModeEnabled, forKey: Keys.privacyModeEnabled)
        defaults.set(snapshot.taskNotificationsEnabled, forKey: Keys.taskNotificationsEnabled)
    }
}
