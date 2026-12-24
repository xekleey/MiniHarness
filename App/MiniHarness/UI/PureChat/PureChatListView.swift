import MiniAgentCore
import SwiftUI

/// Independent native iOS list for pure conversational chats (`Chats` tab).
/// Operates directly on `PureChatSummary` with zero Agent/Workspace coupling.
struct PureChatListView: View {
    let chats: [PureChatSummary]
    let isLLMConfigured: Bool
    let errorBanner: String?
    let onDismissError: () -> Void
    let onSelectChat: (PureChatID) -> Void
    let onCreateChat: () async -> Void
    let onRenameChat: (PureChatID, String) async -> Void
    let onDeleteChat: (PureChatID) async -> Void
    let onOpenProviders: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var renamingChat: PureChatSummary?
    @State private var renameDraft: String = ""
    @State private var createTapTrigger: Int = 0

    private var timeGroups: [PureChatTimeGroup] {
        PureChatTimeGroup.buildGroups(chats: chats)
    }

    var body: some View {
        Group {
            if timeGroups.isEmpty && errorBanner == nil {
                emptyStateView
            } else {
                List {
                    if let error = errorBanner {
                        Section {
                            HStack(spacing: 8) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.red)
                                Text(error)
                                    .font(.caption)
                                    .foregroundStyle(.red)
                                Spacer()
                                Button(action: onDismissError) {
                                    Image(systemName: "xmark")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    ForEach(timeGroups) { group in
                        Section(group.title) {
                            ForEach(group.chats) { chat in
                                Button {
                                    onSelectChat(chat.id)
                                } label: {
                                    HStack(spacing: 8) {
                                        PureChatRowView(chat: chat, showsChatBadge: false)
                                        Image(systemName: "chevron.right")
                                            .font(.footnote.weight(.semibold))
                                            .foregroundStyle(.tertiary)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .tint(.primary)
                                .contextMenu {
                                    Button {
                                        renameDraft = chat.renamePrefillTitle
                                        renamingChat = chat
                                    } label: {
                                        Label("Rename", systemImage: "pencil")
                                    }
                                    Button(role: .destructive) {
                                        Task { await onDeleteChat(chat.id) }
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                }
                                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                    Button(role: .destructive) {
                                        Task { await onDeleteChat(chat.id) }
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                }
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)
            }
        }
        .navigationTitle(Text(verbatim: "Chat"))
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await onCreateChat() }
                } label: {
                    Image(systemName: "square.and.pencil")
                }
                .accessibilityLabel("New Chat")
            }
        }
        .alert(
            "Rename Chat",
            isPresented: Binding(
                get: { renamingChat != nil },
                set: { if !$0 { renamingChat = nil } }
            ),
            presenting: renamingChat
        ) { chat in
            TextField("Chat title", text: $renameDraft)
            Button("Save") {
                let newTitle = renameDraft
                Task { await onRenameChat(chat.id, newTitle) }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private var emptyStateView: some View {
        ZStack {
            ChatTheme.background
                .ignoresSafeArea()

            // Subtle luminous aura behind the glass emblem & button so Liquid Glass catches gentle depth.
            RadialGradient(
                colors: [
                    Color(red: 0.24, green: 0.77, blue: 1.0)
                        .opacity(colorScheme == .dark ? 0.13 : 0.11),
                    Color.accentColor
                        .opacity(colorScheme == .dark ? 0.05 : 0.045),
                    .clear
                ],
                center: .center,
                startRadius: 10,
                endRadius: 185
            )
            .frame(width: 370, height: 370)
            .offset(y: -26)
            .allowsHitTesting(false)

            VStack(spacing: 0) {
                emptyStateEmblem
                    .padding(.bottom, 18)

                Text("No Chats Yet")
                    .font(.system(size: 22, weight: .semibold))
                    .tracking(-0.3)
                    .foregroundStyle(ChatTheme.primaryText)
                    .padding(.bottom, 22)

                LiquidGlassGroupContainer(spacing: 12) {
                    VStack(spacing: 12) {
                        Button {
                            createTapTrigger &+= 1
                            Task { await onCreateChat() }
                        } label: {
                            HStack(spacing: 7) {
                                Image(systemName: "square.and.pencil")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(Color.accentColor)
                                Text("New Chat")
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(ChatTheme.primaryText)
                            }
                            .padding(.horizontal, 12)
                        }
                        .modifier(LiquidGlassEmptyActionButtonModifier(isProminentSize: true))
                        .sensoryFeedback(.impact(weight: .light), trigger: createTapTrigger)

                        if !isLLMConfigured {
                            Button(action: onOpenProviders) {
                                HStack(spacing: 6) {
                                    Image(systemName: "key.fill")
                                        .font(.system(size: 12.5, weight: .semibold))
                                        .foregroundStyle(ChatTheme.secondaryText)
                                    Text("Configure API Provider")
                                        .font(.system(size: 14, weight: .medium))
                                        .foregroundStyle(ChatTheme.secondaryText)
                                }
                                .padding(.horizontal, 8)
                            }
                            .modifier(LiquidGlassEmptyActionButtonModifier(isProminentSize: false))
                        }
                    }
                }
            }
            .padding(.horizontal, 32)
            .padding(.bottom, 28)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyStateEmblem: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [Color(red: 0.24, green: 0.77, blue: 1.0), Color.accentColor],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .frame(width: 58, height: 58)
                .rotationEffect(.degrees(-10))
                .offset(x: -8, y: -6)
                .shadow(
                    color: Color.accentColor.opacity(colorScheme == .dark ? 0.34 : 0.22),
                    radius: 16,
                    x: 0,
                    y: 8
                )

            Image(systemName: "bubble.left.and.bubble.right.fill")
                .symbolRenderingMode(.hierarchical)
                .font(.system(size: 24, weight: .medium))
                .foregroundStyle(ChatTheme.primaryText)
                .frame(width: 62, height: 62)
                .modifier(LiquidGlassEmblemTileModifier(cornerRadius: 20))
                .offset(x: 5, y: 4)
        }
        .frame(width: 82, height: 82)
        .accessibilityHidden(true)
    }
}

private struct LiquidGlassEmblemTileModifier: ViewModifier {
    let cornerRadius: CGFloat

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    }

    func body(content: Content) -> some View {
        content
            .glassEffect(.regular, in: shape)
    }
}

private struct LiquidGlassEmptyActionButtonModifier: ViewModifier {
    let isProminentSize: Bool

    func body(content: Content) -> some View {
        content
            .buttonStyle(.glass)
            .buttonBorderShape(.capsule)
            .controlSize(isProminentSize ? .large : .regular)
    }
}

/// Reusable list row for `PureChatSummary` (used in `PureChatListView` and unified `SessionSearchView`).
struct PureChatRowView: View {
    let chat: PureChatSummary
    var showsChatBadge: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if chat.status != .idle {
                    Circle()
                        .fill(statusColor(chat.status))
                        .frame(width: 7, height: 7)
                }

                Text(chat.displayTitle)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Spacer(minLength: 6)

                Text(chat.updatedAt.formatted(date: .omitted, time: .shortened))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }

            if !chat.lastMessagePreview.isEmpty {
                Text(chat.lastMessagePreview)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            } else {
                Text("No messages yet")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }

            if showsChatBadge {
                HStack(spacing: 4) {
                    Image(systemName: "bubble.left")
                        .font(.system(size: 10))
                    Text("Chat")
                        .font(.caption2)
                        .lineLimit(1)
                }
                .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 3)
    }

    private func statusColor(_ status: PureChatStatus) -> Color {
        switch status {
        case .idle: return .clear
        case .running: return .blue
        case .failed: return .red
        case .cancelled: return .secondary
        }
    }
}
