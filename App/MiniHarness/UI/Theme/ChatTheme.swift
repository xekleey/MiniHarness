import MiniAgentCore
import SwiftUI
import UIKit

/// Unified semantic color palette & surface tokens for the Chat workspace.
///
/// Design principles:
/// - Calm editorial canvas with clear visual hierarchy between user messages, assistant prose,
///   tool activity, and floating chrome.
/// - Native iOS 26 Liquid Glass surfaces for the composer, interactive composer buttons,
///   user message bubbles, and floating scroll-to-bottom control.
enum ChatTheme {
    // MARK: - Canvas & Surfaces

    static let background = Color(UIColor.systemBackground)
    static let secondaryBackground = Color(UIColor.secondarySystemBackground)
    static let groupedBackground = Color(UIColor.systemGroupedBackground)

    static let inputSurfaceFill = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.12, green: 0.12, blue: 0.13, alpha: 0.96)
            : UIColor(white: 1.0, alpha: 0.96)
    })
    static let composerPillFill = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 0.20, alpha: 0.92)
            : UIColor.white.withAlphaComponent(0.94)
    })
    static let composerControlFill = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 1.0, alpha: 0.08)
            : UIColor(white: 0.0, alpha: 0.05)
    })
    static let inputBorder = Color(UIColor.separator).opacity(0.32)

    // MARK: - Typography

    static let primaryText = Color(UIColor.label)
    static let secondaryText = Color(UIColor.secondaryLabel)
    static let tertiaryText = Color(UIColor.tertiaryLabel)

    // MARK: - Transcript Surfaces

    static let userBubbleFill = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.16, green: 0.16, blue: 0.18, alpha: 1)
            : UIColor(red: 0.945, green: 0.949, blue: 0.960, alpha: 1)
    })
    static let userBubbleBorder = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 1.0, alpha: 0.07)
            : UIColor(white: 0.0, alpha: 0.03)
    })

    static let toolCapsuleFill = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.11, green: 0.115, blue: 0.125, alpha: 1)
            : UIColor(red: 0.968, green: 0.971, blue: 0.978, alpha: 1)
    })
    static let toolCapsuleBorder = Color(UIColor.separator).opacity(0.28)

    static let thinkingFill = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 1.0, alpha: 0.04)
            : UIColor(white: 0.0, alpha: 0.028)
    })

    static let codeBlockFill = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.094, green: 0.098, blue: 0.110, alpha: 1)
            : UIColor(red: 0.969, green: 0.969, blue: 0.976, alpha: 1)
    })
    static let codeHeaderFill = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.129, green: 0.133, blue: 0.149, alpha: 1)
            : UIColor(red: 0.937, green: 0.937, blue: 0.949, alpha: 1)
    })

    // MARK: - Primary Action Button

    static let sendButtonActive = Color(UIColor.label)
    static let sendButtonForeground = Color(UIColor.systemBackground)
}

/// Floating rounded-card Liquid Glass composer shell.
struct ComposerSurfaceModifier: ViewModifier {
    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 24, style: .continuous)
    }

    func body(content: Content) -> some View {
        content
            .glassEffect(.regular, in: shape)
            .clipShape(shape)
    }
}

/// Rounded Liquid Glass bubble for user messages.
struct UserBubbleSurfaceModifier: ViewModifier {
    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 20, style: .continuous)
    }

    func body(content: Content) -> some View {
        content
            .glassEffect(.regular, in: shape)
    }
}

/// Interactive Liquid Glass circular button surface for floating overlay chrome (e.g. scroll-to-bottom).
struct LiquidGlassCircleButtonModifier: ViewModifier {
    var tint: Color? = nil

    func body(content: Content) -> some View {
        if let tint {
            content
                .glassEffect(.regular.tint(tint).interactive(), in: .circle)
                .contentShape(Circle())
        } else {
            content
                .glassEffect(.regular.interactive(), in: .circle)
                .contentShape(Circle())
        }
    }
}

/// Interactive Liquid Glass capsule button surface for standalone floating pills.
struct LiquidGlassCapsuleButtonModifier: ViewModifier {
    var tint: Color? = nil

    func body(content: Content) -> some View {
        if let tint {
            content
                .glassEffect(.regular.tint(tint).interactive(), in: .capsule)
                .contentShape(Capsule())
        } else {
            content
                .glassEffect(.regular.interactive(), in: .capsule)
                .contentShape(Capsule())
        }
    }
}

/// Non-interactive floating Liquid Glass capsule surface.
struct LiquidGlassCapsuleSurfaceModifier: ViewModifier {
    var tint: Color? = nil

    func body(content: Content) -> some View {
        if let tint {
            content
                .glassEffect(.regular.tint(tint), in: .capsule)
        } else {
            content
                .glassEffect(.regular, in: .capsule)
        }
    }
}

/// Groups sibling Liquid Glass controls inside `GlassEffectContainer`.
struct LiquidGlassGroupContainer<Content: View>: View {
    let spacing: CGFloat
    @ViewBuilder let content: () -> Content

    var body: some View {
        GlassEffectContainer(spacing: spacing) {
            content()
        }
    }
}

/// Caps a view's maximum width without greedily expanding when its content is narrower.
///
/// Unlike `.frame(maxWidth:)`, which expands up to `maxWidth` whenever the parent offers
/// more space, `MaxWidthCapLayout` preserves the child's intrinsic content-hugging width
/// below `maxWidth` and only clamps/truncates once content exceeds `maxWidth`.
struct MaxWidthCapLayout: Layout {
    let maxWidth: CGFloat

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        guard let subview = subviews.first else { return .zero }
        let limit = max(0, maxWidth)
        let cappedProposalWidth: CGFloat? = switch proposal.width {
        case .none:
            limit
        case .some(let width):
            min(width, limit)
        }
        let childSize = subview.sizeThatFits(
            ProposedViewSize(width: cappedProposalWidth, height: proposal.height)
        )
        return CGSize(
            width: min(childSize.width, limit),
            height: childSize.height
        )
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        guard let subview = subviews.first else { return }
        subview.place(
            at: CGPoint(x: bounds.midX, y: bounds.midY),
            anchor: .center,
            proposal: ProposedViewSize(width: bounds.width, height: bounds.height)
        )
    }
}

extension View {
    /// Caps the view's maximum width while allowing it to shrink to fit narrower content.
    func fitMaxWidth(_ maxWidth: CGFloat) -> some View {
        MaxWidthCapLayout(maxWidth: maxWidth) {
            self
        }
    }
}

/// Non-interactive or card-level Liquid Glass rounded rectangle surface.
struct LiquidGlassTileModifier: ViewModifier {
    var cornerRadius: CGFloat = 20
    var tint: Color? = nil

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    }

    func body(content: Content) -> some View {
        if let tint {
            content
                .glassEffect(.regular.tint(tint), in: shape)
        } else {
            content
                .glassEffect(.regular, in: shape)
        }
    }
}

/// Native `.buttonStyle(.glass)` / `.buttonStyle(.glassProminent)` capsule action button.
struct LiquidGlassActionButtonModifier: ViewModifier {
    var controlSize: ControlSize = .regular
    var prominent: Bool = false

    func body(content: Content) -> some View {
        if prominent {
            content
                .buttonStyle(.glassProminent)
                .buttonBorderShape(.capsule)
                .controlSize(controlSize)
        } else {
            content
                .buttonStyle(.glass)
                .buttonBorderShape(.capsule)
                .controlSize(controlSize)
        }
    }
}

/// Layered Liquid Glass emblem matching MiniHarness's iconic visual language.
struct LiquidGlassHeroEmblem: View {
    let systemName: String
    var gradientColors: [Color] = [Color(red: 0.24, green: 0.77, blue: 1.0), Color.accentColor]
    var size: CGFloat = 82

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let backSize = size * 0.70
        let frontSize = size * 0.75
        let radius = size * 0.244

        ZStack {
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: gradientColors,
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .frame(width: backSize, height: backSize)
                .rotationEffect(.degrees(-10))
                .offset(x: -size * 0.095, y: -size * 0.07)
                .shadow(
                    color: (gradientColors.last ?? Color.accentColor)
                        .opacity(colorScheme == .dark ? 0.34 : 0.22),
                    radius: size * 0.19,
                    x: 0,
                    y: size * 0.095
                )

            Image(systemName: systemName)
                .symbolRenderingMode(.hierarchical)
                .font(.system(size: size * 0.29, weight: .medium))
                .foregroundStyle(ChatTheme.primaryText)
                .frame(width: frontSize, height: frontSize)
                .modifier(LiquidGlassTileModifier(cornerRadius: radius))
                .offset(x: size * 0.06, y: size * 0.05)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Compact Liquid Glass icon badge for provider cards & hero headers.
struct LiquidGlassProviderBadge: View {
    let systemName: String
    let color: Color
    var size: CGFloat = 38

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let radius = size * 0.30
        ZStack {
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(color.gradient.opacity(colorScheme == .dark ? 0.30 : 0.20))
                .frame(width: size, height: size)

            Image(systemName: systemName)
                .font(.system(size: size * 0.42, weight: .semibold))
                .foregroundStyle(color)
                .frame(width: size, height: size)
                .modifier(LiquidGlassTileModifier(cornerRadius: radius))
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Unified iOS 26 Liquid Glass empty state with ambient radial glow, layered emblem,
/// crisp editorial title, optional short subtitle, and Liquid Glass action buttons.
struct LiquidGlassEmptyStateView<Actions: View>: View {
    let title: LocalizedStringKey
    let systemImage: String
    var subtitle: String? = nil
    var gradientColors: [Color] = [Color(red: 0.24, green: 0.77, blue: 1.0), Color.accentColor]
    var emblemSize: CGFloat = 80
    var usesFullCanvasBackground: Bool = true
    @ViewBuilder let actions: () -> Actions

    @Environment(\.colorScheme) private var colorScheme

    init(
        _ title: LocalizedStringKey,
        systemImage: String,
        subtitle: String? = nil,
        gradientColors: [Color] = [Color(red: 0.24, green: 0.77, blue: 1.0), Color.accentColor],
        emblemSize: CGFloat = 80,
        usesFullCanvasBackground: Bool = true,
        @ViewBuilder actions: @escaping () -> Actions
    ) {
        self.title = title
        self.systemImage = systemImage
        self.subtitle = subtitle
        self.gradientColors = gradientColors
        self.emblemSize = emblemSize
        self.usesFullCanvasBackground = usesFullCanvasBackground
        self.actions = actions
    }

    var body: some View {
        ZStack {
            if usesFullCanvasBackground {
                ChatTheme.background
                    .ignoresSafeArea()
            }

            RadialGradient(
                colors: [
                    (gradientColors.first ?? Color.accentColor)
                        .opacity(colorScheme == .dark ? 0.14 : 0.11),
                    (gradientColors.last ?? Color.accentColor)
                        .opacity(colorScheme == .dark ? 0.055 : 0.045),
                    .clear
                ],
                center: .center,
                startRadius: 10,
                endRadius: 180
            )
            .frame(width: 360, height: 360)
            .offset(y: -22)
            .allowsHitTesting(false)

            VStack(spacing: 0) {
                LiquidGlassHeroEmblem(
                    systemName: systemImage,
                    gradientColors: gradientColors,
                    size: emblemSize
                )
                .padding(.bottom, 18)

                Text(title)
                    .font(.system(size: 21, weight: .semibold))
                    .tracking(-0.3)
                    .foregroundStyle(ChatTheme.primaryText)
                    .multilineTextAlignment(.center)

                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(ChatTheme.secondaryText)
                        .multilineTextAlignment(.center)
                        .padding(.top, 8)
                }

                if Actions.self != EmptyView.self {
                    LiquidGlassGroupContainer(spacing: 12) {
                        actions()
                    }
                    .padding(.top, 22)
                }
            }
            .padding(.horizontal, 32)
            .padding(.bottom, usesFullCanvasBackground ? 24 : 8)
        }
        .frame(maxWidth: .infinity, maxHeight: usesFullCanvasBackground ? .infinity : nil)
    }
}

extension LiquidGlassEmptyStateView where Actions == EmptyView {
    init(
        _ title: LocalizedStringKey,
        systemImage: String,
        subtitle: String? = nil,
        gradientColors: [Color] = [Color(red: 0.24, green: 0.77, blue: 1.0), Color.accentColor],
        emblemSize: CGFloat = 80,
        usesFullCanvasBackground: Bool = true
    ) {
        self.init(
            title,
            systemImage: systemImage,
            subtitle: subtitle,
            gradientColors: gradientColors,
            emblemSize: emblemSize,
            usesFullCanvasBackground: usesFullCanvasBackground
        ) {
            EmptyView()
        }
    }
}

/// Consistent iOS 26 Liquid Glass tinted Settings icon badge.
struct SettingsIconBadge: View {
    let systemName: String
    let color: Color

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        ZStack {
            shape
                .fill(color.gradient.opacity(colorScheme == .dark ? 0.30 : 0.18))
                .frame(width: 28, height: 28)

            Image(systemName: systemName)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(color)
                .frame(width: 28, height: 28)
                .modifier(LiquidGlassTileModifier(cornerRadius: 8))
        }
        .frame(width: 28, height: 28)
    }
}

/// Visual branding helpers for LLM Provider profiles.
enum ProviderVisualStyle {
    static func iconName(for profile: LLMProviderProfile) -> String {
        let lower = (profile.displayName + " " + profile.baseURLString).lowercased()
        if lower.contains("openrouter") {
            return "arrow.triangle.branch"
        }
        if lower.contains("deepseek") {
            return "waveform.path.ecg"
        }
        if lower.contains("generativelanguage.googleapis.com") || lower.contains("gemini") || profile.protocolKind == .geminiGenerateContent {
            return "diamond"
        }
        if lower.contains("api.openai.com") {
            return "atom"
        }
        if lower.contains("api.anthropic.com") {
            return "sparkles"
        }
        return profile.protocolKind == .anthropicMessages ? "sparkles" : "server.rack"
    }

    static func color(for profile: LLMProviderProfile) -> Color {
        let lower = (profile.displayName + " " + profile.baseURLString).lowercased()
        if lower.contains("openrouter") {
            return .indigo
        }
        if lower.contains("deepseek") {
            return Color(red: 0.25, green: 0.45, blue: 0.90)
        }
        if lower.contains("generativelanguage.googleapis.com") || lower.contains("gemini") || profile.protocolKind == .geminiGenerateContent {
            return .blue
        }
        if lower.contains("api.openai.com") {
            return Color(red: 0.14, green: 0.62, blue: 0.49)
        }
        if lower.contains("api.anthropic.com") || profile.protocolKind == .anthropicMessages {
            return Color(red: 0.80, green: 0.46, blue: 0.30)
        }
        return .teal
    }

    static func protocolDisplayName(_ kind: LLMProtocolKind) -> String {
        switch kind {
        case .openAIChatCompletions: return "OpenAI Chat Completions"
        case .openAIResponses: return "OpenAI Responses"
        case .anthropicMessages: return "Anthropic Messages"
        case .geminiGenerateContent: return "Google Gemini"
        }
    }

    static func protocolShortLabel(_ kind: LLMProtocolKind) -> String {
        switch kind {
        case .openAIChatCompletions: return "Chat Completions"
        case .openAIResponses: return "Responses API"
        case .anthropicMessages: return "Anthropic Messages"
        case .geminiGenerateContent: return "Gemini"
        }
    }

    static func iconName(for template: ProviderQuickFillTemplate) -> String {
        switch template {
        case .custom: return "slider.horizontal.3"
        case .openRouter: return "arrow.triangle.branch"
        case .deepSeek: return "waveform.path.ecg"
        case .openAI: return "atom"
        case .anthropic: return "sparkles"
        case .gemini: return "diamond"
        }
    }

    static func color(for template: ProviderQuickFillTemplate) -> Color {
        switch template {
        case .custom: return .teal
        case .openRouter: return .indigo
        case .deepSeek: return Color(red: 0.25, green: 0.45, blue: 0.90)
        case .openAI: return Color(red: 0.14, green: 0.62, blue: 0.49)
        case .anthropic: return Color(red: 0.80, green: 0.46, blue: 0.30)
        case .gemini: return .blue
        }
    }
}
