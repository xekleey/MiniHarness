import Foundation
import Observation

/// In-memory unsent composer payload (text, staged attachments, and staged MCP resources)
/// scoped to a single conversation during the current app process lifetime.
struct ComposerDraft: Equatable, Sendable {
    var text: String = ""
    var attachments: [StagedComposerAttachment] = []
    var mcpResources: [StagedMCPResource] = []

    var isEmpty: Bool {
        text.isEmpty && attachments.isEmpty && mcpResources.isEmpty
    }
}

/// Observable per-conversation container held inside a non-`@Observable` `ComposerDraftStore`
/// so typing at 120 Hz only invalidates `ChatComposerBar` — never the parent list, workspace view,
/// or UIKit transcript.
@MainActor
@Observable
final class ComposerDraftBox {
    var draft: ComposerDraft = ComposerDraft()
    var isSubmitting: Bool = false
}

/// Non-`@Observable`, strictly in-memory cache of unsent composer drafts keyed by conversation ID.
///
/// Mirrors `LiveStreamChannel` ownership on `WorkspaceStore` and `PureChatViewModel`:
/// - Survives navigation pops and session switches during the current app run.
/// - Never writes drafts to disk (dropped cleanly on app exit).
/// - Owns temp-file cleanup for staged attachments strictly when a conversation is deleted or discarded.
@MainActor
final class ComposerDraftStore<Key: Hashable> {
    private var boxes: [Key: ComposerDraftBox] = [:]

    var count: Int {
        boxes.count
    }

    func box(for key: Key) -> ComposerDraftBox {
        if let existing = boxes[key] {
            return existing
        }
        let created = ComposerDraftBox()
        boxes[key] = created
        return created
    }

    func draft(for key: Key) -> ComposerDraft {
        boxes[key]?.draft ?? ComposerDraft()
    }

    /// Drops an empty box after popping a conversation so opened-then-abandoned screens keep zero footprint.
    /// Keeps the box alive while a submission is in-flight so a rejected send can still restore its draft.
    func removeIfEmpty(for key: Key) {
        guard let box = boxes[key], !box.isSubmitting, box.draft.isEmpty else {
            return
        }
        boxes.removeValue(forKey: key)
    }

    /// Discards the draft for a deleted or abandoned conversation and removes its staged temp files.
    func remove(for key: Key) {
        guard let removed = boxes.removeValue(forKey: key) else { return }
        let attachments = removed.draft.attachments
        removed.draft = ComposerDraft()
        if !attachments.isEmpty {
            Task.detached(priority: .utility) {
                ComposerAttachmentStager.cleanupAll(attachments)
            }
        }
    }
}
