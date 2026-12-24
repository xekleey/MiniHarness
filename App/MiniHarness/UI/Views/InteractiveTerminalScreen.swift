import MiniRuntimeSPI
import MiniTerminalUI
import SwiftUI
import UIKit

/// Unified modal sheet container shared by all 3 terminal entry points:
/// session chat terminal, standalone workspace folder terminal, and Linux Runtime `/root` shell.
///
/// Cleanup of ephemeral terminals is owned exclusively by the presenter's real dismissal callback
/// (`DismissObservingHostingController.onDidDismiss` or SwiftUI `.sheet(onDismiss:)`) rather than
/// `.onDisappear`, so presenting an auxiliary modal (e.g. Web Browser) over the terminal never kills the PTY.
struct TerminalSheetContainer: View {
    let viewModel: InteractiveTerminalViewModel
    let navigationTitle: String

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            InteractiveTerminalScreen(viewModel: viewModel)
                .id(viewModel.id)
                .navigationTitle(navigationTitle)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Done") {
                            dismiss()
                        }
                        .fontWeight(.semibold)
                    }
                }
        }
    }
}

/// Native interactive terminal screen embedding `MiniTerminalUI.TerminalView` (CoreText dirty-row canvas
/// + `TerminalKeyboardAccessory`) connected to `InteractiveTerminalViewModel`.
struct InteractiveTerminalScreen: View {
    @Bindable var viewModel: InteractiveTerminalViewModel

    var body: some View {
        VStack(spacing: 0) {
            if let unavailable = viewModel.unavailableReason {
                LiquidGlassEmptyStateView(
                    "Interactive Terminal Unavailable",
                    systemImage: "terminal.fill",
                    subtitle: unavailable,
                    gradientColors: [.teal, .blue],
                    emblemSize: 74
                )
            } else {
                terminalToolbar
                Divider()

                if let error = viewModel.errorMessage {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                        Text(error)
                            .font(.caption)
                            .lineLimit(3)
                        Spacer()
                        Button("Retry") {
                            Task { await viewModel.reconnect() }
                        }
                        .modifier(LiquidGlassActionButtonModifier(controlSize: .mini))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color.red.opacity(0.1))
                }

                ZStack {
                    // Do NOT ignore keyboard safe area: let the canvas shrink above the software
                    // keyboard + accessory bar so layoutSubviews updates PTY rows via SIGWINCH.
                    TerminalView(
                        controller: viewModel.controller,
                        theme: viewModel.theme,
                        fontSize: viewModel.fontSize,
                        autoFocus: false
                    )

                    if viewModel.phase.isConnecting {
                        connectingOverlay
                    }
                }
            }
        }
        .task(id: viewModel.id) {
            if viewModel.supportsInteractivePTY {
                await viewModel.connectIfNeeded()
            }
        }
    }

    private var connectingOverlay: some View {
        let message: String = switch viewModel.phase {
        case .bootingKernel:
            viewModel.isRemoteSSH
                ? String(localized: "Connecting via SSH…")
                : String(localized: "Booting Linux kernel…")
        case .openingPTY:
            viewModel.isRemoteSSH
                ? String(localized: "Opening remote PTY…")
                : String(localized: "Starting shell…")
        default:
            String(localized: "Connecting…")
        }
        return VStack(spacing: 10) {
            ProgressView()
                .controlSize(.regular)
            Text(message)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .modifier(LiquidGlassTileModifier(cornerRadius: 16))
    }

    private var terminalToolbar: some View {
        HStack(spacing: 8) {
            stateIndicator

            if !viewModel.terminalTitle.isEmpty {
                Text(viewModel.terminalTitle)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            LiquidGlassGroupContainer(spacing: 6) {
                HStack(spacing: 6) {
                    Button {
                        viewModel.decreaseFontSize()
                    } label: {
                        Image(systemName: "textformat.size.smaller")
                    }
                    .modifier(LiquidGlassActionButtonModifier(controlSize: .mini))

                    Button {
                        viewModel.increaseFontSize()
                    } label: {
                        Image(systemName: "textformat.size.larger")
                    }
                    .modifier(LiquidGlassActionButtonModifier(controlSize: .mini))

                    Button {
                        viewModel.useDarkTheme.toggle()
                    } label: {
                        Image(systemName: viewModel.useDarkTheme ? "sun.max" : "moon")
                    }
                    .modifier(LiquidGlassActionButtonModifier(controlSize: .mini))

                    Button {
                        WebPresentationRouter.presentAddressLauncher()
                    } label: {
                        Image(systemName: "globe")
                    }
                    .modifier(LiquidGlassActionButtonModifier(controlSize: .mini))
                    .accessibilityLabel("Web Browser")

                    Button {
                        let selected = viewModel.controller.buffer.selectedText()
                        if !selected.isEmpty {
                            UIPasteboard.general.string = selected
                        }
                    } label: {
                        Image(systemName: "doc.on.doc")
                    }
                    .modifier(LiquidGlassActionButtonModifier(controlSize: .mini))
                    .accessibilityLabel("Copy terminal selection")

                    if viewModel.phase.isConnected {
                        Button(role: .destructive) {
                            Task { await viewModel.closePTY() }
                        } label: {
                            Image(systemName: "xmark.circle")
                        }
                        .modifier(LiquidGlassActionButtonModifier(controlSize: .mini))
                        .accessibilityLabel("Close PTY session")
                    } else {
                        Button {
                            Task { await viewModel.reconnect() }
                        } label: {
                            if viewModel.phase.isConnecting {
                                ProgressView().controlSize(.mini)
                            } else {
                                Label("Connect", systemImage: "bolt.fill")
                                    .font(.caption2.weight(.semibold))
                            }
                        }
                        .modifier(LiquidGlassActionButtonModifier(controlSize: .mini))
                        .disabled(viewModel.phase.isConnecting)
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color(.secondarySystemBackground))
    }

    private var stateIndicator: some View {
        let (label, color): (String, Color) = switch viewModel.phase {
        case .idle: (String(localized: "Idle"), .gray)
        case .bootingKernel: (String(localized: "Booting"), .orange)
        case .openingPTY: (String(localized: "Starting"), .orange)
        case .connected: (String(localized: "Live PTY"), .green)
        case .closed: (String(localized: "Closed"), .orange)
        case .failed: (String(localized: "Error"), .red)
        }
        return HStack(spacing: 4) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
            Text(label)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(color)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(color.opacity(0.14), in: Capsule())
    }
}
