import Foundation
import MiniRuntimeSPI
import SwiftUI

/// Modal sheet for managing SSH local port forwards (`direct-tcpip`: `127.0.0.1:<localPort> -> remoteHost:<remotePort>`)
/// on a remote SSH host and opening forwarded HTTP endpoints in `SFSafariViewController`.
struct PortForwardSheet: View {
    let container: AppContainer
    let hostID: SSHHostID
    let hostDisplayName: String

    @Environment(\.dismiss) private var dismiss

    @State private var activeForwards: [PortForwardHandle] = []
    @State private var remotePortText: String = "3000"
    @State private var isWorking: Bool = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            List {
                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }

                Section {
                    HStack(spacing: 10) {
                        Text("Remote Port")
                        TextField("3000", text: $remotePortText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .font(.body.monospacedDigit())
                    }

                    Button {
                        Task { await addForward() }
                    } label: {
                        HStack {
                            Label("Forward Remote Port", systemImage: "arrow.left.arrow.right.circle.fill")
                            Spacer()
                            if isWorking {
                                ProgressView()
                                    .controlSize(.small)
                            }
                        }
                    }
                    .disabled(isWorking || (UInt16(remotePortText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0) == 0)
                } header: {
                    Text("New Forward on \(hostDisplayName)")
                } footer: {
                    Text("Forwards local port to remote 127.0.0.1:<port>.")
                }

                Section("Active Forwards") {
                    if activeForwards.isEmpty {
                        Text("No active port forwards on this host.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(activeForwards, id: \.id) { handle in
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("127.0.0.1:\(handle.localPort) → :\(handle.guestPort)")
                                        .font(.callout.monospaced().weight(.medium))
                                    Text("http://127.0.0.1:\(handle.localPort)")
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                }

                                Spacer()

                                Button {
                                    if let url = URL(string: "http://127.0.0.1:\(handle.localPort)") {
                                        WebPresentationRouter.openURL(url)
                                    }
                                } label: {
                                    Label("Open", systemImage: "safari")
                                        .font(.caption.weight(.medium))
                                }
                                .modifier(LiquidGlassActionButtonModifier(controlSize: .mini))
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button(role: .destructive) {
                                    Task { await stopForward(handle) }
                                } label: {
                                    Label("Stop", systemImage: "xmark.circle")
                                }
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Port Forwarding")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
            .task {
                await reloadForwards()
                for await _ in container.runtimeRegistry.subscribeHostStates() {
                    if Task.isCancelled { break }
                    await reloadForwards()
                }
            }
        }
    }

    private func reloadForwards() async {
        guard let runtime = await container.runtimeRegistry.existingRuntime(for: .ssh(hostID: hostID)) as? any PortForwardCapable else {
            activeForwards = []
            return
        }
        activeForwards = await runtime.activePortForwards()
    }

    private func addForward() async {
        guard let port = UInt16(remotePortText.trimmingCharacters(in: .whitespacesAndNewlines)), port > 0 else {
            errorMessage = String(localized: "Enter a valid port number (1–65535).")
            return
        }

        isWorking = true
        errorMessage = nil
        defer { isWorking = false }

        do {
            let runtime = try await container.runtimeRegistry.runtime(for: .ssh(hostID: hostID))
            guard let forwarder = runtime as? any PortForwardCapable else {
                errorMessage = String(localized: "This runtime does not support TCP port forwarding.")
                return
            }
            if await !forwarder.currentState.isReady {
                try await forwarder.boot()
            }
            _ = try await forwarder.forwardPort(guestPort: port)
            await reloadForwards()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func stopForward(_ handle: PortForwardHandle) async {
        guard let forwarder = await container.runtimeRegistry.existingRuntime(for: .ssh(hostID: hostID)) as? any PortForwardCapable else {
            return
        }
        await forwarder.stopForwarding(handle)
        await reloadForwards()
    }
}
