import SwiftUI
import UniformTypeIdentifiers

extension View {
    func composerCardChrome(_ palette: T3Palette, targetingDrop: Bool = false) -> some View {
        let shape = RoundedRectangle(cornerRadius: 16)
        return self
            .background {
                shape.fill(palette.composerFill)
                    .background(.ultraThinMaterial, in: shape)
                    .shadow(color: .black.opacity(palette.isDark ? 0 : 0.05), radius: 1, y: 1)
            }
            .overlay {
                shape.strokeBorder(targetingDrop ? palette.primary : palette.composerBorder)
                    .allowsHitTesting(false)
            }
    }
}

struct ComposerAttachmentsView<Prompt: View, Controls: View>: View {
    @ObservedObject var model: WorkspaceModel
    let target: ComposerAttachmentTarget
    @State private var choosingFiles = false
    @State private var picker: FilePicker?
    let previewFocus: FocusState<ChatAttachment.Opener?>.Binding
    let openPreview: (ChatAttachment.Opener) -> Void
    let openFilePreview: (ChatAttachment.Opener) -> Void
    @ViewBuilder let prompt: () -> Prompt
    @ViewBuilder let controls: () -> Controls
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    private struct FilePicker {
        let target: ComposerAttachmentTarget
        let threadRevision: Int
        let replacementID: UUID?
    }

    private var isSideChat: Bool {
        if case .sideChat = target.destination { return true }
        return false
    }

    private var canReceive: Bool { model.canReceiveAttachments(in: target) }
    private var palette: T3Palette { T3Palette(colorScheme, t3Themes) }

    var body: some View {
        // 13 + 53.5 editor + 4 + 32 footer + 9 = the measured 111.5pt empty card.
        VStack(alignment: .leading, spacing: 4) {
            VStack(alignment: .leading, spacing: 6) {
                // A message waiting on its worktree shows its files with it in the transcript.
                let files = model.attachments(in: target)
                if !files.isEmpty && (isSideChat || model.conversation?.worktreeLaunch == nil) {
                    attachments(files)
                }
                if let error = model.attachmentSendError(in: target) {
                    Text(error)
                        .t3Font(.callout)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier(isSideChat ? "side-chat-attachment-send-error" : "attachment-send-error")
                }
                prompt()
            }
            .padding(.horizontal, WorkspaceLayout.editorInset)
            .padding(.top, WorkspaceLayout.editorInset)

            HStack(spacing: 8) {
                Button {
                    chooseFiles(replacing: nil)
                } label: {
                    Label("Attach Files", systemImage: "paperclip")
                        .labelStyle(.iconOnly)
                        .offset(y: 1)
                }
                .buttonStyle(T3IconButtonStyle())
                .help("Attach files")
                .accessibilityIdentifier(isSideChat ? "attach-side-files" : "attach-files")
                .disabled(!canReceive)
                .padding(.trailing, 8)
                Spacer(minLength: 0)
                controls()
            }
            .t3Font(size: 14)
            .frame(minHeight: 32)
            .padding(.horizontal, 9)
            .padding(.bottom, 9)
        }
        .fileImporter(isPresented: $choosingFiles, allowedContentTypes: [.item],
                      allowsMultipleSelection: picker?.replacementID == nil) { result in
            guard let picker, picker.target == target, model.canReceiveAttachments(in: picker.target),
                  picker.threadRevision == model.threadSelectionRevision else { return }
            self.picker = nil
            switch result {
            case .success(let urls):
                model.attach(urls.map(ComposerAttachmentInput.file), to: picker.target, replacing: picker.replacementID)
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled {
                    model.reportAttachmentError(error.localizedDescription, in: picker.target)
                }
            }
        }
        .fileDialogDefaultDirectory(model.workingDirectory.map { URL(fileURLWithPath: $0, isDirectory: true) })
        .onChange(of: target) { _, _ in closePicker() }
        .onChange(of: model.threadSelectionRevision) { _, _ in closePicker() }
        .onDisappear { closePicker() }
        .onPasteCommand(of: ComposerAttachmentInput.contentTypes) { providers in
            model.pasteAttachments(providers, to: target)
        }
    }

    /// T3 Code's media row (64pt tiles that wrap) above its file list, each block 12pt above the next.
    private func attachments(_ attachments: [ComposerAttachment]) -> some View {
        let images = attachments.filter { $0.payload?.isImage == true }
        let files = attachments.filter { $0.payload?.isImage != true }
        return VStack(alignment: .leading, spacing: 12) {
            if !images.isEmpty {
                WrappingRow(spacing: 8) {
                    ForEach(images) { imageTile($0) }
                }
            }
            if !files.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(files) { fileRow($0) }
                }
            }
        }
        .padding(.bottom, 6)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("composer-attachments")
    }

    private func chooseFiles(replacing id: UUID?) {
        picker = FilePicker(target: target, threadRevision: model.threadSelectionRevision, replacementID: id)
        choosingFiles = true
    }

    private func closePicker() {
        picker = nil
        choosingFiles = false
    }

    private func imageTile(_ attachment: ComposerAttachment) -> some View {
        let owner = target
        let shape = RoundedRectangle(cornerRadius: 8)
        return ZStack(alignment: .topTrailing) {
            ChatAttachmentPreviewButton(opener: .init(owner: .composer(owner), attachmentID: attachment.id),
                                        name: attachment.name, identifier: "preview-attachment-\(attachment.id)",
                                        focus: previewFocus, open: openPreview) {
                Group {
                    if let image = attachment.preview(maximumSize: 128) {
                        Image(nsImage: image).resizable().scaledToFill()
                    } else {
                        LucideIcon(.image, size: 16).foregroundStyle(palette.secondaryLabel)
                    }
                }
                .frame(width: 64, height: 64)
                .contentShape(shape)
            }
            .buttonStyle(.plain)
            Button {
                model.removeAttachment(attachment.id, in: owner)
            } label: {
                LucideIcon(.x, size: 14)
            }
            .buttonStyle(MediaCloseButtonStyle())
            .disabled(!canReceive)
            .padding(4)
            .accessibilityLabel("Remove \(attachment.name)")
            .accessibilityIdentifier(removeID(attachment))
        }
        .frame(width: 64, height: 64)
        .background(palette.canvas)
        .clipShape(shape)
        .overlay { shape.strokeBorder(palette.border.opacity(0.8)).allowsHitTesting(false) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("composer-attachment-\(attachment.id)")
    }

    private func fileRow(_ attachment: ComposerAttachment) -> some View {
        let owner = target
        return HStack(spacing: 8) {
            LucideIcon(attachment.payload?.text != nil ? .fileText : .file, size: 16)
                .foregroundStyle(palette.mutedForeground)
            if let payload = attachment.payload {
                ChatAttachmentPreviewButton(opener: .init(owner: .composer(owner), attachmentID: attachment.id),
                                            name: attachment.name, identifier: "preview-attachment-\(attachment.id)",
                                            focus: previewFocus, open: openFilePreview) {
                    Text(verbatim: attachment.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(T3TextLinkStyle(color: palette.foreground, underline: true))
                Text(verbatim: Self.sizeLabel(payload.data.count))
                    .t3Font(size: 12)
                    .foregroundStyle(palette.secondaryLabel)
                    .fixedSize()
            } else {
                // The bytes are gone (a draft restored without its file): choose the file again or remove it.
                Text(verbatim: attachment.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Attach again") { chooseFiles(replacing: attachment.id) }
                    .buttonStyle(T3TextLinkStyle(color: palette.secondaryLabel, underline: true))
                    .t3Font(size: 12)
                    .fixedSize()
                    .disabled(!canReceive)
                    .accessibilityLabel("Attach \(attachment.name) again")
                    .accessibilityIdentifier("reattach-attachment-\(attachment.id)")
            }
            Button {
                model.removeAttachment(attachment.id, in: owner)
            } label: {
                LucideIcon(.x, size: 14)
            }
            .buttonStyle(T3IconButtonStyle(size: 24, foreground: palette.mutedForeground))
            .disabled(!canReceive)
            .accessibilityLabel("Remove \(attachment.name)")
            .accessibilityIdentifier(removeID(attachment))
        }
        .t3Font(size: 14)
        .foregroundStyle(palette.foreground)
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("composer-attachment-\(attachment.id)")
    }

    private func removeID(_ attachment: ComposerAttachment) -> String {
        isSideChat ? "remove-side-file-\(attachment.id)" : "remove-attachment-\(attachment.id)"
    }

    /// formatAttachmentSize: whole KB (at least 1), or MB with one decimal from 1024 KB.
    static func sizeLabel(_ bytes: Int) -> String {
        let kilobytes = max(1, Int((Double(bytes) / 1024).rounded(.up)))
        if kilobytes >= 1024 { return String(format: "%.1f MB", Double(bytes) / (1024 * 1024)) }
        return "\(kilobytes) KB"
    }
}

/// T3 Code's `media-close` button: 24pt, radius 8, 65% black (80% on hover) with a white glyph and a faint ring.
private struct MediaCloseButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        Chrome(configuration: configuration, isEnabled: isEnabled)
    }

    private struct Chrome: View {
        let configuration: ButtonStyleConfiguration
        let isEnabled: Bool
        @State private var hovering = false

        var body: some View {
            configuration.label
                .foregroundStyle(.white)
                .frame(width: 24, height: 24)
                .background(.black.opacity(hovering || configuration.isPressed ? 0.8 : 0.65),
                            in: RoundedRectangle(cornerRadius: 8))
                .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.white.opacity(0.2)) }
                .shadow(color: .black.opacity(0.05), radius: 1, y: 1)
                .contentShape(RoundedRectangle(cornerRadius: 8))
                .scaleEffect(configuration.isPressed ? 0.97 : 1)
                .opacity(isEnabled ? 1 : 0.64)
                .onHover { hovering = $0 && isEnabled }
        }
    }
}

/// Left-to-right row that wraps onto new lines (CSS `flex flex-wrap`).
private struct WrappingRow: Layout {
    let spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = rows(for: subviews, width: proposal.width ?? .infinity)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(0, rows.count - 1))
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in rows(for: subviews, width: bounds.width) {
            var x = bounds.minX
            for index in row.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }

    private func rows(for subviews: Subviews, width: CGFloat) -> [(indices: [Int], width: CGFloat, height: CGFloat)] {
        var rows: [(indices: [Int], width: CGFloat, height: CGFloat)] = []
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            if let last = rows.last, last.width + spacing + size.width <= width {
                rows[rows.count - 1] = (last.indices + [index], last.width + spacing + size.width, max(last.height, size.height))
            } else {
                rows.append(([index], size.width, size.height))
            }
        }
        return rows
    }
}
