import AVFoundation
import Foundation
import MiniRuntimeSPI
import os

// MARK: - Markdown-to-Speech Sanitizer

enum SpeechTextSanitizer {
    /// Converts raw assistant Markdown into clean, natural spoken prose by removing
    /// fenced code blocks, inline formatting noise, and raw URLs.
    static func sanitize(_ raw: String, maxCharacters: Int = 2_400) -> String {
        var text = raw.replacingOccurrences(of: "\r\n", with: "\n")

        // Replace fenced code blocks with a brief spoken placeholder.
        text = replaceRegex(
            in: text,
            pattern: #"```[\s\S]*?```"#,
            with: " "
        )
        // Convert Markdown links [label](url) -> label.
        text = replaceRegex(
            in: text,
            pattern: #"\[([^\]]+)\]\([^\)]+\)"#,
            with: "$1"
        )
        // Strip raw URLs.
        text = replaceRegex(
            in: text,
            pattern: #"https?://\S+"#,
            with: ""
        )
        // Strip inline code ticks, bold/italic markers, heading prefixes, blockquotes.
        text = replaceRegex(
            in: text,
            pattern: #"(?m)^\s{0,3}(?:#{1,6}\s+|>\s*|[-*+]\s+)"#,
            with: ""
        )
        text = text.replacingOccurrences(of: "`", with: "")
        text = text.replacingOccurrences(of: "**", with: "")
        text = text.replacingOccurrences(of: "__", with: "")
        text = text.replacingOccurrences(of: "~~", with: "")
        // Collapse repeated whitespace/newlines.
        text = replaceRegex(in: text, pattern: #"\s+"#, with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard text.count > maxCharacters else { return text }
        let idx = text.index(text.startIndex, offsetBy: maxCharacters)
        return String(text[..<idx]).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }

    private static func replaceRegex(in input: String, pattern: String, with template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return input
        }
        let range = NSRange(input.startIndex..<input.endIndex, in: input)
        return regex.stringByReplacingMatches(in: input, options: [], range: range, withTemplate: template)
    }
}

// MARK: - Testable Speech Synthesizer Abstraction

protocol SpeechSynthesizing: AnyObject, Sendable {
    var isSpeaking: Bool { get }
    var onFinished: (@Sendable () -> Void)? { get set }
    func speak(text: String, voiceIdentifier: String?, rate: Float)
    func stopImmediate()
}

final class SystemSpeechSynthesizer: NSObject, SpeechSynthesizing, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let synthesizer = AVSpeechSynthesizer()
    private var _onFinished: (@Sendable () -> Void)?

    var onFinished: (@Sendable () -> Void)? {
        get { lock.withLock { _onFinished } }
        set { lock.withLock { _onFinished = newValue } }
    }

    var isSpeaking: Bool {
        synthesizer.isSpeaking
    }

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func speak(text: String, voiceIdentifier: String?, rate: Float) {
        let utterance = AVSpeechUtterance(string: text)
        utterance.rate = rate
        if let voiceIdentifier, let voice = AVSpeechSynthesisVoice(identifier: voiceIdentifier) {
            utterance.voice = voice
        } else {
            let preferredLang = Bundle.main.preferredLocalizations.first ?? Locale.current.identifier
            utterance.voice = AVSpeechSynthesisVoice(language: preferredLang)
        }
        synthesizer.speak(utterance)
    }

    func stopImmediate() {
        if synthesizer.isSpeaking || synthesizer.isPaused {
            synthesizer.stopSpeaking(at: .immediate)
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        onFinished?()
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        onFinished?()
    }
}

// MARK: - Playback State Snapshot

struct SpeechPlaybackSnapshot: Sendable, Equatable {
    let speakingMessageID: UUID?
    let isSpeaking: Bool

    static let idle = SpeechPlaybackSnapshot(
        speakingMessageID: nil,
        isSpeaking: false
    )
}

// MARK: - Speech Narration Service

/// Single owner of user-facing TTS narration (`AVSpeechSynthesizer`) across foreground
/// reply playback and background task completion announcements.
actor BackgroundAudioSpeechService {
    let preferences: BackgroundSpeechPreferences
    let sessionCoordinator: AudioSessionCoordinator

    private let speechSynthesizer: any SpeechSynthesizing
    private let idleTimerLease: IdleTimerLease?
    private let breadcrumbs: CrashBreadcrumbs?
    private nonisolated let broadcaster: StateBroadcaster<SpeechPlaybackSnapshot>

    private var isInBackground: Bool = false
    private var speakingMessageID: UUID?
    private var isSynthesizing: Bool = false
    private var systemEventTask: Task<Void, Never>?

    init(
        preferences: BackgroundSpeechPreferences,
        sessionCoordinator: AudioSessionCoordinator,
        speechSynthesizer: any SpeechSynthesizing = SystemSpeechSynthesizer(),
        idleTimerLease: IdleTimerLease? = nil,
        breadcrumbs: CrashBreadcrumbs? = nil,
        installSystemObservers: Bool = true
    ) {
        self.preferences = preferences
        self.sessionCoordinator = sessionCoordinator
        self.speechSynthesizer = speechSynthesizer
        self.idleTimerLease = idleTimerLease
        self.breadcrumbs = breadcrumbs
        self.broadcaster = StateBroadcaster(initialState: .idle)

        speechSynthesizer.onFinished = { [weak self] in
            guard let self else { return }
            Task { await self.handleSpeechDidFinish() }
        }

        if installSystemObservers {
            Task {
                await self.startObservingAudioSessionEvents()
            }
        }
    }

    private func startObservingAudioSessionEvents() {
        let stream = sessionCoordinator.subscribeSystemEvents()
        systemEventTask = Task { [weak self] in
            for await event in stream {
                if Task.isCancelled { break }
                guard let self else { break }
                await self.handleArbitratedAudioEvent(event)
            }
        }
    }

    deinit {
        systemEventTask?.cancel()
    }

    nonisolated var currentSnapshot: SpeechPlaybackSnapshot {
        broadcaster.currentState
    }

    nonisolated func subscribe() -> AsyncStream<SpeechPlaybackSnapshot> {
        broadcaster.subscribe()
    }

    func setAppInBackground(_ inBackground: Bool) {
        isInBackground = inBackground
    }

    // MARK: - User-Facing Real TTS Narration

    /// Toggles reading a specific assistant message aloud. Tapping the currently speaking message stops it.
    func toggleSpeak(messageID: UUID, rawText: String) async {
        if speakingMessageID == messageID && isSynthesizing {
            await stopSpeech()
            return
        }
        let cleaned = SpeechTextSanitizer.sanitize(rawText)
        guard !cleaned.isEmpty else { return }
        await speakInternal(text: cleaned, messageID: messageID)
    }

    /// Speaks a short voice test sample from Settings.
    func speakTestSample(_ sampleText: String) async {
        let cleaned = sampleText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        await speakInternal(text: cleaned, messageID: nil)
    }

    /// Automatically reads a new assistant reply aloud when `autoSpeakReplies` is enabled.
    func speakReplyIfAutoEnabled(messageID: UUID, rawText: String) async {
        guard preferences.current.autoSpeakReplies else { return }
        let cleaned = SpeechTextSanitizer.sanitize(rawText)
        guard !cleaned.isEmpty else { return }
        await speakInternal(text: cleaned, messageID: messageID)
    }

    /// Announces a background completion, failure, or approval event when enabled.
    func announceBackgroundEventIfEnabled(_ announcement: String) async {
        let settings = preferences.current
        guard settings.announceBackgroundEvents,
              isInBackground else {
            return
        }
        let cleaned = announcement.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        // Do not clobber an active reply narration.
        guard !isSynthesizing else { return }
        await speakInternal(text: cleaned, messageID: nil)
    }

    func stopSpeech() async {
        speakingMessageID = nil
        isSynthesizing = false
        speechSynthesizer.stopImmediate()
        await sessionCoordinator.end(.replyTTS)
        if let lease = idleTimerLease {
            await MainActor.run { lease.set(.manualSpeech, held: false) }
        }
        publishSnapshot()
    }

    private func speakInternal(text: String, messageID: UUID?) async {
        if isSynthesizing {
            speechSynthesizer.stopImmediate()
        }
        let settings = preferences.current
        _ = await sessionCoordinator.begin(.replyTTS)
        speakingMessageID = messageID
        isSynthesizing = true
        if let lease = idleTimerLease {
            await MainActor.run { lease.set(.manualSpeech, held: true) }
        }
        speechSynthesizer.speak(
            text: text,
            voiceIdentifier: settings.speechVoiceIdentifier,
            rate: settings.speechRate
        )
        publishSnapshot()
    }

    private func handleSpeechDidFinish() async {
        // Ignore stale finish callbacks if a newer utterance already started.
        guard !speechSynthesizer.isSpeaking else { return }
        speakingMessageID = nil
        isSynthesizing = false
        await sessionCoordinator.end(.replyTTS)
        if let lease = idleTimerLease {
            await MainActor.run { lease.set(.manualSpeech, held: false) }
        }
        publishSnapshot()
    }

    /// Called on app termination (`applicationWillTerminate`) to stop any active TTS narration.
    func prepareForTermination() async {
        await stopSpeech()
    }

    private func handleArbitratedAudioEvent(_ event: AudioSessionSystemEvent) async {
        switch event {
        case .interruptionBegan:
            if isSynthesizing {
                await stopSpeech()
            }
        case .interruptionEnded, .routeOldDeviceUnavailable:
            break
        }
    }

    // MARK: - System Audio Interruptions (Direct entry point for deterministic unit tests)

    func handleAudioInterruption(
        type: AVAudioSession.InterruptionType?,
        options: AVAudioSession.InterruptionOptions
    ) async {
        guard let type else { return }
        switch type {
        case .began:
            breadcrumbs?.record(
                category: .lifecycle,
                severity: .info,
                message: "AVAudioSession interruption began"
            )
            if isSynthesizing {
                await stopSpeech()
            }
        case .ended:
            breadcrumbs?.record(
                category: .lifecycle,
                severity: .info,
                message: "AVAudioSession interruption ended (shouldResume=\(options.contains(.shouldResume)))"
            )
        @unknown default:
            break
        }
    }

    // MARK: - Private Helpers

    private func publishSnapshot() {
        broadcaster.send(
            SpeechPlaybackSnapshot(
                speakingMessageID: speakingMessageID,
                isSpeaking: isSynthesizing
            )
        )
    }
}
