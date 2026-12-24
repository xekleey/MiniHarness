import AVFoundation
import SwiftUI
import UIKit

/// Dedicated Settings subpage for Background Execution, Foreground Awake,
/// Live Activity / Dynamic Island, Task Notifications, and Voice Narration.
struct BackgroundSpeechSettingsView: View {
    @Bindable var viewModel: SettingsAndDiagnosticsViewModel

    @State private var isTestingVoice = false

    private var availableVoices: [AVSpeechSynthesisVoice] {
        let preferredPrefix = (Bundle.main.preferredLocalizations.first ?? Locale.current.identifier)
            .split(separator: "-")
            .first
            .map(String.init) ?? "en"
        let all = AVSpeechSynthesisVoice.speechVoices()
        let filtered = all.filter { voice in
            voice.language.hasPrefix(preferredPrefix) || voice.language.hasPrefix("en") || voice.language.hasPrefix("zh")
        }
        return (filtered.isEmpty ? all : filtered).sorted { lhs, rhs in
            if lhs.language != rhs.language {
                return lhs.language < rhs.language
            }
            return lhs.name < rhs.name
        }
    }

    var body: some View {
        List {
            // MARK: Execution
            Section {
                Toggle(
                    "Continue Tasks in Background",
                    isOn: Binding(
                        get: { viewModel.backgroundSpeechSettings.backgroundExecutionEnabled },
                        set: { value in
                            viewModel.updateBackgroundSpeechSettings { $0.backgroundExecutionEnabled = value }
                        }
                    )
                )

                Toggle(
                    "Keep Screen Awake While Running",
                    isOn: Binding(
                        get: { viewModel.backgroundSpeechSettings.keepScreenAwake },
                        set: { value in
                            viewModel.updateBackgroundSpeechSettings { $0.keepScreenAwake = value }
                        }
                    )
                )
            } header: {
                Text("Execution")
            }

            // MARK: Notifications & Privacy
            Section {
                Toggle(
                    "Task Notifications",
                    isOn: Binding(
                        get: { viewModel.backgroundSpeechSettings.taskNotificationsEnabled },
                        set: { value in
                            viewModel.updateBackgroundSpeechSettings { $0.taskNotificationsEnabled = value }
                            if value {
                                Task { await viewModel.requestNotificationPermission() }
                            }
                        }
                    )
                )

                Toggle(
                    "Privacy Mode",
                    isOn: Binding(
                        get: { viewModel.backgroundSpeechSettings.privacyModeEnabled },
                        set: { value in
                            viewModel.updateBackgroundSpeechSettings { $0.privacyModeEnabled = value }
                        }
                    )
                )
            } header: {
                Text("Notifications")
            } footer: {
                Text("Privacy Mode hides titles and previews on Lock Screen and notifications.")
            }

            // MARK: Voice Narration
            Section {
                Toggle(
                    "Auto-Speak New Replies",
                    isOn: Binding(
                        get: { viewModel.backgroundSpeechSettings.autoSpeakReplies },
                        set: { value in
                            viewModel.updateBackgroundSpeechSettings { $0.autoSpeakReplies = value }
                        }
                    )
                )

                Toggle(
                    "Announce Background Events",
                    isOn: Binding(
                        get: { viewModel.backgroundSpeechSettings.announceBackgroundEvents },
                        set: { value in
                            viewModel.updateBackgroundSpeechSettings { $0.announceBackgroundEvents = value }
                        }
                    )
                )

                Picker(
                    "Voice",
                    selection: Binding<String>(
                        get: { viewModel.backgroundSpeechSettings.speechVoiceIdentifier ?? "" },
                        set: { value in
                            viewModel.updateBackgroundSpeechSettings {
                                $0.speechVoiceIdentifier = value.isEmpty ? nil : value
                            }
                        }
                    )
                ) {
                    Text("System Default").tag("")
                    ForEach(availableVoices, id: \.identifier) { voice in
                        Text("\(voice.name) (\(voice.language))").tag(voice.identifier)
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Speech Rate")
                        Spacer()
                        Text(String(format: "%.2fx", speechRateDisplayMultiplier))
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Slider(
                        value: Binding<Float>(
                            get: { viewModel.backgroundSpeechSettings.speechRate },
                            set: { value in
                                viewModel.updateBackgroundSpeechSettings { $0.speechRate = value }
                            }
                        ),
                        in: AVSpeechUtteranceMinimumSpeechRate...AVSpeechUtteranceMaximumSpeechRate
                    )
                }

                LiquidGlassGroupContainer(spacing: 8) {
                    Button {
                        Task {
                            isTestingVoice = true
                            await viewModel.speakVoiceTestSample()
                            isTestingVoice = false
                        }
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: "speaker.wave.2.fill")
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(Color.accentColor)
                            Text("Test Voice")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(ChatTheme.primaryText)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 8)
                    }
                    .modifier(LiquidGlassActionButtonModifier(controlSize: .regular))
                    .disabled(isTestingVoice)
                }
                .padding(.vertical, 2)
            } header: {
                Text("Voice Narration")
            }

            // MARK: System Permissions
            Section {
                HStack {
                    Text("Notifications Permission")
                    Spacer()
                    switch viewModel.notificationAuthState {
                    case .authorized:
                        Text("Allowed")
                            .font(.subheadline)
                            .foregroundStyle(.green)
                    case .notDetermined:
                        Button("Allow Notifications") {
                            Task { await viewModel.requestNotificationPermission() }
                        }
                        .font(.subheadline)
                    case .denied, .unavailable:
                        Button("Open Settings") {
                            openSystemSettings()
                        }
                        .font(.subheadline)
                    }
                }
            } header: {
                Text("Permissions")
            }
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(.compact)
        .navigationTitle("Background & Speech")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await viewModel.reloadBackgroundSpeechStatus()
        }
    }

    private var speechRateDisplayMultiplier: Float {
        let base = max(0.01, AVSpeechUtteranceDefaultSpeechRate)
        return viewModel.backgroundSpeechSettings.speechRate / base
    }

    private func openSystemSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
    }
}
