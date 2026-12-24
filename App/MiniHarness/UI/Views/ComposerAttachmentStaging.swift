import Foundation
import ImageIO
import MiniAgentCore
import MiniRuntimeSPI
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Zero-OOM PhotosPicker FileRepresentation Transferable

/// Streams picked Photos items directly to a temporary file on disk instead of loading
/// full 48MP HEIC/ProRAW `Data` into RAM on iOS.
struct StagedPickedPhotoFile: Transferable {
    let tempFileURL: URL
    let suggestedFilename: String

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { received in
            let fm = FileManager.default
            let stagingDir = fm.temporaryDirectory
                .appendingPathComponent("miniharness_photo_imports", isDirectory: true)
            try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)

            let ext = received.file.pathExtension.isEmpty ? "jpg" : received.file.pathExtension
            let rawName = received.file.lastPathComponent
            let baseName = rawName.isEmpty ? "photo-\(UUID().uuidString.prefix(8)).\(ext)" : rawName
            let dest = stagingDir.appendingPathComponent("\(UUID().uuidString.lowercased())-\(baseName)")
            try fm.copyItem(at: received.file, to: dest)
            return StagedPickedPhotoFile(tempFileURL: dest, suggestedFilename: baseName)
        }
    }
}

// MARK: - Staged Composer Attachment Model (Phase 1: Local Temp Only)

/// Local staged attachment held in `Caches/composer_staging/` BEFORE the user hits Send.
/// Removing it deletes `tempFileURL` immediately (zero orphan files on local disk or remote SSH).
struct StagedComposerAttachment: Identifiable, Equatable, Sendable {
    let id: UUID
    let tempFileURL: URL
    /// Authoritative pre-inspected metadata (`sha256`, `mimeType`, `kind`, `byteCount`, `pixelWidth`, `pixelHeight`, `pageCount`).
    /// Its `path` is populated with the final canonical path/URI upon commit.
    let draftDescriptor: AttachmentDescriptor

    var filename: String { draftDescriptor.filename }
    var byteCount: Int64 { draftDescriptor.byteCount }
    var kind: AttachmentKind { draftDescriptor.kind }
    var isImage: Bool { draftDescriptor.kind == .image }

    var formattedSize: String {
        AttachmentDescriptor.formatByteCount(byteCount)
    }
}

// MARK: - Shared Two-Phase Staging Controller (Agent Workspace & Pure Chat)

enum ComposerStagingError: Error, LocalizedError, Sendable {
    case fileTooLarge(filename: String, actualBytes: Int64, maxBytes: Int64)
    case unreadableFile(filename: String, reason: String)

    var errorDescription: String? {
        switch self {
        case .fileTooLarge(let name, let actual, let limit):
            let actualStr = AttachmentDescriptor.formatByteCount(actual)
            let limitStr = AttachmentDescriptor.formatByteCount(limit)
            return String(localized: "File '\(name)' (\(actualStr)) exceeds the \(limitStr) upload limit.")
        case .unreadableFile(let name, let reason):
            return String(localized: "Failed to stage '\(name)': \(reason)")
        }
    }
}

/// Off-main-actor staging service performing 32 MiB pre-read validation, streaming file copy,
/// authoritative `AttachmentIngestor.inspectFile`, and `ContentAddressedMediaCache` pre-warming.
enum ComposerAttachmentStager {
    static let maxAttachmentBytes: Int64 = AttachmentIngestor.maxIngestFileBytes

    static var stagingRootDirectory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches
            .appendingPathComponent("MiniHarness", isDirectory: true)
            .appendingPathComponent("composer_staging", isDirectory: true)
    }

    static func stageSecurityScopedFile(
        from securityScopedURL: URL,
        mediaCache: ContentAddressedMediaCache?
    ) async throws -> StagedComposerAttachment {
        let staged = try await Task.detached(priority: .userInitiated) { () throws -> StagedComposerAttachment in
            let accessed = securityScopedURL.startAccessingSecurityScopedResource()
            defer {
                if accessed {
                    securityScopedURL.stopAccessingSecurityScopedResource()
                }
            }

            let sanitizedName = sanitizeFilename(securityScopedURL.lastPathComponent)
            let values = try? securityScopedURL.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey])
            if values?.isDirectory == true {
                throw ComposerStagingError.unreadableFile(filename: sanitizedName, reason: "Folders cannot be attached directly.")
            }
            if let fileSize = values?.fileSize, Int64(fileSize) > maxAttachmentBytes {
                throw ComposerStagingError.fileTooLarge(
                    filename: sanitizedName,
                    actualBytes: Int64(fileSize),
                    maxBytes: maxAttachmentBytes
                )
            }

            return try copyAndInspectToStaging(
                sourceURL: securityScopedURL,
                sanitizedFilename: sanitizedName,
                removeSourceAfterCopy: false
            )
        }.value

        await prewarmMediaCacheIfApplicable(staged, mediaCache: mediaCache)
        return staged
    }

    static func stagePickedPhotoFile(
        _ picked: StagedPickedPhotoFile,
        mediaCache: ContentAddressedMediaCache?
    ) async throws -> StagedComposerAttachment {
        let staged = try await Task.detached(priority: .userInitiated) { () throws -> StagedComposerAttachment in
            let sanitizedName = sanitizeFilename(picked.suggestedFilename)
            let attrs = try? FileManager.default.attributesOfItem(atPath: picked.tempFileURL.path)
            if let num = attrs?[.size] as? NSNumber, num.int64Value > maxAttachmentBytes {
                try? FileManager.default.removeItem(at: picked.tempFileURL)
                throw ComposerStagingError.fileTooLarge(
                    filename: sanitizedName,
                    actualBytes: num.int64Value,
                    maxBytes: maxAttachmentBytes
                )
            }

            return try copyAndInspectToStaging(
                sourceURL: picked.tempFileURL,
                sanitizedFilename: sanitizedName,
                removeSourceAfterCopy: true
            )
        }.value

        await prewarmMediaCacheIfApplicable(staged, mediaCache: mediaCache)
        return staged
    }

    static func stageCapturedImage(
        _ image: UIImage,
        mediaCache: ContentAddressedMediaCache?
    ) async throws -> StagedComposerAttachment {
        let staged = try await Task.detached(priority: .userInitiated) { () throws -> StagedComposerAttachment in
            guard let jpegData = image.jpegData(compressionQuality: 0.90) else {
                throw ComposerStagingError.unreadableFile(filename: "camera.jpg", reason: "Unable to encode photo.")
            }
            if Int64(jpegData.count) > maxAttachmentBytes {
                throw ComposerStagingError.fileTooLarge(
                    filename: "camera.jpg",
                    actualBytes: Int64(jpegData.count),
                    maxBytes: maxAttachmentBytes
                )
            }
            let id = UUID()
            let slotDir = stagingRootDirectory.appendingPathComponent(id.uuidString.lowercased(), isDirectory: true)
            try FileManager.default.createDirectory(at: slotDir, withIntermediateDirectories: true)
            let filename = "photo-\(Int(Date().timeIntervalSince1970)).jpg"
            let destURL = slotDir.appendingPathComponent(filename, isDirectory: false)
            try AtomicFileWriter.write(jpegData, to: destURL)
            let descriptor = AttachmentIngestor.inspect(data: jpegData, path: destURL.path, filename: filename)
            return StagedComposerAttachment(id: id, tempFileURL: destURL, draftDescriptor: descriptor)
        }.value

        await prewarmMediaCacheIfApplicable(staged, mediaCache: mediaCache)
        return staged
    }

    static func restageLocalFile(
        from hostURL: URL,
        descriptor: AttachmentDescriptor,
        mediaCache: ContentAddressedMediaCache?
    ) async throws -> StagedComposerAttachment {
        let filename = sanitizeFilename(descriptor.filename)
        let staged = try await Task.detached(priority: .userInitiated) { () throws -> StagedComposerAttachment in
            let fm = FileManager.default
            let id = UUID()
            let slotDir = stagingRootDirectory.appendingPathComponent(id.uuidString.lowercased(), isDirectory: true)
            try fm.createDirectory(at: slotDir, withIntermediateDirectories: true)
            let destURL = slotDir.appendingPathComponent(filename, isDirectory: false)
            try fm.copyItem(at: hostURL, to: destURL)
            let updatedDescriptor = descriptor.withRewrittenPath(destURL.path)
            return StagedComposerAttachment(id: id, tempFileURL: destURL, draftDescriptor: updatedDescriptor)
        }.value
        await prewarmMediaCacheIfApplicable(staged, mediaCache: mediaCache)
        return staged
    }

    static func restageData(
        _ data: Data,
        descriptor: AttachmentDescriptor,
        mediaCache: ContentAddressedMediaCache?
    ) async throws -> StagedComposerAttachment {
        let filename = sanitizeFilename(descriptor.filename)
        let staged = try await Task.detached(priority: .userInitiated) { () throws -> StagedComposerAttachment in
            let fm = FileManager.default
            let id = UUID()
            let slotDir = stagingRootDirectory.appendingPathComponent(id.uuidString.lowercased(), isDirectory: true)
            try fm.createDirectory(at: slotDir, withIntermediateDirectories: true)
            let destURL = slotDir.appendingPathComponent(filename, isDirectory: false)
            try AtomicFileWriter.write(data, to: destURL)
            let updatedDescriptor = descriptor.withRewrittenPath(destURL.path)
            return StagedComposerAttachment(id: id, tempFileURL: destURL, draftDescriptor: updatedDescriptor)
        }.value
        await prewarmMediaCacheIfApplicable(staged, mediaCache: mediaCache)
        return staged
    }

    static func cleanup(_ attachment: StagedComposerAttachment) {
        let dir = attachment.tempFileURL.deletingLastPathComponent()
        if dir.path.hasPrefix(stagingRootDirectory.path) {
            try? FileManager.default.removeItem(at: dir)
        } else {
            try? FileManager.default.removeItem(at: attachment.tempFileURL)
        }
    }

    static func cleanupAll(_ attachments: [StagedComposerAttachment]) {
        for item in attachments {
            cleanup(item)
        }
    }

    static func sanitizeFilename(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleaned = trimmed
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: "\0", with: "")
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
            return "attachment-\(UUID().uuidString.prefix(8).lowercased())"
        }
        return cleaned
    }

    /// Generates an oriented UIKit thumbnail directly via `CGImageSourceCreateThumbnailAtIndex`
    /// without decoding the full-resolution bitmap into RAM.
    static func loadThumbnail(from url: URL, maxPixelDimension: CGFloat) async -> UIImage? {
        await Task.detached(priority: .utility) { () -> UIImage? in
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
                return nil
            }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: max(32, Int(maxPixelDimension.rounded(.up))),
            ]
            guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                return nil
            }
            return UIImage(cgImage: cgImage)
        }.value
    }

    // MARK: - Internal

    private static func copyAndInspectToStaging(
        sourceURL: URL,
        sanitizedFilename: String,
        removeSourceAfterCopy: Bool
    ) throws -> StagedComposerAttachment {
        let fm = FileManager.default
        let id = UUID()
        let slotDir = stagingRootDirectory.appendingPathComponent(id.uuidString.lowercased(), isDirectory: true)
        try fm.createDirectory(at: slotDir, withIntermediateDirectories: true)
        let destURL = slotDir.appendingPathComponent(sanitizedFilename, isDirectory: false)

        do {
            try fm.copyItem(at: sourceURL, to: destURL)
            if removeSourceAfterCopy {
                try? fm.removeItem(at: sourceURL)
            }
            let descriptor = try AttachmentIngestor.inspectFile(
                at: destURL,
                logicalPath: destURL.path,
                filename: sanitizedFilename
            )
            if descriptor.byteCount > maxAttachmentBytes {
                try? fm.removeItem(at: slotDir)
                throw ComposerStagingError.fileTooLarge(
                    filename: sanitizedFilename,
                    actualBytes: descriptor.byteCount,
                    maxBytes: maxAttachmentBytes
                )
            }
            return StagedComposerAttachment(id: id, tempFileURL: destURL, draftDescriptor: descriptor)
        } catch let err as ComposerStagingError {
            throw err
        } catch {
            try? fm.removeItem(at: slotDir)
            if removeSourceAfterCopy {
                try? fm.removeItem(at: sourceURL)
            }
            throw ComposerStagingError.unreadableFile(filename: sanitizedFilename, reason: error.localizedDescription)
        }
    }

    private static func prewarmMediaCacheIfApplicable(
        _ staged: StagedComposerAttachment,
        mediaCache: ContentAddressedMediaCache?
    ) async {
        guard let mediaCache, let sha = staged.draftDescriptor.sha256 else { return }
        switch staged.kind {
        case .image:
            let url = staged.tempFileURL
            _ = await Task.detached(priority: .utility) {
                await mediaCache.prewarmImage(fromFileAt: url, sha256: sha, profile: .standard)
            }.value
        case .pdf:
            if staged.byteCount <= Int64(AttachmentIngestor.maxNativeInlinePDFBytes) {
                let url = staged.tempFileURL
                await Task.detached(priority: .utility) {
                    if let pdfData = try? Data(contentsOf: url, options: [.mappedIfSafe]) {
                        await mediaCache.storeOriginalPDFBytes(pdfData, sha256: sha)
                    }
                }.value
            }
        default:
            break
        }
    }
}

// MARK: - Native Camera Picker Sheet

struct CameraPickerSheet: UIViewControllerRepresentable {
    let onImagePicked: (UIImage) -> Void
    @Environment(\.dismiss) private var dismiss

    static var isCameraAvailable: Bool {
        UIImagePickerController.isSourceTypeAvailable(.camera)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onImagePicked: onImagePicked, dismiss: dismiss)
    }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.cameraCaptureMode = .photo
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UINavigationControllerDelegate, UIImagePickerControllerDelegate {
        let onImagePicked: (UIImage) -> Void
        let dismiss: DismissAction

        init(onImagePicked: @escaping (UIImage) -> Void, dismiss: DismissAction) {
            self.onImagePicked = onImagePicked
            self.dismiss = dismiss
        }

        func imagePickerController(
            _ picker: UIImagePickerController,
            didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
        ) {
            if let image = (info[.editedImage] ?? info[.originalImage]) as? UIImage {
                onImagePicked(image)
            }
            dismiss()
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            dismiss()
        }
    }
}

// MARK: - Composer Staged Thumbnail View (Async ImageIO Downsampling)

struct ComposerStagedThumbnailView: View {
    let attachment: StagedComposerAttachment
    let onRemove: () -> Void

    @Environment(\.displayScale) private var displayScale
    @State private var thumbnail: UIImage?

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Group {
                if let thumbnail {
                    Image(uiImage: thumbnail)
                        .resizable()
                        .scaledToFill()
                } else {
                    ZStack {
                        ChatTheme.composerControlFill
                        ProgressView()
                            .controlSize(.mini)
                    }
                }
            }
            .frame(width: 52, height: 52)
            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .stroke(ChatTheme.toolCapsuleBorder, lineWidth: 0.5)
            )

            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 16))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, Color.black.opacity(0.68))
            }
            .buttonStyle(.plain)
            .offset(x: 4, y: -4)
            .accessibilityLabel("Remove attachment")
        }
        .padding(.top, 4)
        .padding(.trailing, 4)
        .task(id: attachment.id) {
            let scale = max(1.0, displayScale)
            thumbnail = await ComposerAttachmentStager.loadThumbnail(
                from: attachment.tempFileURL,
                maxPixelDimension: 52 * scale
            )
        }
    }
}
