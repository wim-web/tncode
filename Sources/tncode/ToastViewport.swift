import AppKit
import SwiftUI

/// Where each card of T3 Code's toast stack sits (`ToastViewport` and its `--toast-*` variables, top position).
/// Collapsed, the front card shows whole and each card behind it is drawn at the front card's height, 10% smaller
/// per step and 12pt lower, so its bottom edge peeks out; expanded (the pointer over the stack), every card shows
/// whole, 12pt apart. Cards after the limit stay hidden until one in front closes.
struct ToastStackLayout: Equatable {
    struct Placement: Equatable {
        var offsetY: CGFloat
        var scale: CGFloat
        /// The height a card behind the front one is drawn at while collapsed; nil for its own.
        var height: CGFloat?
        var showsContent: Bool
        /// Base UI's `data-limited`: past the limit, transparent.
        var hidden: Bool
    }

    static let gap: CGFloat = 12
    static let peek: CGFloat = 12

    let placements: [Placement]
    /// The stack's height, gaps included, for the area the pointer expands it in.
    let height: CGFloat

    init(heights: [CGFloat], expanded: Bool, limit: Int = ToastCenter.limit) {
        let front = heights.first ?? 0
        var placements: [Placement] = []
        var above: CGFloat = 0
        for (index, height) in heights.enumerated() {
            let step = CGFloat(index)
            if expanded || index == 0 {
                placements.append(Placement(offsetY: above + step * Self.gap, scale: 1, height: nil,
                                            showsContent: true, hidden: index >= limit))
            } else {
                let scale = max(0, 1 - step * 0.1)
                placements.append(Placement(offsetY: step * Self.peek + (1 - scale) * front, scale: scale,
                                            height: front, showsContent: false, hidden: index >= limit))
            }
            above += height
        }
        self.placements = placements
        let shown = min(heights.count, limit)
        if shown == 0 {
            height = 0
        } else if expanded {
            height = heights.prefix(shown).reduce(0, +) + CGFloat(shown - 1) * Self.gap
        } else {
            height = front + CGFloat(shown - 1) * Self.peek
        }
    }
}

/// T3 Code's toast viewport: the stack at the window's top right, below the 52pt top bar, above the workspace,
/// Settings and popups. Hovering expands it and pauses every countdown, as do the window going to the background.
struct ToastViewport: View {
    @ObservedObject var center: ToastCenter
    /// The open thread: toasts that belong to another thread wait until it opens again.
    let threadID: UUID?
    let pasteboard: NSPasteboard
    @State private var heights: [UUID: CGFloat] = [:]
    @State private var expanded = false
    @Environment(\.controlActiveState) private var activeState

    /// `max-w-90`.
    static let maxWidth: CGFloat = 360

    /// `--toast-inset`: 16pt, 32pt from the `sm` breakpoint.
    static func inset(windowWidth: CGFloat) -> CGFloat { windowWidth >= 640 ? 32 : 16 }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("ToastViewport.body")
        GeometryReader { window in
            let inset = Self.inset(windowWidth: window.size.width)
            stack(width: max(0, min(Self.maxWidth, window.size.width - inset * 2)), inset: inset)
                .padding(.top, inset + WorkspaceLayout.headerHeight)
                .padding(.trailing, inset)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        }
        .ignoresSafeArea()
        .onChange(of: activeState, initial: true) { _, state in center.setWindowActive(state == .key) }
        .onChange(of: center.toasts.isEmpty) { _, empty in if empty { setExpanded(false) } }
    }

    private func stack(width: CGFloat, inset: CGFloat) -> some View {
        let _ = DiagnosticActivity.shared.count("ToastViewport.stack")
        let toasts = center.visible(in: threadID)
        let layout = ToastStackLayout(heights: toasts.map { heights[$0.id] ?? 0 }, expanded: expanded)
        let slide = width + inset
        return ZStack(alignment: .top) {
            ForEach(Array(toasts.enumerated()), id: \.element.id) { index, toast in
                let placement = layout.placements[index]
                ToastCard(toast: toast, width: width, height: placement.height, showsContent: placement.showsContent,
                          pasteboard: pasteboard, close: { center.close(toast.id) }) { height in
                    if heights[toast.id] != height { heights[toast.id] = height }
                }
                .scaleEffect(placement.scale, anchor: .top)
                .offset(y: placement.offsetY)
                .opacity(placement.hidden ? 0 : 1)
                .allowsHitTesting(!placement.hidden && (index == 0 || expanded))
                .zIndex(Double(-index))
                .transition(.asymmetric(insertion: .offset(x: slide),
                                        removal: .offset(x: slide).combined(with: .opacity)))
            }
        }
        .frame(width: width, height: layout.height, alignment: .top)
        .contentShape(Rectangle())
        .onHover { setExpanded($0) }
        .animation(.timingCurve(0.22, 1, 0.36, 1, duration: 0.5), value: layout)
        .animation(.timingCurve(0.22, 1, 0.36, 1, duration: 0.5), value: toasts.map(\.id))
        .onChange(of: center.toasts.map(\.id)) { _, ids in
            let open = Set(ids)
            heights = heights.filter { open.contains($0.key) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Notifications"))
        .accessibilityIdentifier("toast-viewport")
    }

    private func setExpanded(_ hovering: Bool) {
        let expand = hovering && !center.toasts.isEmpty
        if expanded != expand { expanded = expand }
        center.setHovering(expand)
    }
}

/// One toast: the type's icon and the title, the description below in muted text, "Copy error" on an error with
/// a description, and the round close button over the top-right corner.
private struct ToastCard: View {
    let toast: ToastItem
    let width: CGFloat
    let height: CGFloat?
    let showsContent: Bool
    let pasteboard: NSPasteboard
    let close: () -> Void
    let measured: (CGFloat) -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    private var palette: T3Palette { T3Palette(colorScheme, t3Themes) }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("ToastCard.body")
        content
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { measured($0) }
            .opacity(showsContent ? 1 : 0)
            .animation(.easeOut(duration: 0.25), value: showsContent)
            .allowsHitTesting(showsContent)
            .frame(width: width, alignment: .leading)
            .frame(height: height, alignment: .top)
            .modifier(ToastSurface())
            .overlay(alignment: .topTrailing) {
                // A card behind the front one shows only its edge, so its button stays hidden with its content.
                ToastCloseButton(action: close)
                    .offset(x: 6, y: -6)
                    .opacity(showsContent ? 1 : 0)
                    .allowsHitTesting(showsContent)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("toast")
            .onAppear(perform: announce)
            .onChange(of: toast.updateKey) { _, _ in announce() }
    }

    /// `flex items-center justify-between gap-1.5 py-3 pl-3.5`, with room for the trailing controls or the close
    /// button on the right.
    private var content: some View {
        let _ = DiagnosticActivity.shared.count("ToastCard.content")
        let copyable = toast.copyableError
        return HStack(alignment: .center, spacing: 6) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .top, spacing: 8) {
                    if let kind = toast.kind {
                        ToastIcon(kind: kind)
                            .frame(width: 16, height: 20)
                    }
                    Text(verbatim: toast.title)
                        .t3Font(size: 14, weight: .medium)
                        .lineSpacing(3)
                        .foregroundStyle(palette.foreground)
                        .frame(minHeight: 20)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("toast-title")
                }
                .padding(.trailing, copyable == nil ? 24 : 0)
                if let description = toast.description {
                    descriptionText(description)
                        .t3Font(size: 14)
                        .lineSpacing(3)
                        .foregroundStyle(palette.mutedForeground)
                        .tint(palette.mutedForeground)
                        .lineLimit(toast.kind == .error && description.count >= 180 ? 4 : nil)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("toast-description")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let copyable {
                ToastCopyErrorButton(text: copyable, pasteboard: pasteboard)
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, copyable == nil ? 14 : 24)
        .padding(.vertical, 12)
    }

    /// The description, then the toast's link (`ml-2 underline decoration-dotted underline-offset-4`, an arrow
    /// turned up-right), which opens in the browser.
    private func descriptionText(_ description: String) -> Text {
        guard let link = toast.link else { return Text(verbatim: description) }
        var label = AttributedString(link.title + " ↗")
        label.link = link.url
        label.underlineStyle = Text.LineStyle(pattern: .dot)
        return Text(verbatim: description + "  ") + Text(label)
    }

    /// Base UI's live region reads each toast as it arrives.
    private func announce() {
        guard showsContent else { return }
        let text = [toast.title, toast.description].compactMap { $0 }.joined(separator: ". ")
        AccessibilityNotification.Announcement(text).post()
    }
}

/// `vr`: circle-alert (error), info, loader (loading), circle-check (success) and triangle-alert (warning), in the
/// type's colour.
private struct ToastIcon: View {
    let kind: ToastKind
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("ToastIcon.body")
        let palette = T3Palette(colorScheme, t3Themes)
        switch kind {
        case .error: LucideIcon(.circleAlert).foregroundStyle(palette.destructive)
        case .info: LucideIcon(.info).foregroundStyle(palette.info)
        case .success: LucideIcon(.circleCheck).foregroundStyle(palette.success)
        case .warning: LucideIcon(.triangleAlert).foregroundStyle(palette.warning)
        case .loading: ToastSpinner().foregroundStyle(palette.foreground.opacity(0.8))
        }
    }
}

private struct ToastSpinner: View {
    @State private var turned = false

    var body: some View {
        let _ = DiagnosticActivity.shared.count("ToastSpinner.body")
        LucideIcon(.loaderCircle)
            .rotationEffect(.degrees(turned ? 360 : 0))
            .animation(.linear(duration: 1).repeatForever(autoreverses: false), value: turned)
            .onAppear { turned = true }
            .accessibilityLabel(Text("Loading"))
    }
}

/// `toast-close`: a 24pt round button half outside the card's corner, with a 12pt x.
private struct ToastCloseButton: View {
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("ToastCloseButton.body")
        let palette = T3Palette(colorScheme, t3Themes)
        Button(action: action) {
            LucideShape(glyph: .x)
                .stroke(style: StrokeStyle(lineWidth: 2.25 * 12 / 24, lineCap: .round, lineJoin: .round))
                .frame(width: 12, height: 12)
                .foregroundStyle(hovering ? palette.foreground : palette.mutedForeground)
                .frame(width: 24, height: 24)
                .background(Circle().fill(hovering ? palette.popover : palette.popover.opacity(0.92)))
                .background(Circle().fill(.ultraThinMaterial))
                .overlay(Circle().strokeBorder(palette.border.opacity(0.6)))
                .shadow(color: .black.opacity(0.05), radius: 1, y: 1)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hovering = $0 }
        .accessibilityLabel(Text("Dismiss notification"))
        .accessibilityIdentifier("toast-close")
    }
}

/// `CopyErrorButton`: copies an error toast's description; a check stands in for two seconds after.
private struct ToastCopyErrorButton: View {
    let text: String
    let pasteboard: NSPasteboard
    @State private var copied = false
    @State private var reset: Task<Void, Never>?
    @State private var hovering = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("ToastCopyErrorButton.body")
        let palette = T3Palette(colorScheme, t3Themes)
        let label = copied ? String(localized: "Copied error") : String(localized: "Copy error")
        Button(action: copy) {
            Group {
                if copied {
                    LucideIcon(.check, size: 12).foregroundStyle(palette.success)
                } else {
                    LucideIcon(.copy, size: 12)
                        .foregroundStyle(palette.mutedForeground.opacity(hovering ? 1 : 0.8))
                }
            }
            .frame(width: 20, height: 20)
            .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hovering = $0 }
        .help(Text(verbatim: label))
        .accessibilityLabel(Text(verbatim: label))
        .accessibilityIdentifier("toast-copy-error")
        .onDisappear { reset?.cancel() }
    }

    private func copy() {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        copied = true
        reset?.cancel()
        reset = Task {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            copied = false
        }
    }
}

/// `dropdown-glass rounded-lg shadow-xl shadow-black/25`: the popup glass with a hairline border, and Tailwind's
/// two-layer extra-large shadow kept outside the card so none shows through the glass.
private struct ToastSurface: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    func body(content: Content) -> some View {
        let _ = DiagnosticActivity.shared.count("ToastSurface.body")
        let palette = T3Palette(colorScheme, t3Themes)
        let shape = RoundedRectangle(cornerRadius: 8)
        content
            .background(palette.dropdownGlass, in: shape)
            .background(.ultraThinMaterial, in: shape)
            .clipShape(shape)
            .overlay { shape.strokeBorder(palette.dropdownBorder).allowsHitTesting(false) }
            .background {
                // 0 20px 25px -5px and 0 8px 10px -6px: a box shadow's negative spread is the shadow of a smaller box.
                ZStack {
                    shape.inset(by: 5).fill(Color.black).shadow(color: .black.opacity(0.25), radius: 12.5, y: 20)
                    shape.inset(by: 6).fill(Color.black).shadow(color: .black.opacity(0.25), radius: 5, y: 8)
                }
                .mask { T3PopupShadowMask(radius: 8).fill(style: FillStyle(eoFill: true)) }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
    }
}
