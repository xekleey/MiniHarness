import MiniAgentCore
import MiniRuntimeSPI
import SwiftUI
import UIKit

enum SettingsSubpage: Hashable {
    case providers
    case subagents
    case webTools
    case mcpServers
    case localEnvironment
    case tailscale
    case sshHosts
    case sshKeys
    case runtime
    case backgroundAndSpeech
    case telemetry
    case logs
}

/// Clean hierarchical Settings tab:
/// Top-level grouped menu drilling into dedicated subpages for Providers & Models,
/// Agent & Runtime, Remote SSH, General, and Diagnostics.
struct SettingsAndDiagnosticsView: View {
    @Bindable var viewModel: SettingsAndDiagnosticsViewModel
    let globalStatus: AppGlobalStatusProjection
    @Binding var navPath: [SettingsSubpage]

    private var configuredProviderCount: Int {
        viewModel.apiKeyConfiguredByProfileID.values.filter { $0 }.count
    }

    private var currentLanguageDisplayName: String {
        let preferred = Bundle.main.preferredLocalizations.first ?? Locale.current.identifier
        let locale = Locale(identifier: preferred)
        return locale.localizedString(forIdentifier: preferred)?.capitalized ?? preferred
    }

    private var appVersionDisplayString: String {
        let shortVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        let buildNumber = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        if let buildNumber, !buildNumber.isEmpty {
            return "\(shortVersion) (\(buildNumber))"
        }
        return shortVersion
    }

    var body: some View {
        NavigationStack(path: $navPath) {
            List {
                if let notice = viewModel.statusNotice {
                    Section {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                            Text(notice)
                                .font(.caption)
                            Spacer()
                            Button {
                                viewModel.statusNotice = nil
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                if let error = viewModel.errorMessage {
                    Section {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.red)
                            Text(error)
                                .font(.caption)
                                .foregroundStyle(.red)
                            Spacer()
                            Button {
                                viewModel.errorMessage = nil
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                // MARK: Providers & Models
                Section {
                    NavigationLink(value: SettingsSubpage.providers) {
                        HStack(spacing: 12) {
                            SettingsIconBadge(systemName: "key.fill", color: .indigo)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Providers & Models")
                                    .font(.body)
                                Text(globalStatus.activeModelDisplayName ?? String(localized: "Not configured"))
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Text("\(configuredProviderCount)/\(viewModel.profiles.count)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                // MARK: Agent & Execution Runtime
                Section("Agent & Runtime") {
                    NavigationLink(value: SettingsSubpage.subagents) {
                        HStack(spacing: 12) {
                            SettingsIconBadge(systemName: "sparkles", color: .indigo)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Subagents")
                                Text(subagentSummaryLabel)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    NavigationLink(value: SettingsSubpage.webTools) {
                        HStack(spacing: 12) {
                            SettingsIconBadge(systemName: "globe", color: .blue)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Web & Browser Tools")
                                Text(webToolsSummaryLabel)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    NavigationLink(value: SettingsSubpage.mcpServers) {
                        HStack(spacing: 12) {
                            SettingsIconBadge(systemName: "puzzlepiece.extension.fill", color: .orange)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("MCP Servers")
                                Text(
                                    viewModel.mcpViewModel.servers.isEmpty
                                        ? String(localized: "Not configured")
                                        : String(localized: "\(viewModel.mcpViewModel.connectedCount)/\(viewModel.mcpViewModel.servers.count) connected")
                                )
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if viewModel.mcpViewModel.connectedCount > 0 {
                                Circle()
                                    .fill(Color.green)
                                    .frame(width: 7, height: 7)
                            }
                        }
                    }

                    NavigationLink(value: SettingsSubpage.localEnvironment) {
                        HStack(spacing: 12) {
                            SettingsIconBadge(systemName: "slider.horizontal.3", color: .indigo)
                            Text("Environment Variables")
                            Spacer()
                            Text("\(viewModel.enabledLocalEnvironmentCount)")
                                .font(.subheadline.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }

                    NavigationLink(value: SettingsSubpage.runtime) {
                        HStack(spacing: 12) {
                            SettingsIconBadge(systemName: "terminal.fill", color: .teal)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Linux Runtime")
                                Text(globalStatus.runtimeDescriptor?.displayName ?? String(localized: "Unavailable"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            if viewModel.didResetRootfsWhileBooted {
                                Text("Restart Required")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.orange)
                            } else {
                                runtimeStateBadge
                            }
                        }
                    }
                }

                // MARK: Remote SSH & ACP
                Section {
                    NavigationLink(value: SettingsSubpage.tailscale) {
                        HStack(spacing: 12) {
                            SettingsIconBadge(systemName: "network", color: .indigo)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Tailscale")
                                Text(tailscaleSummaryLabel)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if viewModel.tailscaleStatus.isRunning {
                                Circle()
                                    .fill(Color.green)
                                    .frame(width: 7, height: 7)
                            } else if viewModel.tailscaleStatus.backendState == .needsLogin {
                                Circle()
                                    .fill(Color.yellow)
                                    .frame(width: 7, height: 7)
                            }
                        }
                    }

                    NavigationLink(value: SettingsSubpage.sshHosts) {
                        HStack(spacing: 12) {
                            SettingsIconBadge(systemName: "server.rack", color: .blue)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("SSH Hosts")
                                Text(sshHostsSummaryLabel)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if connectedSSHHostCount > 0 {
                                Circle()
                                    .fill(Color.green)
                                    .frame(width: 7, height: 7)
                            }
                        }
                    }

                    NavigationLink(value: SettingsSubpage.sshKeys) {
                        HStack(spacing: 12) {
                            SettingsIconBadge(systemName: "key.radiowaves.forward.fill", color: .teal)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("SSH Keys")
                                Text(sshKeysSummaryLabel)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                } header: {
                    Text("Remote SSH")
                }

                // MARK: General
                Section("General") {
                    NavigationLink(value: SettingsSubpage.backgroundAndSpeech) {
                        HStack(spacing: 12) {
                            SettingsIconBadge(systemName: "waveform.circle.fill", color: .indigo)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Background & Speech")
                                Text(backgroundModeShortLabel)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    Button {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    } label: {
                        HStack(spacing: 12) {
                            SettingsIconBadge(systemName: "globe", color: .cyan)
                            Text("Language")
                                .foregroundStyle(.primary)
                            Spacer()
                            Text(currentLanguageDisplayName)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            Image(systemName: "arrow.up.forward.app")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                }

                // MARK: Diagnostics
                Section("Diagnostics") {
                    NavigationLink(value: SettingsSubpage.telemetry) {
                        HStack(spacing: 12) {
                            SettingsIconBadge(systemName: "gauge.with.dots.needle.33percent", color: .blue)
                            Text("System Telemetry & Cache")
                            Spacer()
                            if let sample = viewModel.latestMemorySample {
                                Text(ByteCountFormatter.string(fromByteCount: Int64(sample.physicalFootprintBytes), countStyle: .memory))
                                    .font(.subheadline.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    NavigationLink(value: SettingsSubpage.logs) {
                        HStack(spacing: 12) {
                            SettingsIconBadge(systemName: "doc.text.magnifyingglass", color: .gray)
                            Text("Breadcrumbs & Crash Trail")
                            Spacer()
                            Text("\(viewModel.breadcrumbs.count)")
                                .font(.subheadline.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                // MARK: About & Privacy
                Section {
                    HStack(spacing: 12) {
                        SettingsIconBadge(systemName: "info.circle.fill", color: .blue)
                        Text("Version")
                        Spacer()
                        Text(appVersionDisplayString)
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }

                    Link(destination: URL(string: "https://miniharness.online/privacy.html")!) {
                        HStack(spacing: 12) {
                            SettingsIconBadge(systemName: "hand.raised.fill", color: .teal)
                            Text("Privacy Policy")
                                .foregroundStyle(.primary)
                            Spacer()
                            Image(systemName: "arrow.up.forward.app")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }

                    Link(destination: URL(string: "https://miniharness.online")!) {
                        HStack(spacing: 12) {
                            SettingsIconBadge(systemName: "safari.fill", color: .indigo)
                            Text("Website")
                                .foregroundStyle(.primary)
                            Spacer()
                            Image(systemName: "arrow.up.forward.app")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }

                    Link(destination: URL(string: "https://github.com/xekleey/MiniHarness/issues")!) {
                        HStack(spacing: 12) {
                            SettingsIconBadge(systemName: "questionmark.circle.fill", color: .orange)
                            Text("Support & Community")
                                .foregroundStyle(.primary)
                            Spacer()
                            Image(systemName: "arrow.up.forward.app")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }

                    Link(destination: URL(string: "https://github.com/xekleey/MiniHarness/blob/main/LICENSE")!) {
                        HStack(spacing: 12) {
                            SettingsIconBadge(systemName: "doc.plaintext.fill", color: .gray)
                            Text("Open Source License")
                                .foregroundStyle(.primary)
                            Spacer()
                            Text("GPLv3")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            Image(systemName: "arrow.up.forward.app")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                } header: {
                    Text("About")
                } footer: {
                    Text("All API keys are encrypted in iOS Keychain and prompts are sent directly to your configured AI providers.")
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.large)
            .navigationDestination(for: SettingsSubpage.self) { page in
                switch page {
                case .providers:
                    ProviderInstancesView(viewModel: viewModel)
                case .subagents:
                    SubagentSettingsView(viewModel: viewModel)
                case .webTools:
                    WebToolsSettingsView(viewModel: viewModel)
                case .mcpServers:
                    MCPServersSettingsView(viewModel: viewModel.mcpViewModel)
                case .localEnvironment:
                    LocalEnvironmentVariablesView(store: viewModel.container.localEnvironmentStore)
                case .tailscale:
                    TailscaleSettingsView(container: viewModel.container)
                case .sshHosts:
                    SSHHostsSettingsView(
                        container: viewModel.container,
                        workspaceStore: viewModel.workspaceStore
                    )
                case .sshKeys:
                    SSHKeysSettingsView(container: viewModel.container)
                case .runtime:
                    LinuxRuntimeView(
                        settingsViewModel: viewModel,
                        globalStatus: globalStatus,
                        onRefreshWorkspaces: {
                            viewModel.workspaceStore?.refreshWorkspaces()
                        },
                        onStatusChanged: {
                            Task { await viewModel.reloadRuntimeMetadata() }
                        }
                    )
                case .backgroundAndSpeech:
                    BackgroundSpeechSettingsView(viewModel: viewModel)
                case .telemetry:
                    DiagnosticsTelemetryView(viewModel: viewModel, globalStatus: globalStatus)
                case .logs:
                    BreadcrumbsLogView(viewModel: viewModel)
                }
            }
        }
        .task {
            await viewModel.reloadAll()
        }
    }

    private var tailscaleSummaryLabel: String {
        let snap = viewModel.tailscaleStatus
        switch snap.backendState {
        case .running:
            if let ip4 = snap.selfIPv4 {
                return String(localized: "\(ip4) · \(snap.onlinePeerCount) online")
            }
            return String(localized: "Connected")
        case .starting:
            return String(localized: "Connecting…")
        case .needsLogin:
            return String(localized: "Sign in required")
        case .needsMachineAuth:
            return String(localized: "Awaiting approval")
        case .error:
            return String(localized: "Error")
        case .stopped, .noState:
            return String(localized: "Off")
        }
    }

    private var sshHostsSummaryLabel: String {
        let hosts = viewModel.workspaceStore?.sshHosts ?? viewModel.container.sshConfigStore.currentSnapshot.hosts
        if hosts.isEmpty {
            return String(localized: "Not configured")
        }
        let connected = connectedSSHHostCount
        if connected > 0 {
            return String(localized: "\(connected)/\(hosts.count) connected")
        }
        return String(localized: "\(hosts.count) configured")
    }

    private var connectedSSHHostCount: Int {
        let states = viewModel.workspaceStore?.sshHostStates ?? viewModel.container.runtimeRegistry.currentHostStates
        return states.values.filter(\.isReady).count
    }

    private var sshKeysSummaryLabel: String {
        let keys = viewModel.workspaceStore?.sshKeys ?? viewModel.container.sshConfigStore.currentSnapshot.keys
        if keys.isEmpty {
            return String(localized: "Not configured")
        }
        return String(localized: "\(keys.count) key(s)")
    }

    private var subagentSummaryLabel: String {
        let cap = viewModel.subagentSettings.maxConcurrentSubagents
        let overrides = viewModel.subagentSettings.modelOverrides.count
        if overrides > 0 {
            return String(localized: "Up to \(cap) concurrent · \(overrides) routed")
        }
        return String(localized: "Up to \(cap) concurrent · Inherit model")
    }

    private var webToolsSummaryLabel: String {
        let s = viewModel.webToolsSettings
        let enabledCount = [s.webSearchEnabled, s.webFetchEnabled, s.browserUseEnabled].filter { $0 }.count
        if enabledCount == 0 {
            return String(localized: "Disabled")
        }
        if s.webSearchEnabled {
            return String(localized: "\(enabledCount)/3 enabled · \(s.searchProvider.displayName)")
        }
        return String(localized: "\(enabledCount)/3 enabled")
    }

    private var runtimeStateBadge: some View {
        let (label, color): (String, Color) = switch globalStatus.runtimeState {
        case .ready: (String(localized: "Ready"), .green)
        case .preparing, .booting: (String(localized: "Booting"), .orange)
        case .suspended: (String(localized: "Suspended"), .yellow)
        case .failed: (String(localized: "Error"), .red)
        default: (String(localized: "Idle"), .secondary)
        }
        return HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
            Text(label)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
        }
    }

    private var backgroundModeShortLabel: String {
        let settings = viewModel.backgroundSpeechSettings
        switch (settings.backgroundExecutionEnabled, settings.autoSpeakReplies) {
        case (true, true):
            return String(localized: "Background · Auto-Speak")
        case (true, false):
            return String(localized: "Background Enabled")
        case (false, true):
            return String(localized: "Auto-Speak")
        case (false, false):
            return String(localized: "Disabled")
        }
    }
}

// MARK: - Subpage: System Telemetry & KV-Cache

private struct DiagnosticsTelemetryView: View {
    @Bindable var viewModel: SettingsAndDiagnosticsViewModel
    let globalStatus: AppGlobalStatusProjection

    var body: some View {
        let net = globalStatus.networkStatus
        let life = globalStatus.backgroundLifecycle
        let hang = globalStatus.hangDetector
        let sample = viewModel.latestMemorySample

        List {
            Section("Memory & Kernel Telemetry") {
                if let sample {
                    LabeledContent(
                        "Physical Footprint",
                        value: ByteCountFormatter.string(fromByteCount: Int64(sample.physicalFootprintBytes), countStyle: .memory)
                    )
                    if let avail = sample.availableBytes {
                        let availText = ByteCountFormatter.string(fromByteCount: Int64(avail), countStyle: .memory)
                        let displayValue: String = if let ratio = sample.headroomRatio {
                            "\(availText) (\(Int((ratio * 100).rounded()))%)"
                        } else {
                            availText
                        }
                        LabeledContent("Available Memory", value: displayValue)
                    }
                    LabeledContent("Thermal State", value: sample.thermalState.rawValue)
                }
                if let metrics = viewModel.kernelMetrics {
                    LabeledContent("Kernel Memory Brake", value: metrics.isMemoryBrakeActive ? "Active" : "Normal")
                    LabeledContent("Guest Processes", value: "\(metrics.liveProcessCount)")
                }
            }

            Section("Lifecycle & Network") {
                LabeledContent("Lifecycle State", value: life.state.rawValue)
                if let err = life.lastResumeError {
                    LabeledContent("Last Resume Error", value: err)
                }
                LabeledContent("Network", value: "\(net.status.rawValue) (DNS: \(net.dnsSyncSuccessCount) ok / \(net.dnsSyncFailureCount) fail)")
                LabeledContent("Main-Thread Hangs", value: "\(hang.totalHangCount)")

                Button {
                    Task { await viewModel.forceMemorySampleAndDNSSync() }
                } label: {
                    Label("Refresh Telemetry & Sync DNS", systemImage: "waveform.path.ecg")
                }
            }

            Section("KV-Cache Stability") {
                if viewModel.sessionCacheMetrics.isEmpty {
                    Text("No active orchestrator sessions yet.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(viewModel.sessionCacheMetrics, id: \.sessionID) { item in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.sessionID.uuidString.prefix(8) + "…")
                                .font(.caption.monospaced().weight(.semibold))
                            HStack {
                                let prefixPct = item.metrics.prefixStabilityRatio.formatted(.percent.precision(.fractionLength(1)))
                                let cachePct = item.metrics.tokenCacheHitRate.formatted(.percent.precision(.fractionLength(1)))
                                Text("Prefix Stable: \(prefixPct)")
                                Spacer()
                                Text("Cache Hit: \(cachePct)")
                            }
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            Text("Steps: \(item.metrics.totalSteps) · Invalidations: \(item.metrics.prefixInvalidations) · Compactions: \(item.metrics.compactionCount)")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Telemetry & Cache")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await viewModel.reloadAll() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
            }
        }
    }
}

// MARK: - Subpage: Redacted Breadcrumbs & Crash Trail

private struct BreadcrumbsLogView: View {
    @Bindable var viewModel: SettingsAndDiagnosticsViewModel
    @State private var showPreviousCrashTrail = false

    var body: some View {
        List {
            Section {
                Picker("Category", selection: Binding(
                    get: { viewModel.selectedBreadcrumbCategory },
                    set: { newCat in
                        viewModel.selectedBreadcrumbCategory = newCat
                        viewModel.reloadDiagnostics()
                    }
                )) {
                    Text("All Categories").tag(Optional<BreadcrumbCategory>.none)
                    ForEach(BreadcrumbCategory.allCases, id: \.self) { category in
                        Text(category.rawValue).tag(Optional(category))
                    }
                }

                if viewModel.previousCrashTrail != nil {
                    Button {
                        showPreviousCrashTrail = true
                    } label: {
                        Label("Inspect Previous Session Trail", systemImage: "doc.text.magnifyingglass")
                    }
                }
            }

            Section("Recent Events (\(viewModel.breadcrumbs.count))") {
                if viewModel.breadcrumbs.isEmpty {
                    Text("No breadcrumbs recorded.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(viewModel.breadcrumbs.prefix(60)) { entry in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(entry.category.rawValue)
                                    .font(.caption2.monospaced().weight(.semibold))
                                    .foregroundStyle(.secondary)
                                Text(entry.severity.rawValue.uppercased())
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(severityColor(entry.severity))
                                Spacer()
                                Text(entry.timestamp.formatted(date: .omitted, time: .standard))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.tertiary)
                            }
                            Text(entry.message)
                                .font(.caption)
                                .textSelection(.enabled)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Diagnostics Logs")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    viewModel.reloadDiagnostics()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
            }
        }
        .sheet(isPresented: $showPreviousCrashTrail) {
            NavigationStack {
                ScrollView {
                    Text(viewModel.previousCrashTrail ?? String(localized: "No previous session trail found."))
                        .font(.system(.caption2, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                }
                .navigationTitle("Previous Session Trail")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Done") { showPreviousCrashTrail = false }
                    }
                }
            }
        }
    }

    private func severityColor(_ severity: BreadcrumbSeverity) -> Color {
        switch severity {
        case .debug: return .gray
        case .info: return .blue
        case .warning: return .orange
        case .error: return .red
        case .fatal: return .purple
        }
    }
}
