import MiniAgentCore
import MiniRuntimeSPI
import SwiftUI
import UIKit
import WebKit

/// Fullscreen live multi-tab in-app browser view:
/// - Zero-reload `WKWebView` handoff via `WebViewPlacement` (seamlessly promotes from the floating
///   real-time PiP preview or hidden window anchor into fullscreen interactive mode and back on dismiss).
/// - Edge glow + floating activity banner with **Take Over** while the agent is driving.
/// - **Hand Back** control beside the address bar once the user takes manual control (e.g. for
///   login or CAPTCHA), resuming `AgentOrchestrator` seamlessly.
struct AgentBrowserSheetView: View {
    @Bindable var pool: BrowserTabPool
    var onTakeOver: (() -> Void)?
    var onHandBack: (() -> Void)?
    var onDismiss: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var addressText: String = ""
    @FocusState private var addressFocused: Bool

    private var activeTab: AgentBrowserTab? { pool.activeTab }
    private var agentDriving: Bool {
        !pool.isTakeoverActive && pool.activeAgentActivity != nil
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                headerControls
                Divider()
                browserStage
                Divider()
                bottomToolbar
            }
            .navigationTitle(navigationTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    HStack(spacing: 10) {
                        Button {
                            closeToFloatingPreview()
                        } label: {
                            Image(systemName: "arrow.down.right.and.arrow.up.left")
                                .font(.subheadline.weight(.semibold))
                        }
                        .accessibilityLabel(String(localized: "Minimize to floating preview"))

                        if let tab = activeTab {
                            Image(systemName: tab.userAgentProfile == .mobileSafari ? "iphone" : "desktopcomputer")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(String(localized: "Done")) {
                        closeToFloatingPreview()
                    }
                }
            }
            .onAppear {
                syncAddressFromTab()
            }
            .onDisappear {
                // Guarantee Take Over never deadlocks the session if the user dismisses fullscreen.
                if pool.isTakeoverActive {
                    pool.isTakeoverActive = false
                    onHandBack?()
                }
                onDismiss?()
            }
            .onChange(of: activeTab?.currentURL) { _, _ in
                if !addressFocused {
                    syncAddressFromTab()
                }
            }
            .onChange(of: pool.selectedTabID) { _, _ in
                syncAddressFromTab()
            }
        }
    }

    private func closeToFloatingPreview() {
        dismiss()
    }

    private var navigationTitle: String {
        if let title = activeTab?.pageTitle, !title.isEmpty {
            return title
        }
        return String(localized: "Live Browser")
    }

    // MARK: - Header (Tab Strip + Address Bar + Hand Back)

    private var headerControls: some View {
        VStack(spacing: 6) {
            if pool.tabs.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(pool.tabs) { tab in
                            let selected = tab.id == activeTab?.id
                            HStack(spacing: 5) {
                                Button {
                                    pool.selectTab(id: tab.id)
                                } label: {
                                    Text(tab.pageTitle.isEmpty ? "Tab \(tab.id)" : tab.pageTitle)
                                        .font(.caption.weight(selected ? .semibold : .regular))
                                        .lineLimit(1)
                                        .frame(maxWidth: 140, alignment: .leading)
                                }
                                .buttonStyle(.plain)
                                .disabled(agentDriving)

                                Button {
                                    _ = pool.closeTab(id: tab.id)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .disabled(agentDriving)
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(
                                selected ? Color.accentColor.opacity(0.15) : Color(UIColor.tertiarySystemFill),
                                in: Capsule()
                            )
                        }
                    }
                    .padding(.horizontal, 12)
                }
            }

            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: activeTab?.currentURL.hasPrefix("https://") == true ? "lock.fill" : "globe")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    TextField(String(localized: "Enter URL"), text: $addressText)
                        .font(.subheadline)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .submitLabel(.go)
                        .focused($addressFocused)
                        .disabled(agentDriving)
                        .onSubmit {
                            addressFocused = false
                            activeTab?.loadInteractiveURL(addressText)
                        }
                    if let status = activeTab?.lastHTTPStatusCode, status >= 400 {
                        Text(verbatim: "\(status)")
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Color.orange, in: Capsule())
                    }
                    if activeTab?.isLoading == true {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Button {
                            Task { await activeTab?.reload() }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .disabled(agentDriving || activeTab == nil)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(Color(UIColor.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                if pool.isTakeoverActive, let onHandBack {
                    Button {
                        pool.isTakeoverActive = false
                        onHandBack()
                    } label: {
                        Label(String(localized: "Hand Back"), systemImage: "arrow.uturn.left.circle.fill")
                            .font(.caption.weight(.semibold))
                    }
                    .modifier(LiquidGlassActionButtonModifier(controlSize: .small))
                }
            }
            .padding(.horizontal, 12)

            if let progress = activeTab?.estimatedProgress, activeTab?.isLoading == true, progress < 1.0 {
                ProgressView(value: progress)
                    .progressViewStyle(.linear)
                    .tint(.accentColor)
            }
        }
        .padding(.vertical, 8)
        .background(Color(UIColor.secondarySystemBackground))
    }

    // MARK: - Live WKWebView Stage + Agent Take Over Overlay

    private var browserStage: some View {
        ZStack {
            if let tab = activeTab {
                AgentWebViewSlotContainer(webView: tab.webView, mode: .interactive)
                    .overlay {
                        if agentDriving {
                            RoundedRectangle(cornerRadius: 4)
                                .stroke(Color.accentColor.opacity(0.65), lineWidth: 3)
                                .allowsHitTesting(false)
                        }
                    }
            } else {
                LiquidGlassEmptyStateView(
                    "No Active Browser Tab",
                    systemImage: "safari.fill",
                    gradientColors: [Color(red: 0.24, green: 0.77, blue: 1.0), .blue]
                )
            }

            if agentDriving, let activity = pool.activeAgentActivity {
                VStack {
                    Spacer()
                    HStack(spacing: 10) {
                        ProgressView()
                            .controlSize(.small)
                        Text(activity)
                            .font(.caption.weight(.medium))
                            .lineLimit(2)
                        if let onTakeOver {
                            Button {
                                pool.isTakeoverActive = true
                                onTakeOver()
                            } label: {
                                Text(String(localized: "Take Over"))
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(Color.accentColor, in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .modifier(LiquidGlassTileModifier(cornerRadius: 24))
                    .padding(.bottom, 18)
                    .padding(.horizontal, 16)
                }
            } else if !pool.isTakeoverActive, let onTakeOver, activeTab != nil {
                // Allow proactive manual takeover even between agent steps (e.g. to sign in before resuming).
                VStack {
                    HStack {
                        Spacer()
                        Button {
                            pool.isTakeoverActive = true
                            onTakeOver()
                        } label: {
                            Label(String(localized: "Take Over"), systemImage: "hand.raised.fill")
                                .font(.caption2.weight(.semibold))
                        }
                        .modifier(LiquidGlassActionButtonModifier(controlSize: .mini))
                        .padding(10)
                    }
                    Spacer()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Bottom Bar

    private var bottomToolbar: some View {
        HStack {
            Button {
                Task { try? await activeTab?.goBack() }
            } label: {
                Image(systemName: "chevron.backward")
            }
            .disabled(agentDriving || activeTab?.canGoBack != true)

            Spacer()

            Button {
                Task { try? await activeTab?.goForward() }
            } label: {
                Image(systemName: "chevron.forward")
            }
            .disabled(agentDriving || activeTab?.canGoForward != true)

            Spacer()

            Button {
                guard let tab = activeTab else { return }
                let next: WebBrowserUserAgentProfile = tab.userAgentProfile == .desktopSafari ? .mobileSafari : .desktopSafari
                tab.applyUserAgent(profile: next)
                Task { await tab.reload() }
            } label: {
                Image(systemName: activeTab?.userAgentProfile == .desktopSafari ? "iphone" : "desktopcomputer")
            }
            .disabled(agentDriving || activeTab == nil)

            Spacer()

            Button {
                _ = try? pool.createTab()
            } label: {
                Image(systemName: "plus.square")
            }
            .disabled(agentDriving)

            Spacer()

            Button {
                if let tab = activeTab {
                    _ = pool.closeTab(id: tab.id)
                    if !pool.hasLiveTabs {
                        closeToFloatingPreview()
                    }
                }
            } label: {
                Image(systemName: "xmark.square")
            }
            .disabled(agentDriving || activeTab == nil)
            .accessibilityLabel(String(localized: "Close Tab"))
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 12)
        .background(Color(UIColor.secondarySystemBackground))
    }

    private func syncAddressFromTab() {
        addressText = activeTab?.currentURL ?? ""
    }
}
