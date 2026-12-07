import SwiftUI

/// T3 Code's text attachment dialog (ComposerAttachmentStrip's file dialog around files/AttachmentFilePreview.tsx):
/// a 896pt glass card, min(85% of the window, 832pt) tall, with a 40pt bar holding the "Draft › name  size"
/// breadcrumb and Copy contents / Save file / Remove from draft / Close icon buttons.
struct ChatFilePreview: View {
    let name: String
    let origin: String
    let localText: String?
    let load: (() async -> ComposerAttachment.Payload?)?
    let remove: (() -> Void)?
    let save: () -> Void
    let close: () -> Void
    var pasteboard: NSPasteboard = .general
    @State private var sentText: String?
    @State private var sentSize: Int?
    @State private var loading = true
    @State private var copied = false
    @FocusState private var closeFocused: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("ChatFilePreview.body")
        let palette = T3Palette(colorScheme, t3Themes)
        let text = localText ?? sentText
        let size = localText.map { $0.utf8.count } ?? sentSize
        GeometryReader { window in
            ZStack {
                T3ModalBackdrop(dismiss: close)
                VStack(spacing: 0) {
                    header(text: text, size: size, palette: palette)
                    Group {
                        if let text {
                            FileTextView(text: text, editable: false, wraps: true, identifier: "file-preview-contents")
                        } else if loading {
                            ProgressView("Loading attachment…")
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else {
                            Text("Attachment unavailable.")
                                .t3Font(size: 14)
                                .foregroundStyle(palette.mutedForeground)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .accessibilityIdentifier("file-preview-unavailable")
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .background(palette.canvas)
                .frame(width: min(896, max(0, window.size.width - 32)),
                       height: min(window.size.height * 0.85, 832))
                .modifier(T3DialogSurface())
                .accessibilityElement(children: .contain)
                .accessibilityLabel("File preview")
                .accessibilityIdentifier("attachment-file-preview")
            }
            .frame(width: window.size.width, height: window.size.height)
        }
        .ignoresSafeArea()
        .task {
            closeFocused = true
            let payload = await load?()
            guard !Task.isCancelled else { return }
            sentText = payload?.text
            sentSize = payload?.data.count
            loading = false
        }
    }

    /// FILE_SURFACE_SUBHEADER_CLASS: 40pt, bottom border, 12pt breadcrumb and 28pt ghost icon buttons.
    private func header(text: String?, size: Int?, palette: T3Palette) -> some View {
        let _ = DiagnosticActivity.shared.count("ChatFilePreview.header")
        return HStack(spacing: 8) {
            HStack(spacing: 0) {
                Text(verbatim: origin)
                    .foregroundStyle(palette.mutedForeground)
                    .padding(.horizontal, 2)
                    .fixedSize()
                Image(systemName: "chevron.right")
                    .t3Font(size: 10, weight: .medium)
                    .foregroundStyle(palette.mutedForeground.opacity(0.6))
                    .frame(width: 14, height: 14)
                    .padding(.horizontal, 4)
                    .accessibilityHidden(true)
                Text(verbatim: name)
                    .fontWeight(.medium)
                    .foregroundStyle(palette.foreground)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, 2)
                    .textSelection(.enabled)
                if let size, size > 0 {
                    Text(verbatim: Self.sizeLabel(size))
                        .foregroundStyle(palette.mutedForeground)
                        .padding(.leading, 8)
                        .fixedSize()
                }
            }
            .t3Font(size: 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            if text != nil {
                action(copied ? "Copied" : "Copy contents", symbol: copied ? "checkmark" : "doc.on.doc",
                       id: "copy-file-preview", palette: palette) {
                    guard let text else { return }
                    pasteboard.clearContents()
                    pasteboard.setString(text, forType: .string)
                    copied = true
                }
                .task(id: copied) {
                    guard copied else { return }
                    try? await Task.sleep(for: .seconds(1.2))
                    copied = false
                }
            }
            action("Save file", symbol: "arrow.down.to.line", id: "save-file-preview", palette: palette, perform: save)
                .disabled(text == nil)
            if let remove {
                action("Remove from draft", symbol: "trash", id: "remove-file-preview", palette: palette, perform: remove)
            }
            action("Close", symbol: "xmark", id: "close-file-preview", palette: palette, perform: close)
                .focusable()
                .focused($closeFocused)
                .focusVisibleRing()
        }
        .padding(.horizontal, 12)
        .frame(height: 40)
        .background(palette.canvas)
        .overlay(alignment: .bottom) { Rectangle().fill(palette.border.opacity(0.6)).frame(height: 1) }
    }

    private func action(_ label: String, symbol: String, id: String, palette: T3Palette,
                        perform: @escaping () -> Void) -> some View {
        let _ = DiagnosticActivity.shared.count("ChatFilePreview.action")
        return Button(action: perform) {
            Image(systemName: symbol).t3Font(size: 12, weight: .medium)
        }
        .buttonStyle(T3IconButtonStyle(size: 28, foreground: palette.mutedForeground))
        .help(Text(localized: label))
        .accessibilityLabel(Text(localized: label))
        .accessibilityIdentifier(id)
    }

    /// formatAttachmentSize: whole kilobytes rounded up (at least 1), or megabytes with one decimal.
    static func sizeLabel(_ bytes: Int) -> String {
        let kilobytes = max(1, Int((Double(bytes) / 1024).rounded(.up)))
        if kilobytes >= 1024 {
            return String(localized: "\(String(format: "%.1f", Double(bytes) / (1024 * 1024))) MB")
        }
        return String(localized: "\(kilobytes) KB")
    }
}

@MainActor
struct ChatFileSavePicker {
    typealias Completion = (Result<URL?, Error>) -> Void
    let present: (NSWindow, String, @escaping Completion) -> () -> Void

    static let native = Self { window, name, complete in
        let panel = NSSavePanel()
        panel.nameFieldStringValue = (name as NSString).lastPathComponent
        panel.beginSheetModal(for: window) { [weak panel] response in
            if response == .abort {
                complete(.failure(WorkspaceError("Could not open the save dialog.")))
            } else {
                complete(.success(response == .OK ? panel?.url : nil))
            }
        }
        return { panel.cancel(nil) }
    }
}

struct ChatFileSavePanel: NSViewRepresentable {
    struct Request: Identifiable {
        let id: UUID
        let name: String
        let load: () async -> ComposerAttachment.Payload?
        let isCurrent: () -> Bool
        let finish: (String?) -> Void
    }

    let request: Request?
    let picker: ChatFileSavePicker

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView {
        DiagnosticActivity.shared.count("ChatFileSavePanel.makeNSView")
        return NSView()
    }

    func updateNSView(_ view: NSView, context: Context) {
        DiagnosticActivity.shared.count("ChatFileSavePanel.updateNSView")
        context.coordinator.update(request, in: view, picker: picker)
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        DiagnosticActivity.shared.count("ChatFileSavePanel.dismantleNSView")
        coordinator.cancel()
    }

    @MainActor final class Coordinator {
        private var requestID: UUID?
        private var task: Task<Void, Never>?
        private var cancelPicker: (() -> Void)?

        func update(_ request: Request?, in view: NSView, picker: ChatFileSavePicker) {
            guard requestID != request?.id else { return }
            cancel()
            guard let request else { return }
            requestID = request.id
            task = Task { [weak self, weak view] in
                let payload = await request.load()
                guard let self, self.requestID == request.id, !Task.isCancelled, request.isCurrent() else { return }
                guard let payload, let window = view?.window else {
                    request.finish(String(localized: "The attachment is unavailable."))
                    return
                }
                self.cancelPicker = picker.present(window, request.name) { [weak self] result in
                    guard let self, self.requestID == request.id, request.isCurrent() else { return }
                    self.cancelPicker = nil
                    do {
                        if let url = try result.get() {
                            try payload.data.write(to: url, options: .atomic)
                        }
                    } catch {
                        request.finish(error.localizedDescription)
                        return
                    }
                    request.finish(nil)
                }
            }
        }

        func cancel() {
            requestID = nil
            task?.cancel()
            task = nil
            cancelPicker?()
            cancelPicker = nil
        }
    }
}
