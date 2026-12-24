import MiniRuntimeSPI
import SwiftUI
import UIKit

extension MirrorCategory {
    var localizedTitle: String {
        switch self {
        case .alpine: return String(localized: "Alpine APK")
        case .debian: return String(localized: "Debian APT")
        case .pip: return String(localized: "Python pip")
        case .npm: return String(localized: "Node.js npm")
        }
    }

    var badgeColor: Color {
        switch self {
        case .alpine: return .blue
        case .debian: return .pink
        case .pip: return .green
        case .npm: return .red
        }
    }
}

/// Unified Linux Runtime screen for `RuntimeMicroterm` (Debian 13):
/// - Kernel status, lifecycle controls (Boot / Stop / Reclaim Memory), `/` browser
/// - System environment storage, reset, `/tmp` cleanup, and `/root` backup (`RuntimeEnvironmentManageable`)
/// - Package mirrors (`PackageMirrorConfigurable`) & container DNS (`ContainerDNSConfigurable`)
struct LinuxRuntimeView: View {
    @Bindable var settingsViewModel: SettingsAndDiagnosticsViewModel
    let globalStatus: AppGlobalStatusProjection
    let onRefreshWorkspaces: () -> Void
    let onStatusChanged: () -> Void

    @State private var viewModel: LinuxRuntimeViewModel
    @State private var showResetConfirmation = false
    @State private var showResetWithBackupConfirmation = false
    @State private var showClearTempConfirmation = false
    @State private var showDeleteBackupConfirmation = false
    @State private var rootFilesViewModel: FileBrowserViewModel?

    init(
        settingsViewModel: SettingsAndDiagnosticsViewModel,
        globalStatus: AppGlobalStatusProjection,
        onRefreshWorkspaces: @escaping () -> Void = {},
        onStatusChanged: @escaping () -> Void = {}
    ) {
        self.settingsViewModel = settingsViewModel
        self.globalStatus = globalStatus
        self.onRefreshWorkspaces = onRefreshWorkspaces
        self.onStatusChanged = onStatusChanged
        self._viewModel = State(
            initialValue: LinuxRuntimeViewModel(
                container: settingsViewModel.container
            )
        )
    }

    private var activeDescriptor: RuntimeDescriptor? {
        viewModel.activeRuntime?.descriptor ?? globalStatus.runtimeDescriptor
    }

    var body: some View {
        List {
            feedbackSections

            if !viewModel.isSupported && activeDescriptor == nil {
                Section {
                    LiquidGlassEmptyStateView(
                        "Runtime Unavailable",
                        systemImage: "cpu",
                        subtitle: globalStatus.runtimeUnavailableReason
                            ?? viewModel.container.runtimeUnavailableReason
                            ?? String(localized: "No local Linux runtime is available on this host."),
                        gradientColors: [.teal, .blue],
                        emblemSize: 72,
                        usesFullCanvasBackground: false
                    )
                    .padding(.vertical, 24)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }
            } else {
                if let descriptor = activeDescriptor {
                    activeKernelAndLifecycleSection(descriptor: descriptor)
                }

                if viewModel.canOperateOnEnvironment {
                    exploreSection
                }

                if viewModel.supportsEnvironmentManagement {
                    systemEnvironmentSection
                    environmentActionsSection
                }

                if viewModel.supportsPackageMirrors && viewModel.canOperateOnEnvironment {
                    mirrorsSection
                }

                if viewModel.supportsContainerDNS {
                    containerNetworkSection
                }

                aboutSection
            }
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(.compact)
        .navigationTitle("Linux Runtime")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            viewModel.startObservingLocalSlot()
            await viewModel.reload()
        }
        .onDisappear {
            viewModel.cancelBackgroundTasks()
        }
        .onChange(of: viewModel.status) { _, _ in
            onStatusChanged()
        }
        .alert("Reset System Environment?", isPresented: $showResetConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Reset", role: .destructive) {
                Task { await viewModel.resetRootfs(backupRootHome: false) }
            }
        } message: {
            Text("Rebuilds this kernel's system rootfs to factory state. All workspaces under /workspaces, chat history, and Keychain secrets are always preserved.")
        }
        .alert("Reset & Backup /root?", isPresented: $showResetWithBackupConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Reset & Backup", role: .destructive) {
                Task { await viewModel.resetRootfs(backupRootHome: true) }
            }
        } message: {
            Text("Saves your /root home directory (dotfiles, scripts, configs, and permissions) outside the rootfs, then resets the system rootfs. You can restore the backup afterward. Workspaces and chats remain untouched.")
        }
        .alert("Clear /tmp Temporary Files?", isPresented: $showClearTempConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Clear", role: .destructive) {
                Task { await viewModel.clearTemporaryFiles() }
            }
        } message: {
            Text("Deletes temporary files inside Linux /tmp while keeping active sockets and FIFOs intact.")
        }
        .alert("Delete /root Backup?", isPresented: $showDeleteBackupConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Delete Backup", role: .destructive) {
                Task { await viewModel.deleteRootHomeBackup() }
            }
        } message: {
            Text("Permanently deletes the saved /root backup snapshot from local storage.")
        }
        .sheet(
            isPresented: Binding(
                get: { rootFilesViewModel != nil },
                set: { if !$0 { rootFilesViewModel = nil } }
            ),
            onDismiss: {
                onRefreshWorkspaces()
                Task { await viewModel.reload() }
            }
        ) {
            if let filesVM = rootFilesViewModel {
                FileBrowserSheet(viewModel: filesVM)
            }
        }
    }

    // MARK: - Feedback Banners

    @ViewBuilder
    private var feedbackSections: some View {
        if viewModel.isProcessing {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(viewModel.processingMessage ?? String(localized: "Working…"))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    if viewModel.installProgress > 0 && viewModel.installProgress < 1 {
                        ProgressView(value: viewModel.installProgress)
                            .animation(.default, value: viewModel.installProgress)
                    }
                }
            }
        }

        if let fallbackReason = viewModel.fallbackReason {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Image(systemName: "info.circle.fill")
                            .foregroundStyle(.blue)
                        Text("Preferred Engine Unavailable")
                            .font(.subheadline.weight(.semibold))
                    }
                    Text(fallbackReason)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
            }
        }

        if viewModel.didResetWhileBooted {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                            .foregroundStyle(.orange)
                        Text("Restart Required")
                            .font(.subheadline.weight(.semibold))
                    }
                    Text("The system rootfs was deleted while Linux was running. Restart MiniHarness to initialize a fresh Linux environment.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
            }
        }

        if let notice = viewModel.statusNotice ?? settingsViewModel.statusNotice {
            Section {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text(notice)
                        .font(.caption)
                    Spacer()
                    Button {
                        viewModel.statusNotice = nil
                        settingsViewModel.statusNotice = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
        }

        if let error = viewModel.errorMessage ?? settingsViewModel.errorMessage {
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
                        settingsViewModel.errorMessage = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: - Active Kernel & Lifecycle

    private func activeKernelAndLifecycleSection(descriptor: RuntimeDescriptor) -> some View {
        let isRunning = viewModel.isKernelBooted && !viewModel.didResetWhileBooted
        let stateColor: Color = viewModel.didResetWhileBooted ? .orange : (isRunning ? .green : .secondary)
        let stateLabel: String = viewModel.didResetWhileBooted
            ? String(localized: "Restart Required")
            : (viewModel.isKernelBooted ? String(localized: "Running") : String(localized: "Idle"))

        return Section {
            HStack(spacing: 12) {
                LiquidGlassProviderBadge(
                    systemName: "terminal.fill",
                    color: .teal,
                    size: 40
                )

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(descriptor.displayName)
                            .font(.headline)
                            .foregroundStyle(ChatTheme.primaryText)
                            .lineLimit(1)

                        Spacer(minLength: 4)

                        HStack(spacing: 4) {
                            Circle()
                                .fill(stateColor)
                                .frame(width: 7, height: 7)
                            Text(stateLabel)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(viewModel.didResetWhileBooted ? .orange : .secondary)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            (viewModel.didResetWhileBooted ? Color.orange.opacity(0.12) : Color(.tertiarySystemFill)),
                            in: Capsule()
                        )
                    }

                    Text(verbatim: "\(descriptor.architecture) · \(descriptor.osSummary) · \(descriptor.shellDialect.rawValue)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.vertical, 2)

            LiquidGlassGroupContainer(spacing: 10) {
                HStack(spacing: 10) {
                    if !viewModel.runtimeState.isReady {
                        Button {
                            Task {
                                await settingsViewModel.bootRuntime()
                                await viewModel.reload()
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "power")
                                    .font(.system(size: 13.5, weight: .semibold))
                                    .foregroundStyle(.teal)
                                Text("Boot Runtime")
                                    .font(.system(size: 13.5, weight: .semibold))
                                    .foregroundStyle(ChatTheme.primaryText)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.horizontal, 6)
                        }
                        .modifier(LiquidGlassActionButtonModifier(controlSize: .regular))
                        .disabled(settingsViewModel.isPerformingRuntimeAction || viewModel.didResetWhileBooted)
                    }

                    if viewModel.supportsCleanShutdown && viewModel.isKernelBooted {
                        Button {
                            Task {
                                await viewModel.stopKernel()
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "stop.circle.fill")
                                    .font(.system(size: 13.5, weight: .semibold))
                                    .foregroundStyle(.orange)
                                Text("Stop Kernel")
                                    .font(.system(size: 13.5, weight: .semibold))
                                    .foregroundStyle(ChatTheme.primaryText)
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.horizontal, 6)
                        }
                        .modifier(LiquidGlassActionButtonModifier(controlSize: .regular))
                        .disabled(viewModel.isProcessing || settingsViewModel.isPerformingRuntimeAction)
                    }

                    Button {
                        Task {
                            await settingsViewModel.reclaimRuntimeMemory()
                            await viewModel.reload()
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "memorychip")
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(Color.accentColor)
                            Text("Reclaim Kernel Memory")
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(ChatTheme.primaryText)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 6)
                    }
                    .modifier(LiquidGlassActionButtonModifier(controlSize: .regular))
                    .disabled(settingsViewModel.isPerformingRuntimeAction)
                }
            }
            .padding(.vertical, 2)
        }
    }

    // MARK: - Browse

    private var exploreSection: some View {
        Section("Browse") {
            Button {
                rootFilesViewModel = FileBrowserViewModel(
                    container: viewModel.container,
                    runtimeID: viewModel.activeLocalRuntimeID ?? .defaultLocal,
                    initialDirectory: "/",
                    sessionID: nil
                )
            } label: {
                HStack(spacing: 12) {
                    SettingsIconBadge(systemName: "folder.fill", color: .blue)
                    Text("Browse Linux Files (/)")
                        .foregroundStyle(.primary)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }

    // MARK: - System Environment & Storage

    private var systemEnvironmentSection: some View {
        let snap = viewModel.status
        let isInstalled = snap?.isInstalled == true

        return Section("System Environment") {
            HStack {
                Text("Rootfs Status")
                Spacer()
                if viewModel.didResetWhileBooted {
                    Text("Restart Required")
                        .foregroundStyle(.orange)
                    Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                        .foregroundStyle(.orange)
                } else if isInstalled {
                    Text("Installed")
                        .foregroundStyle(.secondary)
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                } else {
                    Text("Not Installed")
                        .foregroundStyle(.secondary)
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.red)
                }
            }

            if let snap {
                LabeledContent("Version", value: "\(snap.installedVersion ?? snap.expectedVersion) · \(snap.architecture)")
                    .font(.subheadline)

                Button {
                    UIPasteboard.general.string = snap.rootfsPath
                    viewModel.statusNotice = String(localized: "Copied rootfs path.")
                } label: {
                    HStack {
                        Text("Path")
                            .foregroundStyle(.primary)
                        Spacer()
                        Text(snap.rootfsPath)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .buttonStyle(.plain)
            }

            if viewModel.canOperateOnEnvironment {
                if viewModel.isCalculatingSize {
                    HStack {
                        Text("Storage Size")
                        Spacer()
                        ProgressView()
                            .controlSize(.small)
                        Button("Cancel") {
                            viewModel.cancelDiskUsageCalculation()
                        }
                        .font(.caption.weight(.medium))
                    }
                } else if let rootfsFormatted = viewModel.formattedRootfsSize,
                          let workspacesFormatted = viewModel.formattedWorkspacesSize {
                    if let logicalCapacity = viewModel.formattedSystemLogicalCapacity {
                        LabeledContent("System Rootfs", value: "\(rootfsFormatted) (\(logicalCapacity) max)")
                    } else {
                        LabeledContent("System Rootfs", value: rootfsFormatted)
                    }
                    LabeledContent("Workspaces", value: workspacesFormatted)
                    if let tempFormatted = viewModel.formattedGuestTempSize {
                        LabeledContent("Temporary (/tmp)", value: tempFormatted)
                    }
                    if let backupFormatted = viewModel.formattedBackupSize {
                        LabeledContent("/root Backup", value: backupFormatted)
                    }
                    Button {
                        viewModel.calculateDiskUsage()
                    } label: {
                        Label("Recalculate Size", systemImage: "arrow.clockwise")
                            .font(.subheadline)
                    }
                } else {
                    HStack {
                        Text("Storage Size")
                        Spacer()
                        Button("Calculate") {
                            viewModel.calculateDiskUsage()
                        }
                        .font(.subheadline.weight(.medium))
                    }
                }
            }
        }
    }

    // MARK: - Environment Actions

    private var environmentActionsSection: some View {
        let isInstalled = viewModel.status?.isInstalled == true
        let backupInfo = viewModel.status?.rootBackupInfo

        return Section("Environment Maintenance") {
            if !isInstalled && !viewModel.didResetWhileBooted {
                Button {
                    Task { await viewModel.installRootfs() }
                } label: {
                    HStack(spacing: 12) {
                        SettingsIconBadge(systemName: "arrow.down.circle.fill", color: .green)
                        Text("Install Rootfs")
                            .foregroundStyle(.primary)
                    }
                }
                .disabled(viewModel.isProcessing)
            } else if viewModel.canOperateOnEnvironment {
                Button {
                    showResetConfirmation = true
                } label: {
                    HStack(spacing: 12) {
                        SettingsIconBadge(systemName: "arrow.clockwise", color: .orange)
                        Text("Reset System Rootfs")
                            .foregroundStyle(.primary)
                    }
                }
                .disabled(viewModel.isProcessing)

                Button {
                    showResetWithBackupConfirmation = true
                } label: {
                    HStack(spacing: 12) {
                        SettingsIconBadge(systemName: "archivebox.fill", color: .indigo)
                        Text("Reset & Backup /root")
                            .foregroundStyle(.primary)
                    }
                }
                .disabled(viewModel.isProcessing)

                Button {
                    Task { await viewModel.backupRootHomeNow() }
                } label: {
                    HStack(spacing: 12) {
                        SettingsIconBadge(systemName: "externaldrive.badge.plus", color: .blue)
                        Text("Backup /root Now")
                            .foregroundStyle(.primary)
                    }
                }
                .disabled(viewModel.isProcessing)

                Button {
                    showClearTempConfirmation = true
                } label: {
                    HStack(spacing: 12) {
                        SettingsIconBadge(systemName: "trash.slash.fill", color: .gray)
                        Text("Clear Temporary Files (/tmp)")
                            .foregroundStyle(.primary)
                    }
                }
                .disabled(viewModel.isProcessing)
            }

            if let backupInfo {
                let formattedSize = ByteCountFormatter.string(fromByteCount: backupInfo.totalBytes, countStyle: .file)
                Button {
                    Task { await viewModel.restoreRootHome() }
                } label: {
                    HStack(spacing: 12) {
                        SettingsIconBadge(systemName: "arrow.up.circle.fill", color: .teal)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Restore /root Backup")
                                .foregroundStyle(.primary)
                            Text("\(backupInfo.fileCount) files · \(formattedSize) · \(backupInfo.createdAt.formatted(date: .abbreviated, time: .shortened))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .disabled(viewModel.isProcessing || !viewModel.canOperateOnEnvironment)

                Button(role: .destructive) {
                    showDeleteBackupConfirmation = true
                } label: {
                    HStack(spacing: 12) {
                        SettingsIconBadge(systemName: "trash.fill", color: .red)
                        Text("Delete /root Backup")
                    }
                }
                .disabled(viewModel.isProcessing)
            }
        }
    }

    // MARK: - Package Mirrors

    private var mirrorsSection: some View {
        Section {
            Button {
                viewModel.runAllMirrorTests()
            } label: {
                HStack(spacing: 12) {
                    SettingsIconBadge(systemName: "bolt.fill", color: .orange)
                    Text("Detect Fast Mirrors")
                        .foregroundStyle(.primary)
                }
            }
            .disabled(viewModel.isTestingMirrors)

            if viewModel.isTestingMirrors {
                ProgressView(value: viewModel.mirrorTestProgress)
                    .animation(.default, value: viewModel.mirrorTestProgress)
            }

            ForEach(viewModel.supportedMirrorCategories) { category in
                NavigationLink {
                    MirrorCategoryDetailView(category: category, viewModel: viewModel)
                } label: {
                    HStack(spacing: 12) {
                        SettingsIconBadge(systemName: category.systemImage, color: category.badgeColor)
                        Text(category.localizedTitle)
                        Spacer()
                        if viewModel.isCustomMirrorActive(for: category),
                           let selected = viewModel.selectedMirror(for: category) {
                            Text(selected.name)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if let fastest = viewModel.fastestResult(for: category),
                           let ms = fastest.latencyMs {
                            MirrorLatencyBadge(milliseconds: ms)
                        }
                    }
                }
            }
        } header: {
            Text("Package Mirrors")
        }
    }

    // MARK: - Container Network (DNS)

    private var containerNetworkSection: some View {
        let parsed = viewModel.dnsParseResult
        return Section {
            Picker("DNS Mode", selection: Binding(
                get: { viewModel.dnsMode },
                set: { newMode in
                    Task { await viewModel.setDNSMode(newMode) }
                }
            )) {
                Text("Auto").tag(ContainerDNSMode.auto)
                Text("Custom").tag(ContainerDNSMode.custom)
            }

            if viewModel.dnsMode == .custom {
                TextField("One IPv4 or IPv6 address per line", text: $viewModel.dnsDraft, axis: .vertical)
                    .lineLimit(2...6)
                    .font(.system(.body, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.numbersAndPunctuation)

                if !parsed.invalid.isEmpty {
                    Text("Invalid IP address: \(parsed.invalid.joined(separator: ", "))")
                        .font(.caption)
                        .foregroundStyle(.red)
                } else if parsed.servers.isEmpty {
                    Text("Enter at least one DNS server. Until then system DNS is used.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                Button("Save DNS Servers") {
                    Task { await viewModel.saveCustomDNS() }
                }
                .disabled(!parsed.isValidForCustomMode || !viewModel.dnsDraftChanged)
            }

            if !viewModel.activeNameservers.isEmpty {
                LabeledContent("In Use") {
                    Text(viewModel.activeNameservers.joined(separator: "\n"))
                        .font(.system(.footnote, design: .monospaced))
                        .multilineTextAlignment(.trailing)
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Container Network")
        } footer: {
            Text(
                viewModel.dnsMode == .auto
                    ? String(localized: "Keep Auto when using a VPN or Fake-IP proxy.")
                    : String(localized: "Separate with newlines or commas (first 3 used).")
            )
        }
    }

    // MARK: - About

    private var aboutSection: some View {
        Section {
            Text("/workspaces, chats, and Keychain secrets survive system resets.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

/// Shared color-coded latency capsule used in both `LinuxRuntimeView` and `MirrorCategoryDetailView`.
struct MirrorLatencyBadge: View {
    let milliseconds: Int

    private var color: Color {
        if milliseconds < 200 { return .green }
        if milliseconds < 500 { return .orange }
        return .red
    }

    var body: some View {
        Text("\(milliseconds)ms")
            .font(.caption.monospacedDigit())
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.12))
            .clipShape(Capsule())
    }
}
