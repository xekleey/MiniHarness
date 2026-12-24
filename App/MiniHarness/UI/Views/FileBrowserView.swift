import MiniAgentCore
import MiniRuntimeSPI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Single unified modal sheet wrapping `FileBrowserView` for all file-browsing entry points
/// (active sessions, workspace sidebar folders, and Linux Runtime root).
struct FileBrowserSheet: View {
    let viewModel: FileBrowserViewModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            FileBrowserView(viewModel: viewModel)
                .navigationTitle(viewModel.navigationTitle)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Done") { dismiss() }
                            .fontWeight(.semibold)
                    }
                }
        }
    }
}

/// Single unified Linux POSIX File Browser supporting full navigation across workspaces and Linux paths.
struct FileBrowserView: View {
    @Bindable var viewModel: FileBrowserViewModel

    @State private var isCreatingFolder = false
    @State private var newFolderName: String = ""
    @State private var isImportingFile = false
    @State private var entryPendingDeletion: FileEntry?
    @State private var showCopiedToast = false

    var body: some View {
        VStack(spacing: 0) {
            if let error = viewModel.errorMessage {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    Text(error)
                        .font(.caption)
                    Spacer()
                    Button("Dismiss") { viewModel.errorMessage = nil }
                        .font(.caption2)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.red.opacity(0.1))
            }

            HStack(spacing: 8) {
                Menu {
                    if viewModel.isRemoteSSH {
                        if viewModel.initialDirectory != "/" && viewModel.initialDirectory != "~" {
                            Button {
                                Task { await viewModel.navigateToInitialDirectory() }
                            } label: {
                                Label(
                                    viewModel.initialDirectory,
                                    systemImage: "folder.badge.person.crop"
                                )
                            }
                        }
                        Button {
                            Task { await viewModel.navigateToHome() }
                        } label: {
                            Label("Home (~)", systemImage: "house")
                        }
                        Button {
                            Task { await viewModel.navigate(to: "/") }
                        } label: {
                            Label("Remote Root (/)", systemImage: "server.rack")
                        }
                    } else if viewModel.isIsolatedScoped {
                        if let isolatedRoot = viewModel.isolatedRootGuestPath {
                            Button {
                                Task { await viewModel.navigate(to: isolatedRoot) }
                            } label: {
                                Label(
                                    viewModel.isolatedRootTitle,
                                    systemImage: "folder.badge.person.crop"
                                )
                            }
                        }
                    } else {
                        if viewModel.initialDirectory != "/"
                            && viewModel.initialDirectory != WorkspaceStorageLayout.workspacesGuestRoot {
                            Button {
                                Task { await viewModel.navigateToInitialDirectory() }
                            } label: {
                                Label(
                                    WorkspaceStorageLayout.localizedDisplayName(forWorkingDirectory: viewModel.initialDirectory),
                                    systemImage: "folder.badge.person.crop"
                                )
                            }
                        }
                        Button {
                            Task { await viewModel.navigateToAllWorkspaces() }
                        } label: {
                            Label("Workspaces (/workspaces)", systemImage: "folder.fill")
                        }
                        Button {
                            Task { await viewModel.navigate(to: "/") }
                        } label: {
                            Label("Linux Root (/)", systemImage: "internaldrive")
                        }
                    }
                } label: {
                    Label(
                        viewModel.navigationTitle,
                        systemImage: viewModel.isAtInitialDirectory ? "folder.fill" : "folder"
                    )
                    .font(.caption.weight(.medium))
                }
                .modifier(LiquidGlassActionButtonModifier(controlSize: .small))

                Spacer()

                Menu {
                    Button {
                        isImportingFile = true
                    } label: {
                        Label("Import Files", systemImage: "square.and.arrow.down")
                    }

                    Button {
                        isCreatingFolder = true
                    } label: {
                        Label("New Folder", systemImage: "folder.badge.plus")
                    }

                    Button {
                        Task { await viewModel.reloadDirectory() }
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }

                    Divider()

                    Menu("Sort By") {
                        ForEach(FileBrowserSortKey.allCases) { key in
                            Button {
                                if viewModel.sortKey == key {
                                    viewModel.sortAscending.toggle()
                                } else {
                                    viewModel.sortKey = key
                                    viewModel.sortAscending = true
                                }
                            } label: {
                                if viewModel.sortKey == key {
                                    Label(
                                        key.localizedTitle,
                                        systemImage: viewModel.sortAscending ? "arrow.up" : "arrow.down"
                                    )
                                } else {
                                    Text(key.localizedTitle)
                                }
                            }
                        }
                    }

                    Toggle(isOn: $viewModel.showHiddenFiles) {
                        Label("Show Hidden Files", systemImage: "eye")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.subheadline)
                }
                .modifier(LiquidGlassActionButtonModifier(controlSize: .small))
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 6)

            breadcrumbBar

            Divider()

            if viewModel.isLoading && viewModel.visibleEntries.isEmpty {
                ProgressView("Loading files…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if viewModel.visibleEntries.isEmpty {
                LiquidGlassEmptyStateView(
                    "Empty Directory",
                    systemImage: "folder.fill",
                    subtitle: viewModel.displayCurrentPath,
                    gradientColors: [Color(red: 0.24, green: 0.77, blue: 1.0), .blue],
                    emblemSize: 72
                )
            } else {
                List {
                    if viewModel.canNavigateUp {
                        Button {
                            Task { await viewModel.navigateUp() }
                        } label: {
                            Label("..", systemImage: "arrow.up.doc")
                                .font(.body.monospaced())
                        }
                    }

                    ForEach(viewModel.visibleEntries, id: \.guestPath) { entry in
                        let isProtected = viewModel.isProtectedPath(entry.guestPath)
                        fileRow(entry)
                            .contextMenu {
                                Button {
                                    copyPathToClipboard(entry.guestPath)
                                } label: {
                                    Label("Copy Path", systemImage: "doc.on.doc")
                                }
                                if !isProtected {
                                    Button(role: .destructive) {
                                        entryPendingDeletion = entry
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                }
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                if !isProtected {
                                    Button(role: .destructive) {
                                        entryPendingDeletion = entry
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                }
                            }
                    }
                }
                .listStyle(.plain)
            }
        }
        .task(id: "\(viewModel.sessionID?.uuidString ?? "standalone"):\(viewModel.initialDirectory)") {
            await viewModel.reloadDirectory()
        }
        .alert("New Folder", isPresented: $isCreatingFolder) {
            TextField("Folder name", text: $newFolderName)
            Button("Create") {
                let name = newFolderName
                newFolderName = ""
                Task { await viewModel.createFolder(named: name) }
            }
            Button("Cancel", role: .cancel) {
                newFolderName = ""
            }
        }
        .fileImporter(
            isPresented: $isImportingFile,
            allowedContentTypes: [.item, .folder],
            allowsMultipleSelection: true
        ) { result in
            if case .success(let urls) = result, !urls.isEmpty {
                Task { await viewModel.importItems(from: urls) }
            }
        }
        .alert(
            String(localized: "Delete \"\(entryPendingDeletion?.name ?? "")\"?"),
            isPresented: Binding(
                get: { entryPendingDeletion != nil },
                set: { if !$0 { entryPendingDeletion = nil } }
            )
        ) {
            Button("Delete", role: .destructive) {
                if let entry = entryPendingDeletion {
                    entryPendingDeletion = nil
                    Task { await viewModel.deleteEntry(entry) }
                }
            }
            Button("Cancel", role: .cancel) {
                entryPendingDeletion = nil
            }
        } message: {
            Text("This action cannot be undone.")
        }
        .overlay(alignment: .bottom) {
            if showCopiedToast {
                Label("Copied", systemImage: "checkmark.circle.fill")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.black.opacity(0.8), in: Capsule())
                    .padding(.bottom, 24)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.28), value: showCopiedToast)
        .sheet(item: $viewModel.selectedPreviewResource) { resource in
            ResourcePreviewSheet(resource: resource)
        }
    }

    private var breadcrumbBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(Array(viewModel.pathBreadcrumbs.enumerated()), id: \.offset) { idx, crumb in
                    if idx > 0 {
                        Image(systemName: "chevron.right")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    Button(crumb.label) {
                        Task { await viewModel.navigate(to: crumb.guestPath) }
                    }
                    .font(.caption.monospaced())
                    .buttonStyle(.plain)
                    .foregroundStyle(idx == viewModel.pathBreadcrumbs.count - 1 ? Color.primary : Color.accentColor)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
        .background(Color(.secondarySystemBackground).opacity(0.6))
    }

    private func copyPathToClipboard(_ guestPath: String) {
        UIPasteboard.general.string = guestPath
        showCopiedToast = true
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1500))
            showCopiedToast = false
        }
    }

    private func fileRow(_ entry: FileEntry) -> some View {
        Button {
            Task { await viewModel.activateEntry(entry) }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: icon(for: entry))
                    .foregroundStyle(entry.stat.kind == .directory ? Color.accentColor : Color.secondary)
                    .frame(width: 22)

                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.name)
                        .font(.body)
                        .lineLimit(1)
                    HStack(spacing: 8) {
                        if entry.stat.kind != .directory {
                            Text(ByteCountFormatter.string(fromByteCount: Int64(entry.stat.size), countStyle: .file))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        if let modified = entry.stat.modifiedAt {
                            Text(modified.formatted(date: .abbreviated, time: .shortened))
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                }

                Spacer()

                if entry.stat.kind == .directory {
                    Image(systemName: "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .buttonStyle(.plain)
    }

    private func icon(for entry: FileEntry) -> String {
        switch entry.stat.kind {
        case .directory: return "folder.fill"
        case .symbolicLink: return "link"
        case .regularFile, .other:
            return ResourceURLResolver.classify(url: URL(fileURLWithPath: entry.name)).systemImageName
        }
    }
}
