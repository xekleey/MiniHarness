import AVFoundation
import AVKit
import MiniRuntimeSPI
import QuickLook
import SwiftUI
import UIKit

// MARK: - Native QuickLook Bridge

struct QuickLookPreviewSheet: UIViewControllerRepresentable {
    let url: URL

    func makeCoordinator() -> Coordinator {
        Coordinator(url: url)
    }

    func makeUIViewController(context: Context) -> UINavigationController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return UINavigationController(rootViewController: controller)
    }

    func updateUIViewController(_ uiViewController: UINavigationController, context: Context) {
        context.coordinator.url = url
        if let preview = uiViewController.topViewController as? QLPreviewController {
            preview.reloadData()
        }
    }

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        var url: URL

        init(url: URL) {
            self.url = url
        }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int {
            1
        }

        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem {
            url as NSURL
        }
    }
}

// MARK: - Lightweight Native Audio Player

@MainActor
@Observable
final class InlineAudioPlayerModel: NSObject, AVAudioPlayerDelegate {
    private var player: AVAudioPlayer?
    private(set) var isPlaying: Bool = false
    private(set) var duration: TimeInterval = 0
    private(set) var errorMessage: String?

    func load(url: URL) {
        stop()
        do {
            let p = try AVAudioPlayer(contentsOf: url)
            p.delegate = self
            p.prepareToPlay()
            self.player = p
            self.duration = p.duration
            self.errorMessage = nil
        } catch {
            self.player = nil
            self.errorMessage = error.localizedDescription
        }
    }

    func togglePlayback() {
        guard let player else { return }
        if player.isPlaying {
            player.pause()
            isPlaying = false
        } else {
            player.play()
            isPlaying = true
        }
    }

    func stop() {
        player?.stop()
        isPlaying = false
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            self?.isPlaying = false
        }
    }
}

struct InlineAudioPlayerView: View {
    let url: URL
    let title: String
    @State private var model = InlineAudioPlayerModel()

    var body: some View {
        HStack(spacing: 10) {
            Button {
                model.togglePlayback()
            } label: {
                Image(systemName: model.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                    .font(.title2)
            }
            .disabled(model.errorMessage != nil)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                if let err = model.errorMessage {
                    Text(err)
                        .font(.caption2)
                        .foregroundStyle(.red)
                } else {
                    Text(Self.formatDuration(model.duration))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
        }
        .padding(10)
        .background(Color(.tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
        .onAppear {
            model.load(url: url)
        }
        .onDisappear {
            model.stop()
        }
    }

    private static func formatDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

// MARK: - Stateful Async Image & Video Media Views (Zero Main-Thread Decode / Player Churn)

private struct InlineImageThumbnailView: View {
    let url: URL
    let maxHeight: CGFloat
    @State private var image: UIImage?
    @State private var didFailLoad = false

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxHeight: maxHeight)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
            } else if didFailLoad {
                Label("Unable to decode image", systemImage: "photo")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(10)
                    .background(Color(.tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
            } else {
                ProgressView()
                    .frame(height: 80)
                    .frame(maxWidth: .infinity)
                    .background(Color(.tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
            }
        }
        .task(id: url) {
            image = nil
            didFailLoad = false
            let decoded: UIImage? = await Task.detached(priority: .userInitiated) {
                UIImage(contentsOfFile: url.path)
            }.value
            if let decoded {
                image = decoded
            } else {
                didFailLoad = true
            }
        }
    }
}

private struct InlineVideoPlayerView: View {
    let url: URL
    @State private var player: AVPlayer?

    var body: some View {
        Group {
            if let player {
                VideoPlayer(player: player)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.black.opacity(0.08))
            }
        }
        .task(id: url) {
            player?.pause()
            player = AVPlayer(url: url)
        }
        .onDisappear {
            player?.pause()
            player = nil
        }
    }
}

// MARK: - Inline Media & Interactive File Capsule Strip

struct ResourceAttachmentStripView: View {
    let paths: [String]
    let resolver: ResourceURLResolver
    let sessionID: SessionID
    let workingDirectory: String
    let onOpenResource: (ResolvedHarnessResource) -> Void

    private var resolvedItems: [ResolvedHarnessResource] {
        let ctx = RuntimeSessionContext(sessionID: sessionID, workingDirectory: workingDirectory)
        return paths.compactMap { path in
            try? resolver.resolve(path: path, in: ctx)
        }
    }

    var body: some View {
        let items = resolvedItems
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(items) { resource in
                    if resource.exists {
                        switch resource.kind {
                        case .image:
                            inlineImageCard(resource)
                        case .video:
                            inlineVideoCard(resource)
                        case .audio:
                            InlineAudioPlayerView(url: resource.hostURL, title: resource.fileName)
                        case .codeOrText, .document, .directory, .binary:
                            fileCapsule(resource)
                        }
                    } else {
                        missingCapsule(resource)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func inlineImageCard(_ resource: ResolvedHarnessResource) -> some View {
        Button {
            onOpenResource(resource)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                InlineImageThumbnailView(url: resource.hostURL, maxHeight: 220)
                Text(resource.guestPath)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .buttonStyle(.plain)
    }

    private func inlineVideoCard(_ resource: ResolvedHarnessResource) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            InlineVideoPlayerView(url: resource.hostURL)
                .frame(height: 200)
                .clipShape(RoundedRectangle(cornerRadius: 10))
            HStack {
                Text(resource.guestPath)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Button("Inspect") {
                    onOpenResource(resource)
                }
                .font(.caption2)
            }
        }
    }

    private func fileCapsule(_ resource: ResolvedHarnessResource) -> some View {
        Button {
            onOpenResource(resource)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: resource.kind.systemImageName)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 1) {
                    Text(resource.fileName)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                    Text(resource.guestPath)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if let size = resource.fileSize {
                    Text(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Image(systemName: "chevron.right")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color(.tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(Color(.separator).opacity(0.4), lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
    }

    private func missingCapsule(_ resource: ResolvedHarnessResource) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "doc.questionmark")
                .foregroundStyle(.secondary)
            Text(resource.guestPath)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer()
            Text("Not on disk")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(.tertiarySystemBackground).opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
    }
}

// MARK: - Full Resource Preview Sheet (Code / Media / QuickLook / Diff / Export)

struct ResourcePreviewSheet: View {
    private enum WebDisplayMode: String, CaseIterable, Identifiable {
        case preview
        case source
        var id: String { rawValue }
    }

    let resource: ResolvedHarnessResource

    @Environment(\.dismiss) private var dismiss
    @State private var showQuickLook = false
    @State private var loadedText: String?
    @State private var textLoadError: String?
    @State private var webDisplayMode: WebDisplayMode = .preview
    @State private var webSession: LocalWebPreviewSession?
    @State private var webReattachToken: Int = 0

    private static let maxInlineTextBytes = 512 * 1024

    private var webPreviewTarget: LocalWebPreviewTarget {
        .localFile(
            fileURL: resource.hostURL,
            rootDirectory: resource.webPreviewReadAccessRoot,
            title: resource.fileName
        )
    }

    var body: some View {
        NavigationStack {
            Group {
                if !resource.exists {
                    LiquidGlassEmptyStateView(
                        "File Unavailable",
                        systemImage: "doc.questionmark.fill",
                        subtitle: resource.guestPath,
                        gradientColors: [.orange, .red],
                        emblemSize: 72
                    )
                } else {
                    previewBody
                }
            }
            .navigationTitle(resource.fileName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") {
                        webSession?.teardown()
                        webSession = nil
                        dismiss()
                    }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if resource.exists {
                        if resource.isWebPreviewable && webDisplayMode == .preview, let webSession {
                            Button {
                                webSession.reload()
                            } label: {
                                Label("Reload", systemImage: "arrow.clockwise")
                            }
                            Button {
                                WebPresentationRouter.presentImmersivePreview(
                                    session: webSession,
                                    onExit: {
                                        webReattachToken &+= 1
                                    }
                                )
                            } label: {
                                Label("Immersive Fullscreen", systemImage: "arrow.up.left.and.arrow.down.right")
                            }
                        } else {
                            Button {
                                showQuickLook = true
                            } label: {
                                Label("QuickLook", systemImage: "eye")
                            }
                        }
                        ShareLink(item: resource.hostURL) {
                            Label("Export", systemImage: "square.and.arrow.up")
                        }
                    }
                }
            }
            .sheet(isPresented: $showQuickLook) {
                QuickLookPreviewSheet(url: resource.hostURL)
            }
            .task(id: resource.id) {
                if resource.isWebPreviewable {
                    let session = webSession ?? LocalWebPreviewSession()
                    webSession = session
                    await session.openIfNeeded(webPreviewTarget)
                }
                await loadTextIfNeeded()
            }
        }
    }

    @ViewBuilder
    private var previewBody: some View {
        switch resource.kind {
        case .image:
            ScrollView([.horizontal, .vertical]) {
                InlineImageThumbnailView(url: resource.hostURL, maxHeight: 640)
                    .padding()
            }

        case .video:
            InlineVideoPlayerView(url: resource.hostURL)
                .ignoresSafeArea(edges: .bottom)

        case .audio:
            VStack(spacing: 16) {
                InlineAudioPlayerView(url: resource.hostURL, title: resource.fileName)
                    .padding()
                Spacer()
            }

        case .codeOrText:
            if resource.isWebPreviewable {
                VStack(spacing: 0) {
                    Picker("View Mode", selection: $webDisplayMode) {
                        Text("Preview").tag(WebDisplayMode.preview)
                        Text("Source").tag(WebDisplayMode.source)
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)

                    if webDisplayMode == .preview {
                        if let webSession {
                            EmbeddedLocalWebPreviewView(
                                session: webSession,
                                reattachToken: webReattachToken
                            )
                            .ignoresSafeArea(edges: .bottom)
                        } else {
                            ProgressView("Loading preview…")
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    } else {
                        sourceTextPreview
                    }
                }
            } else {
                sourceTextPreview
            }

        case .document, .binary, .directory:
            VStack(spacing: 16) {
                Image(systemName: resource.kind.systemImageName)
                    .font(.system(size: 48))
                    .foregroundStyle(.secondary)
                Text(resource.guestPath)
                    .font(.footnote.monospaced())
                    .multilineTextAlignment(.center)
                if let size = resource.fileSize {
                    Text(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Button {
                    showQuickLook = true
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "eye")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                        Text("Open in QuickLook")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(ChatTheme.primaryText)
                    }
                    .padding(.horizontal, 12)
                }
                .modifier(LiquidGlassActionButtonModifier(controlSize: .large))
            }
            .padding()
        }
    }

    @ViewBuilder
    private var sourceTextPreview: some View {
        if let text = loadedText {
            ScrollView([.vertical, .horizontal]) {
                Text(text)
                    .font(.system(.footnote, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
        } else if let error = textLoadError {
            LiquidGlassEmptyStateView(
                "Text Preview Unavailable",
                systemImage: "doc.text.magnifyingglass",
                subtitle: error,
                gradientColors: [.gray, .indigo],
                emblemSize: 72
            )
        } else {
            ProgressView("Loading file…")
        }
    }

    private func loadTextIfNeeded() async {
        loadedText = nil
        textLoadError = nil
        guard case .codeOrText = resource.kind, resource.exists else { return }

        let targetURL = resource.hostURL
        let totalSize = resource.fileSize
        let maxBytes = Self.maxInlineTextBytes

        let outcome: Result<String, Error> = await Task.detached(priority: .userInitiated) {
            do {
                let handle = try FileHandle(forReadingFrom: targetURL)
                defer { try? handle.close() }
                let data = try handle.read(upToCount: maxBytes) ?? Data()
                if data.contains(0x00) {
                    return .failure(NSError(
                        domain: "MiniHarness.Preview",
                        code: 1,
                        userInfo: [NSLocalizedDescriptionKey: String(localized: "Binary file detected (contains NUL bytes). Use QuickLook or Export.")]
                    ))
                }
                guard let decoded = String(data: data, encoding: .utf8) else {
                    return .failure(NSError(
                        domain: "MiniHarness.Preview",
                        code: 2,
                        userInfo: [NSLocalizedDescriptionKey: String(localized: "File is not valid UTF-8 text. Use QuickLook or Export.")]
                    ))
                }
                let effectiveSize = Int(totalSize ?? UInt64(data.count))
                if effectiveSize > maxBytes {
                    let kb = maxBytes / 1024
                    return .success(decoded + "\n\n" + String(localized: "[Preview truncated at \(kb) KB — use QuickLook or Export for full file]"))
                }
                return .success(decoded)
            } catch {
                return .failure(error)
            }
        }.value

        switch outcome {
        case .success(let text):
            loadedText = text
        case .failure(let error):
            textLoadError = error.localizedDescription
        }
    }
}
