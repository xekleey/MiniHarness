import MiniAgentCore
import SwiftUI

/// Identifiable payload launching the shared native iOS Message Edit Sheet
/// for both Pure Chat and Agent Workspace user messages.
struct EditableMessageDraft: Identifiable, Equatable, Sendable {
    let id: UUID
    let text: String
    let attachments: [AttachmentDescriptor]
}

/// Shared native iOS sheet for non-destructively editing a user message.
/// Saving creates a sibling branch under the same parent and triggers a new assistant turn.
struct MessageEditSheet: View {
    let draft: EditableMessageDraft
    let allowsAttachments: Bool
    let onSubmit: (UUID, String, [AttachmentDescriptor]) async -> Bool

    @Environment(\.dismiss) private var dismiss
    @FocusState private var isEditorFocused: Bool
    @State private var editedText: String
    @State private var attachments: [AttachmentDescriptor]
    @State private var isSubmitting = false

    init(
        draft: EditableMessageDraft,
        allowsAttachments: Bool,
        onSubmit: @escaping (UUID, String, [AttachmentDescriptor]) async -> Bool
    ) {
        self.draft = draft
        self.allowsAttachments = allowsAttachments
        self.onSubmit = onSubmit
        self._editedText = State(initialValue: draft.text)
        self._attachments = State(initialValue: draft.attachments)
    }

    private var canSubmit: Bool {
        !isSubmitting && (!editedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (allowsAttachments && !attachments.isEmpty))
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                if allowsAttachments && !attachments.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(attachments, id: \.path) { att in
                                HStack(spacing: 5) {
                                    Image(systemName: att.kind == .image ? "photo" : "paperclip")
                                        .font(.caption2)
                                    Text(att.filename)
                                        .font(.caption.monospaced())
                                        .lineLimit(1)
                                    Button {
                                        attachments.removeAll { $0.path == att.path }
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(ChatTheme.composerControlFill, in: Capsule())
                            }
                        }
                        .padding(.horizontal, 16)
                    }
                    .padding(.top, 4)
                }

                TextEditor(text: $editedText)
                    .font(.body)
                    .scrollContentBackground(.hidden)
                    .focused($isEditorFocused)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(
                        ChatTheme.toolCapsuleFill,
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(ChatTheme.toolCapsuleBorder, lineWidth: 0.5)
                    )
                    .padding(.horizontal, 16)

                HStack(spacing: 6) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.caption2)
                    Text("Editing creates a new branch and preserves the original conversation.")
                        .font(.caption)
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 18)
                .padding(.bottom, 12)
            }
            .padding(.top, 8)
            .background(ChatTheme.background.ignoresSafeArea())
            .navigationTitle("Edit Message")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                    .disabled(isSubmitting)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save & Send") {
                        submit()
                    }
                    .fontWeight(.semibold)
                    .disabled(!canSubmit)
                }
            }
            .onAppear {
                isEditorFocused = true
            }
        }
    }

    private func submit() {
        let trimmed = editedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (!trimmed.isEmpty || (allowsAttachments && !attachments.isEmpty)), !isSubmitting else { return }
        isSubmitting = true
        Task {
            let accepted = await onSubmit(draft.id, trimmed, attachments)
            isSubmitting = false
            if accepted {
                dismiss()
            }
        }
    }
}
