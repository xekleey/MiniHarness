import MiniAgentCore
import SwiftUI
import UIKit

/// Floating native iOS 26 Liquid Glass capsule queue tray positioned directly above the composer bar.
///
/// Each queued (`.followUp`) or steering (`.steer`) prompt renders as a sleek single-line
/// Liquid Glass capsule paired with sibling Liquid Glass Steer (插队) and Remove controls inside a
/// `GlassEffectContainer`, letting scrolling transcript content refract cleanly beneath them.
struct PendingPromptQueueTray: View {
    let prompts: [QueuedPrompt]
    let isExecuting: Bool
    let isQueueHeld: Bool
    let onSteer: (UUID) async -> Void
    let onRecall: (UUID) async -> Void
    let onRemove: (UUID) async -> Void
    let onResumeQueue: () async -> Void
    let onClearQueue: () async -> Void

    @State private var busyPromptIDs: Set<UUID> = []

    var body: some View {
        VStack(spacing: 6) {
            if isQueueHeld && !isExecuting {
                heldHeaderBar
                    .padding(.horizontal, 12)
            }

            if prompts.count > 3 {
                ScrollView(.vertical, showsIndicators: false) {
                    promptRowsStack
                        .padding(.horizontal, 12)
                        .padding(.vertical, 2)
                }
                .frame(maxHeight: 136)
            } else {
                promptRowsStack
                    .padding(.horizontal, 12)
            }
        }
    }

    private var heldHeaderBar: some View {
        LiquidGlassGroupContainer(spacing: 6) {
            HStack(spacing: 6) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(Color.orange)
                        .frame(width: 6, height: 6)
                    Text("Queue paused (\(prompts.count))")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(ChatTheme.secondaryText)
                        .lineLimit(1)
                }
                .padding(.horizontal, 11)
                .frame(height: 30)
                .modifier(LiquidGlassCapsuleSurfaceModifier())

                Spacer(minLength: 6)

                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    Task { await onResumeQueue() }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "play.fill")
                            .font(.system(size: 9, weight: .semibold))
                        Text("Resume")
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 11)
                    .frame(height: 30)
                    .modifier(LiquidGlassCapsuleButtonModifier())
                }
                .buttonStyle(.plain)

                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    Task { await onClearQueue() }
                } label: {
                    Text("Clear")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(ChatTheme.secondaryText)
                        .padding(.horizontal, 11)
                        .frame(height: 30)
                        .modifier(LiquidGlassCapsuleButtonModifier())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var promptRowsStack: some View {
        VStack(spacing: 6) {
            ForEach(prompts) { prompt in
                PendingPromptRow(
                    prompt: prompt,
                    isExecuting: isExecuting,
                    isBusy: busyPromptIDs.contains(prompt.id),
                    onSteer: {
                        guard !busyPromptIDs.contains(prompt.id) else { return }
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        busyPromptIDs.insert(prompt.id)
                        Task {
                            await onSteer(prompt.id)
                            busyPromptIDs.remove(prompt.id)
                        }
                    },
                    onRecall: {
                        guard !busyPromptIDs.contains(prompt.id) else { return }
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        busyPromptIDs.insert(prompt.id)
                        Task {
                            await onRecall(prompt.id)
                            busyPromptIDs.remove(prompt.id)
                        }
                    },
                    onRemove: {
                        guard !busyPromptIDs.contains(prompt.id) else { return }
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        busyPromptIDs.insert(prompt.id)
                        Task {
                            await onRemove(prompt.id)
                            busyPromptIDs.remove(prompt.id)
                        }
                    }
                )
            }
        }
    }
}

private struct PendingPromptRow: View {
    let prompt: QueuedPrompt
    let isExecuting: Bool
    let isBusy: Bool
    let onSteer: () -> Void
    let onRecall: () -> Void
    let onRemove: () -> Void

    private var previewText: String {
        let collapsed = prompt.text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !collapsed.isEmpty {
            return collapsed
        }
        if let first = prompt.attachments.first {
            let extra = prompt.attachments.count > 1 ? " (+\(prompt.attachments.count - 1))" : ""
            return "\(first.filename)\(extra)"
        }
        return ""
    }

    var body: some View {
        LiquidGlassGroupContainer(spacing: 6) {
            HStack(spacing: 6) {
                Button(action: onRecall) {
                    HStack(spacing: 7) {
                        Image(systemName: prompt.mode == .steer ? "bolt.fill" : "arrow.turn.down.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(prompt.mode == .steer ? Color.orange : ChatTheme.secondaryText)
                            .frame(width: 14)

                        Text(previewText)
                            .font(.system(size: 13.5))
                            .foregroundStyle(ChatTheme.primaryText)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        if !prompt.attachments.isEmpty {
                            HStack(spacing: 2.5) {
                                Image(systemName: "paperclip")
                                    .font(.system(size: 10, weight: .medium))
                                Text("\(prompt.attachments.count)")
                                    .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                            }
                            .foregroundStyle(ChatTheme.secondaryText)
                            .fixedSize()
                        }
                    }
                    .padding(.horizontal, 13)
                    .frame(height: 36)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .modifier(LiquidGlassCapsuleButtonModifier())
                }
                .buttonStyle(.plain)
                .disabled(isBusy)
                .accessibilityLabel(String(localized: "Edit queued message"))

                if prompt.mode == .steer {
                    HStack(spacing: 4) {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 10, weight: .semibold))
                        Text("Steering")
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(Color.orange)
                    .padding(.horizontal, 11)
                    .frame(height: 36)
                    .fixedSize()
                    .modifier(LiquidGlassCapsuleSurfaceModifier())
                } else {
                    Button(action: onSteer) {
                        HStack(spacing: 4) {
                            Image(systemName: "bolt.fill")
                                .font(.system(size: 10, weight: .semibold))
                            Text(isExecuting ? String(localized: "Steer") : String(localized: "Send Now"))
                                .font(.system(size: 12, weight: .semibold))
                                .lineLimit(1)
                        }
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 11)
                        .frame(height: 36)
                        .fixedSize()
                        .modifier(LiquidGlassCapsuleButtonModifier())
                    }
                    .buttonStyle(.plain)
                    .disabled(isBusy)
                    .accessibilityLabel(isExecuting ? String(localized: "Steer now") : String(localized: "Send Now"))
                }

                Button(action: onRemove) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(ChatTheme.secondaryText)
                        .frame(width: 36, height: 36)
                        .modifier(LiquidGlassCircleButtonModifier())
                }
                .buttonStyle(.plain)
                .disabled(isBusy)
                .accessibilityLabel(String(localized: "Remove queued message"))
            }
        }
    }
}
