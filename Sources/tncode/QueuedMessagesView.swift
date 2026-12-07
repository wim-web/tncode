import SwiftUI

/// Queued follow-ups at the end of the transcript, as T3 Code's QueuedRunsControl draws them: right-aligned
/// dashed bubbles with their actions underneath. A long queue shows its first two and a "Show all" toggle.
struct QueuedMessagesView: View {
    @ObservedObject var model: WorkspaceModel
    let threadID: UUID
    let focusComposer: () -> Void
    let previewFocus: FocusState<ChatAttachment.Opener?>.Binding
    let openPreview: (ChatAttachment.Opener) -> Void
    let openFilePreview: (ChatAttachment.Opener) -> Void
    @State private var expanded = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    /// QUEUE_VISIBLE_ROWS: a longer queue shows one fewer and the toggle.
    static let visibleRows = 3

    private var palette: T3Palette { T3Palette(colorScheme, t3Themes) }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("QueuedMessagesView.body")
        let items = model.queuedMessages
        let collapsible = items.count > Self.visibleRows
        let visible = Array(items.prefix(collapsible && !expanded ? Self.visibleRows - 1 : items.count))
        if !items.isEmpty {
            VStack(alignment: .trailing, spacing: 8) {
                VStack(alignment: .trailing, spacing: 12) {
                    ForEach(Array(visible.enumerated()), id: \.element.id) { position, item in
                        row(item, position: position, total: items.count)
                    }
                }
                if collapsible { toggle(count: items.count) }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.bottom, 16)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(items.count == 1 ? Text("1 queued message") : Text("\(items.count) queued messages"))
            .accessibilityIdentifier("queued-messages")
            .onChange(of: collapsible) { _, collapsible in
                if !collapsible { expanded = false }
            }
            .onChange(of: model.editingQueuedMessageID) { _, id in
                // Editing a row the collapsed list hides shows the whole queue, as T3 Code does.
                if let id, !visible.contains(where: { $0.id == id }) { expanded = true }
            }
        }
    }

    private func row(_ item: QueuedMessage, position: Int, total: Int) -> some View {
        let _ = DiagnosticActivity.shared.count("QueuedMessagesView.row")
        let editing = model.editingQueuedMessageID == item.id
        return VStack(alignment: .trailing, spacing: 4) {
            FractionWidthLayout(fraction: 0.8) { bubble(item, editing: editing) }
            actions(item, editing: editing)
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Queued message \(position + 1) of \(total), not sent"))
        .accessibilityAddTraits(editing ? .isSelected : [])
    }

    private func bubble(_ item: QueuedMessage, editing: Bool) -> some View {
        let _ = DiagnosticActivity.shared.count("QueuedMessagesView.bubble")
        let attachments = item.attachments ?? []
        return VStack(alignment: .leading, spacing: 8) {
            if !attachments.isEmpty {
                let thumbnails = thumbnailRow(attachments, message: item.id)
                if item.text.isEmpty {
                    thumbnails.accessibilityIdentifier("queued-message-\(item.id)")
                } else {
                    thumbnails
                }
            }
            if !item.text.isEmpty {
                // In full, like a sent turn: a queued message is read before it is sent.
                Text(TranscriptText.rendered(item.text, role: .user))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("queued-message-\(item.id)")
            }
        }
        .t3Font(size: 14)
        .lineSpacing(3)
        .foregroundStyle(editing ? palette.foreground : palette.mutedForeground)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .overlay {
            RoundedRectangle(cornerRadius: 16)
                .strokeBorder(editing ? palette.primary.opacity(0.6) : palette.mutedForeground.opacity(0.4),
                              style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                .allowsHitTesting(false)
        }
    }

    private func thumbnailRow(_ attachments: [ComposerAttachment], message: UUID) -> some View {
        let _ = DiagnosticActivity.shared.count("QueuedMessagesView.thumbnailRow")
        return HStack(spacing: 4) {
            ForEach(attachments) { attachment in
                thumbnail(attachment, message: message)
            }
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func thumbnail(_ attachment: ComposerAttachment, message: UUID) -> some View {
        let _ = DiagnosticActivity.shared.count("QueuedMessagesView.thumbnail")
        let shape = RoundedRectangle(cornerRadius: 6)
        if let payload = attachment.payload {
            let isImage = payload.isImage
            ChatAttachmentPreviewButton(opener: .init(owner: .queued(thread: threadID, message: message),
                                                      attachmentID: attachment.id),
                                        name: attachment.name,
                                        identifier: "preview-queued-attachment-\(message)-\(attachment.id)",
                                        focus: previewFocus, open: isImage ? openPreview : openFilePreview) {
                Group {
                    if isImage, let raster = attachment.preview(maximumSize: 64) {
                        Image(nsImage: raster).resizable().scaledToFill()
                    } else {
                        LucideIcon(isImage ? .image : .fileText, size: 14)
                            .foregroundStyle(palette.secondaryLabel)
                    }
                }
                .frame(width: 32, height: 32)
                .background(palette.canvas)
                .clipShape(shape)
                .overlay { shape.strokeBorder(palette.border.opacity(0.7)).allowsHitTesting(false) }
                .contentShape(shape)
            }
            .buttonStyle(.plain)
        } else {
            // No bytes to show, like T3 Code's thumbnail without a preview URL.
            palette.muted.opacity(0.6)
                .frame(width: 32, height: 32)
                .clipShape(shape)
                .overlay { shape.strokeBorder(palette.border.opacity(0.7)) }
                .accessibilityElement()
                .accessibilityLabel(Text(verbatim: attachment.name))
        }
    }

    @ViewBuilder
    private func actions(_ item: QueuedMessage, editing: Bool) -> some View {
        let _ = DiagnosticActivity.shared.count("QueuedMessagesView.actions")
        HStack(spacing: 2) {
            if editing {
                Text("Editing in the composer")
                    .foregroundStyle(palette.foreground)
                    .padding(.horizontal, 4)
                Button("Cancel", action: model.cancelQueuedMessageEdit)
                    .buttonStyle(T3ChipButtonStyle(height: 24, horizontalPadding: 7, foreground: palette.foreground))
                    .fontWeight(.medium)
                    .accessibilityLabel("Cancel editing queued message")
                    .accessibilityIdentifier("queue-cancel-editing-\(item.id)")
            } else {
                if model.canStartQueuedMessage || model.canSteer || model.canSkipCompaction {
                    let sendLabel = sendLabel
                    Button {
                        model.sendQueuedMessageNow(item.id)
                    } label: {
                        HStack(spacing: 6) {
                            LucideIcon(.arrowUp, size: 14)
                            Text("Send now")
                        }
                    }
                    .buttonStyle(T3ChipButtonStyle(height: 24, horizontalPadding: 7))
                    .fontWeight(.medium)
                    .help(Text(localized: sendLabel))
                    .accessibilityHint(Text(localized: sendLabel))
                    .accessibilityIdentifier("queue-send-now-\(item.id)")
                }
                Button {
                    model.editQueuedMessage(item.id)
                    focusComposer()
                } label: {
                    LucideIcon(.pencil, size: 14)
                }
                .buttonStyle(T3IconButtonStyle(size: 24))
                .disabled(!model.canStartEditingQueuedMessage)
                .help(model.pendingAgentQuestion != nil ? Text("Answer the question to edit queued messages")
                                                        : Text("Edit in the composer"))
                .accessibilityLabel("Edit queued message")
                .accessibilityIdentifier("queue-edit-\(item.id)")
                Button {
                    model.removeQueuedMessage(item.id)
                } label: {
                    LucideIcon(.x, size: 14)
                }
                .buttonStyle(T3IconButtonStyle(size: 24))
                .disabled(!model.canEditQueue)
                .help("Remove from queue")
                .accessibilityLabel("Remove queued message")
                .accessibilityIdentifier("queue-remove-\(item.id)")
            }
        }
        .t3Font(size: 12)
        .foregroundStyle(palette.mutedForeground)
        .padding(.trailing, 4)
    }

    private var sendLabel: String {
        if model.canStartQueuedMessage { return "Start a turn with this message" }
        if model.canSkipCompaction { return "Skip compaction and send this message" }
        return "Send into the current turn"
    }

    private func toggle(count: Int) -> some View {
        let _ = DiagnosticActivity.shared.count("QueuedMessagesView.toggle")
        return Button {
            expanded.toggle()
        } label: {
            HStack(spacing: 2) {
                expanded ? Text("Show fewer") : Text("Show all \(count) queued")
                LucideIcon(.chevronDown, size: 14)
                    .rotationEffect(.degrees(expanded ? 180 : 0))
                    .animation(.easeOut(duration: 0.15), value: expanded)
            }
        }
        .buttonStyle(T3TextLinkStyle(color: palette.mutedForeground, underline: true))
        .t3Font(size: 12, weight: .medium)
        .padding(.trailing, 4)
        .accessibilityValue(expanded ? Text("Expanded") : Text("Collapsed"))
        .accessibilityIdentifier("toggle-queued-messages")
    }
}

/// Offers its one child `fraction` of the width it gets and puts it at the trailing edge (CSS `max-w-[80%]`).
private struct FractionWidthLayout: Layout {
    let fraction: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        DiagnosticActivity.shared.count("FractionWidthLayout.sizeThatFits")
        guard let child = subviews.first else { return .zero }
        let size = child.sizeThatFits(ProposedViewSize(width: proposal.width.map { $0 * fraction }, height: nil))
        return CGSize(width: proposal.width ?? size.width, height: size.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        DiagnosticActivity.shared.count("FractionWidthLayout.placeSubviews")
        guard let child = subviews.first else { return }
        let size = child.sizeThatFits(ProposedViewSize(width: bounds.width * fraction, height: nil))
        child.place(at: CGPoint(x: bounds.maxX, y: bounds.minY), anchor: .topTrailing,
                    proposal: ProposedViewSize(width: size.width, height: size.height))
    }
}
