import MiniAgentCore
import SwiftUI
import UIKit

// MARK: - Pure PiP Corner Snapping Math (Unit-Testable Without SwiftUI Layout)

enum BrowserPiPCorner: CaseIterable, Equatable, Sendable {
    case topLeading
    case topTrailing
    case bottomLeading
    case bottomTrailing
}

enum BrowserPiPSnapPlanner: Sendable {
    static func center(
        for corner: BrowserPiPCorner,
        cardSize: CGSize,
        containerSize: CGSize,
        insets: EdgeInsets = EdgeInsets(top: 10, leading: 12, bottom: 12, trailing: 12)
    ) -> CGPoint {
        let minX = insets.leading + cardSize.width / 2
        let maxX = max(minX, containerSize.width - insets.trailing - cardSize.width / 2)
        let minY = insets.top + cardSize.height / 2
        let maxY = max(minY, containerSize.height - insets.bottom - cardSize.height / 2)

        switch corner {
        case .topLeading:
            return CGPoint(x: minX, y: minY)
        case .topTrailing:
            return CGPoint(x: maxX, y: minY)
        case .bottomLeading:
            return CGPoint(x: minX, y: maxY)
        case .bottomTrailing:
            return CGPoint(x: maxX, y: maxY)
        }
    }

    static func nearestCorner(
        to predictedCenter: CGPoint,
        cardSize: CGSize,
        containerSize: CGSize,
        insets: EdgeInsets = EdgeInsets(top: 10, leading: 12, bottom: 12, trailing: 12)
    ) -> BrowserPiPCorner {
        var bestCorner: BrowserPiPCorner = .topTrailing
        var bestDistSq: CGFloat = .greatestFiniteMagnitude

        for candidate in BrowserPiPCorner.allCases {
            let pt = center(for: candidate, cardSize: cardSize, containerSize: containerSize, insets: insets)
            let dx = predictedCenter.x - pt.x
            let dy = predictedCenter.y - pt.y
            let distSq = dx * dx + dy * dy
            if distSq < bestDistSq {
                bestDistSq = distSq
                bestCorner = candidate
            }
        }
        return bestCorner
    }

    static func clampedPoint(
        _ point: CGPoint,
        cardSize: CGSize,
        containerSize: CGSize,
        insets: EdgeInsets = EdgeInsets(top: 10, leading: 12, bottom: 12, trailing: 12)
    ) -> CGPoint {
        let minX = insets.leading + cardSize.width / 2
        let maxX = max(minX, containerSize.width - insets.trailing - cardSize.width / 2)
        let minY = insets.top + cardSize.height / 2
        let maxY = max(minY, containerSize.height - insets.bottom - cardSize.height / 2)
        return CGPoint(
            x: min(max(point.x, minX), maxX),
            y: min(max(point.y, minY), maxY)
        )
    }
}

// MARK: - Floating Real-Time Browser PiP Overlay

/// Floating real-time Picture-in-Picture browser overlay displayed above the chat transcript
/// whenever the active session has live agent browser tabs (`browser_use`).
///
/// - Renders the actual live `WKWebView` via `CGAffineTransform` width-fit scaling (zero DOM resize).
/// - Suppresses keyboard & touch while floating via `WebViewSlotMode.preview` + `HeadlessUIGate`.
/// - Supports free drag + 4-corner spring snapping and collapse-to-pill.
/// - Single tap expands directly into fullscreen interactive mode with zero page reload.
struct AgentBrowserPiPOverlayView: View {
    @Bindable var pool: BrowserTabPool
    let isFullscreenPresented: Bool
    let onExpandFullscreen: () -> Void

    @State private var corner: BrowserPiPCorner = .topTrailing
    @State private var dragTranslation: CGSize = .zero
    @State private var isDragging: Bool = false
    @State private var isMinimized: Bool = false
    @State private var pulseActive: Bool = false

    private let cornerInsets = EdgeInsets(top: 10, leading: 12, bottom: 12, trailing: 12)

    private var activeTab: AgentBrowserTab? { pool.activeTab }
    private var agentDriving: Bool {
        !pool.isTakeoverActive && pool.activeAgentActivity != nil
    }

    private var isPortraitLogicalViewport: Bool {
        guard let tab = activeTab else { return false }
        let vp = tab.effectiveLogicalViewport
        return vp.height > vp.width
    }

    private var expandedCardSize: CGSize {
        if isPortraitLogicalViewport {
            return CGSize(width: 124, height: 206)
        }
        return CGSize(width: 176, height: 138)
    }

    private var pillSize: CGSize {
        CGSize(width: 148, height: 34)
    }

    private var currentSize: CGSize {
        isMinimized ? pillSize : expandedCardSize
    }

    private var borderColor: Color {
        if pool.isTakeoverActive {
            return Color.orange.opacity(0.85)
        }
        if agentDriving {
            return Color.accentColor.opacity(0.85)
        }
        return ChatTheme.inputBorder
    }

    private var borderLineWidth: CGFloat {
        (agentDriving || pool.isTakeoverActive) ? 1.5 : 0.75
    }

    private var statusDotColor: Color {
        if pool.isTakeoverActive {
            return .orange
        }
        if agentDriving {
            return .accentColor
        }
        return .green.opacity(0.85)
    }

    var body: some View {
        if pool.hasLiveTabs, let tab = activeTab {
            GeometryReader { proxy in
                let containerSize = proxy.size
                let baseCenter = BrowserPiPSnapPlanner.center(
                    for: corner,
                    cardSize: currentSize,
                    containerSize: containerSize,
                    insets: cornerInsets
                )
                let liveCenter = BrowserPiPSnapPlanner.clampedPoint(
                    CGPoint(
                        x: baseCenter.x + dragTranslation.width,
                        y: baseCenter.y + dragTranslation.height
                    ),
                    cardSize: currentSize,
                    containerSize: containerSize,
                    insets: cornerInsets
                )

                Group {
                    if isMinimized {
                        minimizedPill
                    } else {
                        expandedPiPCard(tab: tab)
                    }
                }
                .frame(width: currentSize.width, height: currentSize.height)
                .scaleEffect(isDragging ? 1.03 : 1.0)
                .highPriorityGesture(
                    DragGesture(minimumDistance: 8, coordinateSpace: .named("browserPiPCanvas"))
                        .onChanged { value in
                            if !isDragging {
                                isDragging = true
                            }
                            dragTranslation = value.translation
                        }
                        .onEnded { value in
                            let predicted = CGPoint(
                                x: baseCenter.x + value.predictedEndTranslation.width,
                                y: baseCenter.y + value.predictedEndTranslation.height
                            )
                            let targetCorner = BrowserPiPSnapPlanner.nearestCorner(
                                to: predicted,
                                cardSize: currentSize,
                                containerSize: containerSize,
                                insets: cornerInsets
                            )
                            withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                                corner = targetCorner
                                dragTranslation = .zero
                                isDragging = false
                            }
                        }
                )
                .position(liveCenter)
                .opacity(isFullscreenPresented ? 0 : 1)
                .allowsHitTesting(!isFullscreenPresented)
                .animation(.spring(response: 0.32, dampingFraction: 0.84), value: isMinimized)
                .animation(.spring(response: 0.32, dampingFraction: 0.84), value: isPortraitLogicalViewport)
                .transition(.scale(scale: 0.86).combined(with: .opacity))
            }
            .coordinateSpace(name: "browserPiPCanvas")
            .onChange(of: agentDriving) { _, driving in
                if driving {
                    withAnimation(.easeInOut(duration: 0.85).repeatForever(autoreverses: true)) {
                        pulseActive = true
                    }
                } else {
                    withAnimation(.easeOut(duration: 0.2)) {
                        pulseActive = false
                    }
                }
            }
            .onAppear {
                if agentDriving {
                    withAnimation(.easeInOut(duration: 0.85).repeatForever(autoreverses: true)) {
                        pulseActive = true
                    }
                }
            }
        }
    }

    // MARK: - Expanded Real-Time PiP Card

    private func expandedPiPCard(tab: AgentBrowserTab) -> some View {
        VStack(spacing: 0) {
            pipHeaderBar
            pipLiveStage(tab: tab)
        }
        .background(Color(UIColor.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(borderColor, lineWidth: borderLineWidth)
        )
        .shadow(color: Color.black.opacity(0.18), radius: 14, x: 0, y: 6)
    }

    private var pipHeaderBar: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(statusDotColor)
                .frame(width: 6.5, height: 6.5)
                .opacity(agentDriving ? (pulseActive ? 0.35 : 1.0) : 1.0)

            Text(pool.activeDisplayHost)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(ChatTheme.primaryText)
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer(minLength: 2)

            if pool.tabs.count > 1 {
                Text(verbatim: "\(pool.tabs.count)")
                    .font(.system(size: 9.5, weight: .bold).monospacedDigit())
                    .foregroundStyle(ChatTheme.secondaryText)
                    .padding(.horizontal, 4.5)
                    .padding(.vertical, 1)
                    .background(Color(UIColor.tertiarySystemFill), in: Capsule())
            }

            Button {
                withAnimation(.spring(response: 0.32, dampingFraction: 0.84)) {
                    isMinimized = true
                }
            } label: {
                Image(systemName: "minus")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(ChatTheme.secondaryText)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "Collapse browser preview"))
        }
        .padding(.leading, 8)
        .padding(.trailing, 4)
        .frame(height: 26)
        .background(.ultraThinMaterial)
    }

    private func pipLiveStage(tab: AgentBrowserTab) -> some View {
        ZStack(alignment: .top) {
            AgentWebViewSlotContainer(webView: tab.webView, mode: .preview)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .allowsHitTesting(false)

            if tab.isLoading && tab.estimatedProgress < 1.0 {
                GeometryReader { barProxy in
                    Rectangle()
                        .fill(Color.accentColor)
                        .frame(width: max(6, barProxy.size.width * tab.estimatedProgress), height: 2)
                        .animation(.easeOut(duration: 0.15), value: tab.estimatedProgress)
                }
                .frame(height: 2)
            }

            VStack {
                Spacer()
                HStack(alignment: .bottom, spacing: 4) {
                    if pool.isTakeoverActive {
                        Text(String(localized: "Manual Control"))
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(Color.orange.opacity(0.92), in: Capsule())
                    } else if let activity = pool.activeAgentActivity {
                        Text(activity)
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(Color.black.opacity(0.62), in: Capsule())
                    }

                    Spacer(minLength: 2)

                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(5)
                        .background(Color.black.opacity(0.55), in: Circle())
                }
                .padding(6)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            onExpandFullscreen()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(String(localized: "Expand Live Browser"))
        .accessibilityAddTraits(.isButton)
    }

    // MARK: - Minimized Corner Pill

    private var minimizedPill: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(statusDotColor)
                .frame(width: 7, height: 7)
                .opacity(agentDriving ? (pulseActive ? 0.35 : 1.0) : 1.0)

            Image(systemName: "safari")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(ChatTheme.primaryText)

            Text(pool.activeDisplayHost)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(ChatTheme.primaryText)
                .lineLimit(1)
                .truncationMode(.middle)

            if pool.tabs.count > 1 {
                Text(verbatim: "\(pool.tabs.count)")
                    .font(.system(size: 10, weight: .bold).monospacedDigit())
                    .foregroundStyle(ChatTheme.secondaryText)
            }

            Button {
                withAnimation(.spring(response: 0.32, dampingFraction: 0.84)) {
                    isMinimized = false
                }
            } label: {
                Image(systemName: "pip.exit")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(ChatTheme.secondaryText)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "Show floating preview"))
        }
        .padding(.leading, 10)
        .padding(.trailing, 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .modifier(LiquidGlassCapsuleButtonModifier())
        .contentShape(Capsule())
        .onTapGesture {
            onExpandFullscreen()
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(String(localized: "Expand Live Browser"))
    }
}
