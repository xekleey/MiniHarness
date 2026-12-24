import MiniAgentCore
import MiniRuntimeSPI
import Observation
import SwiftUI

// MARK: - Subagent Inspection Target

struct SubagentInspectionTarget: Identifiable, Equatable, Hashable {
    var id: String { "\(callID)-\(childSessionID.uuidString)" }

    let childSessionID: SessionID
    let callID: String
    let role: SubagentRole?
    let title: String
    let modelID: String?
}

// MARK: - SubagentTranscriptViewModel

@MainActor
@Observable
final class SubagentTranscriptViewModel {
    let target: SubagentInspectionTarget
    let sessionStore: SessionStore
    let subagentCoordinator: SubagentCoordinator
    let resolver: ResourceURLResolver

    @ObservationIgnored let liveStreamChannel = LiveStreamChannel()

    private(set) var projection: SessionProjection?
    private(set) var persistedItems: [ConversationTimelineItem] = []
    private(set) var phase: OrchestratorPhase = .idle
    private(set) var liveSnapshot: SubagentRunSnapshot?
    private(set) var isLoading: Bool = true
    private(set) var errorMessage: String?

    @ObservationIgnored private var orchestratorObserverTask: Task<Void, Never>?
    @ObservationIgnored private var snapshotObserverTask: Task<Void, Never>?
    @ObservationIgnored private var lastLoadedSequence: Int64 = -1

    init(
        target: SubagentInspectionTarget,
        sessionStore: SessionStore,
        subagentCoordinator: SubagentCoordinator,
        resolver: ResourceURLResolver
    ) {
        self.target = target
        self.sessionStore = sessionStore
        self.subagentCoordinator = subagentCoordinator
        self.resolver = resolver
        self.liveSnapshot = subagentCoordinator.currentSnapshots[target.callID]
    }

    func start() async {
        await reloadFromStore()
        isLoading = false

        // 1. Observe SubagentCoordinator snapshots for live step/model/status metadata.
        let snapStream = subagentCoordinator.subscribeSnapshots()
        snapshotObserverTask = Task { [weak self] in
            for await map in snapStream {
                guard let self, !Task.isCancelled else { return }
                if let snap = map[self.target.callID] {
                    let prevStatus = self.liveSnapshot?.status
                    self.liveSnapshot = snap
                    if snap.status.isActive && self.orchestratorObserverTask == nil {
                        await self.attachToActiveOrchestratorIfNeeded()
                    }
                    if prevStatus != snap.status && !snap.status.isActive {
                        await self.reloadFromStore()
                    }
                }
            }
        }

        // 2. If child orchestrator is currently active, attach directly to its live state stream!
        await attachToActiveOrchestratorIfNeeded()
    }

    private func attachToActiveOrchestratorIfNeeded() async {
        guard orchestratorObserverTask == nil,
              let activeOrch = await subagentCoordinator.activeOrchestrator(for: target.childSessionID) else {
            return
        }
        let stateStream = activeOrch.subscribeState()
        orchestratorObserverTask = Task { [weak self] in
            for await orchSnap in stateStream {
                guard let self, !Task.isCancelled else { return }
                self.phase = orchSnap.phase

                if let streaming = orchSnap.streaming,
                   let liveItem = SessionTimelineProjector.buildStreamingItem(
                       from: streaming,
                       resolver: self.resolver,
                       context: RuntimeSessionContext(
                           sessionID: self.target.childSessionID,
                           workingDirectory: orchSnap.workingDirectory
                       )
                   ) {
                    self.liveStreamChannel.publish(
                        LiveStreamChannel.Snapshot(
                            sessionID: self.target.childSessionID,
                            turnID: streaming.turnID,
                            stepIndex: streaming.stepIndex,
                            startedAt: Date(),
                            item: liveItem,
                            latestUsage: streaming.latestUsage
                        )
                    )
                } else {
                    self.liveStreamChannel.publish(nil)
                }

                let nextSeq = orchSnap.projection?.latestSequence ?? -1
                if nextSeq != self.lastLoadedSequence {
                    await self.reloadFromStore()
                }
            }
        }
    }

    func stop() {
        orchestratorObserverTask?.cancel()
        orchestratorObserverTask = nil
        snapshotObserverTask?.cancel()
        snapshotObserverTask = nil
        liveStreamChannel.publish(nil)
    }

    private func reloadFromStore() async {
        do {
            guard let proj = try await sessionStore.projection(for: target.childSessionID) else {
                errorMessage = String(localized: "Subagent session history is no longer available.")
                return
            }
            let tree = try await sessionStore.loadTree(for: target.childSessionID)
            let ctx = RuntimeSessionContext(
                sessionID: target.childSessionID,
                workingDirectory: proj.workingDirectory
            )
            self.projection = proj
            self.lastLoadedSequence = proj.latestSequence
            self.persistedItems = SessionTimelineProjector.buildPersistedConversationItems(
                tree: tree,
                resolver: resolver,
                context: ctx
            )
            if orchestratorObserverTask == nil {
                self.phase = .idle
            }
            self.errorMessage = nil
        } catch {
            self.errorMessage = error.localizedDescription
        }
    }
}

// MARK: - SubagentTranscriptView

/// Full read-only child session transcript inspector reusing `ChatTranscriptCollectionView`.
/// Supports watching an actively running subagent stream live OR inspecting historical subagents after restart.
struct SubagentTranscriptView: View {
    @State private var viewModel: SubagentTranscriptViewModel
    @State private var inspectedChildTool: ToolExecutionDisplayItem?
    @State private var previewResource: ResolvedHarnessResource?

    @Environment(\.dismiss) private var dismiss

    init(
        target: SubagentInspectionTarget,
        sessionStore: SessionStore,
        subagentCoordinator: SubagentCoordinator,
        resolver: ResourceURLResolver
    ) {
        _viewModel = State(
            initialValue: SubagentTranscriptViewModel(
                target: target,
                sessionStore: sessionStore,
                subagentCoordinator: subagentCoordinator,
                resolver: resolver
            )
        )
    }

    private var effectiveRole: SubagentRole? {
        viewModel.liveSnapshot?.role
            ?? viewModel.target.role
            ?? viewModel.projection?.subagentRole.flatMap { SubagentRole(rawValue: $0) }
    }

    private var effectiveModelID: String? {
        viewModel.liveSnapshot?.modelID ?? viewModel.target.modelID
    }

    private var effectiveWorkingDirectory: String {
        viewModel.projection?.workingDirectory ?? WorkspaceStorageLayout.workspacesGuestRoot
    }

    var body: some View {
        NavigationStack {
            Group {
                if let error = viewModel.errorMessage, viewModel.persistedItems.isEmpty {
                    ContentUnavailableView(
                        "Transcript Unavailable",
                        systemImage: "doc.text.magnifyingglass",
                        description: Text(error)
                    )
                } else if viewModel.isLoading && viewModel.persistedItems.isEmpty {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ChatTranscriptCollectionView(
                        sessionID: viewModel.target.childSessionID,
                        workingDirectory: effectiveWorkingDirectory,
                        persistedItems: viewModel.persistedItems,
                        phase: viewModel.phase,
                        resolver: viewModel.resolver,
                        liveStreamChannel: viewModel.liveStreamChannel,
                        subagentProgressChannel: nil,
                        audioSpeechService: nil,
                        isReadOnly: true,
                        scrollToBottomToken: 0,
                        onOpenResource: { previewResource = $0 },
                        onInspectTool: { inspectedChildTool = $0 },
                        onExecuteRecoveryAction: { _, _ in },
                        onResumeTurn: {},
                        onEditMessage: { _, _, _ in },
                        onRegenerateMessage: { _ in },
                        onForkMessage: { _ in },
                        onSwitchBranch: { _ in },
                        onPreviewWeb: { WebPresentationRouter.presentLocalPreview($0) },
                        onDismissKeyboard: {},
                        onPinnedToBottomChanged: { _ in }
                    )
                }
            }
            .background(ChatTheme.background)
            .safeAreaInset(edge: .top, spacing: 0) {
                headerSummaryStrip
            }
            .navigationTitle(viewModel.target.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(item: $inspectedChildTool) { entry in
                ToolExecutionDetailSheet(
                    entry: entry,
                    onOpenOffload: { offloadPath in
                        let ctx = RuntimeSessionContext(
                            sessionID: viewModel.target.childSessionID,
                            workingDirectory: effectiveWorkingDirectory
                        )
                        if let resolved = try? viewModel.resolver.resolve(path: offloadPath, in: ctx) {
                            previewResource = resolved
                        }
                    }
                )
                .presentationDetents([.medium, .large])
            }
            .sheet(item: $previewResource) { resource in
                ResourcePreviewSheet(resource: resource)
            }
        }
        .task {
            await viewModel.start()
        }
        .onDisappear {
            viewModel.stop()
        }
    }

    private var headerSummaryStrip: some View {
        HStack(spacing: 8) {
            if let role = effectiveRole {
                HStack(spacing: 4) {
                    Image(systemName: roleIcon(role))
                        .font(.system(size: 11, weight: .semibold))
                    Text(roleDisplayLabel(role))
                        .font(.caption.weight(.semibold))
                }
                .foregroundStyle(roleTint(role))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(roleTint(role).opacity(0.12), in: Capsule())
            }

            statusChip

            if let model = effectiveModelID, !model.isEmpty {
                Text(shortModelName(model))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            if let proj = viewModel.projection {
                let totalTok = proj.totalInputTokens + proj.totalOutputTokens
                if totalTok > 0 {
                    Text(formatTokens(totalTok))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.bar)
        .overlay(alignment: .bottom) {
            Divider()
        }
    }

    @ViewBuilder
    private var statusChip: some View {
        if let snap = viewModel.liveSnapshot, snap.status.isActive {
            HStack(spacing: 5) {
                ProgressView()
                    .controlSize(.mini)
                Text("Step \(snap.stepsCompleted)/\(snap.maxSteps)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        } else if let proj = viewModel.projection {
            switch proj.status {
            case .running:
                HStack(spacing: 5) {
                    ProgressView()
                        .controlSize(.mini)
                    Text("Running")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            case .failed:
                Label("Failed", systemImage: "exclamationmark.circle.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.red)
            case .cancelled:
                Label("Cancelled", systemImage: "stop.circle")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.orange)
            case .idle, .paused:
                Label("Completed", systemImage: "checkmark.circle.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.green)
            }
        }
    }

    private func roleIcon(_ role: SubagentRole) -> String {
        switch role {
        case .explore: return "magnifyingglass"
        case .general: return "gearshape.2"
        case .plan: return "list.bullet.clipboard"
        }
    }

    private func roleTint(_ role: SubagentRole) -> Color {
        switch role {
        case .explore: return .blue
        case .general: return .orange
        case .plan: return .purple
        }
    }

    private func roleDisplayLabel(_ role: SubagentRole) -> String {
        switch role {
        case .explore: return String(localized: "Explore")
        case .general: return String(localized: "General")
        case .plan: return String(localized: "Plan")
        }
    }

    private func shortModelName(_ raw: String) -> String {
        if let slash = raw.lastIndex(of: "/") {
            return String(raw[raw.index(after: slash)...])
        }
        return raw
    }

    private func formatTokens(_ count: Int) -> String {
        if count >= 1_000 {
            return String(format: "%.1fk tok", Double(count) / 1_000.0)
        }
        return "\(count) tok"
    }
}
