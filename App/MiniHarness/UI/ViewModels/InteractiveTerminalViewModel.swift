import CoreGraphics
import Foundation
import MiniRuntimeSPI
import MiniTerminalUI
#if canImport(UIKit)
import UIKit
#endif

/// Explicit, honest connection lifecycle phase of an `InteractiveTerminalViewModel`.
enum TerminalConnectionPhase: Sendable, Equatable {
    case idle
    case bootingKernel
    case openingPTY
    case connected(ptyID: UUID)
    case closed
    case failed(String)

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    var isConnecting: Bool {
        switch self {
        case .bootingKernel, .openingPTY: return true
        default: return false
        }
    }
}

/// `@MainActor @Observable` view model driving a single `MiniTerminalUI.TerminalSessionController`
/// directly against `AppContainer.runtime` (`MicrotermRuntimeAdapter`) with single-flight connection
/// coalescing, cancellation-safe PTY cleanup, and Jetsam scrollback governance.
@MainActor
@Observable
final class InteractiveTerminalViewModel: Identifiable {
    let id = UUID()
    let container: AppContainer
    let runtimeID: RuntimeID
    /// Nil for ephemeral terminals (Workspace folder / SSH workspace / Root shell).
    let sessionID: SessionID?
    let workingDirectory: String
    let controller: TerminalSessionController

    private(set) var phase: TerminalConnectionPhase = .idle
    private(set) var terminalTitle: String = ""
    var errorMessage: String?

    var fontSize: CGFloat = TerminalFontMetrics.defaultFontSize
    var useDarkTheme: Bool = true

    @ObservationIgnored private var connectTask: Task<Void, Never>?
    @ObservationIgnored private let ephemeralContextSessionID = SessionID()

    init(
        container: AppContainer,
        runtimeID: RuntimeID = .defaultLocal,
        sessionID: SessionID? = nil,
        workingDirectory: String = WorkspaceStorageLayout.workspacesGuestRoot
    ) {
        self.container = container
        self.runtimeID = runtimeID
        self.sessionID = sessionID
        self.workingDirectory = GuestPathResolver.normalizeLexicalAbsolutePath(workingDirectory)
        self.controller = TerminalSessionController(
            size: PTYSize(columns: 80, rows: 24),
            maxScrollbackLines: TerminalBuffer.defaultMaxScrollbackLines,
            coalesceInterval: Self.displayFrameCoalesceInterval()
        )

        self.controller.onStateDidChange = { [weak self] newState in
            self?.handleControllerStateChange(newState)
        }
        self.controller.onTitleDidChange = { [weak self] newTitle in
            self?.terminalTitle = newTitle
        }
    }

    private static func displayFrameCoalesceInterval() -> Duration {
        #if canImport(UIKit)
        let maxFPS = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.screen.maximumFramesPerSecond }
            .max() ?? 60
        if maxFPS >= 120 {
            return .milliseconds(8)
        }
        #endif
        return .milliseconds(16)
    }

    var theme: TerminalTheme {
        useDarkTheme ? .defaultDark : .defaultLight
    }

    var sessionState: TerminalSessionState {
        controller.state
    }

    var isConnecting: Bool {
        phase.isConnecting
    }

    var isRemoteSSH: Bool {
        runtimeID.isRemoteSSH
    }

    var supportsInteractivePTY: Bool {
        if let hostID = runtimeID.sshHostID {
            return container.sshConfigStore.host(id: hostID) != nil
        }
        guard let runtime = container.activeLocalRuntime else { return false }
        return runtime.descriptor.capabilities.contains(.interactivePTY)
            && (runtime is any InteractiveTerminalRuntime)
    }

    var unavailableReason: String? {
        if let hostID = runtimeID.sshHostID {
            return container.sshConfigStore.host(id: hostID) == nil
                ? String(localized: "SSH host profile was not found.")
                : nil
        }
        guard let runtime = container.activeLocalRuntime else {
            return container.runtimeUnavailableReason
                ?? String(localized: "No local Linux runtime is attached.")
        }
        guard supportsInteractivePTY else {
            return String(localized: "Runtime '\(runtime.descriptor.displayName)' does not expose interactive PTY support.")
        }
        return nil
    }

    // MARK: - Connection Lifecycle (Single-Flight)

    func connectIfNeeded() async {
        if phase.isConnected {
            return
        }
        if let existing = connectTask {
            await existing.value
            return
        }

        let task = Task<Void, Never> { @MainActor [weak self] in
            guard let self else { return }
            await self.performConnect()
        }
        connectTask = task
        await task.value
        if connectTask == task {
            connectTask = nil
        }
    }

    func reconnect() async {
        connectTask?.cancel()
        connectTask = nil
        await controller.close()
        phase = .idle
        errorMessage = nil
        await connectIfNeeded()
    }

    func closePTY() async {
        connectTask?.cancel()
        connectTask = nil
        await controller.close()
        phase = .closed
    }

    func cleanup() async {
        connectTask?.cancel()
        connectTask = nil
        await controller.close()
        phase = .closed
    }

    // MARK: - Typography

    func increaseFontSize() {
        fontSize = min(TerminalFontMetrics.maxFontSize, fontSize + 1)
    }

    func decreaseFontSize() {
        fontSize = max(TerminalFontMetrics.minFontSize, fontSize - 1)
    }

    func resetFontSize() {
        fontSize = TerminalFontMetrics.defaultFontSize
    }

    // MARK: - Private

    private func performConnect() async {
        errorMessage = nil

        do {
            let (resolvedRuntime, localGen) = try await container.runtimeRegistry.resolveSessionRuntime(for: runtimeID)
            guard let interactiveRuntime = resolvedRuntime as? any InteractiveTerminalRuntime else {
                setFailed("Runtime '\(resolvedRuntime.descriptor.displayName)' does not support interactive PTY.")
                return
            }

            // Single-flight boot: safe to await concurrently with autoBoot or agent turns.
            if !(await interactiveRuntime.currentState.isReady) {
                phase = .bootingKernel
                try await interactiveRuntime.boot()
            }
            guard !Task.isCancelled else { return }
            if let localGen, container.runtimeRegistry.currentLocalGeneration != localGen {
                phase = .closed
                return
            }

            let effectiveSessionID = sessionID ?? ephemeralContextSessionID
            if !isRemoteSSH {
                if let sessionID {
                    try container.storageLayout.ensureSessionAuxiliaryDirectoriesExist(for: sessionID)
                } else {
                    try container.storageLayout.ensureBaseDirectoriesExist()
                }
            }

            let targetDirectory = try await resolveAndValidateWorkingDirectory(
                runtime: interactiveRuntime,
                sessionID: effectiveSessionID
            )
            guard !Task.isCancelled else { return }

            phase = .openingPTY
            let context = RuntimeSessionContext(sessionID: effectiveSessionID, workingDirectory: targetDirectory)
            let pty = try await interactiveRuntime.openPTY(
                in: context,
                size: controller.buffer.size,
                command: nil,
                environment: [
                    "COLORTERM": "truecolor",
                ]
            )

            // If dismissed, cancelled, or local engine switched while `openPTY` was in flight, release immediately.
            if Task.isCancelled || (localGen != nil && container.runtimeRegistry.currentLocalGeneration != localGen) {
                await pty.close()
                return
            }

            controller.attach(pty: pty)
            phase = .connected(ptyID: pty.id)
            errorMessage = nil
        } catch is CancellationError {
            if phase.isConnecting {
                phase = .idle
            }
        } catch {
            if !Task.isCancelled {
                setFailed(error.localizedDescription)
            }
        }
    }

    private func resolveAndValidateWorkingDirectory(
        runtime: any ExecutionRuntime,
        sessionID: SessionID
    ) async throws -> String {
        let candidate: String
        if let sid = self.sessionID,
           let projection = try? await container.sessionStore.projection(for: sid) {
            candidate = GuestPathResolver.normalizeLexicalAbsolutePath(projection.workingDirectory)
        } else {
            candidate = workingDirectory
        }

        // For host-mounted local workspace directories, ensure the directory exists on host before spawning.
        if !isRemoteSSH && (candidate == WorkspaceStorageLayout.workspacesGuestRoot
            || candidate.hasPrefix(WorkspaceStorageLayout.workspacesGuestRoot + "/")) {
            _ = try container.storageLayout.ensureWorkspaceDirectoryExists(at: candidate)
            return candidate
        }

        // For guest VFS or remote SSH directories, verify existence explicitly.
        let context = RuntimeSessionContext(sessionID: sessionID, workingDirectory: candidate)
        let fs = runtime.fileSystem(for: context)
        guard await fs.exists(at: candidate) else {
            throw RuntimeError.invalidWorkingDirectory(path: candidate)
        }
        return candidate
    }

    private func handleControllerStateChange(_ newState: TerminalSessionState) {
        switch newState {
        case .attached(_, let ptyID):
            phase = .connected(ptyID: ptyID)
            errorMessage = nil
        case .closed:
            if !phase.isConnecting {
                phase = .closed
            }
        case .failed(let message):
            setFailed(message)
        case .detached:
            if phase.isConnected {
                phase = .idle
            }
        }
    }

    private func setFailed(_ message: String) {
        phase = .failed(message)
        errorMessage = message
    }
}
