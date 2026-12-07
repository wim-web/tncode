import SwiftUI

/// Geometry shared by surfaces attached to the composer card's top edge (T3 Code's ComposerBanner).
enum ComposerShoulder {
    /// `--chat-composer-drawer-inset`: an attached surface sits this far in from the card's left and right edges.
    static let inset: CGFloat = 22
    /// `--chat-composer-attachment-overlap`: an attached surface's bottom tucks this far under the card.
    static let overlap: CGFloat = 17
}

/// The "Stash" tab on the composer card's top edge (ComposerStashBadge). Its frame includes the
/// `ComposerShoulder.overlap` points that belong under the card, so the card must be drawn above it.
struct ComposerStashBadge: View {
    let count: Int
    let menuOpen: Bool
    let toggle: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("ComposerStashBadge.body")
        let palette = T3Palette(colorScheme, t3Themes)
        Button(action: toggle) {
            HStack(spacing: 4) {
                ComposerShoulderIcon(glyph: .bookmark)
                Text("Stash")
                Text(verbatim: "\(count)")
                    .fontWeight(.medium)
                    .monospacedDigit()
                    .foregroundStyle(palette.mutedForeground)
                    .frame(minWidth: 24)
            }
        }
        .buttonStyle(ComposerShoulderRowStyle(open: menuOpen))
        .accessibilityLabel(Text("Stashed prompts: \(count). Open stash."))
        .accessibilityValue(menuOpen ? Text("Expanded") : Text("Collapsed"))
        .accessibilityIdentifier("open-composer-stash")
        // While the menu is open its own header closes it.
        .allowsHitTesting(!menuOpen)
        .padding(.horizontal, 4)
        .padding(.vertical, 5)
        .modifier(ComposerShoulderSurface())
        .fixedSize()
    }
}

/// The open stash (ComposerStashMenu): an attached surface above the composer card, `card width − 2 × inset`
/// wide. Like the badge, its frame includes the `ComposerShoulder.overlap` points that tuck under the card.
struct ComposerStashView: View {
    let entries: [StashedPrompt]
    let canRestore: Bool
    let restore: (UUID) -> Void
    let delete: (UUID) -> Void
    let close: () -> Void
    @State private var highlighted: UUID?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    @Environment(\.keybindings) private var keybindings

    private var palette: T3Palette { T3Palette(colorScheme, t3Themes) }
    private var stashShortcut: String? { keybindings.label(for: .composerStash, in: .init(composerFocus: true)) }
    private var highlightedEntry: StashedPrompt? { entries.first { $0.id == highlighted } ?? entries.first }
    private static let rowHeight: CGFloat = 24
    private static let maxListHeight: CGFloat = 384

    var body: some View {
        let _ = DiagnosticActivity.shared.count("ComposerStashView.body")
        VStack(alignment: .leading, spacing: 0) {
            Button(action: close) {
                HStack(spacing: 4) {
                    ComposerShoulderIcon(glyph: .bookmark)
                    Text("Stash")
                        .foregroundStyle(palette.mutedForeground)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(verbatim: "\(entries.count)")
                        .fontWeight(.medium)
                        .monospacedDigit()
                        .foregroundStyle(palette.mutedForeground)
                        .frame(minWidth: 24)
                    LucideIcon(.chevronDown, size: 14)
                        .foregroundStyle(palette.mutedForeground)
                        .frame(width: 24, height: 24)
                }
            }
            .buttonStyle(ComposerShoulderRowStyle(open: true))
            .accessibilityLabel("Close stash")
            .accessibilityValue(Text("Expanded"))
            .accessibilityIdentifier("close-composer-stash")
            list
        }
        .padding(4)
        .modifier(ComposerShoulderSurface())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("composer-stash")
        .background {
            WindowKeyMonitor { event, window in handleKey(event, in: window) }
        }
    }

    @ViewBuilder
    private var list: some View {
        let _ = DiagnosticActivity.shared.count("ComposerStashView.list")
        if entries.isEmpty {
            HStack(spacing: 4) {
                Color.clear.frame(width: 24, height: 1)
                Text(stashShortcut.map { String(localized: "Nothing stashed yet.") + " "
                        + String(localized: "Press \($0) with a prompt in the composer to stash it.") }
                     ?? String(localized: "Nothing stashed yet."))
                    .foregroundStyle(palette.mutedForeground)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 20)
            .accessibilityElement(children: .combine)
        } else {
            let height = CGFloat(entries.count) * (Self.rowHeight + 1) - 1
            ScrollViewReader { reader in
                ScrollView {
                    VStack(spacing: 1) {
                        ForEach(entries) { entry in
                            row(entry).id(entry.id)
                        }
                    }
                    .padding(.trailing, height > Self.maxListHeight ? 8 : 0)
                }
                .scrollIndicators(height > Self.maxListHeight ? .automatic : .never)
                .frame(height: min(height, Self.maxListHeight))
                .onChange(of: highlighted) { _, id in
                    if let id { reader.scrollTo(id) }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Stashed prompts")
        }
    }

    private func row(_ entry: StashedPrompt) -> some View {
        let _ = DiagnosticActivity.shared.count("ComposerStashView.row")
        let selected = entry.id == highlightedEntry?.id
        let snippet = Self.snippet(for: entry)
        let images = entry.attachments.filter { $0.payload?.isImage == true }
        let files = entry.attachments.count - images.count
        return HStack(spacing: 4) {
            ComposerShoulderIcon(glyph: .fileText)
            Button { restore(entry.id) } label: {
                Text(verbatim: snippet)
                    .lineLimit(1)
                    .foregroundStyle(palette.foreground.opacity(0.8))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: Self.rowHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canRestore)
            .accessibilityLabel(Text("Restore stashed prompt: \(snippet)"))
            .accessibilityIdentifier("restore-stashed-prompt-\(entry.id)")
            HStack(spacing: 4) {
                if !images.isEmpty {
                    HStack(spacing: -6) {
                        ForEach(images.prefix(3)) { image in
                            Group {
                                if let raster = image.preview(maximumSize: 32) {
                                    Image(nsImage: raster).resizable().scaledToFill()
                                } else {
                                    palette.muted
                                }
                            }
                            .frame(width: 16, height: 16)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                            .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(palette.border.opacity(0.7)) }
                        }
                    }
                    .accessibilityHidden(true)
                }
                if files > 0 {
                    HStack(spacing: 4) {
                        LucideIcon(.file, size: 12)
                        Text(verbatim: "\(files)")
                    }
                    .foregroundStyle(palette.mutedForeground)
                }
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    Text(ProviderCheckedTime.text(since: entry.createdAt, now: context.date))
                        .monospacedDigit()
                        .foregroundStyle(palette.mutedForeground)
                }
                .help(entry.createdAt.formatted())
                Button { delete(entry.id) } label: {
                    LucideIcon(.x, size: 14)
                }
                .buttonStyle(T3IconButtonStyle(size: 24, foreground: palette.mutedForeground))
                .accessibilityLabel("Delete stashed prompt")
                .accessibilityIdentifier("delete-stashed-prompt-\(entry.id)")
            }
            .fixedSize()
        }
        .frame(minHeight: 20)
        .background(selected ? palette.accentFill : .clear, in: RoundedRectangle(cornerRadius: 4))
        .onHover { if $0 { highlighted = entry.id } }
    }

    /// The row text, as T3 Code's stashEntrySnippet writes it.
    static func snippet(for entry: StashedPrompt) -> String {
        let text = entry.prompt.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if !text.isEmpty { return text.count > 90 ? String(text.prefix(90)) + "…" : text }
        let images = entry.attachments.filter { $0.payload?.isImage == true }.count
        let files = entry.attachments.count - images
        let count = images + files
        if count == 0 { return String(localized: "(empty)") }
        if images > 0 && files > 0 {
            return count == 1 ? String(localized: "(1 attachment)") : String(localized: "(\(count) attachments)")
        }
        if files > 0 { return count == 1 ? String(localized: "(1 file)") : String(localized: "(\(count) files)") }
        return count == 1 ? String(localized: "(1 image)") : String(localized: "(\(count) images)")
    }

    private func handleKey(_ event: NSEvent, in window: NSWindow) -> Bool {
        // Keys reach the menu from the composer or from nowhere in particular, not from other fields.
        let responder = window.firstResponder
        guard responder == nil || responder === window || responder is ComposerTextField.Editor ||
                responder is ComposerTextField.Field,
              (responder as? NSTextView)?.hasMarkedText() != true else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        switch Int(event.keyCode) {
        case 53: // Escape
            guard modifiers.isEmpty else { return false }
            if !event.isARepeat { close() }
            return true
        case 125, 126: // Down, Up
            guard modifiers.isEmpty, !entries.isEmpty else { return false }
            let index = entries.firstIndex { $0.id == highlightedEntry?.id } ?? 0
            let offset = event.keyCode == 125 ? 1 : -1
            highlighted = entries[(index + offset + entries.count) % entries.count].id
            return true
        case 36, 76: // Return, keypad Enter
            guard modifiers.isEmpty, let entry = highlightedEntry else { return false }
            if !event.isARepeat && canRestore { restore(entry.id) }
            return true
        case 51: // ⌘⌫
            guard modifiers == [.command] || modifiers == [.control], let entry = highlightedEntry else { return false }
            if !event.isARepeat { delete(entry.id) }
            return true
        default:
            return false
        }
    }
}

/// 12pt glyph centred in the banner's 24pt icon column, always muted.
struct ComposerShoulderIcon: View {
    let glyph: LucideGlyph
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("ComposerShoulderIcon.body")
        LucideIcon(glyph, size: 12)
            .foregroundStyle(T3Palette(colorScheme, t3Themes).mutedForeground)
            .frame(width: 24, height: 24)
    }
}

/// A banner row that is a button: 12pt, radius 12, muted text that brightens on hover over a 5% foreground fill.
struct ComposerShoulderRowStyle: ButtonStyle {
    let open: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    func makeBody(configuration: Configuration) -> some View {
        let _ = DiagnosticActivity.shared.count("ComposerShoulderRowStyle.makeBody")
        Chrome(configuration: configuration, open: open, palette: T3Palette(colorScheme, t3Themes))
    }

    private struct Chrome: View {
        let configuration: ButtonStyleConfiguration
        let open: Bool
        let palette: T3Palette
        @State private var hovering = false

        var body: some View {
            let _ = DiagnosticActivity.shared.count("Chrome.body")
            configuration.label
                .t3Font(size: 12)
                .foregroundStyle(open || hovering ? palette.foreground : palette.mutedForeground)
                .frame(minHeight: 24)
                .background(hovering ? palette.foreground.opacity(0.05) : .clear, in: RoundedRectangle(cornerRadius: 12))
                .contentShape(RoundedRectangle(cornerRadius: 12))
                .animation(.easeOut(duration: 0.2), value: hovering)
                .onHover { hovering = $0 }
        }
    }
}

/// The attached glass surface: rounded top corners, hairline border, and a bottom that runs
/// `ComposerShoulder.overlap` points under the card with only its first point still painted.
struct ComposerShoulderSurface: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    func body(content: Content) -> some View {
        let _ = DiagnosticActivity.shared.count("ComposerShoulderSurface.body")
        let palette = T3Palette(colorScheme, t3Themes)
        let shape = UnevenRoundedRectangle(topLeadingRadius: 16, topTrailingRadius: 16)
        let hidden = ComposerShoulder.overlap - 1
        content
            .t3Font(size: 12)
            .contentShape(Rectangle())
            .padding(.bottom, ComposerShoulder.overlap)
            .background {
                ZStack(alignment: .bottom) {
                    shape.fill(.ultraThinMaterial)
                    shape.fill(palette.composerFill)
                    if palette.isDark {
                        // The dark seam shade: 18% black at the card's edge, gone 10pt above it.
                        LinearGradient(colors: [.black.opacity(0.18), .clear], startPoint: .bottom, endPoint: .top)
                            .frame(height: 10)
                            .padding(.bottom, ComposerShoulder.overlap)
                    }
                    shape.strokeBorder(palette.composerBorder)
                }
                .mask {
                    VStack(spacing: 0) {
                        Rectangle()
                        Color.clear.frame(height: hidden)
                    }
                }
                .allowsHitTesting(false)
            }
    }
}

/// One of T3 Code's composer banners: an attached surface above the card with an icon, a title, an optional
/// description, optional actions after them and an optional dismiss button (ComposerBanner.tsx).
struct ComposerBanner: View {
    enum Icon {
        case glyph(LucideGlyph)
        case text(String)
    }

    let icon: Icon
    let title: String
    var description: String? = nil
    /// Small text buttons and figures after the text, 10pt apart, as T3 Code's banner actions.
    var actions: AnyView? = nil
    var dismissLabel: String? = nil
    var dismiss: (() -> Void)? = nil
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("ComposerBanner.body")
        let palette = T3Palette(colorScheme, t3Themes)
        HStack(alignment: .top, spacing: 0) {
            Group {
                switch icon {
                case .glyph(let glyph): LucideIcon(glyph, size: 14)
                case .text(let text): Text(verbatim: text).t3Font(size: 12)
                }
            }
            .foregroundStyle(palette.secondaryLabel)
            .frame(width: 28, height: 16)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: title)
                    .foregroundStyle(palette.foreground)
                if let description {
                    Text(verbatim: description)
                        .foregroundStyle(palette.secondaryLabel)
                }
            }
            .t3Font(size: 12)
            .lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 1)
            if let actions {
                HStack(spacing: 10) { actions }
                    .t3Font(size: 12)
                    .foregroundStyle(palette.secondaryLabel)
                    .fixedSize()
                    .padding(.leading, 6)
            }
            if let dismiss, let dismissLabel {
                Button(action: dismiss) {
                    LucideIcon(.x, size: 14)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(T3ChipButtonStyle(height: 24, horizontalPadding: 0, foreground: palette.secondaryLabel))
                .help(dismissLabel)
                .accessibilityLabel(dismissLabel)
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 4)
        .modifier(ComposerShoulderSurface())
        .accessibilityElement(children: .contain)
    }
}
