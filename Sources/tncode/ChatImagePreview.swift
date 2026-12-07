import Carbon
import SwiftUI
import UniformTypeIdentifiers

enum ChatAttachment {
    enum Owner: Hashable {
        case composer(ComposerAttachmentTarget)
        case queued(thread: UUID, message: UUID)
        case sent(thread: UUID, message: String)

        var threadID: UUID {
            switch self {
            case .composer(let target): target.threadID
            case .queued(let thread, _), .sent(let thread, _): thread
            }
        }
    }

    struct Opener: Hashable {
        let owner: Owner
        let attachmentID: UUID
    }
}

struct ChatImagePreview {
    let opener: ChatAttachment.Opener
    var selectedID: UUID

    init(_ opener: ChatAttachment.Opener) {
        self.opener = opener
        selectedID = opener.attachmentID
    }

    func index(in images: [ImageItem]) -> Int? {
        guard images.contains(where: { $0.id == opener.attachmentID }) else { return nil }
        return images.firstIndex { $0.id == selectedID }
    }

    struct ImageItem: Identifiable {
        let id: UUID
        let name: String
        let payload: ComposerAttachment.Payload?

        init?(_ attachment: ComposerAttachment) {
            guard let payload = attachment.payload, payload.isImage else { return nil }
            self.init(id: attachment.id, name: attachment.name, payload: payload)
        }

        init?(_ attachment: SentAttachment) {
            guard attachment.hasImage == true else { return nil }
            self.init(id: attachment.id, name: attachment.name, payload: nil)
        }

        private init(id: UUID, name: String, payload: ComposerAttachment.Payload?) {
            self.id = id
            self.name = name
            self.payload = payload
        }
    }
}

struct ChatAttachmentPreviewButton<Label: View>: View {
    let opener: ChatAttachment.Opener
    let name: String
    let identifier: String
    let focus: FocusState<ChatAttachment.Opener?>.Binding
    let open: (ChatAttachment.Opener) -> Void
    @ViewBuilder let label: () -> Label

    var body: some View {
        let _ = DiagnosticActivity.shared.count("ChatAttachmentPreviewButton.body")
        Button { open(opener) } label: { label() }
            .focusable()
            .focused(focus, equals: opener)
            .focusVisibleRing()
            .help("Preview \(name)")
            .accessibilityLabel("Preview \(name)")
            .accessibilityIdentifier(identifier)
    }
}

struct SentImageThumbnail: View {
    let name: String
    let load: () async -> ComposerAttachment.Payload?
    @State private var raster: NSImage?

    var body: some View {
        let _ = DiagnosticActivity.shared.count("SentImageThumbnail.body")
        HStack(spacing: 6) {
            Group {
                if let raster {
                    Image(nsImage: raster).resizable().scaledToFit()
                } else {
                    Image(systemName: "photo")
                }
            }
            .frame(width: 34, height: 34)
            Text(name).lineLimit(1)
        }
        .task {
            guard let payload = await load(), !Task.isCancelled else { return }
            raster = ComposerAttachment.preview(payload, maximumSize: 96)
        }
    }
}

/// T3 Code's ExpandedImageDialog: the image over black 75% with no card, a close button at the top right,
/// previous/next on the edges and the name under the image.
struct ChatImagePreviewDialog: View {
    let items: [ChatImagePreview.ImageItem]
    let index: Int
    let close: () -> Void
    let navigate: (Int) -> Void
    let load: (ChatImagePreview.ImageItem) async -> ComposerAttachment.Payload?
    let pasteboard: NSPasteboard
    @FocusState private var closeFocused: Bool

    var body: some View {
        let _ = DiagnosticActivity.shared.count("ChatImagePreviewDialog.body")
        GeometryReader { window in
            let size = window.size
            // The popup takes 92% of the window; the image fits 96pt narrower and under 86% (or 160pt less) high.
            let popup = CGSize(width: size.width * 0.92, height: size.height * 0.92)
            let bounds = CGSize(width: max(1, popup.width - (size.width >= 640 ? 96 : 0)),
                                height: max(1, min(size.height * 0.86, size.height - 160)))
            let item = items[index]
            ZStack {
                Color.black.opacity(0.75)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: close)
                    .accessibilityHidden(true)
                ZStack {
                    ChatImagePreviewContent(item: item, bounds: bounds, pasteboard: pasteboard, load: load, close: close,
                                            navigate: items.count > 1 ? navigate : nil) {
                        Text(verbatim: items.count == 1 ? item.name : "\(item.name) (\(index + 1)/\(items.count))")
                            .t3Font(size: 12)
                            .foregroundStyle(.white.opacity(0.8))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: bounds.width)
                            .accessibilityIdentifier("image-preview-caption")
                    }
                    .id(item.id)
                    if items.count > 1 {
                        HStack {
                            navigationButton(-1, symbol: "chevron.left", label: "Previous media", id: "previous-image-preview")
                            Spacer(minLength: 0)
                            navigationButton(1, symbol: "chevron.right", label: "Next media", id: "next-image-preview")
                        }
                    }
                    Button(action: close) {
                        Image(systemName: "xmark")
                            .t3Font(size: 13, weight: .medium)
                            .frame(width: 16, height: 16)
                    }
                    .buttonStyle(MediaCloseStyle())
                    .focusable()
                    .focused($closeFocused)
                    .focusVisibleRing()
                    .accessibilityLabel("Close image preview")
                    .accessibilityIdentifier("close-image-preview")
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                }
                .frame(width: popup.width, height: popup.height)
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Expanded image preview")
                .accessibilityIdentifier("attachment-image-preview")
            }
            .frame(width: size.width, height: size.height)
        }
        .ignoresSafeArea()
        .task { closeFocused = true }
    }

    private func navigationButton(_ step: Int, symbol: String, label: LocalizedStringKey, id: String) -> some View {
        let _ = DiagnosticActivity.shared.count("ChatImagePreviewDialog.navigationButton")
        return Button { navigate(step) } label: {
            Image(systemName: symbol)
                .t3Font(size: 16, weight: .medium)
                .frame(width: 20, height: 20)
        }
        .buttonStyle(MediaNavigationStyle())
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
    }
}

/// ui/button.tsx `variant="media-close"`: 32pt, black 65% (80% on hover), white 20% ring, radius 8.
private struct MediaCloseStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        let _ = DiagnosticActivity.shared.count("MediaCloseStyle.makeBody")
        Chrome(configuration: configuration)
    }

    private struct Chrome: View {
        let configuration: ButtonStyleConfiguration
        @State private var hovering = false

        var body: some View {
            let _ = DiagnosticActivity.shared.count("Chrome.body")
            configuration.label
                .foregroundStyle(.white)
                .frame(width: 32, height: 32)
                .background(Color.black.opacity(hovering || configuration.isPressed ? 0.8 : 0.65),
                            in: RoundedRectangle(cornerRadius: 8))
                .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.white.opacity(0.2)) }
                .shadow(color: .black.opacity(0.1), radius: 1, y: 1)
                .contentShape(RoundedRectangle(cornerRadius: 8))
                .scaleEffect(configuration.isPressed ? 0.97 : 1)
                .onHover { hovering = $0 }
        }
    }
}

/// `variant="media-navigation"`: a transparent 32pt button, white 90% glyph, white 10% fill on hover.
private struct MediaNavigationStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        let _ = DiagnosticActivity.shared.count("MediaNavigationStyle.makeBody")
        Chrome(configuration: configuration)
    }

    private struct Chrome: View {
        let configuration: ButtonStyleConfiguration
        @State private var hovering = false

        var body: some View {
            let _ = DiagnosticActivity.shared.count("Chrome.body")
            configuration.label
                .foregroundStyle(.white.opacity(hovering ? 1 : 0.9))
                .frame(width: 32, height: 32)
                .background(hovering || configuration.isPressed ? Color.white.opacity(0.1) : .clear,
                            in: RoundedRectangle(cornerRadius: 8))
                .contentShape(RoundedRectangle(cornerRadius: 8))
                .scaleEffect(configuration.isPressed ? 0.97 : 1)
                .onHover { hovering = $0 }
        }
    }
}

private struct ChatImagePreviewContent<Caption: View>: View {
    let item: ChatImagePreview.ImageItem
    /// Largest box the image may take; it fits inside without enlarging and grows with zoom up to this.
    let bounds: CGSize
    let pasteboard: NSPasteboard
    let load: (ChatImagePreview.ImageItem) async -> ComposerAttachment.Payload?
    let close: () -> Void
    let navigate: ((Int) -> Void)?
    @ViewBuilder let caption: () -> Caption
    @State private var image: ImageState = .loading
    @State private var actionError: String?
    @State private var zoom: CGFloat = 1
    @State private var pan: CGSize = .zero
    @GestureState private var drag: CGSize = .zero
    @GestureState private var magnification: CGFloat = 1
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    private enum ImageState {
        case loading
        case unavailable
        case loaded(ComposerAttachment.Payload, NSImage?)

        var raster: NSImage? {
            if case .loaded(_, let raster) = self { return raster }
            return nil
        }
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("ChatImagePreviewContent.body")
        let palette = T3Palette(colorScheme, t3Themes)
        VStack(spacing: 8) {
            Group {
                if case .loaded(let payload, let raster?) = image {
                    let scale = clampedZoom(zoom * magnification)
                    let layout = layout(raster.size, scale: scale)
                    Image(nsImage: raster)
                        .resizable()
                        .frame(width: layout.base.width, height: layout.base.height)
                        .scaleEffect(scale)
                        .offset(boundedPan(pan + drag, layout: layout, scale: scale))
                        .frame(width: layout.box.width, height: layout.box.height)
                        .background(palette.canvas)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(palette.border.opacity(0.7)) }
                        .shadow(color: .black.opacity(0.25), radius: 25, y: 25)
                        .contentShape(Rectangle())
                        .onTapGesture { updateZoom(zoom > 1 ? 1 : 2, raster: raster) }
                        .gesture(DragGesture().updating($drag) { gesture, state, _ in state = gesture.translation }
                            .onEnded { pan = boundedPan(pan + $0.translation, layout: layout, scale: zoom) })
                        .gesture(MagnifyGesture().updating($magnification) { gesture, state, _ in
                            state = gesture.magnification
                        }.onEnded { updateZoom(zoom * $0.magnification, raster: raster) })
                        .focusable()
                        .focusVisibleRing()
                        .onKeyPress(keys: [.return, .space]) { _ in
                            updateZoom(zoom > 1 ? 1 : 2, raster: raster)
                            return .handled
                        }
                        .accessibilityLabel(item.name)
                        .accessibilityIdentifier("expanded-attachment-\(item.id)")
                        .accessibilityAction(named: "Toggle Zoom") { updateZoom(zoom > 1 ? 1 : 2, raster: raster) }
                        .accessibilityAction(named: "Copy Image") { copy(payload) }
                } else if case .loading = image {
                    ProgressView("Loading image…")
                        .foregroundStyle(.white.opacity(0.8))
                        .environment(\.colorScheme, .dark)
                        .accessibilityIdentifier("image-preview-loading")
                } else {
                    // EXPANDED_MEDIA_STATE_CLASS_NAME: a black 192pt box with the reason in white.
                    Text("Image unavailable. The file may have been moved or deleted.")
                        .t3Font(size: 14)
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding(24)
                        .frame(width: min(bounds.width, 512), height: 192)
                        .background(.black, in: RoundedRectangle(cornerRadius: 8))
                        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(palette.border.opacity(0.7)) }
                        .accessibilityIdentifier("image-preview-unavailable")
                }
            }
            .contextMenu {
                if case .loaded(let payload, let raster) = image {
                    Button("Save Image…") { save(payload) }
                        .accessibilityIdentifier("save-preview-image")
                    Button("Copy Image") { copy(payload) }
                        .disabled(raster == nil)
                        .accessibilityIdentifier("copy-preview-image")
                }
            }
            caption()
            if let actionError {
                Text(actionError)
                    .t3Font(size: 12)
                    .foregroundStyle(palette.destructiveForeground)
                    .accessibilityIdentifier("image-preview-action-error")
            }
        }
        .background {
            WindowKeyMonitor { event, _ in handleKey(event) }
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
        .task(id: item.payload) {
            let payload = await load(item)
            guard !Task.isCancelled else { return }
            if let payload {
                image = .loaded(payload, ComposerAttachment.preview(payload, maximumSize: 2_000))
            } else {
                image = .unavailable
            }
        }
    }

    private struct Layout {
        /// The image at fit, before zoom.
        let base: CGSize
        /// The visible box: the zoomed image, capped by the bounds.
        let box: CGSize
    }

    private func layout(_ image: CGSize, scale: CGFloat) -> Layout {
        let fit = min(1, bounds.width / max(image.width, 1), bounds.height / max(image.height, 1))
        let base = CGSize(width: image.width * fit, height: image.height * fit)
        return Layout(base: base, box: CGSize(width: min(base.width * scale, bounds.width),
                                              height: min(base.height * scale, bounds.height)))
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control])
        guard modifiers.isEmpty else { return false }
        let current = image.raster.map { layout($0.size, scale: zoom) }
        switch Int(event.keyCode) {
        case kVK_Escape: close()
        case kVK_LeftArrow, kVK_RightArrow:
            let direction = event.keyCode == kVK_LeftArrow ? -1 : 1
            if let current, current.base.width * zoom > current.box.width {
                pan = boundedPan(pan + CGSize(width: CGFloat(-direction) * 48, height: 0), layout: current, scale: zoom)
            } else {
                guard let navigate else { return false }
                navigate(direction)
            }
        case kVK_UpArrow, kVK_DownArrow:
            guard zoom > 1, let current else { return false }
            let direction: CGFloat = event.keyCode == kVK_UpArrow ? 1 : -1
            pan = boundedPan(pan + CGSize(width: 0, height: direction * 48), layout: current, scale: zoom)
        default:
            guard let raster = image.raster else { return false }
            switch event.charactersIgnoringModifiers {
            case "+", "=": updateZoom(zoom * 1.5, raster: raster)
            case "-": updateZoom(zoom / 1.5, raster: raster)
            case "0": updateZoom(1, raster: raster)
            default: return false
            }
        }
        return true
    }

    private func updateZoom(_ value: CGFloat, raster: NSImage) {
        zoom = clampedZoom(value)
        pan = boundedPan(pan, layout: layout(raster.size, scale: zoom), scale: zoom)
    }

    private func clampedZoom(_ scale: CGFloat) -> CGFloat { min(max(scale, 1), 8) }

    private func boundedPan(_ offset: CGSize, layout: Layout, scale: CGFloat) -> CGSize {
        let x = max(0, (layout.base.width * scale - layout.box.width) / 2)
        let y = max(0, (layout.base.height * scale - layout.box.height) / 2)
        return CGSize(width: min(max(offset.width, -x), x), height: min(max(offset.height, -y), y))
    }

    private func copy(_ payload: ComposerAttachment.Payload) {
        actionError = nil
        guard let png = ComposerAttachment.pngForCopy(payload) else {
            actionError = String(localized: "Could not copy image.")
            return
        }
        pasteboard.clearContents()
        if !pasteboard.setData(png, forType: .png) { actionError = String(localized: "Could not copy image.") }
    }

    private func save(_ payload: ComposerAttachment.Payload) {
        actionError = nil
        let panel = NSSavePanel()
        let type: UTType = payload.mimeType == "image/jpeg" ? .jpeg : .png
        let name = item.name as NSString
        panel.nameFieldStringValue = UTType(filenameExtension: name.pathExtension) == type
            ? item.name : "\(name.deletingPathExtension).\(type == .jpeg ? "jpg" : "png")"
        panel.allowedContentTypes = [type]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try payload.data.write(to: url, options: .atomic)
        } catch {
            actionError = error.localizedDescription
        }
    }
}

private func + (left: CGSize, right: CGSize) -> CGSize {
    CGSize(width: left.width + right.width, height: left.height + right.height)
}
